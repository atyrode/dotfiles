{
  config,
  host,
  lib,
  pkgs,
  utils,
  ...
}:

let
  ovnfs = lib.getExe pkgs.ovnfs;
in
{
  # The operator's checkout daemon needs this helper. Do not grant the
  # workspace service account access to another setuid executable.
  users.groups.ovnfs = { };
  users.users.${host.username}.extraGroups = [ "ovnfs" ];
  security.wrappers.fusermount3 = {
    source = "${lib.getBin pkgs.fuse3}/bin/fusermount3";
    owner = "root";
    group = "ovnfs";
    setuid = true;
    permissions = "u+rx,g+x";
  };

  systemd.services.ovnfs = {
    description = "ovnfs checkout daemon";
    wantedBy = [ "multi-user.target" ];
    after = [
      "suid-sgid-wrappers.service"
      "home-manager-${utils.escapeSystemdPath host.username}.service"
    ];
    unitConfig.RequiresMountsFor = host.homeDirectory;

    environment.HOME = host.homeDirectory;
    path = [
      # NixOS appends /bin to each entry when constructing the service PATH.
      (dirOf config.security.wrapperDir)
      pkgs.git
      pkgs.jujutsu
      pkgs.openssh
    ];

    # FUSE has to see the real /home and /dev/fuse, mount in the host's mount
    # namespace, and execute the setuid helper. Keep those available.
    serviceConfig = {
      Type = "exec";
      User = host.username;
      ExecStart = "${ovnfs} serve --idle-exit 0";
      Restart = "on-failure";
      RestartSec = "5s";

      # v0.13.1 handles SIGTERM in the same quiesce/unmount loop as stop.
      # Signal the tracked process, not whichever daemon answers the socket.
      # A busy mount can refuse graceful shutdown; bound the wait for exit.
      KillSignal = "SIGTERM";
      KillMode = "mixed";
      TimeoutStopSec = 60;
    };
  };
}
