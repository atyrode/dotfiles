# CI host runtime contracts for zramSwap, bounded runner `/tmp` tmpfs and the
# localhost-only read-only Docker Hub pull-through mirror (tyrode-dev/myParcelle#6267,
# BP-17b). Asserts:
#   - every CI host keeps user-940.slice MemoryHigh=28G and MemoryMax=29G;
#   - ci-03 enables the Phase 1 canary (runnerTmpfsSize = "4g", registryMirror = true),
#     while ci-01 and ci-02 stay controls until promoted;
#   - bounded `--tmpfs /tmp:rw,exec,nosuid,nodev,size=4g,mode=1777` is passed ONLY
#     to heavy runner containers, never to DinD engines or light runners, and
#     fails assertions if zramSwap is disabled;
#   - the pull-through mirror binds 127.0.0.1 only, opens no firewall port, stays
#     off PATH (libexec/atyrode static ELF bridge), and falls back to mirror.gcr.io.
{
  lib,
  pkgs,
  nixosConfigs,
}:
let
  ciHosts = import ../../fleet/ci-hosts.nix;
  canaryHost = "ci-03";
  controlHosts = lib.filter (name: name != canaryHost) ciHosts;

  withPilot =
    name:
    nixosConfigs.${name}.extendModules {
      modules = [
        {
          myparcelle.ciHost = {
            runnerTmpfsSize = "4g";
            registryMirror.enable = true;
          };
        }
      ];
    };

  # Disabling zramSwap while runnerTmpfsSize is set must fail evaluation assertions.
  tmpfsWithoutZram = nixosConfigs.ci-03.extendModules {
    modules = [
      {
        zramSwap.enable = lib.mkForce false;
        myparcelle.ciHost.runnerTmpfsSize = "4g";
      }
    ];
  };
  tmpfsRequiresZram = lib.any (
    a: !a.assertion && lib.hasInfix "runnerTmpfsSize requires zramSwap.enable" a.message
  ) tmpfsWithoutZram.config.assertions;

  words = lib.splitString " ";
  startOf =
    cfg: slot:
    lib.head (
      words cfg.systemd.services."myparcelle-ci-runner-${toString slot}".serviceConfig.ExecStart
    );

  sliceMemorySafe = lib.all (
    name:
    let
      slice = nixosConfigs.${name}.config.systemd.slices."user-940".sliceConfig;
    in
    slice.MemoryHigh == "28G" && slice.MemoryMax == "29G"
  ) ciHosts;

  canarySplit =
    nixosConfigs.${canaryHost}.config.myparcelle.ciHost.runnerTmpfsSize == "4g"
    && nixosConfigs.${canaryHost}.config.myparcelle.ciHost.registryMirror.enable
    && lib.all (
      name:
      nixosConfigs.${name}.config.myparcelle.ciHost.runnerTmpfsSize == null
      && !nixosConfigs.${name}.config.myparcelle.ciHost.registryMirror.enable
      && !nixosConfigs.${name}.config.services.dockerRegistry.enable
      && !(nixosConfigs.${name}.config.systemd.sockets ? myparcelle-ci-registry-mirror)
    ) controlHosts;

  mirrorContract =
    cfg:
    let
      mirror = cfg.myparcelle.ciHost.registryMirror;
      reg = cfg.services.dockerRegistry;
      regUnit = cfg.systemd.services.docker-registry;
      proxyUnit = cfg.systemd.services.myparcelle-ci-registry-mirror;
      sockUnit = cfg.systemd.sockets.myparcelle-ci-registry-mirror;
    in
    reg.enable
    && reg.listenAddress == "127.0.0.1"
    && reg.port == mirror.port
    && !reg.openFirewall
    && reg.enableDelete
    && reg.extraConfig.proxy.remoteurl == "https://registry-1.docker.io"
    && cfg.networking.firewall.allowedTCPPorts == [ 22 ]
    && lib.elem "network-online.target" regUnit.after
    && regUnit.serviceConfig.Restart == "on-failure"
    && sockUnit.socketConfig.ListenStream == mirror.socketPath
    && sockUnit.socketConfig.SocketUser == "root"
    && sockUnit.socketConfig.SocketGroup == "myparcelle-ci"
    && sockUnit.socketConfig.SocketMode == "0660"
    && proxyUnit.serviceConfig.IPAddressDeny == "any"
    && proxyUnit.serviceConfig.IPAddressAllow == "127.0.0.1/32"
    && lib.elem "SYSTEMD_LOG_TARGET=console" proxyUnit.serviceConfig.Environment
    && !(lib.any (
      p: lib.hasInfix "myparcelle-ci-registry-bridge" (toString p)
    ) cfg.environment.systemPackages)
    && lib.all (a: a.assertion) cfg.assertions;
in
assert lib.assertMsg sliceMemorySafe
  "every CI host must keep user-940.slice MemoryHigh=28G and MemoryMax=29G";
assert lib.assertMsg canarySplit
  "ci-03 must enable the runnerTmpfsSize=4g and registryMirror canary while ci-01 and ci-02 stay controls";
assert lib.assertMsg tmpfsRequiresZram
  "runnerTmpfsSize must fail assertions when zramSwap.enable is false";
