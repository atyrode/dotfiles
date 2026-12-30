# Once a day on dev-01: what only old ovnfs checkouts of the operator's myParcelle
# folder hold is saved in that folder, then those checkouts are removed
# (daily-clean.py; docs/atyrode.md#daily-removal-of-idle-checkouts).
{
  config,
  lib,
  pkgs,
  ...
}:

let
  enabled =
    pkgs.stdenv.hostPlatform.isLinux && (config.home.sessionVariables.ATYRODE_HOST or null) == "dev-01";
  path = lib.makeBinPath [
    pkgs.ovnfs
    pkgs.git
    pkgs.coreutils
    pkgs.findutils
    pkgs.jq
    pkgs.openssh
  ];
  command = lib.concatStringsSep " " [
    pkgs.python3.interpreter
    "-I"
    "${./daily-clean.py}"
    "--source ${config.home.homeDirectory}/myParcelle"
    # ci-metrics is a data branch with no pull request that is never deleted.
    "--keep-branch main --keep-branch ci-metrics"
    "--ovnfs ${lib.getExe pkgs.ovnfs}"
    "--state-dir %S/atyrode/ovnfs-daily-clean"
    "--cache-dir %C/atyrode/ovnfs-daily-clean"
    "-- ${pkgs.atyrode}/bin/atyrode ovnfs clean --check-logs"
  ];
in
{
  systemd.user.services.atyrode-ovnfs-daily-clean = lib.mkIf enabled {
    Unit = {
      Description = "Save what only old ovnfs checkouts hold, then remove them";
      # Off until somebody switches it on by making this file: an activation for
      # something else must not start removing folders.
      ConditionPathExists = "%E/atyrode/daily-clean";
      # A run takes longer than the five minutes an activation may take, and a
      # restart makes the activation wait for the whole run. A switch leaves a
      # running one alone; the next slot starts the new version.
      X-SwitchMethod = "keep-old";
    };
    Service = {
      Type = "oneshot";
      # The git credential helper and gh come from the user's profile.
      Environment = [ "PATH=${path}:/etc/profiles/per-user/%u/bin:/run/current-system/sw/bin" ];
      ExecStart = command;
      TimeoutStartSec = "3h";
      Nice = 15;
      IOSchedulingClass = "best-effort";
      IOSchedulingPriority = 7;
    };
  };

  # Several slots, one run: a slot that finds too little memory or no GitHub
  # leaves the day to the next, and one after a completed run does nothing.
  systemd.user.timers.atyrode-ovnfs-daily-clean = lib.mkIf enabled {
    Unit.Description = "Remove old ovnfs checkouts once a day";
    Timer.OnCalendar = "*-*-* 03/4:00:00 UTC";
    Install.WantedBy = [ "timers.target" ];
  };
}
