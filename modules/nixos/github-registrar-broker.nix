# The CI hosts' runner registrar on dev-01 (atyrode/dotfiles#1198): ci-01, ci-02
# and ci-03 (fleet/ci-hosts.nix) register their runners through here and hold no
# GitHub credential, only an SSH key.
#
# A second instance of ./github-agent-broker.py, its own service, user and runtime
# directory, so a parser bug in the agents' routes never reaches this key and the
# other way round. It holds the registrar App's private key (the organisation's
# self-hosted runner write, no repository permission) and serves no agent: one
# Unix socket per CI host, /run/github-registrar-broker/registrar-<host>.sock, 0600
# and owned by that host's SSH account, `ci-reg-<host>`. The broker also checks the
# caller's UID, and pins each socket to its host:
#   - a name is `<host>-<slot>[-rf]-<epoch>`; its labels come from the slot and set
#     rendered below from the host's own slot lists (./myparcelle-ci-slots.nix), never
#     from the caller, and it is registered in the organisation's `ci-hosts`
#     group, read back from GitHub before a mint (still myParcelle's alone, no
#     public repository; the answer is kept for a minute);
#   - find, list, delete and drain see only that host's names, and any other
#     runner ID is answered 404, untouched;
#   - at most `requestsPerHour` requests an hour per socket.
#
# Each CI host reaches its account by SSH, with its own generated key, from its own
# two addresses (the key's `restrict,from=` and sshd's `AllowUsers`), for one forced
# command, `ci-registrar-<host>`: the verbs `mint NAME`, `find NAME`, `list`,
# `delete ID` and `drain ID` (as wsl-pc-registrar does for the PC, ./github-agent-broker.nix),
# checked there and again in the broker. Nothing else runs: no shell, no TTY, no forwarding.
#
# Off by default: nothing of it exists on a machine (no service, socket, account or sshd
# rule) until `appKeyFile` is set. When `appKeyFile` is the Clan var path
# (`/run/secrets/vars/github-registrar-app/private-key`) and Clan is imported, this
# module declares the prompted `github-registrar-app` generator (0400 for `gh-registrar`).
# Phase 1 of atyrode/dotfiles#1198 enables dev-01 for ci-03 only (lib/configurations.nix);
# ci-01 and ci-02 move in Phase 2. docs/secrets.md#ci-registrar-github-app holds the setup.
{
  config,
  lib,
  options,
  pkgs,
  ...
}:
let
  cfg = config.atyrode.githubRegistrarBroker;
  enable = cfg.appKeyFile != null;
  generator = "github-registrar-app";
  keyFile = "/run/secrets/vars/${generator}/private-key";
  useVar = enable && cfg.appKeyFile == keyFile;
  reported = config.clan.core.vars.generators.${generator}.files."private-key".path;
  user = "gh-registrar";
  runtime = "/run/github-registrar-broker";
  program = import ./github-agent-broker-program.nix { inherit pkgs; };

  registry = import ../../fleet/hosts.nix;
  addressOf = name: import (../../fleet/machines + "/${name}/address.nix");
  slotsOf =
    name:
    import ./myparcelle-ci-slots.nix {
      inherit lib;
      host = registry.${name};
      hostId = name;
    };
  # The host's generated key, published with the vars (public material), once it exists.
  publishedKey =
    name:
    let
      path = ../../vars/per-machine + "/${name}/myparcelle-ci-registrar/public-key/value";
    in
    if builtins.pathExists path then lib.removeSuffix "\n" (builtins.readFile path) else null;

  hostNames = lib.attrNames cfg.hosts;
  account = name: "ci-reg-${name}";
  socketName = name: "registrar-${name}";
  socketUnit = name: "github-registrar-broker-${name}";
  socketUnits = map (name: "${socketUnit name}.socket") hostNames;

  # The forced command of one host's account: one verb and at most one argument, each
  # checked here before the broker checks them again; the name is pinned to the host.
  command =
    name:
    pkgs.writeShellApplication {
      name = "ci-registrar-${name}";
      runtimeInputs = [
        pkgs.curl
        pkgs.util-linux
      ];
      text = ''
        read -r verb argument extra <<<"''${SSH_ORIGINAL_COMMAND:-}" || :
        name='^${name}-[1-6](-rf)?-[0-9]{10}$'
        id='^[1-9][0-9]{0,15}$'
        refuse() {
          logger -t ci-registrar-${name} -- 'refused: unsupported command'
          echo 'Only mint NAME, find NAME, list, delete ID and drain ID are available on this SSH endpoint.' >&2
          exit 64
        }
        broker() {
          curl -q --silent --show-error --max-time 60 --unix-socket ${runtime}/${socketName name}.sock -H 'Host: github-agent-broker' "$@"
        }
        [[ -z ''${extra:-} ]] || refuse
        case "''${verb:-}" in
          mint)
            [[ ''${argument:-} =~ $name ]] || refuse
            broker --fail -X POST -H 'Content-Type: application/json' --data "{\"name\":\"$argument\"}" http://broker/mint
            ;;
          find)
            [[ ''${argument:-} =~ $name ]] || refuse
            broker --fail "http://broker/runners?name=$argument"
            ;;
          list)
            [[ -z ''${argument:-} ]] || refuse
            broker --fail http://broker/runners
            ;;
          delete)
            [[ ''${argument:-} =~ $id ]] || refuse
            broker -o /dev/null -w '%{http_code}' -X DELETE "http://broker/runners/$argument"
            ;;
          drain)
            [[ ''${argument:-} =~ $id ]] || refuse
            broker -o /dev/null -w '%{http_code}' -X PUT "http://broker/runners/$argument/drain"
            ;;
          *) refuse ;;
        esac
      '';
    };

  configFile = pkgs.writeText "github-registrar-broker.json" (
    builtins.toJSON {
      inherit (cfg) api clientId;
      keyFile = cfg.appKeyFile;
      owners.${lib.toLower cfg.owner} = [ cfg.repository ];
      # The broker's quota floors never refuse a registrar's call, but it keeps the count.
      floor = {
        reserve = 500;
        emergency = 100;
      };
      agentSockets = false;
      upstreams."api.github.com" = cfg.api;
      registrars = map (name: {
        socket = socketName name;
        host = name;
        inherit (cfg)
          owner
          group
          repositoryId
          requestsPerHour
          confinedFor
          ;
        callerUser = account name;
        inherit (cfg.hosts.${name}) slots releaseFirst;
      }) hostNames;
    }
  );

  hostModule =
    { name, ... }:
    let
      shared = slotsOf name;
    in
    {
      options = {
        ipv4 = lib.mkOption {
          type = lib.types.str;
          default = (addressOf name).ipv4;
          description = "The host's IPv4 address: with its IPv6, the only place its key is accepted from.";
        };
        ipv6 = lib.mkOption {
          type = lib.types.str;
          default = (addressOf name).ipv6;
          description = "The host's IPv6 address.";
        };
        publicKey = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = publishedKey name;
          description = "The host's registrar SSH public key (its generated var `myparcelle-ci-registrar`), the only one its account accepts.";
        };
        slots = lib.mkOption {
          type = lib.types.attrsOf (lib.types.listOf lib.types.str);
          default = lib.listToAttrs (
            map (slot: lib.nameValuePair (toString slot) (shared.runnerLabels slot)) shared.slotNumbers
          );
          description = "Slot number to the labels that slot's runner registers with: the host's own lists, never the caller's.";
        };
        releaseFirst = {
          slots = lib.mkOption {
            type = lib.types.listOf lib.types.int;
            default = shared.releaseFirstSlots;
            description = "The slots that may register release-first (`-rf` names).";
          };
          labels = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = shared.releaseFirstLabels;
            description = "The labels a release-first runner registers with.";
          };
        };
      };
    };
