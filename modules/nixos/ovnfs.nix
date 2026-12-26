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
    unitConfig = {
      RequiresMountsFor = host.homeDirectory;
      # A daemon that cannot mount (no helper, busy mountpoint) would loop on
      # its 30 s state load; ten tries in ten minutes stop the loop and leave
      # the unit failed, which the dev-01 watcher reports.
      StartLimitIntervalSec = 600;
      StartLimitBurst = 10;
    };

    environment = {
      HOME = host.homeDirectory;
      # A ceiling for peaks only. By default Go may hold about twice its live
      # heap: 33 GB held with at most 15 GB live, measured on a 62 GiB host.
      # 24 GiB cuts such peaks and stays far above the live heap on purpose: a
      # low limit (8 GiB with GOGC=50) made the GC thrash (500-1387% CPU
      # observed) once fragmented spans exceeded it. Measure again before
      # lowering this one. GOGC keeps Go's default.
      GOMEMLIMIT = "24GiB";
      # earlyoom ignore and OOMScoreAdjust = -500 stay unchanged; checkout
      # hygiene and upstream stencil-hq/ovnfs#169 bound real memory growth.
    };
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
      # Always, not on-failure: the daemon traps SIGTERM (earlyoom's first
      # signal, 9 Dec 2026), unmounts and exits 0, which systemd counts as
      # success, so on-failure left every agent without checkouts until a
      # human noticed. `systemctl stop` still stops it.
      Restart = "always";
      RestartSec = "5s";
      # Every agent's workspace is a view this process serves. Keep it behind
      # any worker for the kernel's own OOM killer; earlyoom ignores it by name
      # (modules/shared/earlyoom-policy.nix).
      OOMScoreAdjust = -500;

      # Start the graceful unmount and allow it to exit. If the mount was
      # busy, systemd's normal SIGTERM after ExecStop triggers ovnfs's next
      # unmount attempt and final flush before the SIGKILL deadline.
      ExecStop = [
        "-${lib.getExe' pkgs.coreutils "kill"} -TERM $MAINPID"
        "-${lib.getExe' pkgs.coreutils "timeout"} 5s ${lib.getExe' pkgs.coreutils "tail"} --pid $MAINPID -f /dev/null"
      ];
      KillSignal = "SIGTERM";
      KillMode = "mixed";
      TimeoutStopSec = 60;
    };
  };
}
