# GitHub tokens for omp's agents on dev-01, from the agents' own GitHub App
# (`tyrode-dev-agents`) instead of the operator's login.
#
# An installation token has its own hourly quota, separate from the operator's
# 5,000 (which the WSL autoscaler, reviews and the operator keep), lasts an
# hour and reaches only the repositories the installation was given. The App's
# private key is a prompted clan var placed for the `gh-broker` user alone
# (0400); that user runs ./github-agent-broker.py, a proxy: agents' gh sends
# its requests to the broker's socket (`http_unix_socket`) with a placeholder
# token, and the broker sends the allowed ones on to GitHub with an
# installation token it mints with the App's JWT and keeps for its hour. No
# agent ever holds a token. It allows only the agents' routes, on the
# repositories listed here, and keeps the installation's quota floors. systemd
# owns the sockets, one per account the App is installed on, at
# /run/github-agent-broker/<account>.sock, owned by the operator and mode 0600:
# his agents reach them, other accounts on the machine do not.
#
# myParcelle's quota guard launcher asks ./github-agent-credential.bash, at
# /etc/github-agent-broker/credential, which credential an agent's call uses:
# for an enrolled account the gh configuration naming its socket
# (/etc/github-agent-broker/gh/<account>) and the placeholder (refused if the
# broker does not answer), the operator's login otherwise. docs/secrets.md#agents-github-app
# holds the operator's one-time setup.
{
  config,
  host,
  lib,
  pkgs,
  ...
}:
let
  generator = "github-agent-app";
  keyFile = "/run/secrets/vars/${generator}/private-key";
  reported = config.clan.core.vars.generators.${generator}.files."private-key".path;
  user = "gh-broker";
  runtime = "/run/github-agent-broker";
  inherit (config.atyrode.githubAgentBroker) clientId;
  cfg = config.atyrode.githubAgentBroker;
  # GitHub account names are case-insensitive; sockets, lists and the broker use lower case.
  repositories = lib.mapAttrs' (
    owner: names: lib.nameValuePair (lib.toLower owner) (map lib.toLower names)
  ) cfg.repositories;
  owners = lib.attrNames repositories;
  credential = import ./github-agent-credential.nix { inherit pkgs; };
  socketUnits =
    map (owner: "github-agent-broker-${owner}.socket") owners ++ lib.optional pool.enable poolSocket;

  # The PC registrar (the runner wall, myParcelle's pc-pool.yml): the WSL PC holds no GitHub credential. Its registrar
  # UID reaches `registrar`'s account here by SSH over fleet WireGuard, with its own key, for one forced command, which
  # asks the broker's `pc-pool` socket (that account's alone) to register, list, delete or drain the PC's runners in
  # their organisation group; the broker reads the group back from GitHub before every registration.
  pool = cfg.pcPool // {
    enable = clientId != null && cfg.pcPool.runnerGroupId != null;
  };
  poolSocket = "github-agent-broker-pc-pool.socket";
  registrar = "wsl-pc-registrar";
  wslAddress = (import ../../fleet/wsl-tern-host.nix).address;
  registrarCommand = pkgs.writeShellApplication {
    name = "wsl-pc-registrar";
    runtimeInputs = [
      pkgs.curl
      pkgs.util-linux
    ];
    text = ''
      # One verb and at most one argument, each checked here before the broker checks them again.
      read -r verb argument extra <<<"''${SSH_ORIGINAL_COMMAND:-}" || :
      name='^wsl-merge-[1-4]-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
      id='^[1-9][0-9]{0,15}$'
      refuse() {
        logger -t wsl-pc-registrar -- 'refused: unsupported command'
        echo 'Only mint NAME, find NAME, list, delete ID and drain ID are available on this SSH endpoint.' >&2
        exit 64
      }
      broker() {
        curl -q --silent --show-error --max-time 60 --unix-socket ${runtime}/pc-pool.sock -H 'Host: github-agent-broker' "$@"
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

  configFile = pkgs.writeText "github-agent-broker.json" (
    builtins.toJSON (
      {
        api = "https://api.github.com";
        inherit clientId keyFile;
        owners = repositories;
        inherit (cfg) floor;
      }
      // lib.optionalAttrs pool.enable {
        pcPool = {
          owner = "tyrode-dev";
          group = pool.runnerGroupId;
          repositoryId = 1244832303;
          workflow = "tyrode-dev/myParcelle/.github/workflows/pc-pool.yml@refs/heads/main";
          labels = [
            "self-hosted"
            "linux"
            "x64"
            "ci-shared"
            "ci-compare"
            # The PC's own: a job asking it can only ever wait for the PC (the runner wall's refusal test).
            "wsl-pool"
          ];
          callerUser = registrar;
          inherit (pool) requestsPerHour;
        };
      }
    )
  );
  broker = pkgs.writeTextFile {
    name = "atyrode-github-agent-broker";
    destination = "/libexec/atyrode/github-agent-broker";
    executable = true;
    text =
      "#!${pkgs.python3.withPackages (p: [ p.cryptography ])}/bin/python3\n"
      + builtins.readFile ./github-agent-broker.py;
  };
in
{
  options.atyrode.githubAgentBroker = {
    clientId = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      # Public: the App ID of `tyrode-dev-agents`, its JWT issuer (its Client ID, Iv23lilxrOGEq9Wrajnv, reads
      # ambiguously: an `l`, not an `I`, after `Iv23li`), not a secret.
      # Null disables everything; nothing runs until the key is placed either.
      default = "6125211";
      description = "The agents' GitHub App's JWT issuer: its Client ID or App ID.";
    };
    repositories = lib.mkOption {
      type = lib.types.attrsOf (lib.types.listOf lib.types.str);
      default = {
        tyrode-dev = [
          "myParcelle"
          "website"
          "infra"
          "socle"
          "fleet"
          "fleet-reporter"
          "kroissant"
        ];
        atyrode = [ "dotfiles" ];
      };
      description = "Accounts the App is installed on (each gets a socket) and the repositories agents may use there.";
    };
    floor = {
      reserve = lib.mkOption {
        type = lib.types.ints.positive;
        default = 500;
        description = "Below this many core or GraphQL requests left this hour, only writes and the guard's reserved reads go on.";
      };
      emergency = lib.mkOption {
        type = lib.types.ints.positive;
        default = 100;
        description = "Below this many left, only a merge, a release or a production deploy goes on.";
      };
    };
    pcPool = {
      runnerGroupId = lib.mkOption {
        type = lib.types.nullOr lib.types.ints.positive;
        # Recorded by the operator's one-time setup (myParcelle's runner wall); null keeps the PC registrar off.
        default = (lib.importJSON ./myparcelle-ci-pc-pool.json).runnerGroupId;
        description = "tyrode-dev's runner group of the PC's runners (workflow access: myParcelle's pc-pool.yml at main).";
      };
      registrarPublicKey = lib.mkOption {
        type = lib.types.str;
        # WSL's generated var (modules/nixos/myparcelle-ci-wsl.nix), published with the vars: public material.
        default =
          let
            path = ../../vars/per-machine/wsl/myparcelle-ci-pc-registrar/public-key/value;
          in
          if builtins.pathExists path then
            lib.removeSuffix "\n" (builtins.readFile path)
          else
            throw "The PC registrar needs WSL's key: run `clan vars generate wsl --generator myparcelle-ci-pc-registrar`.";
        description = "The WSL registrar's SSH public key, the only one dev-01's PC registrar account accepts.";
      };
      requestsPerHour = lib.mkOption {
        type = lib.types.ints.positive;
        # Three slots each take one registration a job, plus lookups and cleanup: far under this.
        default = 240;
        description = "At most this many PC registrar requests an hour.";
      };
    };
  };

  config = {
    assertions = [
      {
        assertion = cfg.floor.emergency < cfg.floor.reserve;
        message = "githubAgentBroker.floor.emergency must be below floor.reserve";
      }
      {
        assertion = reported == "/no-such-path" || reported == keyFile;
        message = "github-agent-broker expects ${keyFile}, but sops-nix places it at ${reported}";
      }
      {
        assertion = !pool.enable || pool.runnerGroupId > 1;
        message = "the PC registrar needs its own runner group, not the default one";
      }
    ];

    users.groups.${user} = { };
    users.users.${user} = {
      isSystemUser = true;
      group = user;
    };

    # The PC registrar's account: no password, no home, one forced command from WSL's fleet address alone (the key's
    # options and sshd's Match block both say so), no TTY, no forwarding. Its key file is root-owned (vps.nix).
    users.groups.${registrar} = lib.mkIf pool.enable { };
    users.users.${registrar} = lib.mkIf pool.enable {
      isSystemUser = true;
      group = registrar;
      # sshd runs the forced command as `$SHELL -c`; dash reads no rc file for it.
      shell = pkgs.dash;
      openssh.authorizedKeys.keys = [
        ''restrict,from="${wslAddress}/128",command="${lib.getExe registrarCommand}" ${pool.registrarPublicKey}''
      ];
    };
    services.openssh = lib.mkIf pool.enable {
      settings.AllowUsers = [ "${registrar}@${wslAddress}" ];
      extraConfig = ''
        Match User ${registrar}
          ForceCommand ${lib.getExe registrarCommand}
          DisableForwarding yes
          PermitTTY no
          PermitUserRC no
      '';
    };

    # Per machine, prompted, never minted here: GitHub generates the key. The
    # operator feeds the downloaded PEM on stdin (`clan vars set`), so it never
    # crosses a screen, an argument or shell history.
    clan.core.vars.generators.${generator} = {
      prompts."private-key" = {
        description = "the agents' GitHub App private key (App settings > Private keys > Generate a private key; the downloaded .pem)";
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
          { echo "github-agent-app: private-key is not a PEM private key" >&2; exit 1; }
        cp "$prompts/private-key" "$out/private-key"
      '';
    };

    # The resolver reads which accounts are enrolled here, not from the
    # sockets: an enrolled account whose broker is down is refused, never sent
    # with the operator's login.
    environment.etc = lib.mkIf (clientId != null) (
      {
        "github-agent-broker/owners".text = lib.concatMapStrings (owner: "${owner}\n") owners;
        # Run by myParcelle's quota guard launcher for each agent call
        # (./github-agent-credential.bash).
        "github-agent-broker/credential".source = "${credential}/libexec/atyrode/github-agent-credential";
      }
      # The gh configuration of an agent call for each account: its requests
      # go to the broker's socket. git stays on SSH, as for the operator.
      // lib.listToAttrs (
        map (
          owner:
          lib.nameValuePair "github-agent-broker/gh/${owner}/config.yml" {
            text = ''
              version: "1"
              git_protocol: ssh
              prompt: disabled
              http_unix_socket: ${runtime}/${owner}.sock
            '';
          }
        ) owners
      )
    );

    systemd = lib.mkIf (clientId != null) {
      # One unit per account: systemd names a socket unit's descriptors as one.
      sockets =
        lib.listToAttrs (
          map (owner: {
            name = "github-agent-broker-${owner}";
            value = {
              description = "The agents' GitHub token broker for ${owner}";
              wantedBy = [ "sockets.target" ];
              # No key, no socket (and the resolver refuses enrolled calls):
              # nothing starts a broker that cannot mint.
              unitConfig.ConditionPathExists = keyFile;
              socketConfig = {
                ListenStream = "${runtime}/${owner}.sock";
                FileDescriptorName = owner;
                Service = "github-agent-broker.service";
                SocketUser = host.username;
                SocketMode = "0600";
                DirectoryMode = "0755";
                RemoveOnStop = true;
              };
            };
          }) owners
        )
        // lib.optionalAttrs pool.enable {
          github-agent-broker-pc-pool = {
            description = "The agents' GitHub broker's PC registrar";
            wantedBy = [ "sockets.target" ];
            unitConfig.ConditionPathExists = keyFile;
            socketConfig = {
              ListenStream = "${runtime}/pc-pool.sock";
              FileDescriptorName = "pc-pool";
              Service = "github-agent-broker.service";
              # The registrar's account alone; the broker also checks the caller's UID itself.
              SocketUser = registrar;
              SocketMode = "0600";
              DirectoryMode = "0755";
              RemoveOnStop = true;
            };
          };
        };

      services.github-agent-broker = {
        description = "The agents' GitHub token broker";
        requires = socketUnits;
        after = socketUnits;
        serviceConfig = {
          User = user;
          Group = user;
          Sockets = socketUnits;
          ExecStart = "${broker}/libexec/atyrode/github-agent-broker ${configFile}";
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
  };
}
