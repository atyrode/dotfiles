# The web front of a machine that serves virtual hosts: Caddy, and TCP 80 and
# 443 beside the SSH port modules/nixos/vps.nix always opens. The edge modules
# lib/configurations.nix imports with this one only add virtual hosts; a
# machine that serves none (the CI hosts) imports neither and listens on SSH alone.
{
  services.caddy.enable = true;

  # Merges with SSH's port 22 from modules/nixos/vps.nix at normal priority.
  networking.firewall.allowedTCPPorts = [
    80
    443
  ];
}