assert lib.assertMsg (lib.all (name: mirrorContract (withPilot name).config) ciHosts)
  "every CI host with registryMirror enabled must keep it localhost-only, read-only proxy, firewalled and off PATH";
pkgs.runCommand "check-ci-host-runtime"
  {
    nativeBuildInputs = [ pkgs.binutils ];
  }
  ''
    # The static bridge binary lives under libexec/atyrode and has no dynamic interpreter.
    bridge=${
      nixosConfigs.${canaryHost}.config.myparcelle.ciHost.registryMirror.bridge
    }/libexec/atyrode/myparcelle-ci-registry-bridge
    test -x "$bridge"
    if readelf -l "$bridge" | grep -q 'INTERP'; then
      echo "myparcelle-ci-registry-bridge must be statically linked for Alpine DinD" >&2
      exit 1
    fi

    # Control hosts (ci-01, ci-02): no --tmpfs, public mirror only.
    ${lib.concatMapStringsSep "\n" (name: ''
      start=${lib.escapeShellArg (startOf nixosConfigs.${name}.config 1)}
      run=$(grep -o '/nix/store/[^ ]*/bin/myparcelle-ci-run-job' "$start" | head -n 1)
      test -r "$run"
      if grep -q -- '--tmpfs' "$run"; then
        echo "${name}: control host must not pass --tmpfs" >&2
        exit 1
      fi
      if grep -q -- 'myparcelle-ci-registry-bridge' "$run"; then
        echo "${name}: control host must not mount registry bridge" >&2
        exit 1
      fi
      grep -Fq -- 'runner_args+=(--volume "/sys/fs/cgroup/user.slice/user-940.slice/cpu.max:/run/myparcelle-ci/cgroup-parent/cpu.max:ro")' "$run"
      grep -Fq -- 'runner_args+=(--volume "/sys/fs/cgroup/user.slice/user-940.slice/cpu.stat:/run/myparcelle-ci/cgroup-parent/cpu.stat:ro")' "$run"
      grep -Fq '"registry-mirrors":["https://mirror.gcr.io"]' "$run"
    '') controlHosts}

    # Pilot enabled (ci-03 shipped, plus every CI host with pilot enabled):
    #   - heavy runner gets bounded --tmpfs /tmp:rw,exec,nosuid,nodev,size=4g,mode=1777
    #   - DinD engine NEVER gets --tmpfs (no DinD-on-tmpfs)
    #   - light runners NEVER get --tmpfs or registry mounts
    #   - inner daemon config lists local 127.0.0.1:5000 mirror before mirror.gcr.io
    ${lib.concatMapStringsSep "\n" (name: ''
      start=${lib.escapeShellArg (startOf (withPilot name).config 1)}
      run=$(grep -o '/nix/store/[^ ]*/bin/myparcelle-ci-run-job' "$start" | head -n 1)
      test -r "$run"
      grep -Fq -- 'runner_args+=(--volume "/sys/fs/cgroup/user.slice/user-940.slice/cpu.max:/run/myparcelle-ci/cgroup-parent/cpu.max:ro")' "$run"
      grep -Fq -- 'runner_args+=(--volume "/sys/fs/cgroup/user.slice/user-940.slice/cpu.stat:/run/myparcelle-ci/cgroup-parent/cpu.stat:ro")' "$run"
      if grep -v '^[[:space:]]*#' "$run" | grep -q -- '--cgroupns=host'; then
        echo "${name}: heavy runner must keep private cgroupns instead of --cgroupns=host" >&2
        exit 1
      fi
      grep -Fq -- "runner_args+=(--tmpfs '/tmp:rw,exec,nosuid,nodev,size=4g,mode=1777')" "$run"
      # Count --tmpfs occurrences: exactly one (on runner_args, never on engine_args).
      test "$(grep -c -- '--tmpfs' "$run")" -eq 1
      if sed -n '/engine_args=(/,/engine=\$(docker run/p' "$run" | grep -q -- '--tmpfs'; then
        echo "${name}: DinD engine must never mount tmpfs" >&2
        exit 1
      fi
      grep -Fq -- '/run/myparcelle-ci-registry-mirror:/var/run/registry-mirror' "$run"
      grep -Fq -- '/usr/local/bin/myparcelle-ci-registry-bridge:ro' "$run"
      grep -Fq '"registry-mirrors":["http://127.0.0.1:5000","https://mirror.gcr.io"]' "$run"

      for light_slot in 5 6; do
        light_start=$(case "$light_slot" in
          5) printf '%s' ${lib.escapeShellArg (startOf (withPilot name).config 5)} ;;
          6) printf '%s' ${lib.escapeShellArg (startOf (withPilot name).config 6)} ;;
        esac)
        light_run=$(grep -o '/nix/store/[^ ]*/bin/myparcelle-ci-run-light-job' "$light_start" | head -n 1)
        test -r "$light_run"
        if grep -q -e '--tmpfs' -e 'registry-mirror' "$light_run"; then
          echo "${name} slot $light_slot: light runner must not carry tmpfs or registry mirror mounts" >&2
          exit 1
        fi
      done
    '') ciHosts}

    touch "$out"
  ''
