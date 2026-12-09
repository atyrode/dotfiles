{ pkgs, ... }:

let
  skill = ./skill;
in
{
  # The client that refuses to start a private daemon where the system
  # service owns it (pkgs/ovnfs-guard); the service itself runs pkgs.ovnfs.
  home.packages = [ pkgs.ovnfs-guard ];

  home.file = {
    ".o2/ovnfs.yml".text = ''
      git_hooks: true
    '';
    ".agents/skills/ovnfs".source = skill;
    ".claude/skills/ovnfs".source = skill;
  };
}
