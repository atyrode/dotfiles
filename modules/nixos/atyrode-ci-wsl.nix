# Inert NixOS-WSL bootstrap configuration for a future dedicated `atyrode-ci`
# distribution.
#
# Scope: buildable/importable WSL system only. This configuration stays outside
# `fleet/hosts.nix` and clan management, imports no operator home, SSH,
# credentials, CI registration/control, or `modules/nixos/wsl.nix`, and declares
# no bridge, runner/container engine, host network rules, or Windows actions.
#
# Boundary: WSL2 distributions share the WSL2 utility VM and kernel. Disabling
# automount, interop, Windows PATH, and interactive default-account login sets
# guest-side configuration defaults only; it is neither a kernel/VM security
# boundary nor live operational proof.
{
  lib,
  pkgs,
  ...
}:

let
  binaryCaches = import ../shared/binary-caches.nix;
  defaultUser = "ci-bootstrap";
in
{
  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";

  networking.hostName = "atyrode-ci";

  # Upstream NixOS-WSL (`modules/wsl-distro.nix`) unconditionally sets
  # `users.users.${wsl.defaultUser}.isNormalUser = true` with `uid = mkDefault 1000`.
  # NixOS (`users-groups.nix`) enforces `uid >= 1000` and
  # `xor isSystemUser isNormalUser`, so `wsl.defaultUser` cannot be `root` or a
  # system user. Use a dedicated non-operator normal user kept locked with
  # nologin, no extra groups, no sudo, no home directory, and no Nix daemon trust.
  wsl = {
    enable = true;
    inherit defaultUser;
    useWindowsDriver = false;
    startMenuLaunchers = false;
    docker-desktop.enable = false;
    ssh-agent.enable = false;
    usbip.enable = false;
    interop = {
      register = false;
      includePath = false;
    };
    wslConf = {
      automount = {
        enabled = false;
        mountFsTab = false;
        ldconfig = false;
      };
      boot.systemd = true;
      interop = {
        enabled = false;
        appendWindowsPath = false;
      };
    };
  };

  users = {
    mutableUsers = false;
    # No account carries a password or SSH key; any future local administration
    # enters explicitly as root from the Windows host (`wsl.exe -u root`).
    allowNoPasswordLogin = true;
    users = {
      ${defaultUser} = {
        description = "Locked non-operator default account for the inert atyrode-ci WSL bootstrap distro";
        # Override NixOS-WSL's unconditional `extraGroups = [ "wheel" ]`.
        extraGroups = lib.mkForce [ ];
        hashedPassword = "!";
        useDefaultShell = false;
        shell = pkgs.shadow;
        createHome = false;
        home = "/var/empty";
      };
      root.hashedPassword = "!";
    };
  };

  security.sudo = {
    enable = false;
    # Override NixOS-WSL's `mkDefault false` so its conditional
    # `nix.settings.trusted-users` grant for `wsl.defaultUser` stays inactive.
    wheelNeedsPassword = true;
  };

  nix.settings = {
    auto-optimise-store = true;
    experimental-features = [
      "nix-command"
      "flakes"
    ];
    require-sigs = true;
    substituters = lib.mkForce binaryCaches.substituters;
    trusted-public-keys = lib.mkForce binaryCaches.trusted-public-keys;
    trusted-users = lib.mkForce [ "root" ];
  };

  services.openssh.enable = false;
  virtualisation.docker.enable = false;

  system.stateVersion = "26.05";
}
