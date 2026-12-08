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
  stop = pkgs.writeShellScript "ovnfs-service-stop" ''
    set -o pipefail
    # Do not stop a daemon started outside this unit if our process has exited.
    if [[ -n "''${MAINPID:-}" ]] &&
      ${ovnfs} --json status | ${lib.getExe pkgs.jq} -e --arg pid "$MAINPID" '.pid == ($pid | tonumber)' >/dev/null; then
      exec ${ovnfs} stop
    fi
  '';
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

      # Stop first asks ovnfs to quiesce and unmount. If a busy mount refuses,
      # systemd's SIGTERM to the main process takes the daemon's next (forced)
      # stop path. Bound both the RPC and the subsequent shutdown.
      ExecStop = "-${stop}";
      KillMode = "mixed";
      TimeoutStopSec = "60s";
    };
  };
}
