{
  homeConfigs,
  lib,
  nixosConfigs,
  pkgs,
}:

let
  cli = lib.getExe pkgs.ovnfs;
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
assert lib.all (home: builtins.elem pkgs.ovnfs home.home.packages) (
  builtins.attrValues homeConfigs
);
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
  && unit.Restart == "on-failure"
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
  touch "$out"
''
