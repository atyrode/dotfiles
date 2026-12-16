# Config-level regression coverage for the inert `atyrode-ci` NixOS-WSL
# bootstrap configuration. Verifies evaluated options, upstream NixOS/NixOS-WSL
# assertions, rendered `/etc/wsl.conf`, and separation from fleet/operator
# configurations without building the WSL image.
#
# Boundary: this checks evaluated configuration defaults only; it does not
# establish a kernel/VM security boundary or live WSL boot/runtime proof.
{
  canonicalNixosConfigs,
  ciWslConfig,
  clan,
  hosts,
  lib,
  pkgs,
}:
let
  inherit (ciWslConfig) config;
  binaryCaches = import ../../modules/shared/binary-caches.nix;

  # Only a failing assertion's message is read: some modules' messages do not
  # evaluate when their assertion holds.
  failing = c: map (a: a.message) (builtins.filter (a: !a.assertion) c.assertions);

  defaultUserName = config.wsl.defaultUser;
  defaultUser = config.users.users.${defaultUserName};
  wslConfText = config.environment.etc."wsl.conf".text;
  operatorWsl = canonicalNixosConfigs.wsl.config;

  forbiddenUnitPrefixes = [
    "machine-metrics"
    "myparcelle-ci"
    "operator-alerts"
    "osquery"
    "ovnfs"
    "wsl-tern"
  ];
  hasForbiddenPrefix = name: lib.any (prefix: lib.hasPrefix prefix name) forbiddenUnitPrefixes;
  forbiddenServices = builtins.filter hasForbiddenPrefix (builtins.attrNames config.systemd.services);
  forbiddenTimers = builtins.filter hasForbiddenPrefix (builtins.attrNames config.systemd.timers);

  noAuthorizedKeys = lib.all (
    user: user.openssh.authorizedKeys.keys == [ ] && user.openssh.authorizedKeys.keyFiles == [ ]
  ) (builtins.attrValues config.users.users);
in
assert lib.assertMsg (
  failing config == [ ]
) "atyrode-ci assertions fail: ${toString (failing config)}";
assert lib.assertMsg (
  config.warnings == [ ]
) "atyrode-ci evaluated with warnings: ${toString config.warnings}";
assert lib.assertMsg (
  builtins.isString config.system.build.toplevel.drvPath
  && builtins.isString config.system.build.tarballBuilder.drvPath
) "atyrode-ci must evaluate buildable toplevel and NixOS-WSL tarballBuilder derivations";

# Non-fleet, non-operator, and inertness boundaries.
assert lib.assertMsg (
  !(hosts ? atyrode-ci)
  && !(clan.config.inventory.machines ? atyrode-ci)
  && !(canonicalNixosConfigs ? atyrode-ci)
) "atyrode-ci must not join fleet/hosts.nix, clan inventory, or canonical fleet NixOS configs";
assert lib.assertMsg (
  !(config ? home-manager) && !(config ? sops) && !(config ? clan)
) "atyrode-ci must not import home-manager, sops-nix, or clan-core";
assert lib.assertMsg (
  !(config.users.users ? alex)
  && !(config.environment.etc ? "atyrode/wsl-host.json")
  && !(config.services ? myparcelle-ci-wsl)
  && !(config.services ? fleet-status)
  && !(config.services.osquery.enable or false)
) "atyrode-ci must not carry operator user, operator WSL marker, CI control, or fleet services";
assert lib.assertMsg (
  !config.services.openssh.enable
  && !config.virtualisation.docker.enable
  && !config.hardware.nvidia-container-toolkit.enable
  && noAuthorizedKeys
  && forbiddenServices == [ ]
  && forbiddenTimers == [ ]
) "atyrode-ci must remain inert with no SSH, Docker, authorized keys, or fleet/CI units";

