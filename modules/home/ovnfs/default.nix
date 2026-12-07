{ pkgs, ... }:

let
  skill = ./skill;
in
{
  home.packages = [ pkgs.ovnfs ];

  home.file = {
    ".o2/ovnfs.yml".text = ''
      git_hooks: true
    '';
    ".agents/skills/ovnfs".source = skill;
    ".claude/skills/ovnfs".source = skill;
  };
}
