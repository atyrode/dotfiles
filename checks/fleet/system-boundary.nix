{
  darwinConfigs ? { },
  homeConfigs,
  lib,
  nixosConfigs ? { },
  pkgs,
  system,
}:

let
  boundary = builtins.fromJSON (builtins.readFile ../../fleet/system-boundary.json);
  darwinCasks = import ../../modules/darwin/casks.nix;
  fleetHosts = import ../../fleet/hosts.nix;
  ternWorkspace = import ../../fleet/tern-workspace.nix;

  sort = lib.sort builtins.lessThan;
  normaliseHome = value: value.config or value;
  normaliseDarwin = value: value.config or value;

  configuredHomes = map normaliseHome (builtins.attrValues homeConfigs);
  configuredDarwin = map normaliseDarwin (builtins.attrValues darwinConfigs);
  darwinHomes = lib.concatMap (
    config: builtins.attrValues config.home-manager.users
  ) configuredDarwin;
  nixosHomes = lib.concatMap (machine: builtins.attrValues machine.config.home-manager.users) (
    builtins.attrValues nixosConfigs
  );
  darwinHomePackages = lib.unique (lib.concatMap packageNames darwinHomes);
  portableHomes = configuredHomes ++ darwinHomes ++ nixosHomes;

  packageNames = config: lib.unique (map lib.getName (config.home.packages or [ ]));
  hasCapability =
    capability: config: builtins.elem capability (config.atyrode.capabilities.selected or [ ]);
  hasAll = expected: actual: lib.all (package: builtins.elem package actual) expected;
  noManagedShell = config: !((config.home.sessionVariables or { }) ? SHELL);
  noClamAV = config: !(builtins.elem "clamav" (packageNames config));

  # A capability's packages are what every home selecting it installs and no
  # home without it does; that is what makes a capability a boundary rather
  # than a label, and it is read from the evaluated homes rather than from a
  # separate attribution.
  capabilityBounds =
    capability: expected:
    lib.all (
      config:
      let
        actual = packageNames config;
      in
      if hasCapability capability config then
        hasAll expected actual
      else
        lib.intersectLists expected actual == [ ]
    ) portableHomes;

  expectedContainerPackages =
    if lib.hasSuffix "-darwin" system then
      [
        "orbstack"
      ]
    else
      [
        "docker"
        "docker-compose"
      ];
  # sops edits and inspects the fleet's secrets everywhere; the Secure Enclave
  # plugin only where the enclave is (modules/home/profiles/security.nix says why).
  expectedSecurityPackages = [
    "nmap"
    "socat"
    "sops"
  ]
  ++ lib.optional (lib.hasSuffix "-darwin" system) "age-plugin-se";
  forbiddenContainerPackages =
    if lib.hasSuffix "-darwin" system then
      [
        "docker"
        "docker-compose"
      ]
    else
      [ "orbstack" ];
  noForbiddenContainerClient =
    config: lib.intersectLists forbiddenContainerPackages (packageNames config) == [ ];

  expectedOrder = [
    "login-shell"
    "nix-daemon"
    "nix-policy"
    "container-engine"
    "antivirus-data"
    "device-permissions"
    "homebrew-drift"
    "bootstrap-residue"
    "background-jobs"
  ];
  officialCache = "https://cache.nixos.org/";
  officialKey = "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY=";

  darwinPolicyMatches =
    config:
    let
      postActivation = config.system.activationScripts.postActivation.text;
      homebrewActivation = config.system.activationScripts.homebrew.text;
      shellPaths = map toString config.environment.shells;
      sudoPam = config.security.pam.services.${boundary.sudo.darwinService};
      configuredCasks = map (
        cask: if builtins.isString cask then cask else cask.name
      ) config.homebrew.casks;
      declaredCasks = map (cask: if builtins.isString cask then cask else cask.name) darwinCasks;
    in
    config.programs.zsh.enable
    && builtins.elem boundary.loginShell.darwinPath shellPaths
    && sudoPam.enable
    && sudoPam.touchIdAuth
    && sudoPam.reattach
    && config.users.users.${config.system.primaryUser}.shell == null
    && !(builtins.elem config.system.primaryUser config.users.knownUsers)
    && config.nix.settings.trusted-users == [ "root" ]
    && config.nix.settings.substituters == [ officialCache ]
    && config.nix.settings.trusted-public-keys == [ officialKey ]
    && config.nix.settings.require-sigs
    && config.nix.optimise.automatic
    && config.launchd.daemons."nix-optimise".serviceConfig.Label == boundary.nix.darwinOptimiserLabel
    && config.nix-homebrew.mutableTaps == false
    && config.homebrew.global.autoUpdate == false
    && config.homebrew.global.brewfile
    && config.homebrew.onActivation.autoUpdate == false
    && config.homebrew.onActivation.upgrade == false
    && config.homebrew.onActivation.cleanup == "zap"
    && config.homebrew.onActivation.extraEnv == { }
    && config.homebrew.onActivation.extraFlags == [ ]
    && sort configuredCasks == sort declaredCasks
    && lib.any (
      cask: !builtins.isString cask && cask.name == "zen@twilight" && cask.greedy
    ) config.homebrew.casks
    && lib.hasInfix "--zap --force-cleanup" homebrewActivation
    && lib.hasInfix "--no-upgrade" homebrewActivation
    && !(lib.hasInfix "HOMEBREW_ASK" homebrewActivation)
    && !(lib.hasInfix "manaflow-ai/cmux" homebrewActivation)
    && lib.hasInfix "/usr/bin/dscl" postActivation
    && lib.hasInfix "/run/current-system/sw/bin/zsh" postActivation
    && lib.hasInfix "brew\" outdated --cask --greedy --quiet\n" postActivation
    && lib.hasInfix "brew\" upgrade --cask --greedy zen@twilight" postActivation
    && lib.hasInfix "refusing to create" postActivation;

  # Fleet NixOS host boundaries. VPS/CI hosts enforce rootless Docker, no
  # docker-group membership, declarative root-owned SSH keys, and exact
  # reviewed firewall allowlists; WSL preserves its intentional rootful Docker
  # setup for Windows/NVIDIA CDI while keeping SSH and firewall guards.
  # ADR 0008 intentional wheelNeedsPassword = false and host.nixTrustedUsers
  # choices are preserved here rather than forbidden.
  nixosPolicyMatches =
    name: machine:
    let
      inherit (machine) config;
      host = fleetHosts.${name} or null;
      isWsl = config.wsl.enable or false;
      dockerGroupMembers = config.users.groups.docker.members or [ ];
      noDockerGroupUsers =
        dockerGroupMembers == [ ]
        && lib.all (user: !(builtins.elem "docker" (user.extraGroups or [ ]))) (
          builtins.attrValues config.users.users
        );
      expectedTCP = [
        22
      ]
      ++ lib.optionals config.services.caddy.enable [
        80
        443
      ];
      expectedUDP = sort (
        lib.unique (
          lib.mapAttrsToList (_name: interface: interface.listenPort) config.networking.wireguard.interfaces
          ++ lib.optional (
            config.systemd.services ? "wireguard-${ternWorkspace.interface}"
            && ternWorkspace.serverPublicKey != null
          ) ternWorkspace.port
        )
      );
      trustedUsersMatch =
        host == null
        || !(host ? nixTrustedUsers)
        || config.nix.settings.trusted-users == host.nixTrustedUsers;
      commonMatches =
        config.networking.firewall.enable
        && !(builtins.elem 5353 config.networking.firewall.allowedUDPPorts)
        && !(builtins.elem 25565 config.networking.firewall.allowedTCPPorts)
        && config.services.openssh.openFirewall == false
        && config.services.openssh.settings.PasswordAuthentication == false
        && config.services.openssh.settings.PermitRootLogin == "no"
        && trustedUsersMatch
        && lib.all (entry: entry.assertion) config.assertions;
      vpsMatches =
        !config.virtualisation.docker.enable
        && config.virtualisation.docker.rootless.enable
        && config.virtualisation.docker.rootless.setSocketVariable
        && noDockerGroupUsers
        && config.services.openssh.authorizedKeysFiles == [ "/etc/ssh/authorized_keys.d/%u" ]
        && config.services.openssh.authorizedKeysInHomedir == false
        && config.services.openssh.authorizedKeysCommand == "none"
        && config.users.mutableUsers == false
        && config.services.avahi.openFirewall == false
        && sort config.networking.firewall.allowedTCPPorts == expectedTCP
        && sort config.networking.firewall.allowedUDPPorts == expectedUDP;
    in
    commonMatches && (isWsl || vpsMatches);
