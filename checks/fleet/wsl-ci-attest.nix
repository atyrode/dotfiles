{ pkgs, wslConfig }:
let
  privateFixture = (import ../../fleet/machines/wsl/address.nix).cutoverFixture.lan4;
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
in
pkgs.runCommand "check-wsl-ci-attest"
  {
    nativeBuildInputs = [
      pkgs.powershell
      pkgs.jq
      pkgs.python3
      pkgs.bun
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
    grep -Fx 'ci-burst: unprivileged usage: ci-burst on | off | status' error

    status=0
    PATH=/nonexistent "$attest" unexpected > error 2>&1 || status=$?
    test "$status" = 64
    grep -Fx 'FAIL: usage: sudo ci-burst attest [--release-hold]' error

    status=0
    PATH=/nonexistent "$attest" --release-hold > error 2>&1 || status=$?
    test "$status" = 1
    grep -Fx 'FAIL: WSL CI attestation: local console preflight (exit 1); do not enable burst.' error

    # Verify the isolated path of the installed privileged orchestrator, too.
    attest_path=$(grep '^export PATH=' "$attest")
    (
      PATH=/nonexistent
      eval "$attest_path"
      for tool in base64 cat chmod flock grep iconv ip jq mktemp readlink rm sed sleep timeout touch tr; do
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
      for tool in awk bash blockdev cat curl cut date dd df docker env find findmnt flock grep head install ip journalctl jq losetup mktemp mountpoint mv nft nproc python3 readlink rm runuser sha256sum sleep sort stat sync systemctl tail timeout touch tr uname; do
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
        ${../../modules/nixos/myparcelle-ci-wsl-images.py} ${./wsl-ci-fake-docker.sh}
    )
    # A CI slot never fetches, and its unit does not restart when the archive
    # is unusable (exit 78): only attestation fills or replaces the archive,
    # and only `ci-burst warm` the warm set.
    test ${
      wslConfig.systemd.services."myparcelle-ci-wsl-slot@".serviceConfig.RestartPreventExitStatus
    } = 78
    awk '/^run_slot\(\) \{/ { inside = 1 } inside && /ensure_(images|warm)/ { print } inside && /^}/ { exit }' \
      ${../../modules/nixos/myparcelle-ci-wsl-control.sh} > run-slot-images
    grep -Fx '  ensure_images offline' run-slot-images
    grep -Fx '  ensure_warm offline || :' run-slot-images
    test "$(wc -l < run-slot-images)" = 2
    grep -Fx '    ensure_warm fetch' ${../../modules/nixos/myparcelle-ci-wsl-control.sh}
    test "$(grep -c 'ensure_warm fetch' ${../../modules/nixos/myparcelle-ci-wsl-control.sh})" = 1
    echo 'PASS: a CI slot loads images offline only and does not restart on an unusable archive'
    # The warm set: loading, refusal of a tampered archive, the fetch. On the
    # installed manager's PATH only.
    (
      PATH=/nonexistent
      eval "$runtime_path"
      bash ${./wsl-ci-warm-test.sh} ${../../modules/nixos/myparcelle-ci-wsl-slots.sh} \
        ${../../modules/nixos/myparcelle-ci-wsl-images.py} ${./wsl-ci-warm-fake-docker.py}
    )
    # What Bun verifies and what it trusts, with the real binary.
    HOME=$TMPDIR python3 ${./wsl-ci-bun-integrity-test.py} ${pkgs.lib.getExe pkgs.bun}
    # The warm unit exists, restarts with its pins, and the manager exports them.
    for image in ${pkgs.lib.escapeShellArgs images.serviceImages}; do
      grep -Fq "$image" "$cli"
      python3 ${../../modules/nixos/myparcelle-ci-wsl-images.py} tag "$image" >/dev/null
    done
    test ${
      wslConfig.systemd.services."myparcelle-ci-wsl-warm".serviceConfig.Type
    } = oneshot
    # The skopeo policy admits exactly the repositories of the pinned images,
    # as the verifier normalizes them.
    policy=$(awk -F= '$1 == "export WSL_CI_SKOPEO_POLICY" { print $2 }' "$cli")
    for image in ${pkgs.lib.escapeShellArgs pinned}; do
      repository=$(python3 ${../../modules/nixos/myparcelle-ci-wsl-images.py} reference "$image" | cut -d ' ' -f 1)
      grep -Fq "\"$repository\"" "$policy"
    done
    test "$(grep -o '"insecureAcceptAnything"' "$policy" | wc -l)" = ${toString (builtins.length repositories)}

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
    touch "$out"
  ''
