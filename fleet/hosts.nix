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
    # true installs the switch for SSH on the private network only, still open,
    # and has the fleet reach this host by its overlay name
    # (docs/hosts.md § Private SSH).
    privateSsh = false;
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
    description = "Third dedicated, rebuildable GitHub Actions runner host for myParcelle's CI, as ci-01 but with three heavy slots";
    system = "x86_64-linux";
    platform = "linux";
    activation = "nixos";
    username = "alex";
    homeDirectory = "/home/alex";
    hostname = "ci-03";
    # Heavy runner slots (default four). Three until ci-03's capacity is
    # settled: slot 4 is dropped; slots 1-3 and the two light slots are
    # unchanged. Set it back to 4 to restore (docs/hosts.md § CI host capacity).
    ciHeavySlots = 3;
    # Per-heavy-slot GATE_CORES budget (default three). With three heavy slots
    # on 12 vCPUs, four budgets all 12 cores (3 * 4 = 12, matching ci-01 and
    # ci-02's 4 * 3 = 12) while keeping myParcelle's playwrightWorkers() at
    # floor(4 / 3) = 1. Delete together with ciHeavySlots to restore 4 * 3.
    ciGateCores = 4;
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