in
assert lib.assertMsg (boundary.schemaVersion == 1) "unknown system-boundary policy schema";
assert lib.assertMsg (
  boundary.checkOrder == expectedOrder
) "system diagnostic order differs from the reviewed boundary";
assert lib.assertMsg (
  builtins.length boundary.checkOrder == builtins.length (lib.unique boundary.checkOrder)
) "system diagnostic identifiers must be unique";
assert lib.assertMsg (
  boundary.loginShell.program == "zsh"
  && boundary.loginShell.linuxPath == "$HOME/.nix-profile/bin/zsh"
  && boundary.loginShell.darwinPath == "/run/current-system/sw/bin/zsh"
  && boundary.loginShell.nixosPath == "/run/current-system/sw/bin/zsh"
) "login-shell ownership paths differ from the reviewed boundary";
assert lib.assertMsg (
  boundary.sudo.darwinService == "sudo_local" && boundary.sudo.touchIdAuth && boundary.sudo.reattach
) "Darwin sudo authentication differs from the reviewed boundary";
assert lib.assertMsg (
  boundary.nix.store == "daemon"
  && boundary.nix.trustedUsers == [ "root" ]
  && boundary.nix.substituter == officialCache
  && boundary.nix.trustedPublicKey == officialKey
) "Nix daemon, trust, or cache ownership differs from the reviewed boundary";
assert lib.assertMsg (
  boundary.containers.linux.requiredSecurityOption == "rootless"
  && boundary.containers.linux.forbiddenGroups == [ "docker" ]
  && boundary.containers.linux.socketTemplate == "/run/user/{uid}/docker.sock"
  && boundary.containers.darwin.context == "orbstack"
) "container-engine ownership differs from the reviewed boundary";
assert lib.assertMsg (
  boundary.antivirus.managed == false && boundary.antivirus.reason != ""
) "antivirus must remain explicitly unmanaged until a host owns updates and scanning";
assert lib.assertMsg (
  boundary.android.acceptedAccessPolicies == [
    "uaccess"
    "reviewed-user-group"
  ]
  && boundary.android.ruleIdentification == "filename-mentions-android-or-adb"
  &&
    boundary.android.acceptedGroups == [
      "adbusers"
      "plugdev"
    ]
) "Android device-access policy differs from the reviewed boundary";
assert lib.assertMsg (
  boundary.homebrew.cleanup == "zap"
) "Homebrew cleanup must remove undeclared native state declaratively";
assert lib.assertMsg (lib.all (
  config: hasCapability "base" config
) portableHomes) "every Home Manager configuration must select the base capability";
assert lib.assertMsg (capabilityBounds "security" expectedSecurityPackages)
  "the security capability must be the only source of the reviewed network diagnostics and the secrets editor";
