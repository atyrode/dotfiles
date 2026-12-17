{ config, pkgs, ... }:

let
  skill = ./skill;
in
{
  # The client that refuses to start a private daemon where the system
  # service owns it and never writes the operator's shared myParcelle checkout
  # (pkgs/ovnfs-guard); the service itself runs pkgs.ovnfs.
  home.packages = [
    (pkgs.ovnfs-guard.override { protectedSources = [ "${config.home.homeDirectory}/myParcelle" ]; })
  ];

  home.file = {
    ".o2/ovnfs.yml".text = ''
      git_hooks: true
    '';
    ".agents/skills/ovnfs".source = skill;
    ".claude/skills/ovnfs".source = skill;
  };
}
