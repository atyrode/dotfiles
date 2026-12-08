# GitHub tokens for omp's agents on dev-01, from the agents' own GitHub App
# (`tyrode-dev-agents`) instead of the operator's login.
#
# An installation token has its own hourly quota, separate from the operator's
# 5,000 (which the WSL autoscaler, reviews and the operator keep), lasts an
# hour and reaches only the repositories the installation was given. The App's
# private key is a prompted clan var placed for the `gh-broker` user alone
# (0400); that user runs ./github-agent-broker.py, which signs the App's JWT,
# mints installation tokens and keeps them for their hour. systemd owns the
# sockets, one per account the App is installed on, at
# /run/github-agent-broker/<account>.sock, owned by the operator and mode 0600:
# his agents reach them, other accounts on the machine do not.
#
# The agents' `gh` (pkgs/omp-configured/agent-gh.bash) takes its token from
# the socket of the account a call is for and falls back to the operator's
# login where no socket exists. docs/secrets.md#agents-github-app holds the
# operator's one-time setup.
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
  inherit (config.atyrode.githubAgentBroker) clientId owners;
  socketUnits = map (owner: "github-agent-broker-${owner}.socket") owners;

  configFile = pkgs.writeText "github-agent-broker.json" (
    builtins.toJSON {
      api = "https://api.github.com";
      inherit clientId keyFile owners;
    }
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
      # Public: the App's Client ID is its JWT issuer, not a secret. Null until
      # the App exists; the key can be stored before, nothing runs without both.
      default = null;
      description = "Client ID of the agents' GitHub App.";
    };
    owners = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "tyrode-dev" ];
      description = "Accounts the App is installed on; each gets a socket.";
    };
  };

  config = {
    assertions = [
      {
        assertion = reported == "/no-such-path" || reported == keyFile;
        message = "github-agent-broker expects ${keyFile}, but sops-nix places it at ${reported}";
      }
    ];

    users.groups.${user} = { };
    users.users.${user} = {
      isSystemUser = true;
      group = user;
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

    # The agents' gh reads which accounts are enrolled here, not from the
    # sockets: an enrolled account whose broker is down is refused, never sent
    # with the operator's login.
    environment.etc."github-agent-broker/owners" = lib.mkIf (clientId != null) {
      text = lib.concatMapStrings (owner: "${owner}\n") owners;
    };

    systemd = lib.mkIf (clientId != null) {
      # One unit per account: systemd names a socket unit's descriptors as one.
      sockets = lib.listToAttrs (
        map (owner: {
          name = "github-agent-broker-${owner}";
          value = {
            description = "The agents' GitHub token broker for ${owner}";
            wantedBy = [ "sockets.target" ];
            # No key, no socket: the agents' gh then keeps the operator's
            # login, as before the App, rather than wait on a broker that
            # cannot mint.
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
      );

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