in
{
  options.atyrode.githubRegistrarBroker = {
    appKeyFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      # Phase 1 sets it to the registrar App's prompted key var, `github-registrar-app/private-key`, placed for
      # `gh-registrar` alone (0400). Null creates nothing on the machine.
      default = null;
      example = "/run/secrets/vars/github-registrar-app/private-key";
      description = "Path of the registrar App's private key, readable by `gh-registrar` alone. Null, the default, disables the registrar: no service, socket, account or sshd rule.";
    };
    clientId = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "The registrar App's JWT issuer: its Client ID or App ID (public). Required once `appKeyFile` is set.";
    };
    api = lib.mkOption {
      type = lib.types.str;
      default = "https://api.github.com";
      description = "GitHub's API; another only in a check, against a fake.";
    };
    owner = lib.mkOption {
      type = lib.types.str;
      default = "tyrode-dev";
      description = "The organisation whose runner group the CI hosts register into.";
    };
    repository = lib.mkOption {
      type = lib.types.str;
      default = "myParcelle";
      description = "The one repository the registrar's tokens are bound to.";
    };
    repositoryId = lib.mkOption {
      type = lib.types.ints.positive;
      # myParcelle's, as for the PC pool (./github-agent-broker.nix): the one repository the group may be open to.
      default = 1244832303;
      description = "The ID of the only repository the group may be open to.";
    };
    group = lib.mkOption {
      type = lib.types.strMatching "[a-z][a-z0-9-]*";
      default = "ci-hosts";
      description = "The organisation's runner group of the CI hosts' runners, by name, resolved to its ID by the broker.";
    };
    requestsPerHour = lib.mkOption {
      type = lib.types.ints.positive;
      # Three slots each take a registration a job, plus lookups and cleanup, far under this; a looping host
      # exhausts its own cap, not the installation (design decision 9A).
      default = 600;
      description = "At most this many requests an hour on each host's socket.";
    };
    confinedFor = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 60;
      description = "Seconds a read-back of the group showing it confined to myParcelle is kept before the next mint reads it again.";
    };
    hosts = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule hostModule);
      # Every CI host (fleet/ci-hosts.nix), from its own address and slot lists.
      default = lib.genAttrs (import ../../fleet/ci-hosts.nix) (_: { });
      description = "The CI hosts served, each with its own account, socket and slot labels.";
    };
  };

  config = lib.mkMerge [
    (lib.mkIf enable {
      assertions = [
        {
          assertion = cfg.clientId != null;
          message = "githubRegistrarBroker.appKeyFile is set, but not the registrar App's clientId";
        }
        {
          assertion = hostNames != [ ] && lib.all (name: cfg.hosts.${name}.publicKey != null) hostNames;
          message = "the CI registrar needs each host's key: run `clan vars generate <host> --generator myparcelle-ci-registrar` (or set githubRegistrarBroker.hosts.<host>.publicKey)";
        }
      ];

      users.groups = {
        ${user} = { };
      }
      // lib.genAttrs (map account hostNames) (_: { });
      users.users = {
        ${user} = {
          isSystemUser = true;
          group = user;
        };
      }
      // lib.listToAttrs (
        map (
          name:
          lib.nameValuePair (account name) {
            isSystemUser = true;
            group = account name;
            # sshd runs the forced command as `$SHELL -c`; dash reads no rc file for it.
            shell = pkgs.dash;
            openssh.authorizedKeys.keys =
              lib.optional (cfg.hosts.${name}.publicKey != null)
                ''restrict,from="${cfg.hosts.${name}.ipv4},${cfg.hosts.${name}.ipv6}",command="${lib.getExe (command name)}" ${cfg.hosts.${name}.publicKey}'';
          }
        ) hostNames
      );

      # Each account is admitted from its host's two addresses alone, one forced command, no TTY, no forwarding.
      # No sshd penalty exemption: the CI hosts' egress rule protects each registrar.
      services.openssh = {
        settings.AllowUsers = lib.concatMap (name: [
          "${account name}@${cfg.hosts.${name}.ipv4}"
          "${account name}@${cfg.hosts.${name}.ipv6}"
        ]) hostNames;
        extraConfig = lib.concatMapStrings (name: ''
          Match User ${account name}
            ForceCommand ${lib.getExe (command name)}
            DisableForwarding yes
            PermitTTY no
            PermitUserRC no
        '') hostNames;
      };

      systemd = {
        sockets = lib.listToAttrs (
          map (
            name:
            lib.nameValuePair (socketUnit name) {
              description = "The CI registrar's socket for ${name}";
              wantedBy = [ "sockets.target" ];
              # No key, no socket: nothing starts a broker that cannot mint.
              unitConfig.ConditionPathExists = cfg.appKeyFile;
              socketConfig = {
                ListenStream = "${runtime}/${socketName name}.sock";
                FileDescriptorName = socketName name;
                Service = "github-registrar-broker.service";
                # The host's account alone; the broker also checks the caller's UID itself.
                SocketUser = account name;
                SocketMode = "0600";
                DirectoryMode = "0755";
                RemoveOnStop = true;
              };
            }
          ) hostNames
        );

        services.github-registrar-broker = {
          description = "The CI hosts' runner registrar";
          requires = socketUnits;
          after = socketUnits;
          serviceConfig = {
            User = user;
            Group = user;
            Sockets = socketUnits;
            ExecStart = "${program}/libexec/atyrode/github-agent-broker ${configFile}";
            Restart = "on-failure";
            RestartSec = "5s";
            NoNewPrivileges = true;
            PrivateTmp = true;
            PrivateDevices = true;
            ProtectSystem = "strict";
            ProtectHome = true;
            ProtectKernelTunables = true;
            ProtectKernelModules = true;
            ProtectControlGroups = true;
            RestrictAddressFamilies = [
              "AF_UNIX"
              "AF_INET"
              "AF_INET6"
            ];
            RestrictNamespaces = true;
            LockPersonality = true;
            MemoryDenyWriteExecute = true;
            SystemCallArchitectures = "native";
            CapabilityBoundingSet = "";
          };
        };
      };
    })
    # Standalone VM checks import this module without clan-core and pass a fixture key file.
    (lib.optionalAttrs (options ? clan) (
      lib.mkIf useVar {
        assertions = [
          {
            assertion = reported == "/no-such-path" || reported == keyFile;
            message = "github-registrar-broker expects ${keyFile}, but sops-nix places it at ${reported}";
          }
        ];

        # Per machine, prompted, never minted here: GitHub generates the key. The
        # operator feeds the downloaded PEM on stdin (`clan vars set`), so it never
        # crosses a screen, an argument or shell history.
        clan.core.vars.generators.${generator} = {
          prompts."private-key" = {
            description = "the CI registrar GitHub App (myparcelle-ci-registrar) private key (App settings > Private keys > Generate a private key; the downloaded .pem)";
            type = "multiline-hidden";
          };

          files."private-key" = {
            secret = true;
            owner = user;
            group = user;
            mode = "0400";
          };

          runtimeInputs = [ pkgs.openssl ];

          # A bad paste fails on the operator's terminal, never at activation, and
          # the diagnostic does not quote it.
          script = ''
            openssl pkey -in "$prompts/private-key" -noout 2>/dev/null ||
              { echo "${generator}: private-key is not a PEM private key" >&2; exit 1; }
            cp "$prompts/private-key" "$out/private-key"
          '';
        };
      }
    ))
  ];
}
