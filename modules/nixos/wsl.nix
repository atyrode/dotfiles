{
  config,
  host,
  hostId,
  homeModules,
  lib,
  pkgs,
  ...
}:

let
  inherit (host) username;
  binaryCaches = import ../shared/binary-caches.nix;
  earlyoomPolicy = import ../shared/earlyoom-policy.nix;
  # Windows-started sessions already carry this PATH. Systemd-started shells
  # do not; ask Windows for it instead of retaining another session's socket
  # or guessing the Windows user's App Execution Alias directory.
  windowsPath = "${pkgs.atyrode}/libexec/atyrode-wsl-path";
  windowsEnvironment = ''
    if [ -z "''${WSLPATH:-}" ]; then
      if _atyrode_windows_path="$(${windowsPath} --automount-root ${lib.escapeShellArg config.wsl.wslConf.automount.root} 2>/dev/null)"; then
        export WSLPATH="$_atyrode_windows_path"
        export PATH="$PATH:$WSLPATH"
      fi
      unset _atyrode_windows_path
    fi
  '';
in
{
  imports = [
    ./wsl-tern-host.nix
    ./wsl-tern-network.nix
    ./wsl-fleet-watchdog.nix
    ./myparcelle-ci-wsl.nix
    ./machine-metrics.nix
  ];

  assertions = [
    {
      assertion = host.activation == "nixos-wsl";
      message = "${hostId} must be owned by the nixos-wsl activation backend";
    }
    {
      assertion = host.platform == "linux";
      message = "${hostId} must retain the Linux platform contract inside WSL";
    }
    {
      assertion = host.hostname != null;
      message = "${hostId} must declare a stable WSL hostname";
    }
  ];

  nixpkgs.hostPlatform = lib.mkDefault host.system;

  wsl = {
    enable = true;
    defaultUser = username;
    interop = {
      register = true;
      includePath = true;
    };
    wslConf.interop = {
      enabled = true;
      appendWindowsPath = true;
    };
  };

  # The upstream wrapper sources set-environment, while interactive shells
  # can inherit its already-initialized marker from a user service. Cover
  # both entry points and leave split-path to maintain upstream WSLPATH.
  environment.extraInit = lib.mkBefore windowsEnvironment;
  environment.interactiveShellInit = windowsEnvironment;

  networking.hostName = host.hostname;

  # One host-wide memory guard using the shared policy (modules/shared/earlyoom-policy.nix),
  # replacing the unprivileged per-user guard that cannot stop build/CI UIDs.
  # WSL2 supplies a Windows-managed swap file by default; keep systemd-oomd off.
  services.earlyoom = {
    enable = true;
    freeMemThreshold = earlyoomPolicy.memoryPercent;
    freeSwapThreshold = earlyoomPolicy.swapPercent;
    reportInterval = 0;
    extraArgs = earlyoomPolicy.system.args;
  };
  systemd.oomd.enable = false;

  nix.settings = {
    # Hard-link identical files at write time; the store otherwise keeps every
    # copy of what packages share.
    auto-optimise-store = true;
    experimental-features = [
      "nix-command"
      "flakes"
    ];
    # The same official cache nix-darwin declares: a WSL apply substitutes
    # what the official cache has and rebuilds the rest locally on the Windows
    # machine. Forced because the NixOS module and NixOS-WSL each contribute
    # the official entries as well, and merging would list them twice; doctor
    # asserts the exact reviewed list.
    substituters = lib.mkForce binaryCaches.substituters;
    trusted-public-keys = lib.mkForce binaryCaches.trusted-public-keys;
  };

  # Local CUDA runtime capabilities run in Docker. NVIDIA is supplied by
  # Windows through WSL and exposed to containers through CDI; model data and
  # containers remain machine-local and are never created by activation.
  virtualisation.docker = {
    enable = true;
    enableOnBoot = true;
  };
  hardware.nvidia-container-toolkit = {
    enable = true;
    discovery-mode = "wsl";
    suppressNvidiaDriverAssertion = true;

    # The WSL generator discovers the matching Windows driver files. Avoid
    # appending an unrelated Linux NVIDIA driver closure to the CDI spec.
    mounts = lib.mkForce [ ];
    mount-nvidia-executables = false;
    mount-nvidia-docker-1-directories = false;
  };
  systemd.services.nvidia-container-toolkit-cdi-generator.serviceConfig.Environment =
    "LD_LIBRARY_PATH=/usr/lib/wsl/lib";

  programs.zsh.enable = true;

  # No remote deployment target: the CI module owns the SSH transport (the
  # forced-command toggle and dev-01's agent login as the operator) and never
  # enables fleet deployment.
  clan.core.networking.targetHost = null;

  users.users.${username} = {
    shell = pkgs.zsh;
    extraGroups = [ "docker" ];
  };

  home-manager = {
    backupFileExtension = "backup";
    users.${username} = {
      imports = homeModules;
      home = {
        inherit username;
        inherit (host) homeDirectory;
      };
      atyrode.agentTools.resourceGuard.earlyoom.enable = false;
      systemd.user.services.atyrode-local-qwen-idle-reaper = {
        Unit.Description = "Stop an unused local Qwen runtime after its session grace period";
        Service = {
          Type = "oneshot";
          ExecStart = "${lib.getExe pkgs.atyrode} runtime reap local-qwen";
        };
      };
      systemd.user.timers.atyrode-local-qwen-idle-reaper = {
        Unit.Description = "Check local Qwen session leases and API activity";
        Timer = {
          OnBootSec = "1m";
          OnUnitActiveSec = "1m";
          AccuracySec = "5s";
        };
        Install.WantedBy = [ "timers.target" ];
      };
    };
  };

  # Native bootstrap and the CLI use this non-secret marker to distinguish the
  # managed distribution from an unrelated NixOS WSL instance with the same name.
  environment.etc."atyrode/wsl-host.json".text = builtins.toJSON {
    schemaVersion = 1;
    id = hostId;
    inherit (host) activation;
    inherit (host) hostname system username;
  };

  system.stateVersion = "26.05";
}
