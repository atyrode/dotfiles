# Home Manager, nix-darwin, NixOS-WSL, and portable/server configuration
# constructors, plus the server fixtures/manifests.
{
  self,
  lib,
  clan-core,
  disko,
  fleet-reporter,
  home-manager,
  nix-homebrew,
  nixos-wsl,
  sops-nix,
  homebrew-core,
  homebrew-cask,
  targets,
  packages,
}:

let
  inherit (targets)
    bootstrapProfiles
    hosts
    modulesForHost
    publicBootstrapProfile
    selectHomeManagerProfiles
    ;
  inherit (packages)
    agentToolsOverlay
    allowedUnfreePackages
    mkPackageOverlay
    repositoryPkgsFor
    ;

  darwinModule = ../modules/darwin;
  fleetMachineModules = [
    ../modules/shared/clan-machine.nix
    ../modules/shared/fleet-osquery.nix
  ];
  # The CI hosts (fleet/ci-hosts.nix) run pull-request code and do not carry
  # the operator's Git keys, agent broker or archive credentials. They are not
  # on the fleet overlay.
  ciHosts = import ../fleet/ci-hosts.nix;
  # The CI hosts that register their runners through dev-01 and hold no GitHub
  # token (atyrode/dotfiles#1198); the others move in a later phase.
  ciRegistrarHosts = [
    "ci-02"
    "ci-03"
  ];
  operatorMachineModules = [
    ../modules/shared/git-identity.nix
    ../modules/shared/babel-custody.nix
    ../modules/shared/omp-session-archive.nix
    ../modules/shared/omp-auth-broker.nix
  ];

  # Home Manager inside a NixOS machine of this fleet: the package overlay
  # reads this flake's own registry, so no machine restates it.
  dotfilesHomeNixosModule =
    { lib, ... }:
    {
      imports = [ home-manager.nixosModules.home-manager ];
      config = {
        home-manager.useGlobalPkgs = lib.mkDefault true;
        home-manager.useUserPackages = lib.mkDefault true;
        nixpkgs.overlays = [ (mkPackageOverlay { hostRegistry = hosts; }) ];
        nixpkgs.config.allowUnfreePredicate = lib.mkDefault (
          package: builtins.elem (lib.getName package) allowedUnfreePackages
        );
      };
    };

  mkHomeConfig =
    name: host:
    home-manager.lib.homeManagerConfiguration {
      pkgs = repositoryPkgsFor host.system;

      modules = modulesForHost name host ++ [
        {
          home.username = host.username;
          home.homeDirectory = host.homeDirectory;
        }
      ];
    };

  mkPortableHomeConfiguration =
    {
      homeDirectory,
      profileName,
      username,
      gitAuthMode ? "ssh",
    }:
    let
      profile =
        bootstrapProfiles.${profileName} or (throw "unknown portable bootstrap profile ${profileName}");
      identity = publicBootstrapProfile profileName profile // {
        inherit
          gitAuthMode
          homeDirectory
          username
          ;
      };
    in
    assert lib.assertMsg (
      builtins.isString username
      && builtins.match "[a-z_][a-z0-9_-]*\\$?" username != null
      && username != "root"
    ) "portable bootstrap profile ${profileName} requires a valid non-root username";
    assert lib.assertMsg (
      builtins.isString homeDirectory && lib.hasPrefix "/" homeDirectory
    ) "portable bootstrap profile ${profileName} requires an absolute homeDirectory";
    assert lib.assertMsg (builtins.elem gitAuthMode [
      "ssh"
      "https-gh"
    ]) "portable bootstrap profile ${profileName} requires gitAuthMode ssh or https-gh";
    home-manager.lib.homeManagerConfiguration {
      pkgs = repositoryPkgsFor profile.system;
      modules =
        selectHomeManagerProfiles {
          name = profileName;
          inherit (profile) capabilities system;
        }
        ++ [
          {
            atyrode.gitAuthMode = gitAuthMode;
            home = {
              inherit homeDirectory username;
              sessionPath = [
                "${homeDirectory}/.local/state/nix/profiles/home-manager/home-path/bin"
              ];
              sessionVariables = {
                ATYRODE_HOST = profileName;
                ATYRODE_CAPABILITIES = lib.concatStringsSep "," profile.capabilities;
                ATYRODE_GIT_AUTH_MODE = gitAuthMode;
              };
            };
            xdg.configFile."atyrode/host.json".text = builtins.toJSON identity;
          }
        ];
    };

  # The system-owned hosts are clan machines (ADR 0008 amendment). The host
  # registry stays the source of truth: the machine list is derived from it,
  # and each machine's module list is exactly what the standalone constructors
  # used before clan-core built them. The per-host values the constructors
  # used to pass as `specialArgs` arrive through `_module.args` instead,
  # because clan's `specialArgs` is one set for every machine. None of them is
  # consumed in an `imports` list, so the difference is invisible to the
  # modules.
  darwinMachineModule = name: host: {
    _module.args = {
      inherit host homebrew-cask homebrew-core;
      inherit (host) homeDirectory username;
      homeModules = modulesForHost name host;
    };
    imports = [
      home-manager.darwinModules.home-manager
      nix-homebrew.darwinModules.nix-homebrew
      # clan-core's clanCore already imports sops-nix's darwin module from
      # the same (followed) revision; the module system deduplicates the
      # path, so the explicit import stays for readers.
      sops-nix.darwinModules.sops
      darwinModule
      {
        nixpkgs.hostPlatform = host.system;
        nixpkgs.overlays = [ agentToolsOverlay ];
        nixpkgs.config.allowUnfreePredicate =
          package: builtins.elem (lib.getName package) allowedUnfreePackages;
      }
    ]
    ++ fleetMachineModules
    ++ operatorMachineModules
    ++ lib.optional (name == "macbook") ../modules/darwin/tern-workspace.nix;
  };

  nixosWslMachineModule = name: host: {
    _module.args = {
      inherit host;
      hostId = name;
      homeModules = modulesForHost name host;
    };
    imports = [
      nixos-wsl.nixosModules.default
      sops-nix.nixosModules.sops
      dotfilesHomeNixosModule
      ../modules/nixos/wsl.nix
      ../modules/nixos/ovnfs.nix
    ]
    ++ fleetMachineModules
    ++ operatorMachineModules;
  };

  # A NixOS machine of this fleet owns its whole substrate: disko partitions
  # the disk the machine declares, nixpkgs' hardware.facter supplies the
  # hardware facts its committed report captured, and the machine's own
  # directory under `fleet/` is imported in full so a half-ported machine fails
  # evaluation instead of silently booting without storage, network, or boot authority.
  nixosMachineModule =
    name: host:
    let
      machineDirectory = ../fleet/machines + "/${name}";
    in
    {
      _module.args = {
        inherit host machineDirectory;
        hostId = name;
        homeModules = modulesForHost name host;
      };
      imports = [
        disko.nixosModules.disko
        sops-nix.nixosModules.sops
        dotfilesHomeNixosModule
        (machineDirectory + "/disko.nix")
        (machineDirectory + "/network.nix")
        (machineDirectory + "/boot.nix")
        ../modules/nixos/vps.nix
      ]
      ++ lib.optionals (name == "dev-01") [
        ../modules/nixos/public-web-edge.nix
        ../modules/nixos/cloudflare-dns.nix
        ../modules/nixos/caddy-on-demand-ask.nix
        ../modules/nixos/myparcelle-dev.nix
        ../modules/nixos/myparcelle-dev-gate.nix
        ../modules/nixos/myparcelle-preview.nix
        # Tern's SSH installer replaces its generic Linux binary on each retry.
        { programs.nix-ld.enable = true; }
        ({ pkgs, ... }: { environment.systemPackages = [ pkgs.fleetctl ]; })
        # The myParcelle quota guard holds here (modules/home/agent-tools/contract.nix
        # installs its marker): omp's gh for agents, in the profile and in
        # atyrode's sessions, refuses without the marker instead of falling back
        # to the real gh. Quota tooling, not isolation.
        {
          # After the package overlay that defines omp-configured.
          nixpkgs.overlays = lib.mkAfter [
            (_: prev: { omp-configured = prev.omp-configured.override { ghGuardRequired = true; }; })
          ];
        }
        ../modules/nixos/ovnfs.nix
        ../modules/nixos/tern-workspace-runtime.nix
        ../modules/nixos/tern-workspace-network.nix
        ../modules/nixos/mac-tern-fleet.nix
        ../modules/nixos/myparcelle-ci-runners.nix
        ../modules/nixos/myparcelle-dev-account.nix
        ../modules/nixos/resource-shares.nix
        # Builds yield to interactive work but always progress: `idle` could
        # starve the builds `atyrode apply` runs while holding its lock.
        {
          nix.daemonCPUSchedPolicy = "batch";
          nix.daemonIOSchedClass = "best-effort";
          nix.daemonIOSchedPriority = 7;
          systemd.services.nix-daemon.serviceConfig = {
            CPUWeight = 20;
            IOWeight = 20;
          };
        }
        ../modules/nixos/dev-memory.nix
        ../modules/nixos/dev-host-services.nix
        ../modules/nixos/dev-01-state-backup.nix
        fleet-reporter.nixosModules.default
        ../modules/nixos/fleet-status.nix
        ../modules/nixos/operator-alerts.nix
        ../modules/nixos/github-agent-broker.nix
        ../modules/nixos/github-registrar-broker.nix
        # The CI hosts' runner registrar (atyrode/dotfiles#1198); each host's side is below.
        {
          atyrode.githubRegistrarBroker = {
            appKeyFile = "/run/secrets/vars/github-registrar-app/private-key";
            clientId = "Iv23liGkGCoubQ1MuT2S";
            hosts = lib.genAttrs ciRegistrarHosts (_: { });
          };
        }
        ../modules/nixos/machine-metrics.nix
      ]
      ++ lib.optionals (builtins.elem name ciHosts) [
        ../modules/nixos/myparcelle-ci-host.nix
        ../modules/nixos/operator-alerts.nix
        ../modules/nixos/machine-metrics.nix
      ]
      ++ lib.optional (builtins.elem name ciRegistrarHosts) {
        myparcelle.ciHost.registrar.enable = true;
      }
      ++ lib.optional (name == "ci-03") {
        myparcelle.ciHost = {
          # Phase 1 canary for tyrode-dev/myParcelle#6267 (BP-17b): pilot bounded
          # 4 GiB runner /tmp tmpfs (requires zramSwap; never on DinD) and the
          # localhost-only read-only Docker Hub pull-through mirror. ci-01 and
          # ci-02 stay controls with zramSwap alone until ci-03 measurements
          # validate both.
          runnerTmpfsSize = "4g";
          registryMirror.enable = true;
        };
      }
      ++ fleetMachineModules
      ++ lib.optionals (!(builtins.elem name ciHosts)) operatorMachineModules;
    };

  # Every registered host is a clan machine, one class each; the Darwin
  # subset is named because the checks select their configurations by system.
  darwinHosts = lib.filterAttrs (_name: host: host.activation == "nix-darwin") hosts;
  clanHosts = hosts;

  # The fleet layer. `fleet/hosts.nix` stays the only place a machine is
  # named: the inventory is a projection of it, tagged by activation and
  # platform so a clan service can select machines the way the registry
  # already describes them. `self` is what the clan CLI reads the secrets and
  # vars directories relative to.
  #
  # The overlay (ADR 0008 "Identity and reachability", #582) is clan's
  # wireguard service, one instance named `fleet`: the workshop is the
  # controller. The Mac and WSL peer with it from behind NAT; the CI hosts
  # stay off the overlay. Clan generates keys and ULA addresses and writes the
  # `<name>.fleet` host mappings. WSL uses this network for its private Tern
  # endpoint, not for deployment.
  overlayInstance = "fleet";
  overlayController = "dev-01";
  clan = clan-core.lib.clan {
    inherit self;
    meta.name = "atyrode";
    # The Mac's operator key is a Secure Enclave handle, so every clan
    # command that decrypts with it needs the plugin on its own PATH. Named
    # as a flake reference, not a bare package: clan allowlists the bare
    # names it will put on a PATH and age-plugin-se is not on that list at
    # the pinned revision, while a reference is resolved through its own
    # runtime flake and is not checked. The first `clan vars generate` of the
    # fleet failed on the bare name (#542).
    secrets.age.plugins = [ "nixpkgs#age-plugin-se" ];
    inventory.machines = lib.mapAttrs (_name: host: {
      machineClass = if host.activation == "nix-darwin" then "darwin" else "nixos";
      inherit (host) description;
      tags = [
        host.activation
        host.platform
      ];
    }) clanHosts;
    inventory.instances.${overlayInstance} = {
      module = {
        name = "wireguard";
        input = "clan-core";
      };
      roles.controller.machines.${overlayController}.settings.endpoint = "${
        hosts.${overlayController}.hostname
      }.${(import (../fleet/machines + "/${overlayController}/address.nix")).domain}";
      roles.peer.machines = lib.mapAttrs (_name: _host: { }) (
        lib.filterAttrs (name: _host: name != overlayController && !(builtins.elem name ciHosts)) clanHosts
      );
    };
    machines = lib.mapAttrs (
      name: host:
      let
        machineModule = {
          "nix-darwin" = darwinMachineModule;
          "nixos" = nixosMachineModule;
          "nixos-wsl" = nixosWslMachineModule;
        };
      in
      machineModule.${host.activation} name host
    ) clanHosts;
  };

  canonicalHomeConfigs = lib.mapAttrs mkHomeConfig hosts;
  canonicalDarwinConfigs = clan.config.darwinConfigurations;
  canonicalNixosConfigs = clan.config.nixosConfigurations;

  # Standalone, non-fleet NixOS configurations exported by the flake without
  # joining fleet/hosts.nix, clan inventory, or operator/home modules.
  atyrodeCiWslConfig = lib.nixosSystem {
    modules = [
      nixos-wsl.nixosModules.default
      ../modules/nixos/atyrode-ci-wsl.nix
    ];
  };

  standaloneNixosConfigs =
    let
      configs = {
        atyrode-ci = atyrodeCiWslConfig;
      };
    in
    assert lib.assertMsg (
      lib.intersectAttrs canonicalNixosConfigs configs == { }
    ) "standalone NixOS configurations must stay disjoint from fleet/clan hosts";
    configs;

  # Every host closure a given system can realise, keyed by host id, as the
  # artifact `atyrode apply` activates on that host: the system toplevel,
  # whose Home Manager profile is embedded rather than activated on its own.
  # CI builds this set per system so every declared host closure is verified.
  fleetClosuresFor =
    system:
    let
      onSystem = lib.filterAttrs (name: _config: hosts.${name}.system == system);
    in
    lib.mapAttrs (_name: config: config.system) (onSystem canonicalDarwinConfigs)
    // lib.mapAttrs (_name: config: config.config.system.build.toplevel) (
      onSystem canonicalNixosConfigs
    );

in
{
  inherit
    canonicalDarwinConfigs
    canonicalHomeConfigs
    canonicalNixosConfigs
    clan
    darwinHosts
    darwinModule
    dotfilesHomeNixosModule
    fleetClosuresFor
    mkPortableHomeConfiguration
    standaloneNixosConfigs
    ;
}
