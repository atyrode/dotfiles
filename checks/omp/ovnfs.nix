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
    inherit (machine.config) security users;
    wrapper = security.wrappers.fusermount3;
  in
  wrapper.setuid
  && wrapper.owner == "root"
  && wrapper.permissions == "u+rx,g+x"
  && builtins.elem wrapper.group users.users.${homeConfigs.${name}.home.username}.extraGroups
  && !(builtins.elem wrapper.group (users.users.tern-workspace.extraGroups or [ ]))
  && wrapper.group != (users.users.tern-workspace.group or null)
) (lib.mapAttrsToList (name: machine: { inherit name machine; }) nixosConfigs);
pkgs.runCommand "check-ovnfs" { nativeBuildInputs = [ pkgs.jq ]; } ''
  ${cli} --json version | jq -e --arg version 'v${lib.getVersion pkgs.ovnfs}' '.version == $version'
  ${lib.concatStrings (lib.mapAttrsToList checkHome homeConfigs)}
  touch "$out"
''
