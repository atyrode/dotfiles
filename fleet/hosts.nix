{
  "macbook" = {
    description = "Primary Apple Silicon Mac with the full development, agent, and desktop stack";
    system = "aarch64-darwin";
    platform = "darwin";
    activation = "nix-darwin";
    username = "alex";
    homeDirectory = "/Users/alex";
    capabilities = [
      "base"
      "development"
      "agent-tools"
      "security"
      "desktop"
      "mobile"
      "media"
      "containers"
    ];
  };

  "wsl" = {
    description = "NixOS-WSL development environment and control plane for the home Windows workstation";
    system = "x86_64-linux";
    platform = "linux";
    activation = "nixos-wsl";
    username = "alex";
    homeDirectory = "/home/alex";
    hostname = "wsl";
    # Ed25519 key fingerprint verified on the WSL console by the operator.
    sshHostPublicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDwTFrpGFhgCTCCYVKGObDv9dXZUdVjD63qF0WB7KV5t";
    capabilities = [
      "base"
      "development"
      "agent-tools"
      "security"
    ];
  };

  "dev-01" = {
    description = "Persistent, rebuildable personal development VPS";
    system = "x86_64-linux";
    platform = "linux";
    activation = "nixos";
    username = "alex";
    homeDirectory = "/home/alex";
    hostname = "dev-01";
    # The Nix daemon trusts the operator explicitly because clan copies a
    # closure to this machine before activation escalates, and passwordless
    # sudo already makes that account root-equivalent.
    nixTrustedUsers = [
      "root"
      "alex"
    ];
    capabilities = [
      "base"
      "development"
      "agent-tools"
      "security"
      "containers"
    ];
  };

  "ci-01" = {
    description = "Dedicated, rebuildable GitHub Actions runner host for myParcelle's CI";
    system = "x86_64-linux";
    platform = "linux";
    activation = "nixos";
    username = "alex";
    homeDirectory = "/home/alex";
    hostname = "ci-01";
    nixTrustedUsers = [
      "root"
      "alex"
    ];
    capabilities = [
      "base"
      "security"
      "containers"
    ];
  };
}
