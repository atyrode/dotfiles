{
  pkgs,
  wslConfig,
  wslNatConfig,
}:
let
  privateFixture = wslAddress.cutoverFixture.lan4;
  wslAddress = import ../../fleet/machines/wsl/address.nix;
  ciAddress = import ../../fleet/machines/ci-01/address.nix;
  devAddress = import ../../fleet/machines/dev-01/address.nix;
  deniedIPv4 = pkgs.lib.concatStringsSep ", " (
    ciAddress.blockedJobIPv4
    ++ map (host: (import (../../fleet/machines + "/${host}/address.nix")).ipv4) (
      import ../../fleet/ci-hosts.nix
    )
    ++ [ devAddress.ipv4 ]
    ++ wslAddress.blockedAdditionalIPv4
  );
  manager = pkgs.lib.findFirst (
    p: pkgs.lib.getName p == "ci-burst"
  ) (throw "ci-burst is missing from the WSL system packages") wslConfig.environment.systemPackages;
  probe = ../../modules/nixos/myparcelle-ci-wsl-probe.sh;
  canary = ../../modules/nixos/myparcelle-ci-wsl-canary.py;
  budget = import ../../modules/nixos/myparcelle-ci-wsl-budget.nix wslConfig.services.myparcelle-ci-wsl.attestBudget;
  images = import ../../modules/nixos/myparcelle-ci-images.nix;
  pinned = [
    images.runnerImage
    images.dindImage
  ]
  ++ images.serviceImages
  ++ pkgs.lib.optional (images.warmImage != null) images.warmImage;
  repositories = pkgs.lib.unique (map (images.repositoryOf pkgs.lib) pinned);
  coreFilter = pkgs.lib.head (
    pkgs.lib.splitString " " (
      pkgs.lib.removePrefix "|" wslConfig.boot.kernel.sysctl."kernel.core_pattern"
    )
  );
  autoService = wslConfig.systemd.services."myparcelle-ci-wsl-attest-auto";
  autoPath = wslConfig.systemd.paths."myparcelle-ci-wsl-attest-auto";
  capBytes = wslConfig.services.myparcelle-ci-wsl.bandwidthMbit * 125000;
  upBytes = wslConfig.services.myparcelle-ci-wsl.uploadMbit * 125000;
