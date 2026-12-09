{
  homeConfigs,
  lib,
  nixosConfigs,
  pkgs,
}:

let
  cli = lib.getExe pkgs.ovnfs;
  policy = import ../../modules/shared/earlyoom-policy.nix;
  # The client homes install, aimed at fixtures: a unit file that exists, and a
  # systemctl that reports whatever the check says the unit is doing.
  guardedBy =
    state:
    pkgs.ovnfs-guard.override {
      unitFile = "${pkgs.writeText "ovnfs.service" ""}";
      systemctl = "${pkgs.writeShellScript "systemctl" "echo ${state}"}";
    };
  checkHome = name: home: ''
    echo "Checking the ovnfs home for ${name}"
    export HOME="$TMPDIR/${name}"
    mkdir -p "$HOME/.o2"
    ln -s ${home.home.file.".o2/ovnfs.yml".source} "$HOME/.o2/ovnfs.yml"
    test "$(${cli} config list --global)" = 'git_hooks=true'
    test -s ${home.home.file.".agents/skills/ovnfs".source}/SKILL.md
    test -s ${home.home.file.".claude/skills/ovnfs".source}/SKILL.md
  '';
in
assert lib.all (
  home:
  builtins.elem pkgs.ovnfs-guard home.home.packages && !builtins.elem pkgs.ovnfs home.home.packages
) (builtins.attrValues homeConfigs);
assert lib.all (
  { name, machine }:
  let
    inherit (machine.config) security systemd users;
    inherit (homeConfigs.${name}.home) username homeDirectory;
    wrapper = security.wrappers.fusermount3;
    daemon = systemd.services.ovnfs;
    unit = daemon.serviceConfig;
    path = lib.splitString ":" daemon.environment.PATH;
  in
  wrapper.setuid
  && wrapper.owner == "root"
  && wrapper.permissions == "u+rx,g+x"
  && builtins.elem wrapper.group users.users.${username}.extraGroups
  && !(builtins.elem wrapper.group (users.users.tern-workspace.extraGroups or [ ]))
  && wrapper.group != (users.users.tern-workspace.group or null)
  && users.groups.${wrapper.group}.members == [ username ]
  && lib.all (user: user.name == username || user.group != wrapper.group) (
    builtins.attrValues users.users
  )
  && unit.User == username
  && daemon.environment.HOME == homeDirectory
  && builtins.head path == security.wrapperDir
  && builtins.elem "${lib.getBin pkgs.git}/bin" path
  && builtins.elem "${lib.getBin pkgs.jujutsu}/bin" path
  && unit.ExecStart == "${cli} serve --idle-exit 0"
  # An earlyoom or kernel stop must bring the daemon back, and not be what
  # earlyoom picks first.
  && unit.Restart == "always"
  && daemon.unitConfig.StartLimitBurst > 0
  && daemon.unitConfig.StartLimitIntervalSec > 0
  && unit.OOMScoreAdjust < 0
  && builtins.match ".*[|(]ovnfs[|)].*" policy.system.ignore != null
  && builtins.match ".*[|(]ovnfs[|)].*" policy.user.avoid != null
  &&
    unit.ExecStop == [
      "-${lib.getExe' pkgs.coreutils "kill"} -TERM $MAINPID"
      "-${lib.getExe' pkgs.coreutils "timeout"} 5s ${lib.getExe' pkgs.coreutils "tail"} --pid $MAINPID -f /dev/null"
    ]
  && unit.KillSignal == "SIGTERM"
  && unit.KillMode == "mixed"
  && builtins.isInt unit.TimeoutStopSec
  && unit.TimeoutStopSec > 0
  && builtins.elem "multi-user.target" daemon.wantedBy
  && builtins.elem "suid-sgid-wrappers.service" daemon.after
  &&
    lib.all
      (
        option:
        builtins.elem (unit.${option} or false) [
          false
          "no"
        ]
      )
      [
        "NoNewPrivileges"
        "PrivateDevices"
        "PrivateMounts"
        "PrivateTmp"
        "PrivateUsers"
        "ProtectHome"
        "ProtectSystem"
        "RestrictSUIDSGID"
      ]
) (lib.mapAttrsToList (name: machine: { inherit name machine; }) nixosConfigs);
pkgs.runCommand "check-ovnfs" { nativeBuildInputs = [ pkgs.jq ]; } ''
  ${cli} --json version | jq -e --arg version 'v${lib.getVersion pkgs.ovnfs}' '.version == $version'
  ${lib.concatStrings (lib.mapAttrsToList checkHome homeConfigs)}

  # Where the unit owns the daemon, a client that finds it stopped says so and
  # exits 69 instead of starting a private `ovnfs serve`; it never leaves a
  # daemon log or socket behind. Reading the version needs no daemon at all.
  export HOME="$TMPDIR/guard"
  mkdir -p "$HOME"
  set +e
  ${lib.getExe' (guardedBy "inactive") "ovnfs"} ls 2>"$TMPDIR/guard.err"
  status=$?
  set -e
  test "$status" = 69
  grep -Fq 'ovnfs.service is inactive' "$TMPDIR/guard.err"
  grep -Fq 'not starting a private daemon' "$TMPDIR/guard.err"
  set +e
  ${lib.getExe' (guardedBy "inactive") "ovnfs"} start 2>"$TMPDIR/guard.err"
  test "$?" = 69
  set -e
  grep -Fq 'systemctl status ovnfs.service' "$TMPDIR/guard.err"
  test ! -e "$HOME/.local/state/ovnfs"
  ${lib.getExe' (guardedBy "inactive") "ovnfs"} --json version | jq -e --arg version 'v${lib.getVersion pkgs.ovnfs}' '.version == $version'
  # The client itself never spawns a daemon when told not to (a daemon that
  # exits between the wrapper's probe and the request): it fails, leaving no
  # serve log or socket.
  export HOME="$TMPDIR/noautostart"
  mkdir -p "$HOME"
  if OVNFS_NO_AUTOSTART=1 ${cli} ls 2>/dev/null; then exit 1; fi
  test ! -e "$HOME/.local/state/ovnfs/serve.log"
  test ! -e "$HOME/.local/state/ovnfs/admin.sock"
  # Without the unit (macbook, portable profiles) it is the plain client.
  ${
    lib.getExe (pkgs.ovnfs-guard.override { unitFile = "/nonexistent/ovnfs.service"; })
  } --json version | jq -e '.version != null'
  touch "$out"
''
