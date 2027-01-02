# Services dev-01 does not run, and listeners it does not open.
#
# Ollama is a Home Manager default of the agent-tools contract (a general
# local-model backend); this machine has no model workload, so the user unit
# is switched off here rather than for every host.
#
# systemd-resolved's global LLMNR and mDNS responders bind 0.0.0.0 (:5355 tcp/udp,
# :5353 udp) regardless of the per-link LLMNR=false / MulticastDNS=false in
# fleet/machines/dev-01/network.nix; the global switches remove the sockets.
#
# systemd-oomd is off because the host memory guard is the system earlyoom
# service in modules/nixos/dev-memory.nix, which prefers expendable agent
# workers; a second, cgroup-wide killer would overlap it unpredictably.
{
  host,
  lib,
  pkgs,
  ...
}:
let
  # The PC's organisation runner group: the autoscaler reads the PC's runners there.
  pcPool = lib.importJSON ./myparcelle-ci-pc-pool.json;
  autoscaler = pkgs.writeShellApplication {
    name = "myparcelle-wsl-autoscale";
    runtimeInputs = [
      pkgs.gh
      pkgs.git
      pkgs.openssh
      (pkgs.python3.withPackages (p: [
        p.pyyaml
        p.cryptography
      ]))
    ];
    text = ''
      exec python3 ${./myparcelle-ci-wsl-autoscale.py}
    '';
  };
in
{
  home-manager.users.${host.username} = {
    services.ollama.enable = false;
    systemd.user.services.myparcelle-wsl-autoscale = {
      Unit.Description = "Adapt myParcelle WSL CI capacity to hosted queue pressure";
      Service = {
        Type = "oneshot";
        ExecStart = lib.getExe autoscaler;
        Environment = [
          "GH_PROMPT_DISABLED=1"
          "GH_NO_UPDATE_NOTIFIER=1"
          "MYPARCELLE_PC_RUNNER_GROUP_ID=${toString pcPool.runnerGroupId}"
          # The PC CI section's two keys (admin pages/pc-ci, notify:plug --admin-variable): the reporter of pool
          # states and of each tick's heartbeat, and the claimer of the operator's button requests. Named here only,
          # so a test or a run by hand never reports nor claims.
          "PC_CI_EVENT_FILE=%h/.config/atyrode/pc-ci-event.env"
          "PC_CI_CLAIM_FILE=%h/.config/atyrode/pc-ci-claim.env"
        ];
        StateDirectory = "myparcelle-wsl-autoscale";
        StateDirectoryMode = "0700";
        TimeoutStartSec = "17min";
      };
    };
    systemd.user.timers.myparcelle-wsl-autoscale = {
      Unit.Description = "Observe workload before changing myParcelle WSL CI capacity";
      Timer = {
        OnStartupSec = "2min";
        OnUnitInactiveSec = "2min";
        AccuracySec = "1s";
      };
      Install.WantedBy = [ "timers.target" ];
    };
  };

  services.resolved.settings.Resolve = {
    LLMNR = "no";
    MulticastDNS = "no";
  };

  networking.nftables.enable = true;

  systemd.oomd.enable = false;
}