assert lib.assertMsg (
  lib.intersectLists darwinCasks darwinHomePackages == [ ]
) "a Homebrew-owned Darwin cask is also installed by Home Manager";
assert lib.assertMsg (lib.all noManagedShell portableHomes)
  "Home Manager must not override SHELL; the account database owns the login shell";
assert lib.assertMsg (lib.all noClamAV portableHomes)
  "a portable Home Manager configuration unexpectedly installs ClamAV";
assert lib.assertMsg (
  capabilityBounds "containers" expectedContainerPackages
  && lib.all noForbiddenContainerClient portableHomes
) "the containers capability does not match the platform-specific client policy";
# The author has to survive whatever the identity blocks add under `user`: a
# generation that renders the signing key but no name commits nothing (#590).
assert lib.assertMsg (lib.all (
  config:
  let
    user = config.programs.git.settings.user or { };
  in
  (user.name or "") != "" && (user.email or "") != ""
) portableHomes) "a Home Manager configuration renders git without user.name or user.email";
assert lib.assertMsg (lib.all darwinPolicyMatches configuredDarwin)
  "nix-darwin shell, Nix daemon, or Homebrew policy differs from the reviewed boundary";
assert lib.assertMsg (lib.all (name: nixosPolicyMatches name nixosConfigs.${name}) (
  builtins.attrNames nixosConfigs
)) "NixOS host container, SSH, Nix trust, or firewall policy differs from the reviewed boundary";
pkgs.runCommand "check-system-boundary-${system}" { } ''
  mkdir "$out"
''
