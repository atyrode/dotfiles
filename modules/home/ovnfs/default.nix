{ pkgs, ... }:

let
  skill = ./skill;
in
{
  # The client that refuses to start a private daemon where the system
  # service owns it and never lets ovnfs write the operator's shared myParcelle
  # checkout on dev-01 and WSL (pkgs/ovnfs-guard; on the other hosts that path
  # does not exist); the service itself runs pkgs.ovnfs.
  home.packages = [
    (pkgs.ovnfs-guard.override { protectedSources = [ "/home/alex/myParcelle" ]; })
  ];

  home.file = {
    ".o2/ovnfs.yml".text = ''
      git_hooks: true
    '';
    ".agents/skills/ovnfs".source = skill;
    ".claude/skills/ovnfs".source = skill;
  };
}