in
pkgs.runCommand "check-wsl-ci-attest"
  {
    nativeBuildInputs = [
      pkgs.powershell
      pkgs.jq
      pkgs.python3
      pkgs.bun
      pkgs.curl
      pkgs.util-linux
    ];
  }
  ''
    # Use the actual dispatcher and the immutable helper it execs after sudo.
    cli=${pkgs.lib.getExe manager}
    attest=$(awk -F= '$1 == "export WSL_CI_ATTEST" { print $2 }' "$cli")
    test -x "$attest"
    status=0
    PATH=/nonexistent "$cli" attest --release-hold > error 2>&1 || status=$?
    test "$status" = 64
    grep -Fx 'ci-burst: unprivileged usage: ci-burst on | off | status | auto-on | idle-off | epoch | button-on | button-off' error

    status=0
    PATH=/nonexistent "$attest" unexpected > error 2>&1 || status=$?
    test "$status" = 64
    grep -Fx 'FAIL: usage: sudo ci-burst attest [--release-hold]' error

    status=0
    PATH=/nonexistent "$attest" --release-hold > error 2>&1 || status=$?
    test "$status" = 1
    grep -Fx 'FAIL: WSL CI attestation: local console preflight (exit 1); do not enable burst.' error

    # The unit's mode refuses any caller that is not the running unit itself.
    status=0
    PATH=/nonexistent INVOCATION_ID=0123 "$attest" --auto > error 2>&1 || status=$?
    test "$status" = 1
    grep -Fx 'attest --auto runs only as the attest-auto unit.' error

    # Verify the isolated path of the installed privileged orchestrator, too.
    attest_path=$(grep '^export PATH=' "$attest")
    (
      PATH=/nonexistent
      eval "$attest_path"
      for tool in base64 cat chmod flock grep iconv ip jq mktemp readlink rm sed sleep systemctl timeout touch tr; do
        command -v "$tool" >/dev/null || { echo "ci-burst attest runtime PATH lacks $tool" >&2; exit 1; }
      done
    )

    # Load the actual packaged manager's PATH declaration, without a login
    # profile or any Nix builder tools. Exercise the same host probe that
    # ci-burst verify launches, against a sandbox-local listener.
    runtime_path=$(grep '^export PATH=' ${pkgs.lib.getExe manager})
    (
      PATH=/nonexistent
      eval "$runtime_path"
      for tool in awk bash blockdev cat chown cp curl cut date dd df dmsetup docker env find findmnt flock grep head install ip journalctl jq losetup mkfifo mktemp mount mountpoint mv nft nproc python3 readlink rm runuser setpriv sha256sum sleep sort stat sync systemctl tail timeout touch tr uname unshare; do
        command -v "$tool" >/dev/null || { echo "ci-burst runtime PATH lacks $tool" >&2; exit 1; }
      done
      endpoint=host4=127.0.0.1:45938
      python3 ${canary} "$endpoint" > listener.log 2>&1 &
      listener=$!
      trap 'kill "$listener"; wait "$listener" || true' EXIT
      for _ in {1..40}; do
        if grep -q '^READY:' listener.log; then break; fi
        kill -0 "$listener"
        sleep 0.05
      done
      bash ${probe} --positive "$endpoint"
      # All canaries are probed at once; each verdict still names its own
      # canary. The listening one must fail, the closed one must not.
      status=0
      bash ${probe} --network-only "$endpoint" lan4=127.0.0.1:45939 > parallel 2>&1 || status=$?
      test "$status" = 1
      grep -Fx 'FAIL: host4 accepted TCP' parallel
      grep -Fx 'FAIL: host4 accepted UDP' parallel
      grep -Fx 'FAIL: network canary checks failed (network); see the lines above' parallel
      if grep -q 'lan4' parallel; then exit 1; fi
      echo 'PASS: parallel canary probes attribute each failure to its own canary'
      python3 ${./wsl-ci-processes-test.py} ${../../modules/nixos/myparcelle-ci-wsl-processes.py}
      python3 ${./wsl-ci-canary-stats-test.py} ${../../modules/nixos/myparcelle-ci-wsl-counts.sh} ${canary}

      # A manual off --hold calls this same marker writer under the admission
      # lock. No sleep: two assertions on an already-held pool must differ.
      source ${../../modules/nixos/myparcelle-ci-wsl-hold.sh}
      hold=$PWD/operator-hold
      test "$(hold_id "$hold")" = absent
      touch "$hold"
      legacy=$(hold_id "$hold")
      test "$legacy" != absent
      replace_hold "$hold"
      first=$(hold_id "$hold")
      replace_hold "$hold"
      second=$(hold_id "$hold")
      test "$first" != "$legacy"
      test "$second" != "$first"
      echo 'PASS: reasserting an existing operator hold invalidates the prior release identity'
    )

    # Deadlines: the orchestrator's budget ends before the probe is killed,
    # which happens before the Windows listeners expire and are killed.
    test ${toString budget.orchestratorSeconds} -lt ${toString budget.probeSeconds}
    test ${toString budget.probeSeconds} -lt ${toString budget.listenerSeconds}
    test ${toString budget.listenerSeconds} -lt ${toString budget.nativeKillSeconds}
    # The installed scripts carry exactly these values.
    fixture=$(sed -n "s/^fixture=//p" "$attest")
    grep -Fx 'probe_seconds=${toString budget.probeSeconds}' "$fixture"
    grep -F 'timeout -k 10s "''${probe_seconds}s" "$burst" attest-probe' "$fixture"
    grep -Fx 'listener_seconds=${toString budget.listenerSeconds}' "$attest"
    grep -Fx 'native_kill_seconds=${toString budget.nativeKillSeconds}' "$attest"
    grep -Fx 'export WSL_CI_ATTEST_PROBE_SECONDS=${toString budget.probeSeconds}' "$cli"
    echo 'PASS: orchestrator budget ${toString budget.orchestratorSeconds}s < probe ${toString budget.probeSeconds}s < listeners ${toString budget.listenerSeconds}s < kill ${toString budget.nativeKillSeconds}s'

    # Every orchestrator failure branch, resumption and archive tampering, on
    # the installed manager's PATH only, so a missing runtime tool fails here.
    (
      PATH=/nonexistent
      eval "$runtime_path"
      bash ${./wsl-ci-slots-test.sh} ${../../modules/nixos/myparcelle-ci-wsl-slots.sh} \
        ${../../modules/nixos/myparcelle-ci-wsl-slot-report.sh} ${../../modules/nixos/myparcelle-ci-wsl-hold.sh} \
        ${../../modules/nixos/myparcelle-ci-wsl-images.py} ${./wsl-ci-fake-docker.sh} \
        ${../../modules/nixos/myparcelle-ci-wsl-control.sh} ${../../modules/nixos/myparcelle-ci-wsl-store-resize.sh}
    )
    # Local-only stop and graceful apply are separate paths.
    bash ${./wsl-ci-stop-test.sh} ${../../modules/nixos/myparcelle-ci-wsl-control.sh} \
      ${../../modules/nixos/myparcelle-ci-wsl-hold.sh} ${../../modules/nixos/myparcelle-ci-wsl-engine-stop.py} \
      ${../../modules/nixos/myparcelle-ci-wsl-slots.sh} ${../../modules/nixos/myparcelle-ci-wsl-slot-report.sh} \
      ${../../modules/nixos/myparcelle-ci-wsl-report.sh} ${../../modules/nixos/myparcelle-ci-wsl-auto.sh}
    python3 ${./wsl-ci-observation-test.py} ${../../fleet/wsl-ci-observation.sql}
    bash ${./wsl-ci-idle-off-test.sh} ${../../modules/nixos/myparcelle-ci-wsl-control.sh} \
      ${../../modules/nixos/myparcelle-ci-wsl-hold.sh}
    bash ${./wsl-ci-button-test.sh} ${../../modules/nixos/myparcelle-ci-wsl-control.sh} \
      ${../../modules/nixos/myparcelle-ci-wsl-hold.sh}
    bash ${./wsl-ci-apply-test.sh} ${../../pkgs/atyrode/lib/apply.sh} ${../../pkgs/atyrode/lib/clean.sh}

    # Execute the real core-pattern filter, substituting only its downstream handler.
    sed 's@^exec /nix/store/[^ ]*/lib/systemd/systemd-coredump .*@exit 42@' ${coreFilter} > core-filter
    grep -Fx 'exit 42' core-filter
    for crashing_uid in 941 942 943; do
      bash core-filter 1 "$crashing_uid"
    done
    forwarded=0
    bash core-filter 1 944 || forwarded=$?
    test "$forwarded" = 42
    # The plain-words status report and the daily traffic ledger.
    (
      PATH=/nonexistent
      eval "$runtime_path"
      bash ${./wsl-ci-report-test.sh} ${../../modules/nixos/myparcelle-ci-wsl-report.sh}
    )
    # The post-apply attestation's outcomes, hold handling and result line.
    (
      PATH=/nonexistent
      eval "$runtime_path"
      bash ${./wsl-ci-auto-test.sh} ${../../modules/nixos/myparcelle-ci-wsl-auto.sh} \
        ${../../modules/nixos/myparcelle-ci-wsl-hold.sh} ${../../modules/nixos/myparcelle-ci-wsl-report.sh}
    )
    # Only activation of a switch (an apply) requests it: never boot
    # activation (no NIXOS_ACTION), a dry activation or a boot entry.
    mkdir -m 0700 act
    printf 'legacy-request\n' > act/attest-request
    printf 'recordid=restore-a\n' > act/apply-restore
    previous_request=
    for action in "" boot dry-activate switch test; do
      rm -f act/attest-pending act-run/attest-wake
      systemConfig=/nix/store/aaaa-nixos-system-wsl-x NIXOS_ACTION=$action bash ${
        pkgs.writeText "attest-request-activation" (
          builtins.replaceStrings
            [ "/var/lib/myparcelle-ci-wsl" "/run/myparcelle-ci-wsl" ]
            [ "$PWD/act" "$PWD/act-run" ]
            wslConfig.system.activationScripts."myparcelle-ci-wsl-attest-request".text
        )
      }
      case $action in
        switch | test)
          mapfile -t request < act/attest-pending
          test "''${#request[@]}" = 3
          test "''${request[0]}" = /nix/store/aaaa-nixos-system-wsl-x
          [[ ''${request[1]} =~ ^[0-9a-f-]{36}$ && ''${request[1]} != "$previous_request" ]]
          test "''${request[2]}" = restore-a
          previous_request=''${request[1]}
          test -f act-run/attest-wake
          ;;
        *) test ! -e act/attest-pending && test ! -e act-run/attest-wake ;;
      esac
    done
    test "$(cat act/attest-request)" = legacy-request # Do not wake the old watcher or adopt old work.
    test "$(stat -c %a act)" = 700
    test ${autoService.serviceConfig.Type} = exec
    test '${pkgs.lib.concatStringsSep " " autoService.unitConfig.ConditionPathExists}' = '|/var/lib/myparcelle-ci-wsl/attest-pending |/run/myparcelle-ci-wsl/attest-wake'
    test ${autoPath.pathConfig.PathExists} = /run/myparcelle-ci-wsl/attest-wake
    test ${autoPath.pathConfig.Unit} = myparcelle-ci-wsl-attest-auto.service
    bash ${
      pkgs.writeText "attest-wake-claim" (
        builtins.replaceStrings [ "/run/myparcelle-ci-wsl" ] [ "$PWD/act-run" ]
          autoService.serviceConfig.ExecStartPre
      )
    }
    test ! -e act-run/attest-wake
    test -s act/attest-pending
    echo 'PASS: only an applied switch requests the post-apply attestation; its unit never blocks the switch'
    # One shared download ceiling and one shared upload ceiling for the engine
    # UID (every slot) and the fetch UID, each counted before and after.
    # The egress script calls flock (the cut state's lock): its PATH must carry it.
    egress=${wslConfig.systemd.services.myparcelle-ci-wsl-egress.serviceConfig.ExecStart}
    grep -E '^export PATH=.*util-linux' "$egress"
    rules=$(grep -o '/nix/store/[a-z0-9]*-myparcelle-ci-wsl-egress.nft' ${wslConfig.systemd.services.myparcelle-ci-wsl-egress.serviceConfig.ExecStart})
    grep -Fx 'add limit inet myparcelle_ci_wsl bandwidth_down { rate over ${toString capBytes} bytes/second burst ${toString (capBytes / 4)} bytes }' "$rules"
    grep -Fx 'add limit inet myparcelle_ci_wsl bandwidth_up { rate over ${toString upBytes} bytes/second burst ${toString (upBytes / 4)} bytes }' "$rules"
    grep -Fx 'add rule inet myparcelle_ci_wsl output meta skuid { 941, 942, 943 } ct mark set ct mark or 0x00100000' "$rules"
    grep -Fx 'add rule inet myparcelle_ci_wsl output ct mark and 0x00100000 == 0x00100000 limit name "bandwidth_up" counter name pool_up_dropped drop' "$rules"
    grep -Fx 'add rule inet myparcelle_ci_wsl output ct mark and 0x00100000 == 0x00100000 counter name pool_up' "$rules"
    grep -Fx 'add rule inet myparcelle_ci_wsl input ct mark and 0x00100000 == 0x00100000 limit name "bandwidth_down" counter name pool_down_dropped drop' "$rules"
    grep -Fx 'add rule inet myparcelle_ci_wsl input ct mark and 0x00100000 == 0x00100000 counter name pool_down' "$rules"
    # The delivered counter comes after the dropping rule, so it never counts a dropped packet.
    test "$(grep -n 'limit name "bandwidth_up" counter name pool_up_dropped drop' "$rules" | cut -d: -f1)" -lt "$(grep -n 'counter name pool_up$' "$rules" | cut -d: -f1)"
    test "$(grep -n 'limit name "bandwidth_down" counter name pool_down_dropped drop' "$rules" | cut -d: -f1)" -lt "$(grep -n 'counter name pool_down$' "$rules" | cut -d: -f1)"
    grep -Fx 'export WSL_CI_FETCH_UID=942' "$cli"
    grep -Fx 'export WSL_CI_REG_UID=943' "$cli"
    # The policy follows the declared networking mode: the egress interface is the one the
    # probe route uses (NAT always names eth0), and the controller refuses another running mode.
    grep -Fx 'export WSL_CI_NETWORKING_MODE=${wslConfig.services.myparcelle-ci-wsl.networkingMode}' "$cli"
    grep -Fx 'add rule inet myparcelle_ci_wsl output meta skuid 941 oifname != $uplink goto deny' "$rules"
    grep -F 'nft -D "uplink=\"$uplink\"" -f' "$egress"
    grep -F '== nat ]]; then [[ $uplink == eth0 ]]; fi' "$egress"
    # Mirrored: the guest owns the host's LAN address and its own firewall is masked, so a boot-time
    # unit, independent of the pool and of the on-demand egress table, drops new TCP/UDP flows from
    # every interface but loopback (`lo`, WSL's `loopback0`) and the overlay (dev-01's UDP exempt).
    # NAT keeps no such rule or unit (Windows reaches the guest over eth0): the declared mode is
    # evaluated both ways below, and only the mirrored one has the unit to look at.
    ${pkgs.lib.optionalString (wslConfig.services.myparcelle-ci-wsl.networkingMode == "mirrored") ''
      guard='${wslConfig.systemd.services.myparcelle-ci-wsl-inbound-guard.serviceConfig.ExecStart}'
      guard_rules=$(echo "$guard" | grep -o '/nix/store/[a-z0-9]*-myparcelle-ci-wsl-inbound.nft')
      grep -Fx 'add rule inet myparcelle_ci_wsl_inbound input iifname != { "lo", "loopback0", "fleet" } meta l4proto { tcp, udp } ct state new drop' "$guard_rules"
      grep -F 'meta l4proto udp ct state new ip saddr' "$guard_rules"
      grep -F 'meta l4proto udp ct state new ip6 saddr' "$guard_rules"
      test ${toString (builtins.elem "multi-user.target" wslConfig.systemd.services.myparcelle-ci-wsl-inbound-guard.wantedBy)} = 1
      if grep -F 'counter' "$guard_rules"; then exit 1; fi
      if grep -F 'inbound' "$rules"; then exit 1; fi
    ''}
    # The NAT rollback (the same system with the mode switched): no inbound guard unit at all, the
    # controller told it is NAT, and the egress policy still evaluates.
    test "${toString (builtins.hasAttr "myparcelle-ci-wsl-inbound-guard.service" wslNatConfig.systemd.units)}" = ""
    grep -Fx 'export WSL_CI_NETWORKING_MODE=nat' ${
      pkgs.lib.getExe (
        pkgs.lib.findFirst (p: pkgs.lib.getName p == "ci-burst")
          (throw "ci-burst is missing from the NAT rollback's packages")
          wslNatConfig.environment.systemPackages
      )
    }
    nat_egress='${wslNatConfig.systemd.services.myparcelle-ci-wsl-egress.serviceConfig.ExecStart}'
    nat_rules=$(grep -o '/nix/store/[a-z0-9]*-myparcelle-ci-wsl-egress.nft' "$nat_egress")
    grep -Fx 'add rule inet myparcelle_ci_wsl output meta skuid 941 oifname != $uplink goto deny' "$nat_rules"
    if grep -F 'inbound' "$nat_rules"; then exit 1; fi
    echo 'PASS: one ${toString wslConfig.services.myparcelle-ci-wsl.bandwidthMbit} Mbit/s download and one ${toString wslConfig.services.myparcelle-ci-wsl.uploadMbit} Mbit/s upload ceiling cover every slot and the fetch'
    # The unprivileged fetch gets the same destination denies as a slot.
    grep -Fx 'add rule inet myparcelle_ci_wsl output meta skuid { 941, 942, 943 } meta nfproto ipv6 goto deny' "$rules"
    grep -Fx 'add rule inet myparcelle_ci_wsl output meta skuid { 941, 942, 943 } ip daddr { ${deniedIPv4} } goto deny' "$rules"
    # A missing archive at template preparation is not a transient job error.
    test ${
      wslConfig.systemd.services."myparcelle-ci-wsl-slot@".serviceConfig.RestartPreventExitStatus
    } = 78
    grep -Fx '  (ensure_warm fetch) 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- </dev/null &' ${../../modules/nixos/myparcelle-ci-wsl-control.sh}
    test "$(grep -c 'ensure_warm fetch' ${../../modules/nixos/myparcelle-ci-wsl-control.sh})" = 1
    echo 'PASS: only the warm command fetches warm images; an unusable required archive stops the slot without retry'
    # The warm set: loading, refusal of a tampered archive, the fetch. On the
    # installed manager's PATH only.
    (
      PATH=/nonexistent
      eval "$runtime_path"
      bash ${./wsl-ci-warm-test.sh} ${../../modules/nixos/myparcelle-ci-wsl-slots.sh} \
        ${../../modules/nixos/myparcelle-ci-wsl-images.py} ${./wsl-ci-warm-fake-docker.py}
    )
    # The authenticated pull of the private warm image, against a real
    # authenticated registry on loopback with the real skopeo.
    bash ${./wsl-ci-auth-test.sh} ${../../modules/nixos/myparcelle-ci-wsl-slots.sh} \
      ${../../modules/nixos/myparcelle-ci-wsl-images.py} ${pkgs.lib.getExe pkgs.distribution} \
      ${pkgs.apacheHttpd}/bin/htpasswd ${pkgs.lib.getExe pkgs.skopeo}
    # Preparing a cold warm set with the pool off: the controller's own admission
    # functions against the same authenticated registry and the real skopeo.
    bash ${./wsl-ci-warm-admission-test.sh} ${../../modules/nixos/myparcelle-ci-wsl-control.sh} \
      ${../../modules/nixos/myparcelle-ci-wsl-hold.sh} ${../../modules/nixos/myparcelle-ci-wsl-slots.sh} \
      ${../../modules/nixos/myparcelle-ci-wsl-images.py} ${pkgs.lib.getExe pkgs.distribution} \
      ${pkgs.apacheHttpd}/bin/htpasswd ${pkgs.lib.getExe pkgs.skopeo}
    python3 ${./wsl-ci-rehearsal-scan-test.py} ${./wsl-ci-rehearsal-scan.py} ${./wsl-ci-rehearsal-jobs.sh}
    # What Bun verifies and what it trusts, with the real binary.
    HOME=$TMPDIR python3 ${./wsl-ci-bun-integrity-test.py} ${pkgs.lib.getExe pkgs.bun}
    # The warm unit exists, restarts with its pins, and the manager exports them.
    for image in ${pkgs.lib.escapeShellArgs images.serviceImages}; do
      grep -Fq "$image" "$cli"
      python3 ${../../modules/nixos/myparcelle-ci-wsl-images.py} tag "$image" >/dev/null
    done
    test ${wslConfig.systemd.services."myparcelle-ci-wsl-warm".serviceConfig.Type} = oneshot
    # The skopeo policy admits exactly the repositories of the pinned images,
    # as the verifier normalizes them.
    policy=$(awk -F= '$1 == "export WSL_CI_SKOPEO_POLICY" { print $2 }' "$cli")
    expected=${pkgs.lib.escapeShellArg (builtins.toJSON (builtins.sort builtins.lessThan repositories))}
    jq -e --argjson expected "$expected" '
      .default == [{type:"reject"}] and (.transports.docker | keys == $expected and
        all(.[]; . == [{type:"insecureAcceptAnything"}]))
    ' "$policy" >/dev/null

    LAST_SLOT_SECONDS=$((${toString budget.probeSeconds} + 45)) LIFETIME_SECONDS=${toString budget.listenerSeconds} \
      LIFETIME_TEST=${./wsl-ci-canary-lifetime.cs} PRIVATE_FIXTURE=${privateFixture} \
      NATIVE_SCRIPT=${../../modules/nixos/myparcelle-ci-wsl-attest-native.ps1} pwsh -NoProfile -NonInteractive -Command '
      $ErrorActionPreference = "Stop"
      $tokens = $null; $errors = $null
      $ast = [System.Management.Automation.Language.Parser]::ParseFile($env:NATIVE_SCRIPT, [ref]$tokens, [ref]$errors)
      if ($errors) { $errors | Out-String | Write-Error }
      $source = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $n.StringConstantType -eq "SingleQuotedHereString" }, $true)
      if (!$source) { throw "native canary class missing" }
      Add-Type -TypeDefinition ($source.Value + "`n" + [IO.File]::ReadAllText($env:LIFETIME_TEST))
      [WslCiCanaryLifetimeTest]::Run("$PWD/native-stop", [int]$env:LAST_SLOT_SECONDS, [int]$env:LIFETIME_SECONDS)
      Write-Output "PASS: both native listeners survive the full verifier budget without a counter read"

      $stopEncoded = "Y2ktY2FudXRvdmVyLXN0b3A="
      $mode = "nat"
      $gateway = $env:PRIVATE_FIXTURE; $source4 = $env:PRIVATE_FIXTURE; $source6 = "fe80::2"
      function Get-NetIPAddress { [pscustomobject]@{ InterfaceAlias = "vEthernet (WSL fake)"; InterfaceIndex = 47 } }
      try {
        . $env:NATIVE_SCRIPT
        throw "unsafe adapter passed"
      } catch {
        if ($_.Exception.Message -ne "The NAT gateway is not on the native WSL virtual switch.") { throw }
      }

      function Get-NetIPAddress { [pscustomobject]@{ InterfaceAlias = "vEthernet (WSL)"; InterfaceIndex = 47 } }
      function Get-NetAdapter { [pscustomobject]@{ ifIndex = 47; HardwareInterface = $false; InterfaceDescription = "Hyper-V Virtual Ethernet Adapter" } }
      function Get-NetIPInterface { [pscustomobject]@{ InterfaceIndex = 12; ConnectionState = "Connected"; WeakHostReceive = "Enabled" } }
      try {
        . $env:NATIVE_SCRIPT
        throw "weak-host receive passed"
      } catch {
        if ($_.Exception.Message -ne "An active non-WSL interface permits weak-host receive.") { throw }
      }
      exit 0
    '
    # Mirrored: loopback-only listeners that answer the guest and count any source.
    NATIVE_SCRIPT=${../../modules/nixos/myparcelle-ci-wsl-attest-native.ps1} pwsh -NoProfile -NonInteractive -File ${./wsl-ci-native-mirrored-test.ps1}
    touch "$out"
  ''
