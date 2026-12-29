# Per-system check registry and fixture assembly. Platform gating:
# x86_64-linux carries the whole-tree lints and the Windows/WSL contract,
# Linux carries the portable profile contract, Darwin carries the evaluation
# and signature checks.
{
  lib,
  system,
  pkgs,
  targets,
  packages,
  configurations,
  treefmtCheck,
}:

let
  inherit (targets)
    hosts
    hostsTsv
    publicTargets
    selectHomeManagerProfiles
    targetRegistryJson
    ;
  inherit (packages) windowsPackageInventory;
  inherit (configurations)
    canonicalDarwinConfigs
    canonicalHomeConfigs
    canonicalNixosConfigs
    clan
    darwinHosts
    mkPortableHomeConfiguration
    standaloneNixosConfigs
    ;

  isLinux = lib.hasSuffix "-linux" system;
  hostBudgets = (lib.importJSON ../fleet/host-budgets.json).budgets;
  # The committed sops tree registers this development machine and the
  # recovery recipient alone, so the registered state of the operator probe
  # on any fixture host is unreachable through it. The check CLI reads this
  # tree instead: every fixture device registered with the recipient its
  # stubbed generator mints, in exactly the shape `clan secrets users add`
  # and `clan secrets groups add-user` write -- a key.json per user and a
  # relative symlink per group member.
  fixtureDeviceRecipient = "age1fixturedevice00000000000000000000000000000000000000000000000";
  fixtureEnclaveRecipient = "age1se1fixtureoperator00000000000000000000000000000000000000000000";
  fixtureSopsDirectory =
    pkgs.runCommand "fixture-sops"
      {
        users = builtins.toJSON {
          alex-fixture-nixos = fixtureDeviceRecipient;
          alex-wsl = fixtureDeviceRecipient;
          alex-macbook = fixtureEnclaveRecipient;
          alex-recovery = "age1pjcf90jv97whw39dxtynv99rwgdj4u7nuy7m3a4fvhgfrsrgvsespknzgm";
        };
        nativeBuildInputs = [ pkgs.jq ];
      }
      ''
        mkdir -p "$out/groups/admins/users"
        jq -r 'to_entries[] | "\(.key) \(.value)"' <<<"$users" | while read -r user recipient; do
          mkdir -p "$out/users/$user"
          jq -n --arg recipient "$recipient" '[{publickey: $recipient, type: "age"}]' \
            > "$out/users/$user/key.json"
          ln -s "../../../users/$user" "$out/groups/admins/users/$user"
        done
      '';
  systemDoctorAtyrode = pkgs.atyrode.override {
    enableTestHooks = true;
    sopsDirectory = fixtureSopsDirectory;
    hostRegistry = publicTargets // {
      fixture-nixos = {
        id = "fixture-nixos";
        activation = "nixos";
        capabilities = [
          "base"
          "development"
          "containers"
        ];
        dotfilesDirectory = "/home/fixture/nix-dotfiles";
        homeDirectory = "/home/fixture";
        hostname = null;
        nixTrustedUsers = [
          "root"
          "fixture"
        ];
        platform = "linux";
        system = "x86_64-linux";
        username = "fixture";
      };
      fixture-security = {
        id = "fixture-security";
        activation = "home-manager";
        capabilities = [
          "base"
          "security"
        ];
        dotfilesDirectory = "/home/fixture/nix-dotfiles";
        homeDirectory = "/home/fixture";
        hostname = null;
        platform = "linux";
        system = "x86_64-linux";
        username = "fixture";
      };
      # No registered Linux host carries the desktop stack any more, and the
      # system diagnostics for a Linux desktop (device rules, container
      # engine, antivirus) are a contract of the CLI, not of a machine.
      fixture-desktop = {
        id = "fixture-desktop";
        activation = "home-manager";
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
        description = "Portable x86_64 Linux desktop fixture";
        identityMode = "runtime";
        platform = "linux";
        system = "x86_64-linux";
      };
    };
  };
  systemHomeConfigs = lib.filterAttrs (
    name: _config: hosts.${name}.system == system
  ) canonicalHomeConfigs;
  systemDarwinConfigs = lib.filterAttrs (
    name: _config: darwinHosts.${name}.system == system
  ) canonicalDarwinConfigs;
  systemNixosConfigs = lib.filterAttrs (
    name: _config: hosts.${name}.system == system
  ) canonicalNixosConfigs;
  homeEvaluationPaths = lib.mapAttrsToList (
    _name: config: config.activationPackage.drvPath
  ) systemHomeConfigs;
  darwinEvaluationPaths = lib.mapAttrsToList (
    _name: config: config.system.drvPath
  ) systemDarwinConfigs;
  homeEvaluation = builtins.deepSeq homeEvaluationPaths (
    pkgs.runCommand "check-home-evaluation-${system}" { } ''
      mkdir "$out"
    ''
  );
  darwinEvaluation = builtins.deepSeq darwinEvaluationPaths (
    pkgs.runCommand "check-darwin-evaluation-${system}" { } ''
      mkdir "$out"
    ''
  );
  registryFile = pkgs.writeText "atyrode-target-registry.json" targetRegistryJson;
  # The clan machines are exactly the registry's hosts, one class each: a
  # host clan builds that the registry does not name, or the reverse, is a
  # second place a machine is named.
  expectedClanMachines = lib.mapAttrs (
    _name: host: if host.activation == "nix-darwin" then "darwin" else "nixos"
  ) hosts;
  actualClanMachines = lib.mapAttrs (
    _name: machine: machine.machineClass
  ) clan.config.inventory.machines;
  clanMachineConfigs = lib.mapAttrs (_name: config: config.config) (
    canonicalDarwinConfigs // canonicalNixosConfigs
  );
  # Every clan machine decrypts with the key `atyrode apply` places
  # (pkgs/atyrode/lib/apply.sh names the same path), every value is encrypted
  # to the admins group, and the declared generators are exactly the fleet's:
  # a new one is a reviewed change, not a side effect. Each CI host holds only
  # its runner registration token, its own osquery enrollment secret, the
  # operator-alerts signing key and its own
  # machine-metrics signing key (it can sign that host's samples only).
  fleetGenerators = [
    "babel-custody"
    "fleet-osquery"
    "git-identity"
    "omp-auth-broker"
    "omp-session-archive"
    "wireguard-keys-fleet"
    "wireguard-network-fleet"
  ];
  expectedGenerators =
    name:
    if builtins.elem name (import ../fleet/ci-hosts.nix) then
      # Holds only osquery enrollment, CI credentials and its metrics key, no Git or overlay keys.
      # ci-03 is the Phase 1 canary for atyrode/dotfiles#1198 (registrar SSH key instead of GitHub token).
      [
        "fleet-osquery-${name}"
        "machine-metrics"
        (if name == "ci-03" then "myparcelle-ci-registrar" else "myparcelle-ci-github-token")
        "operator-alerts"
      ]
    else
      lib.sort builtins.lessThan (
        fleetGenerators
        ++ lib.optionals (name == "wsl") [
          # Generated: the PC registrar's SSH identity for dev-01 (the PC holds no GitHub credential).
          "myparcelle-ci-pc-registrar"
          # Operator-supplied (a prompt, never generated): the read-only registry
          # credential for the private warm image; only the wsl machine reads it.
          "myparcelle-ci-ghcr-read"
        ]
        ++ lib.optionals (name == "dev-01") [
          "cloudflare-dns"
          "dev-01-state-backup"
          "dev-01-state-backup-password"
          "github-agent-app"
          "github-registrar-app"
          "operator-alerts"
          "tern-workspace-dns"
        ]
        ++ lib.optional (builtins.elem name [
          "dev-01"
          "wsl"
        ]) "machine-metrics"
        ++ lib.optional (builtins.elem name [
          "dev-01"
          "macbook"
        ]) "tern-workspace-wireguard"
      );
  # The CI hosts with their registrar on, as the slot checks below run them again: ci-03 sets it (Phase 1 canary),
  # and the slots' shape (names, networks, leases, labels, capacity) must not depend on it.
  registrarOnCiHosts = lib.genAttrs (import ../fleet/ci-hosts.nix) (
    name:
    canonicalNixosConfigs.${name}.extendModules {
      modules = [ { myparcelle.ciHost.registrar.enable = true; } ];
    }
  );
  clanMachineSecretsAgree = lib.all (
    name:
    let
      config = clanMachineConfigs.${name};
    in
    config.sops.age.keyFile == "/var/lib/sops-nix/key.txt"
    && config.clan.core.sops.defaultGroups == [ "admins" ]
    && lib.attrNames config.clan.core.vars.generators == expectedGenerators name
  ) (lib.attrNames clanMachineConfigs);
  registryCheck =
    assert lib.assertMsg (
      actualClanMachines == expectedClanMachines
    ) "clan's inventory must name exactly the nix-darwin and NixOS hosts of fleet/hosts.nix, by class";
    assert lib.assertMsg clanMachineSecretsAgree
      "clan machine identities, secret audiences and generator names must agree with the reviewed host registry";
    pkgs.runCommand "check-host-registry-${system}"
      {
        nativeBuildInputs = [ pkgs.jq ];
      }
      ''
        jq -e '
          length >= 5
          and all(.[];
            (.id | type == "string")
            and (.identityMode | IN("fixed", "runtime"))
            and (.activation | IN("home-manager", "nix-darwin", "nixos", "nixos-wsl"))
            and (.system | type == "string")
            and (.description | type == "string" and length > 0)
            and (.capabilities | length > 0)
            and (
              if .identityMode == "runtime" then
                .activation == "home-manager"
                and .platform == "linux"
                and (has("username") | not)
                and (has("homeDirectory") | not)
              else
                (.username | type == "string")
                and (.homeDirectory | startswith("/"))
              end
            ))
        ' ${registryFile} >/dev/null
        if ! diff ${pkgs.writeText "hosts-expected.tsv" hostsTsv} ${../fleet/hosts.tsv}; then
          echo 'fleet/hosts.tsv is out of date with fleet/hosts.nix and fleet/bootstrap-profiles.nix' >&2
          exit 1
        fi
        # The recovery recipient is registered and in the group from day one,
        # so the tree has a break-glass reader before the first value exists;
        # every device and machine registers through its ceremony.
        jq -e 'any(.[]; .publickey | startswith("age1"))' ${../sops/users/alex-recovery/key.json} >/dev/null ||
          { echo 'sops/users/alex-recovery/key.json must register the recovery recipient' >&2; exit 1; }
        test -e ${../sops}/groups/admins/users/alex-recovery/key.json ||
          { echo 'sops/groups/admins must hold the recovery recipient' >&2; exit 1; }
        mkdir "$out"
      '';
  ciInventory = builtins.fromJSON (builtins.readFile ../ci/ci.json);

  # The registry imports the shared CI constants (also read by
  # ci/docs-drift-guard.sh and mirrored by the static matrix in
  # .github/workflows/nix.yml) so a drifting ci/ci.json fails
  # evaluation instead of silently desynchronizing.
  checksForSystem = {
    agy = import ./omp/agy.nix {
      inherit lib pkgs;
      homeConfigs =
        lib.filterAttrs (
          name: _config: builtins.elem "agent-tools" hosts.${name}.capabilities
        ) systemHomeConfigs
        // lib.optionalAttrs isLinux {
          portable = mkPortableHomeConfiguration {
            profileName = "development-${system}";
            username = "agy-check";
            homeDirectory = "/home/agy-check";
          };
        };
      nixosHomeConfigs =
        lib.mapAttrs
          (name: machine: {
            config = machine.config.home-manager.users.${hosts.${name}.username};
          })
          (
            lib.filterAttrs (name: _: builtins.elem "agent-tools" hosts.${name}.capabilities) systemNixosConfigs
          );
    };
    bun-fd-ownership = import ./atyrode/bun.nix { inherit pkgs; };
    claude = import ./omp/claude.nix {
      inherit lib pkgs;
      homeConfigs =
        lib.filterAttrs (
          name: _config: builtins.elem "agent-tools" hosts.${name}.capabilities
        ) systemHomeConfigs
        // lib.optionalAttrs isLinux {
          portable = mkPortableHomeConfiguration {
            profileName = "development-${system}";
            username = "claude-check";
            homeDirectory = "/home/claude-check";
          };
        };
      nixosHomeConfigs =
        lib.mapAttrs
          (name: machine: {
            config = machine.config.home-manager.users.${hosts.${name}.username};
          })
          (
            lib.filterAttrs (name: _: builtins.elem "agent-tools" hosts.${name}.capabilities) systemNixosConfigs
          );
    };
    omp-auth-broker = import ./omp/omp-auth-broker.nix { inherit lib pkgs; };
    omp-stack = import ./omp/omp-stack.nix { inherit lib pkgs; };
    omp-context = import ./omp/omp-context.nix {
      inherit lib pkgs;
      homeConfigs =
        lib.filterAttrs (
          name: _config: builtins.elem "agent-tools" hosts.${name}.capabilities
        ) systemHomeConfigs
        // lib.optionalAttrs isLinux {
          portable = mkPortableHomeConfiguration {
            profileName = "development-${system}";
            username = "agent-context";
            homeDirectory = "/home/agent-context";
          };
        };
    };
    omp-restore = import ./omp/omp-restore.nix { inherit lib pkgs; };
    omp-wrapper = import ./omp/omp-wrapper.nix { inherit lib pkgs; };
    omp-agent-gh = import ./omp/omp-agent-gh.nix { inherit lib pkgs; };
    omp-agent-git = import ./omp/omp-agent-git.nix { inherit lib pkgs; };
    omp-interactive = import ./omp/omp-interactive.nix { inherit lib pkgs; };
    omp-agent-references = import ./omp/omp-agent-references.nix { inherit pkgs; };
    omp-secret-guard = import ./omp/secret-guard.nix { inherit pkgs; };
    omp-autopilot = import ./omp/autopilot.nix { inherit lib pkgs; };
    omp-models-seed = import ./omp/omp-models-seed.nix { inherit pkgs; };
    omp-seed-readback = import ./omp/omp-seed-readback.nix { inherit pkgs; };
    omp-native-routing = import ./omp/omp-native-routing.nix { inherit pkgs; };
    omp-git-hooks = import ./omp/omp-git-hooks.nix { inherit pkgs; };
    ovnfs =
      let
        nixosConfigs = lib.filterAttrs (
          name: _:
          builtins.elem name [
            "dev-01"
            "wsl"
          ]
        ) systemNixosConfigs;
        macbookConfig = builtins.intersectAttrs { macbook = null; } systemDarwinConfigs;
      in
      import ./omp/ovnfs.nix {
        inherit lib pkgs nixosConfigs;
        homeConfigs = lib.mapAttrs (
          name: machine: machine.config.home-manager.users.${hosts.${name}.username}
        ) (nixosConfigs // macbookConfig);
      };
    agent-tools-terminal-viewing = import ./atyrode/agent-terminal-viewing.nix { inherit pkgs; };
    omp-session-archive = import ./atyrode/omp-session-archive.nix {
      inherit lib pkgs;
      atyrode = systemDoctorAtyrode;
      clanMachine = canonicalNixosConfigs.dev-01.config;
      darwinMachine = canonicalDarwinConfigs.macbook.config;
    };
    dev-01-state-backup = import ./atyrode/dev-01-state-backup.nix {
      inherit lib pkgs;
      clanMachine = canonicalNixosConfigs.dev-01.config;
    };
  }
  // {
    atyrode-disruption = import ./atyrode/atyrode-disruption.nix {
      inherit pkgs;
      inherit (pkgs) atyrode;
    };
    atyrode-apply = import ./atyrode/atyrode-apply.nix {
      inherit pkgs;
      atyrode = systemDoctorAtyrode;
      productionAtyrode = pkgs.atyrode;
      # No aarch64-linux host is registered; dev-01 stands in there, and the
      # refusal then also covers the system mismatch.
      productionHost = if system == "aarch64-darwin" then "macbook" else "dev-01";
    };
    atyrode-generations = import ./atyrode/atyrode-generations.nix {
      inherit pkgs;
      atyrode = systemDoctorAtyrode;
    };
    atyrode-ovnfs-checkout = import ./atyrode/atyrode-ovnfs-checkout.nix {
      inherit pkgs;
      inherit (pkgs) atyrode;
    };
    atyrode-ovnfs = import ./atyrode/atyrode-ovnfs.nix {
      inherit pkgs;
      inherit (pkgs) atyrode;
    };
    atyrode-store-notice = import ./atyrode/atyrode-store-notice.nix {
      inherit pkgs;
      atyrode = systemDoctorAtyrode;
    };
    atyrode-runtime = import ./atyrode/atyrode-runtime.nix {
      inherit pkgs;
      atyrode = systemDoctorAtyrode;
    };
    atyrode-credentials = import ./atyrode/atyrode-credentials.nix {
      inherit pkgs;
      atyrode = systemDoctorAtyrode;
    };
    bootstrap-core = import ./atyrode/bootstrap/core.nix { inherit pkgs; };
    bootstrap-darwin-codes-recover = import ./atyrode/bootstrap/darwin-codes-recover.nix {
      inherit pkgs;
    };
    bootstrap-darwin-etc = import ./atyrode/bootstrap/darwin-etc.nix { inherit pkgs; };
    bootstrap-darwin-trust = import ./atyrode/bootstrap/darwin-trust.nix { inherit pkgs; };
    bootstrap-darwin-volumes = import ./atyrode/bootstrap/darwin-volumes.nix { inherit pkgs; };
    bootstrap-lint = import ./atyrode/bootstrap/lint.nix { inherit pkgs; };
    bootstrap-terminal = import ./atyrode/bootstrap/terminal.nix { inherit pkgs; };
    codex-seed = import ./omp/codex-seed.nix { inherit pkgs; };
    desktop-fonts = import ./fleet/desktop-fonts.nix {
      inherit lib pkgs;
      hostConfigs = canonicalHomeConfigs;
    };
    git-identity = import ./fleet/git-identity.nix {
      inherit lib pkgs system;
      clanConfigs = lib.mapAttrs (_name: machine: machine.config) (
        canonicalDarwinConfigs // canonicalNixosConfigs
      );
    };
    get-entrypoint = import ./atyrode/get-sh.nix { inherit pkgs; };
    declared-settings = import ./fleet/declared-settings.nix {
      inherit
        hosts
        lib
        pkgs
        system
        ;
      hostConfigs = canonicalDarwinConfigs // canonicalNixosConfigs;
    };
    home-evaluation = homeEvaluation;
    host-registry = registryCheck;
    shell-surface = import ./fleet/shell-surface.nix {
      inherit lib pkgs;
      hostConfigs = canonicalHomeConfigs;
    };
    system-boundary = import ./fleet/system-boundary.nix {
      inherit lib pkgs system;
      homeConfigs = systemHomeConfigs;
      darwinConfigs = systemDarwinConfigs;
      nixosConfigs = systemNixosConfigs;
    };
  }
  // lib.optionalAttrs (systemNixosConfigs != { } || systemDarwinConfigs != { }) {
    fleet-osquery = import ./fleet/osquery.nix {
      inherit lib pkgs;
      nixosConfigs = systemNixosConfigs;
      darwinConfigs = systemDarwinConfigs;
    };
  }
  // lib.optionalAttrs (system == "x86_64-linux") {
    myparcelle-preview = import ./fleet/myparcelle-preview.nix {
      inherit pkgs;
    };
    myparcelle-dev-gate = import ./fleet/myparcelle-dev-gate.nix {
      inherit pkgs;
    };
    tern-workspace-ingress = import ./fleet/tern-workspace-ingress.nix {
      inherit pkgs;
    };
    tern-workspace-tool-path = import ./fleet/tern-workspace-tool-path.nix {
      inherit pkgs;
      hostConfig = canonicalNixosConfigs.dev-01;
    };
    wsl-tern-network = import ./fleet/wsl-tern-network.nix {
      inherit pkgs;
    };
    wsl-fleet-watchdog = import ./fleet/wsl-fleet-watchdog.nix {
      inherit pkgs;
    };
    ci-job-weight =
      pkgs.runCommand "check-ci-job-weight"
        {
          nativeBuildInputs = [
            pkgs.gawk
            pkgs.jq
          ];
        }
        ''
          bash ${./fleet/ci-job-weight-test.sh} ${../modules/nixos/myparcelle-ci-job-weight.sh}
          touch "$out"
        '';
    wsl-ci-autoscale =
      pkgs.runCommand "check-wsl-ci-autoscale"
        {
          nativeBuildInputs = [
            (pkgs.python3.withPackages (p: [
              p.pyyaml
              p.cryptography
            ]))
          ];
        }
        ''
          python3 ${./fleet/wsl-autoscale-test.py} ${../modules/nixos/myparcelle-ci-wsl-autoscale.py}
          touch "$out"
        '';
    wsl-ci-toggle-ssh = import ./fleet/wsl-ci-toggle-ssh.nix {
      inherit pkgs;
      wslConfig = canonicalNixosConfigs.wsl.config;
    };
    wsl-ci-wg-outer = import ./fleet/wsl-ci-wg-outer.nix {
      inherit pkgs;
      wslConfig = canonicalNixosConfigs.wsl.config;
    };
    wsl-ci-attest = import ./fleet/wsl-ci-attest.nix {
      inherit pkgs;
      wslConfig = canonicalNixosConfigs.wsl.config;
      # The documented rollback: the same system, declared NAT.
      wslNatConfig =
        (canonicalNixosConfigs.wsl.extendModules {
          modules = [ { services.myparcelle-ci-wsl.networkingMode = "nat"; } ];
        }).config;
    };
    atyrode-ci-wsl-bootstrap = import ./fleet/atyrode-ci-wsl-bootstrap.nix {
      inherit
        canonicalNixosConfigs
        clan
        hosts
        lib
        pkgs
        ;
      ciWslConfig = standaloneNixosConfigs.atyrode-ci;
    };
    mac-tern-fleet = import ./fleet/mac-tern-fleet.nix {
      inherit pkgs;
    };
    machine-metrics = import ./fleet/machine-metrics.nix {
      inherit lib pkgs;
      nixosConfigs = canonicalNixosConfigs;
    };
    operator-alerts = import ./fleet/operator-alerts.nix {
      inherit lib pkgs;
      nixosConfigs = canonicalNixosConfigs;
    };
    myparcelle-watcher-unit = import ./fleet/myparcelle-watcher-unit.nix {
      inherit lib pkgs;
      nixosConfigs = canonicalNixosConfigs;
    };
    ci-host-slot-networks = import ./fleet/ci-host-slot-networks.nix {
      inherit lib pkgs;
      nixosConfigs = canonicalNixosConfigs;
    };
    ci-host-slot-lease = import ./fleet/ci-host-slot-lease.nix {
      inherit lib pkgs;
      nixosConfigs = canonicalNixosConfigs;
    };
    ci-host-slot-capacity = import ./fleet/ci-host-slot-capacity.nix {
      inherit lib pkgs;
      nixosConfigs = canonicalNixosConfigs;
    };
    ci-host-runtime = import ./fleet/ci-host-runtime.nix {
      inherit lib pkgs;
      nixosConfigs = canonicalNixosConfigs;
    };
    ci-host-registry-mirror-vm = import ./fleet/ci-host-registry-mirror-vm.nix {
      inherit lib pkgs;
    };
    ci-host-slot-networks-registrar = import ./fleet/ci-host-slot-networks.nix {
      inherit lib pkgs;
      nixosConfigs = registrarOnCiHosts;
    };
    ci-host-slot-lease-registrar = import ./fleet/ci-host-slot-lease.nix {
      inherit lib pkgs;
      nixosConfigs = registrarOnCiHosts;
    };
    ci-host-slot-capacity-registrar = import ./fleet/ci-host-slot-capacity.nix {
      inherit lib pkgs;
      nixosConfigs = registrarOnCiHosts;
    };
    ci-slot-lease-gate = import ./fleet/ci-slot-lease-gate.nix {
      inherit lib pkgs;
      slot = canonicalNixosConfigs.ci-01.config.systemd.services.myparcelle-ci-runner-1;
    };
    ci-host-drain = import ./fleet/ci-host-drain.nix {
      inherit lib pkgs;
      nixosConfigs = canonicalNixosConfigs;
    };
    ci-host-drain-systemd = import ./fleet/ci-host-drain-systemd.nix {
      inherit pkgs;
      nixosConfigs = canonicalNixosConfigs;
    };
    ci-host-registrar-vm = import ./fleet/ci-host-registrar-vm.nix {
      inherit lib pkgs;
      nixosConfigs = canonicalNixosConfigs;
    };
    github-agent-broker = import ./fleet/github-agent-broker.nix {
      inherit lib pkgs;
      nixosConfigs = canonicalNixosConfigs;
    };
    github-registrar-broker = import ./fleet/github-registrar-broker.nix {
      inherit lib pkgs;
      nixosConfigs = canonicalNixosConfigs;
    };
    github-registrar-broker-vm = import ./fleet/github-registrar-broker-vm.nix {
      inherit lib pkgs;
    };
    github-reviewer-review = import ./fleet/github-reviewer-review.nix {
      inherit lib pkgs;
      nixosConfigs = canonicalNixosConfigs;
    };
    fleet-status = import ./fleet/fleet-status.nix {
      inherit lib pkgs;
      nixosConfigs = canonicalNixosConfigs;
    };
    # Two unrelated reasons land checks on this one leg.
    #
    # Platform-independent lints: their output is a pure function of the
    # source tree, so emitting them on every system just re-runs the same
    # work three times in CI. Keep them on one leg only (#169).
    # docs-links, production-facts, and secret-shapes scan the whole tree
    # (docs included); they are the intentional exceptions the docs-only
    # fast path builds directly and ci/docs-drift-guard.sh excludes.
    docs-links = import ./lints/docs-links.nix { inherit lib pkgs; };
    agent-policy = import ./lints/agent-policy.nix { inherit lib pkgs; };
    docs-drift-guard = import ./lints/docs-drift-guard.nix { inherit pkgs; };
    classify-ci-paths = import ./lints/classify-ci-paths.nix { inherit pkgs; };
    development-image-publish = import ./lints/development-image-publish.nix { inherit pkgs; };
    macos-bash = import ./lints/macos-bash.nix { inherit pkgs; };
    update-check = import ./lints/update-check.nix { inherit pkgs; };
    ask-images-check = import ./lints/ask-images-check.nix { inherit pkgs; };
    production-facts = import ./lints/production-facts.nix { inherit pkgs; };
    secret-shapes = import ./lints/secret-shapes.nix { inherit lib pkgs; };
    git-hooks = import ./lints/git-hooks.nix { inherit lib pkgs; };
    darwin-activation = import ./fleet/darwin-activation.nix {
      inherit lib pkgs;
      darwinConfigs = canonicalDarwinConfigs;
    };
    treefmt = treefmtCheck;

    # windows is neither a lint nor source-pure: it stubs wsl.exe and
    # winget.exe and drives pwsh, which makes it the heaviest check in the
    # registry. It sits on this leg because its subject host,
    # wsl, only exists on x86_64-linux.
    windows = import ./fleet/windows.nix {
      inherit lib pkgs;
      nixosConfig = canonicalNixosConfigs.wsl;
      windowsPackages = windowsPackageInventory;
    };
  }
  // lib.optionalAttrs isLinux {
    # The daily run is a Linux user unit; its removals go through the built CLI.
    atyrode-ovnfs-daily-clean = import ./atyrode/ovnfs-daily-clean.nix {
      inherit pkgs;
      inherit (pkgs) atyrode;
    };
    # The resource guard evaluates the Linux module branch (earlyoom is a
    # Linux-only package), so it exists on Linux systems only.
    resource-guard = import ./atyrode/agent-resource-guard.nix {
      inherit lib pkgs;
      nixosConfigs = canonicalNixosConfigs;
    };
    portable-profile-contract = import ./fleet/portable-profile-contract.nix {
      inherit
        lib
        mkPortableHomeConfiguration
        pkgs
        selectHomeManagerProfiles
        ;
      profileName = "development-${system}";
      # No aarch64-linux host is registered, so the Linux fixed host stands
      # in for both Linux legs; the assertions only read its evaluated config.
      fixedHomeConfig = canonicalHomeConfigs.dev-01;
    };
    host-closure = import ./fleet/host-closure.nix {
      inherit lib pkgs system;
      budgets = hostBudgets;
      hostConfigs = systemHomeConfigs;
      # Check CI hosts against their full NixOS system closure (not standalone
      # Home Manager) because myparcelle-ci-host.nix strips agent runtime and
      # clever-tools at the NixOS overlay layer.
      ciHostToplevels = lib.optionalAttrs (systemNixosConfigs ? ci-01) {
        ci-01 = systemNixosConfigs.ci-01.config.system.build.toplevel;
      };
    };
  }
  // lib.optionalAttrs (lib.hasSuffix "-darwin" system) (
    {
      darwin-evaluation = darwinEvaluation;
    }
    // import ./fleet/app-signatures.nix {
      inherit pkgs;
      apps = [
        {
          name = "obsidian-signature";
          app = "Obsidian";
          bundleId = "md.obsidian";
          teamId = "6JSW4SJWN9";
          package = pkgs.obsidian;
        }
        {
          name = "spotify-signature";
          app = "Spotify";
          bundleId = "com.spotify.client";
          teamId = "2FNC3A47ZF";
          package = pkgs.spotify;
        }
        {
          name = "vlc-signature";
          app = "VLC";
          bundleId = "org.videolan.vlc";
          teamId = "75GAHG3SZQ";
          package = pkgs.vlc-bin;
        }
      ];
    }
  );
in
assert lib.assertMsg (builtins.elem system ciInventory.systems)
  "ci/ci.json systems must cover ${system}";
assert lib.assertMsg (
  system != "x86_64-linux"
  || lib.all (name: builtins.hasAttr name checksForSystem) ciInventory.docsOnlyChecks
) "ci/ci.json docsOnlyChecks must name existing x86_64-linux checks";
checksForSystem
