{ pkgs, ... }:

let
  skill = "${pkgs.ovnfs.src}/skills/ovnfs";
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
