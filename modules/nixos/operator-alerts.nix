# Operator alerts: a timer, not a service. Every five minutes this machine
# scans its own health and, when something has failed twice in a row, sends the
# operator one Discord direct message from the operator's own bot (and one when
# it recovers). dev-01 and the CI hosts (fleet/ci-hosts.nix) run it: dev-01
# watches every CI host's sshd and each CI host watches dev-01's, so a dead
# machine is reported by a survivor. The logic is
# modules/nixos/operator-alerts.py; docs/hosts.md#operator-alerts says what it
# checks, how to read the state and what the operator does once.
#
# The bot token and the operator's user id are one prompted clan var, placed
# root-only and handed to the unit as a systemd credential, so neither is ever
# in the store or an argument. The CI hosts run pull-request code and are
# otherwise secret-poor; holding this token is a deliberate exception (it can
# only send direct messages to the operator).
{
  config,
  hostId,
  lib,
  pkgs,
  ...
}:
let
  hosts = import ../../fleet/hosts.nix;
  peerIds = if hostId == "dev-01" then import ../../fleet/ci-hosts.nix else [ "dev-01" ];
  fqdn =
    id: "${hosts.${id}.hostname}.${(import (../../fleet/machines + "/${id}/address.nix")).domain}";

  # Fleet's public address is stated once, in the osquery flags.
  fleetHost = lib.head (
    lib.concatMap (
      flag:
      let
        m = builtins.match "--tls_hostname=(.*)" flag;
      in
      lib.optionals (m != null) m
    ) (import ../../fleet/osquery.nix { secretPath = "/unused"; })
  );

  generator = "operator-alerts";
  credential = "/run/secrets/vars/${generator}/discord.json";
  reported = config.clan.core.vars.generators.${generator}.files."discord.json".path;

  cfg = {
    host = hostId;
    failuresBeforeAlert = 2;
    reminderSeconds = 24 * 3600;
    maxMessagesPerHour = 6;
    # The alerter's own failure is a send failure, which it logs and exits
    # non-zero for; alerting on it would queue a message it cannot deliver.
    ignoreUnits = [
      "operator-alerts.service"
    ];
    # The endpoints are probed from dev-01 only: one message per outage, and
    # the CI hosts keep to their own units and to dev-01.
    urls = lib.optionals (hostId == "dev-01") [
      {
        name = "fleet";
        url = "https://${fleetHost}/healthz";
      }
      {
        name = "admin";
        url = "https://admin.tyrode.dev/";
      }
      # A 503 names why in a JSON `reason`; the alert shows it instead of the
      # status.
      {
        name = "PortalHub collector";
        url = "https://portalhub.tyrode.dev/healthz/collector";
        reason = "json";
      }
      {
        name = "PortalHub storage";
        url = "https://portalhub.tyrode.dev/healthz/storage";
        reason = "json";
      }
    ];
    peers = map (peerId: {
      name = peerId;
      address = fqdn peerId;
      port = 22;
    }) peerIds;
  }
  // lib.optionalAttrs (hostId == "dev-01") {
    wslReceipt = {
      user = hosts.${hostId}.username;
      # Use the same pinned SSH client and key owner as the autoscaler, but
      # this invocation is status-only and independent of autoscaler state.
      command = [
        "${pkgs.python3.withPackages (p: [ p.pyyaml ])}/bin/python3"
        "${./myparcelle-ci-wsl-autoscale.py}"
        "--status"
      ];
    };
    # The autoscaler's record of PC CI work waiting with no PC runner online, and the journal line that counts outages.
    wslPending = rec {
      user = hosts.${hostId}.username;
      file = "${config.users.users.${user}.home}/.local/state/myparcelle-wsl-autoscale/pending.json";
      unit = "myparcelle-wsl-autoscale.service";
      line = "PC wait outage";
    };
    # Every machine with a declared address must be enrolled in Fleet: the
    # listing runs as the operator account, whose ~/.fleet/config is Fleet's
    # read-only `agents` login, and only host names are compared.
    fleetEnrollment = {
      user = hosts.${hostId}.username;
      command = [
        "${pkgs.fleetctl}/bin/fleetctl"
        "get"
        "hosts"
        "--json"
      ];
      hosts = map (name: {
        inherit name;
        hostname = fqdn name;
      }) ([ hostId ] ++ peerIds);
    };
  };

  script = pkgs.writeTextFile {
    name = "atyrode-operator-alerts";
    destination = "/libexec/atyrode/operator-alerts";
    executable = true;
    text = "#!${pkgs.python3}/bin/python3\n" + builtins.readFile ./operator-alerts.py;
  };
  configFile = pkgs.writeText "operator-alerts.json" (builtins.toJSON cfg);
in
{
  assertions = [
    {
      assertion = reported == "/no-such-path" || reported == credential;
      message = "operator-alerts expects ${credential}, but sops-nix places it at ${reported}";
    }
  ];

  # Prompted and shared by dev-01 and the CI hosts alone (clan derives the audience
  # from the machines that declare it). Both values arrive at the operator's
  # hidden prompt, are checked by shape without being echoed, and travel only
  # through clan's $prompts files and jq's file inputs, never argv.
  clan.core.vars.generators.${generator} = {
    share = true;

    prompts."bot-token" = {
      description = "the Discord bot token (Developer Portal > your application > Bot > Reset Token)";
      type = "hidden";
    };
    prompts."user-id" = {
      description = "your Discord user ID (Developer Mode on, then right-click your name > Copy User ID)";
      type = "hidden";
    };

    files."discord.json" = {
      secret = true;
      owner = "root";
      group = "root";
      mode = "0400";
    };

    runtimeInputs = [
      pkgs.jq
      pkgs.gnugrep
    ];

    # A bad paste fails on the operator's terminal and never at an activation.
    # Diagnostics name the prompt, never the value.
    script = ''
      token=$(tr -d '[:space:]' <"$prompts/bot-token")
      id=$(tr -d '[:space:]' <"$prompts/user-id")
      printf '%s' "$token" | grep -Eq '^[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{20,}$' ||
        { echo "operator-alerts: bot-token is not a Discord bot token" >&2; exit 1; }
      printf '%s' "$id" | grep -Eq '^[0-9]{15,22}$' ||
        { echo "operator-alerts: user-id is not a Discord user ID (17-20 digits)" >&2; exit 1; }
      jq -n --rawfile bot_token "$prompts/bot-token" --rawfile user_id "$prompts/user-id" \
        '{ bot_token: ($bot_token | gsub("\\s"; "")), user_id: ($user_id | gsub("\\s"; "")) }' \
        >"$out/discord.json"
    '';
  };

  systemd.services.operator-alerts = {
    description = "Scan this machine's health and DM the operator on change";
    # A change here must not run a scan in the middle of an activation.
    restartIfChanged = false;
    path = [ config.systemd.package ] ++ lib.optional (hostId == "dev-01") pkgs.openssh;
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${script}/libexec/atyrode/operator-alerts ${configFile}";
      LoadCredential = "discord.json:${credential}";
      StateDirectory = "operator-alerts";
      StateDirectoryMode = "0700";
      TimeoutStartSec = "3min";
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectKernelModules = true;
      ProtectControlGroups = true;
    };
  };

  systemd.timers.operator-alerts = {
    description = "Operator alert scan";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "3min";
      OnUnitInactiveSec = "5min";
      AccuracySec = "10s";
    };
  };
}
