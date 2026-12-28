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
# the gh configuration naming an enrolled account's socket
# (/etc/github-agent-broker/gh/<account>) and the placeholder, or a refusal:
# never the operator's login. docs/secrets.md#agents-github-app holds the
# operator's one-time setup.
#
# A second App, the reviewer (`myparcelle-reviewer`, myParcelle #5517), has its
# own key and its own socket, /run/github-agent-broker/reviewer.sock: the broker
# mints its tokens with pull request write and metadata read alone, for
# myParcelle alone, and the socket only reads a pull request and its reviews
# and submits a review bound to the head it examined. The socket belongs to a
# dedicated system account, not the operator's, so an agent session does not
# reach it by accident: the operator's account may run one wrapper as that
# account (./github-reviewer-review.bash). That is attribution and a guard
# against an author agent approving its own work by mistake, not a boundary:
# the operator's account has passwordless sudo (accepted risk,
# atyrode/dotfiles#1148). It is off by default: nothing of it exists until its
# App ID is set, and setting it needs a writer separation that is verified
# independently of the UID and sudo rule above (docs/secrets.md#reviewer-github-app).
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
    map (owner: "github-agent-broker-${owner}.socket") owners
    ++ lib.optional pool.enable poolSocket
    ++ lib.optional reviewer.enable reviewerSocket;

  # The PC registrar: the WSL PC holds no GitHub credential. Its registrar
  # UID reaches `registrar`'s account here by SSH over fleet WireGuard, with its own key, for one forced command, which
  # asks the broker's `pc-pool` socket (that account's alone) to register, list, delete or drain the PC's runners in
  # their organisation group; the broker reads the group back from GitHub before every registration.
  pool = cfg.pcPool // {
    enable = clientId != null && cfg.pcPool.runnerGroupId != null;
  };
  poolSocket = "github-agent-broker-pc-pool.socket";
  registrar = "wsl-pc-registrar";
  wslAddress = (import ../../fleet/wsl-tern-host.nix).address;

  # The reviewer App: its own prompted key, placed only once its App ID is set.
  reviewer = cfg.reviewer // {
    enable = clientId != null && cfg.reviewer.appId != null;
    # Its account is declared and may be sudoed to only when it is not the operator's (an assertion refuses that).
    own = clientId != null && cfg.reviewer.appId != null && cfg.reviewer.callerUser != host.username;
    generator = "github-reviewer-app";
    keyFile = "/run/secrets/vars/github-reviewer-app/private-key";
    socket = "reviewer";
  };
  reviewerReported =
    if reviewer.enable then
      config.clan.core.vars.generators.${reviewer.generator}.files."private-key".path
    else
      "/no-such-path";
  reviewerSocket = "github-agent-broker-reviewer.socket";
  reviewerReview = import ./github-reviewer-review.nix { inherit pkgs; };
  # Where the operator's account finds it (a helper under libexec/atyrode, never on PATH): a root-owned symlink, as for
  # the credential resolver, named in the sudoers rule.
  reviewerCommand = "/etc/github-agent-broker/reviewer-review";

  # A GitHub App's private key: per machine, prompted, never minted here (GitHub generates it). The operator feeds the
  # downloaded PEM on stdin (`clan vars set`), so it never crosses a screen, an argument or shell history; it is placed
  # for the broker's user alone.
  appKey = name: description: {
    prompts."private-key" = {
      inherit description;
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
        { echo "${name}: private-key is not a PEM private key" >&2; exit 1; }
      cp "$prompts/private-key" "$out/private-key"
    '';
  };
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
          labels = [
            "self-hosted"
            "linux"
            "x64"
            "ci-shared"
            "ci-compare"
            # The PC's own: a job asking it can only ever wait for the PC.
            "wsl-pool"
          ];
          callerUser = registrar;
          inherit (pool) requestsPerHour;
        };
      }
      // lib.optionalAttrs reviewer.enable {
        reviewer = {
          inherit (reviewer) appId keyFile callerUser;
          owner = "tyrode-dev";
          repository = "myparcelle";
        };
      }
    )
  );
  broker = import ./github-agent-broker-program.nix { inherit pkgs; };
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
        atyrode = [
          "dotfiles"
          "tern-omp-quota"
        ];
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
        # Recorded by the operator's one-time setup (the PC's own group in tyrode-dev); null keeps the PC registrar off.
        default = (lib.importJSON ./myparcelle-ci-pc-pool.json).runnerGroupId;
        description = "tyrode-dev's runner group of the PC's runners (open to myParcelle alone).";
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
    reviewer = {
      appId = lib.mkOption {
        type = lib.types.nullOr (lib.types.strMatching "[1-9][0-9]*");
        # `myparcelle-reviewer`, created on tyrode-dev and installed on myParcelle alone (docs/secrets.md#reviewer-github-app).
        # Null, the default, keeps its route, socket, key, account and sudo rule undeclared; nothing falls back to the agents' App.
        # Set it only once the writer separation is verified independently of the caller's UID and sudo (docs/secrets.md#reviewer-github-app).
        default = null;
        description = "The reviewer App's (`myparcelle-reviewer`) App ID, its JWT issuer (public). Null, the default, keeps the reviewer route off.";
      };
      callerUser = lib.mkOption {
        type = lib.types.str;
        # Its own account, never the operator's: whatever the operator's sessions run could reach the socket otherwise.
        default = "myparcelle-reviewer";
        description = "The only account whose processes the reviewer's socket serves; the operator's account reaches it through ./github-reviewer-review.bash.";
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
      {
        assertion =
          !reviewer.enable || reviewerReported == "/no-such-path" || reviewerReported == reviewer.keyFile;
        message = "the reviewer route expects ${reviewer.keyFile}, but sops-nix places it at ${reviewerReported}";
      }
      {
        assertion = !reviewer.enable || reviewer.callerUser != host.username;
        message = "the reviewer's caller account must not be the operator's (${host.username}): agent sessions run as the operator";
      }
    ];

    users.groups.${user} = { };
    users.users.${user} = {
      isSystemUser = true;
      group = user;
    };

    # The reviewer's account: no password, no home, no login shell, no group but its own. It runs nothing by itself: the
    # operator's account reaches it through one sudo rule for ./github-reviewer-review.bash, the only command that rule
    # names, which submits a review through the reviewer's socket (that account's alone).
    users.groups.${reviewer.callerUser} = lib.mkIf reviewer.own { };
    users.users.${reviewer.callerUser} = lib.mkIf reviewer.own {
      isSystemUser = true;
      group = reviewer.callerUser;
      description = "myParcelle reviewer App caller";
      shell = "/run/current-system/sw/bin/nologin";
    };
    security.sudo.extraRules = lib.optional reviewer.own {
      users = [ host.username ];
      runAs = reviewer.callerUser;
      commands = [
        {
          command = reviewerCommand;
          options = [ "NOPASSWD" ];
        }
      ];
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
    # The registrar runs one forced command with no TTY and needs no logind
    # session or user manager. Without this, pam_systemd spawns user@UID.service
    # on every SSH call (pulling in unrelated global user units such as rootless
    # docker.service), and tearing it down races switch-to-configuration-ng into
    # exit 4 while /run/user/UID still exists but its bus is already closing.
    security.pam.services.sshd.rules.session."skip-${registrar}-systemd" =
      lib.mkIf (pool.enable && config.security.pam.services.sshd.startSession)
        {
          order = config.security.pam.services.sshd.rules.session.systemd.order - 1;
          control = "[success=1 default=ignore]";
          modulePath = "${pkgs.pam}/lib/security/pam_succeed_if.so";
          args = [
            "quiet"
            "user"
            "="
            registrar
          ];
        };

    clan.core.vars.generators = {
      ${generator} =
        appKey generator "the agents' GitHub App private key (App settings > Private keys > Generate a private key; the downloaded .pem)";
      ${reviewer.generator} = lib.mkIf reviewer.enable (
        appKey reviewer.generator "the reviewer GitHub App (myparcelle-reviewer) private key (App settings > Private keys > Generate a private key; the downloaded .pem)"
      );
    };

    # The resolver reads which accounts are enrolled here, not from the
    # sockets: an enrolled account whose broker is down is refused, never sent
    # with anyone's login.
    environment.etc = lib.mkIf (clientId != null) (
      {
        # The first is the resolver's guess for a call that names no account: the one with the most repositories.
        "github-agent-broker/owners".text = lib.concatMapStrings (owner: "${owner}\n") (
          lib.sort (a: b: lib.length repositories.${a} > lib.length repositories.${b}) owners
        );
        # Run by myParcelle's quota guard launcher for each agent call
        # (./github-agent-credential.bash).
        "github-agent-broker/credential".source = "${credential}/libexec/atyrode/github-agent-credential";
      }
      // lib.optionalAttrs reviewer.enable {
        "github-agent-broker/reviewer-review".source =
          "${reviewerReview}/libexec/atyrode/github-reviewer-review";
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
        }
        // lib.optionalAttrs reviewer.enable {
          github-agent-broker-reviewer = {
            description = "The reviewer App's route: pull request reviews alone";
            wantedBy = [ "sockets.target" ];
            # The reviewer's own key: without it no socket, and the agents' App is never used instead.
            unitConfig.ConditionPathExists = reviewer.keyFile;
            socketConfig = {
              ListenStream = "${runtime}/${reviewer.socket}.sock";
              FileDescriptorName = reviewer.socket;
              Service = "github-agent-broker.service";
              # The reviewer's caller alone; the broker also checks the caller's UID itself.
              SocketUser = reviewer.callerUser;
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
