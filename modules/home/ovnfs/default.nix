{ lib, pkgs, ... }:

let
  skill = ./skill;
  # This module is selected only for the homes that own ovnfs. Use the
  # packaged client directly: the interactive guard may wait for service
  # startup, whereas the observer must never wait for or start a daemon.
  observer = [
    pkgs.python3.interpreter
    "-I"
    "${./observe-idle.py}"
    (lib.getExe pkgs.ovnfs)
  ];
in
{
  imports = [ ./daily-clean.nix ];

  # The client that refuses to start a private daemon where the system
  # service owns it and never lets ovnfs write the operator's shared myParcelle
  # checkout on dev-01 and WSL (pkgs/ovnfs-guard; on the other hosts that path
  # does not exist); the service itself runs pkgs.ovnfs.
  home.packages = [
    (pkgs.ovnfs-guard.override { protectedSources = [ "/home/alex/myParcelle" ]; })
  ];

  home.file = {
    ".o2/ovnfs.yml".text = ''
      git_hooks: true
    '';
    ".agents/skills/ovnfs".source = skill;
    ".claude/skills/ovnfs".source = skill;
  };

  systemd.user.services.atyrode-ovnfs-idle = lib.mkIf pkgs.stdenv.hostPlatform.isLinux {
    Unit.Description = "Record the number of ovnfs checkouts idle for at least 24 hours";
    Service = {
      Type = "oneshot";
      ExecStart = lib.concatStringsSep " " observer;
      TimeoutStartSec = 15;
    };
  };

  systemd.user.timers.atyrode-ovnfs-idle = lib.mkIf pkgs.stdenv.hostPlatform.isLinux {
    Unit.Description = "Check ovnfs checkout activity every six hours";
    Timer = {
      OnStartupSec = "5m";
      OnCalendar = "*-*-* 00/6:00:00";
      Persistent = true;
    };
    Install.WantedBy = [ "timers.target" ];
  };

  launchd.agents.atyrode-ovnfs-idle = lib.mkIf pkgs.stdenv.hostPlatform.isDarwin {
    enable = true;
    config = {
      ProgramArguments = observer;
      StartInterval = 21600;
      RunAtLoad = true;
      ProcessType = "Background";
    };
  };
}
