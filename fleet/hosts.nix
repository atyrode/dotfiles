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

  "ci-02" = {
    description = "Second dedicated, rebuildable GitHub Actions runner host for myParcelle's CI, identical to ci-01";
    system = "x86_64-linux";
    platform = "linux";
    activation = "nixos";
    username = "alex";
    homeDirectory = "/home/alex";
    hostname = "ci-02";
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

  "ci-03" = {
    description = "Third dedicated, rebuildable GitHub Actions runner host for myParcelle's CI, identical to ci-01";
    system = "x86_64-linux";
    platform = "linux";
    activation = "nixos";
    username = "alex";
    homeDirectory = "/home/alex";
    hostname = "ci-03";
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
