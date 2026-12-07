{
  pkgs,
  wslConfig,
  wslCpuConfig,
  wslGpuConfig,
}:
let
  privateFixture = wslAddress.cutoverFixture.lan4;
  wslAddress = import ../../fleet/machines/wsl/address.nix;
  ciAddress = import ../../fleet/machines/ci-01/address.nix;
  devAddress = import ../../fleet/machines/dev-01/address.nix;
  deniedIPv4 = pkgs.lib.concatStringsSep ", " (
    ciAddress.blockedJobIPv4
    ++ [
      ciAddress.ipv4
      devAddress.ipv4
    ]
    ++ wslAddress.blockedAdditionalIPv4
  );
  managerFor =
    config:
    pkgs.lib.findFirst (
      p: pkgs.lib.getName p == "ci-burst"
    ) (throw "ci-burst is missing from the WSL system packages") config.environment.systemPackages;
  manager = managerFor wslConfig;
  gpuManager = managerFor wslGpuConfig;
  renderPin = wslConfig.services.myparcelle-ci-wsl.gpuRunnerImage;
  gpuFixturePin = wslGpuConfig.services.myparcelle-ci-wsl.gpuRunnerImage;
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
  scopes =
    pin:
    builtins.toJSON (
      builtins.sort builtins.lessThan (repositories ++ pkgs.lib.optional (pin != null) pin)
    );
  autoService = wslConfig.systemd.services."myparcelle-ci-wsl-attest-auto";
  autoPath = wslConfig.systemd.paths."myparcelle-ci-wsl-attest-auto";
  egressFor = config: config.systemd.services.myparcelle-ci-wsl-egress.serviceConfig.ExecStart;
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
    grep -Fx 'ci-burst: unprivileged usage: ci-burst on | off | status' error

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

    # Stage DriverStore aliases as readable Linux files and carry the same
    # mandatory basename manifest all the way to the container probe.
    (
      umask 077
      probe=${../../modules/nixos/myparcelle-ci-wsl-gpu-probe.sh}
      source <(sed -n '/^fail() {/,/^}/p; /^check_gpu_mounts() {/,/^}/p; /^check_gpu_libraries() {/,/^}/p; /^classify_chromium_failure() {/,/^}/p; /^report_chromium_failure() {/,/^}/p' "$probe")
      source <(sed -n '/^stamp() /p; /^prepare_gpu_libraries() (/,/^)/p; /^clear_gpu_slot() {/,/^}/p; /^gpu_driver_files() {/,/^}/p; /^start_gpu_runner() {/,/^}/p; /^probe_gpu_runner() {/,/^}/p' ${../../modules/nixos/myparcelle-ci-wsl-slots.sh})
      WSL_CI_GPU_LIBRARIES=${../../modules/nixos/myparcelle-ci-wsl-required-gpu-libs}
      WSL_CI_GPU_DIAGNOSTICS=${../../modules/nixos/myparcelle-ci-wsl-chromium-diagnostics.sh}
      source "$WSL_CI_GPU_DIAGNOSTICS"
      WSL_CI_GPU_PROBE=$probe WSL_CI_GPU_SECCOMP=fixture gpu_id=fixture
      runtime=$PWD/graphics-run
      host=$PWD/wsl-files
      driver_dir=$host/drivers/nv_disp.inf_amd64_a
      mkdir -p "$runtime" "$host/lib" "$driver_dir"
      while IFS= read -r name; do
        printf '%s\n' "$name" > "$driver_dir/$name"
        ln -s "../drivers/nv_disp.inf_amd64_a/$name" "$host/lib/$name"
      done < "$WSL_CI_GPU_LIBRARIES"
      printf 'driver\n' > "$driver_dir/libnvwgf2umx.so"
      printf 'unapproved\n' > "$driver_dir/extra.dll"
      prepare_gpu_libraries 3 "$host"
      check_gpu_libraries "$runtime/gpu-libs" "$WSL_CI_GPU_LIBRARIES"
      test ! -e "$runtime/gpu-libs/drivers/nv_disp.inf_amd64_a/extra.dll"
      mapfile -t libs < <(gpu_driver_files)
      slot_docker() {
        if [[ $2 == create ]]; then
          printf '%s\n' "$@" > graphics-docker-args
          printf '%064d\n' 0
        fi
      }
      start_gpu_runner 3 "''${libs[@]}" >/dev/null
      grep -Fx "type=bind,src=$WSL_CI_GPU_LIBRARIES,dst=/run/pc-gpu-required-libs,readonly" graphics-docker-args
      grep -Fx "type=bind,src=$WSL_CI_GPU_DIAGNOSTICS,dst=/run/pc-gpu-diagnostics,readonly" graphics-docker-args
      while IFS= read -r name; do
        grep -Fx "type=bind,src=/usr/lib/wsl/lib/$name,dst=/usr/lib/wsl/lib/$name,readonly" graphics-docker-args
        staged=$runtime/gpu-libs/lib/$name
        test "$(stat -c %a "$staged")" = 444
        test ! -L "$staged"
        test "$staged" -ef "$runtime/gpu-libs/drivers/nv_disp.inf_amd64_a/$name"
        cmp "$staged" "$driver_dir/$name"
      done < "$WSL_CI_GPU_LIBRARIES"
      {
        printf '%s\n' '21 20 0:9 /dxg /dev/dxg ro,nosuid - devtmpfs udev rw'
        printf '%s\n' '22 20 0:10 /manifest /run/pc-gpu-required-libs ro - ext4 store rw'
        printf '%s\n' '24 20 0:10 /redactor /run/pc-gpu-diagnostics ro - ext4 store rw'
        printf '23 20 0:11 /file %s ro,relatime - tmpfs tmpfs rw\n' "''${libs[@]}"
      } > mountinfo
      check_gpu_mounts "''${libs[@]}" < mountinfo
      for fs in ext4 ntfs3 cifs 9p drvfs virtiofs; do
        if sed "s/tmpfs tmpfs rw/$fs source rw/" mountinfo | check_gpu_mounts "''${libs[@]}"; then exit 1; fi
      done
      if sed 's/ro,relatime/rw,relatime/' mountinfo | check_gpu_mounts "''${libs[@]}"; then exit 1; fi
      if check_gpu_mounts < mountinfo; then exit 1; fi

      # A missing path names the exact vetted file. Only bounded, sanitized
      # Chromium stderr may accompany the fixed failure reason.
      read -r missing < "$WSL_CI_GPU_LIBRARIES"
      rm -- "$runtime/gpu-libs/lib/$missing"
      slot_docker() { check_gpu_libraries "$runtime/gpu-libs" "$WSL_CI_GPU_LIBRARIES"; }
      if probe_gpu_runner 3 container > graphics-out 2> graphics-log; then exit 1; fi
      test ! -s graphics-out
      grep -F "required WSL library $missing is missing, empty, or unreadable" graphics-log
      chrome_error='[1469:1469:1206/152137.518571:ERROR:ui/gl/init/gl_factory.cc:102] Requested GL implementation is not available.'
      {
        printf 'old diagnostic to omit\n'
        printf 'filler diagnostic\n%.0s' {1..42}
        printf '%s\n' 'Vulkan loader: VK_ERROR_INCOMPATIBLE_DRIVER'
        printf '%s\n' 'url=https://user-marker:pass-marker@example.invalid/'
        printf '%s\n' 'url //relative-user:relative-marker@example.invalid/'
        printf '%s\n' 'unfamiliar_name=assignment-marker keep this diagnostic'
        printf 'unfamiliar_name=caf\303\251utfPart\n'
        printf '%s\n' 'passphrase=phrase-marker phraseSuffix' 'client_secret_value=value-marker valueSuffix'
        printf '%s\n' "$chrome_error"
        printf '%s\n' 'password=example,fixtureSuffix' 'passwd: example;fixtureSuffix' 'token=t-marker' 'secret "s marker"' 'key=k-marker'
        printf '%s\n' 'Authorization: Bearer auth-marker' 'Cookie: one=c-marker; two=d-marker' 'bearer b-marker'
        printf '%s\n' 'binary ABCDEFGHIJKLMNOPQRSTUVWXYZabcdef01234567' 'hash 0123456789abcdef0123456789abcdef'
        printf 'nonascii: \033\002\303\251 done\n'
        printf 'long diagnostic: %300s end\n' ""
      } > chromium-error
      slot_docker() {
        printf '%s\n' 'raw Docker diagnostics' >&2
        report_chromium_failure 139 chromium-error
      }
      if probe_gpu_runner 3 container > graphics-out 2> graphics-log; then exit 1; fi
      test ! -s graphics-out
      grep -Ex '[^ ]+ GPU attestation: Vulkan or D3D12 driver load failed; GPU slot left offline' graphics-log
      grep -Fx 'GPU attestation: chromium: exit status 139 (signal-style status: 11)' graphics-log
      grep -Fx 'GPU attestation: chromium: Vulkan loader: VK_ERROR_INCOMPATIBLE_DRIVER' graphics-log
      grep -Fx 'GPU attestation: chromium: url=[REDACTED]' graphics-log
      grep -Fx 'GPU attestation: chromium: url //[REDACTED]@example.invalid/' graphics-log
      grep -Fx 'GPU attestation: chromium: unfamiliar_name=[REDACTED] keep this diagnostic' graphics-log
      grep -Fx 'GPU attestation: chromium: unfamiliar_name=[REDACTED]' graphics-log
      grep -Fx 'GPU attestation: chromium: passphrase=[REDACTED]' graphics-log
      grep -Fx 'GPU attestation: chromium: client_secret_value=[REDACTED]' graphics-log
      grep -Fx "GPU attestation: chromium: $chrome_error" graphics-log
      LC_ALL=C awk '
        /^GPU attestation: chromium: / {
          ++lines
          if (length($0) > 240 || $0 ~ /[^ -~]/) bad=1
          if (length($0) == 240) truncated=1
        }
        END { exit (bad || lines != 40 || !truncated) }
      ' graphics-log
      test "$(wc -l < graphics-log)" -eq 41
      if grep -Eq 'old diagnostic|raw Docker diagnostics|marker|relative-user|[[:alpha:]]Suffix|utfPart|ABCDE|0123456789abcdef' graphics-log; then exit 1; fi

      # The host must refuse a malformed envelope and sanitize even when a
      # syntactically valid container envelope includes raw credentials.
      slot_docker() {
        printf 'token=unsafe-marker\n'
        printf 'unframed diagnostic %d\n' {1..39}
        printf 'GPU_PROBE_REASON=chromium-exit\n'
        return 78
      }
      if probe_gpu_runner 3 container > graphics-out 2> graphics-log; then exit 1; fi
      test ! -s graphics-out
      grep -Ex '[^ ]+ GPU attestation: Chromium exited without diagnostics identifying the cause; GPU slot left offline' graphics-log
      test "$(wc -l < graphics-log)" -eq 1

      slot_docker() {
        printf 'GPU_CHROMIUM_STATUS=\0007\nmust not reach the journal\nGPU_PROBE_REASON=chromium-exit\n'
        return 78
      }
      if probe_gpu_runner 3 container > graphics-out 2> graphics-log; then exit 1; fi
      test ! -s graphics-out
      grep -Ex '[^ ]+ GPU attestation: Chromium exited without diagnostics identifying the cause; GPU slot left offline' graphics-log
      test "$(wc -l < graphics-log)" -eq 1

      slot_docker() {
        printf 'GPU_CHROMIUM_STATUS=7\n'
        printf 'synthetic diagnostic %d\n' {1..39}
        printf 'token=unsafe-marker;fixtureSuffix\n'
        printf 'GPU_PROBE_REASON=chromium-exit\n'
        return 78
      }
      if probe_gpu_runner 3 container > graphics-out 2> graphics-log; then exit 1; fi
      test ! -s graphics-out
      grep -Fx 'GPU attestation: chromium: exit status 7' graphics-log
      grep -Fx 'GPU attestation: chromium: token=[REDACTED]' graphics-log
      test "$(wc -l < graphics-log)" -eq 41
      if grep -Eq 'unsafe-marker|fixtureSuffix|synthetic diagnostic 1$' graphics-log; then exit 1; fi
      slot_docker() { printf '%s\n' 'GPU_PROBE_REASON=library:libother.so'; return 78; }
      if probe_gpu_runner 3 container > graphics-out 2> graphics-log; then exit 1; fi
      test ! -s graphics-out
      grep -Ex '[^ ]+ GPU attestation: invalid GPU probe failure report; GPU slot left offline' graphics-log
      test "$(wc -l < graphics-log)" -eq 1

      # Failure diagnostics may be normalized, but raw renderer admission
      # must not turn a non-printable character into printable output.
      slot_docker() { printf '%b\n' "$raw_renderer"; }
      for raw_renderer in 'ANGLE NVIDIA RTX\t3090 D3D12' 'ANGLE NVIDIA RTX\0003090 D3D12'; do
        if probe_gpu_runner 3 container > graphics-out 2> graphics-log; then exit 1; fi
        test ! -s graphics-out
        grep -Ex '[^ ]+ GPU attestation: invalid GPU probe renderer report; GPU slot left offline' graphics-log
      done
      raw_renderer='ANGLE NVIDIA RTX 3090 D3D12'
      test "$(probe_gpu_runner 3 container)" = "$raw_renderer"

      # Use a sparse file to exercise the real byte limit without consuming RAM.
      runtime=$PWD/oversize-run
      mkdir "$runtime"
      truncate -s 805306369 "$driver_dir/$missing"
      if prepare_gpu_libraries 3 "$host" > graphics-out 2> graphics-log; then exit 1; fi
      test ! -e "$runtime/gpu-libs/lib/$missing"
      grep -F 'WSL graphics staging exceeds the 805306368-byte limit' graphics-log

      # A file that grows after the estimate must not overrun its allocation
      # or publish a partial tree. Report the size change without raw output.
      printf 'known size\n' > "$driver_dir/$missing"
      stat() {
        command stat "$@" || return
        if [[ $1 == -Lc && ''${*: -1} == "$driver_dir/$missing" ]]; then
          printf 'growth' >> "$driver_dir/$missing"
        fi
      }
      if prepare_gpu_libraries 3 "$host" > graphics-out 2> graphics-log; then exit 1; fi
      unset -f stat
      test -z "$(ls -A "$runtime")"
      grep -F "WSL graphics library size changed while staging $missing" graphics-log
      df() { printf 'Avail\n1\n'; }
      if prepare_gpu_libraries 3 "$host" > graphics-out 2> graphics-log; then exit 1; fi
      test -z "$(ls -A "$runtime")"
      grep -F 'insufficient /run headroom' graphics-log
      unset -f df

      # Model SIGKILL without racing a real process: teardown and the next
      # stage must each recover a pending tree left by an absent stager.
      pending=$runtime/gpu-libs.pending-3
      mkdir "$pending"
      touch "$pending/partial" "$runtime/gpu-engine-3"
      clear_gpu_slot 3
      test ! -e "$pending"
      test ! -e "$runtime/gpu-engine-3"
      mkdir "$pending"
      touch "$pending/partial"
      df() { test ! -e "$pending" && command df "$@"; }
      prepare_gpu_libraries 3 "$host"
      check_gpu_libraries "$runtime/gpu-libs" "$WSL_CI_GPU_LIBRARIES"
      test ! -e "$pending"
      test ! -e "$runtime/gpu-libs/partial"
    )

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
    bash ${./wsl-ci-apply-test.sh} ${../../pkgs/atyrode/lib/apply.sh} ${../../pkgs/atyrode/lib/clean.sh} \
      ${../../modules/nixos/myparcelle-ci-wsl-gpu-console.sh} \
      ${../../modules/nixos/myparcelle-ci-wsl-gpu-set-token.sh} \
      ${../../modules/nixos/myparcelle-ci-wsl-gpu-apply.sh}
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
    # Evaluate both egress variants independently of the real fleet pin.
    # A shared up/down ceiling covers the engine, fetch and registrar, plus the
    # narrowly allowed retirement traffic when GPU support is enabled.
    check_egress() {
      local egress=$1 mark=$2 blocked_uids=$3 rules
      # The egress script calls flock (the cut state's lock).
      grep -E '^export PATH=.*util-linux' "$egress"
      rules=$(grep -o '/nix/store/[a-z0-9]*-myparcelle-ci-wsl-egress.nft' "$egress")
      grep -Fx 'add limit inet myparcelle_ci_wsl bandwidth_down { rate over ${toString capBytes} bytes/second burst ${toString (capBytes / 4)} bytes }' "$rules"
      grep -Fx 'add limit inet myparcelle_ci_wsl bandwidth_up { rate over ${toString upBytes} bytes/second burst ${toString (upBytes / 4)} bytes }' "$rules"
      grep -Fx 'add rule inet myparcelle_ci_wsl output meta skuid { 941, 942, 943 } ct mark set ct mark or 0x00100000' "$rules"
      grep -Fx "add rule inet myparcelle_ci_wsl output ct mark $mark limit name \"bandwidth_up\" counter name pool_up_dropped drop" "$rules"
      grep -Fx "add rule inet myparcelle_ci_wsl output ct mark $mark counter name pool_up" "$rules"
      grep -Fx "add rule inet myparcelle_ci_wsl input ct mark $mark limit name \"bandwidth_down\" counter name pool_down_dropped drop" "$rules"
      grep -Fx "add rule inet myparcelle_ci_wsl input ct mark $mark counter name pool_down" "$rules"
      # The delivered counter comes after the drop rule, so it never counts a dropped packet.
      test "$(grep -n 'limit name "bandwidth_up" counter name pool_up_dropped drop' "$rules" | cut -d: -f1)" -lt "$(grep -n 'counter name pool_up$' "$rules" | cut -d: -f1)"
      test "$(grep -n 'limit name "bandwidth_down" counter name pool_down_dropped drop' "$rules" | cut -d: -f1)" -lt "$(grep -n 'counter name pool_down$' "$rules" | cut -d: -f1)"
      # The unprivileged fetch gets the same destination denies as a slot.
      grep -Fx 'add rule inet myparcelle_ci_wsl output meta skuid { 941, 942, 943 } meta nfproto ipv6 goto deny' "$rules"
      grep -Fx "add rule inet myparcelle_ci_wsl output meta skuid { $blocked_uids } ip daddr { ${deniedIPv4} } goto deny" "$rules"
    }
    check_egress ${egressFor wslCpuConfig} 'and 0x00100000 == 0x00100000' '941, 942, 943'
    check_egress ${egressFor wslGpuConfig} 'and 0x00300000 != 0' '941, 942, 943, 944'
    grep -Fx 'export WSL_CI_FETCH_UID=942' "$cli"
    grep -Fx 'export WSL_CI_REG_UID=943' "$cli"
    echo 'PASS: shared download and upload ceilings and destination denies cover both CPU-only and GPU-enabled egress'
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
    gpu_policy=$(awk -F= '$1 == "export WSL_CI_SKOPEO_POLICY" { print $2 }' ${pkgs.lib.getExe gpuManager})
    bash ${./wsl-ci-auth-test.sh} ${../../modules/nixos/myparcelle-ci-wsl-slots.sh} \
      ${../../modules/nixos/myparcelle-ci-wsl-images.py} ${pkgs.lib.getExe pkgs.distribution} \
      ${pkgs.apacheHttpd}/bin/htpasswd ${pkgs.lib.getExe pkgs.skopeo} "$gpu_policy" ${gpuFixturePin}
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
    # Check every scope, including the absence of a render repository-wide
    # rule when a digest is pinned. The pull test exercises the real policy.
    policy=$(awk -F= '$1 == "export WSL_CI_SKOPEO_POLICY" { print $2 }' "$cli")
    for pair in canonical enabled; do
      if [[ $pair == canonical ]]; then
        path=$policy
        expected=${pkgs.lib.escapeShellArg (scopes renderPin)}
      else
        path=$gpu_policy
        expected=${pkgs.lib.escapeShellArg (scopes gpuFixturePin)}
      fi
      jq -e --argjson expected "$expected" '
        .default == [{type:"reject"}] and (.transports.docker | keys == $expected and
          all(.[]; . == [{type:"insecureAcceptAnything"}]))
      ' "$path" >/dev/null
    done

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