# Locked non-operator default account compatible with NixOS-WSL assertions.
assert lib.assertMsg (
  config.wsl.enable
  && defaultUserName == "ci-bootstrap"
  && config.wsl.wslConf.user.default == defaultUserName
  && defaultUser.isNormalUser
  && !defaultUser.isSystemUser
  && defaultUser.uid >= 1000
  && defaultUser.extraGroups == [ ]
  && !(builtins.elem defaultUserName (config.users.groups.wheel.members or [ ]))
  && defaultUser.hashedPassword == "!"
  && defaultUser.password == null
  && defaultUser.hashedPasswordFile == null
  && defaultUser.initialPassword == null
  && defaultUser.initialHashedPassword == null
  && !defaultUser.useDefaultShell
  && defaultUser.shell == pkgs.shadow
  && (pkgs.shadow.shellPath or null) == "/bin/nologin"
  && !defaultUser.createHome
  && defaultUser.home == "/var/empty"
) "atyrode-ci default account must be a locked, unprivileged non-operator normal user with nologin";
assert lib.assertMsg (
  !config.users.mutableUsers
  && config.users.allowNoPasswordLogin
  && config.users.users.root.hashedPassword == "!"
  && !config.security.sudo.enable
  && config.security.sudo.wheelNeedsPassword
) "atyrode-ci must enforce immutable locked accounts and disable sudo";
assert lib.assertMsg (
  config.nix.settings.trusted-users == [ "root" ]
  && config.nix.settings.require-sigs
  && config.nix.settings.substituters == binaryCaches.substituters
  && config.nix.settings.trusted-public-keys == binaryCaches.trusted-public-keys
) "atyrode-ci must trust only root in nix-daemon and keep the reviewed official cache policy";

# WSL isolation defaults: no automount, no interop, no Windows PATH, no host bridges.
assert lib.assertMsg (
  !config.wsl.wslConf.automount.enabled
  && !config.wsl.wslConf.automount.mountFsTab
  && !config.wsl.wslConf.automount.ldconfig
  && !config.wsl.wslConf.interop.enabled
  && !config.wsl.wslConf.interop.appendWindowsPath
  && config.wsl.wslConf.boot.systemd
  && config.wsl.wslConf.network.hostname == "atyrode-ci"
  && !config.wsl.interop.register
  && !config.wsl.interop.includePath
  && !(config.boot.binfmt.registrations ? WSLInterop)
  && !config.wsl.useWindowsDriver
  && !config.wsl.startMenuLaunchers
  && !config.wsl.docker-desktop.enable
  && !config.wsl.ssh-agent.enable
  && !config.wsl.usbip.enable
) "atyrode-ci must disable Windows automount, interop, Windows PATH, and WSL host bridges";
assert lib.assertMsg (
  !(lib.hasInfix "--include-interop" config.environment.extraInit)
  && !(lib.hasInfix "atyrode-wsl-path" config.environment.extraInit)
  && !(lib.hasInfix "atyrode-wsl-path" config.environment.interactiveShellInit)
) "atyrode-ci shell init must not inject Windows PATH or call atyrode-wsl-path";

# Existing operator WSL configuration stays unchanged.
assert lib.assertMsg (
  operatorWsl.wsl.defaultUser == "alex"
  && operatorWsl.wsl.wslConf.automount.enabled
  && operatorWsl.wsl.wslConf.interop.enabled
  && operatorWsl.wsl.wslConf.interop.appendWindowsPath
) "existing operator wsl configuration must remain unchanged";

pkgs.runCommand "check-atyrode-ci-wsl-bootstrap"
  {
    nativeBuildInputs = [ pkgs.python3 ];
    wslConf = pkgs.writeText "atyrode-ci-wsl.conf" wslConfText;
  }
  ''
    python3 - "$wslConf" <<'PY'
    import configparser
    import sys

    parser = configparser.ConfigParser(interpolation=None)
    parser.optionxform = str
    with open(sys.argv[1], encoding="utf-8") as handle:
        parser.read_file(handle)

    expected = {
        ("automount", "enabled"): "false",
        ("automount", "mountFsTab"): "false",
        ("automount", "ldconfig"): "false",
        ("boot", "systemd"): "true",
        ("interop", "enabled"): "false",
        ("interop", "appendWindowsPath"): "false",
        ("network", "hostname"): "atyrode-ci",
        ("user", "default"): "ci-bootstrap",
    }

    for (section, key), want in expected.items():
        if not parser.has_option(section, key):
            raise SystemExit(f"missing [{section}] {key} in /etc/wsl.conf")
        got = parser.get(section, key)
        if got != want:
            raise SystemExit(f"[{section}] {key} = {got!r}, expected {want!r}")
    PY
    touch "$out"
  ''
