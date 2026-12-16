# Operator alerts: a timer, not a service. Every five minutes this machine
# scans its own health and, when something has failed twice in a row, sends the
# operator one alert through the admin's notification ingest (and one when it
# recovers): payload schema 2, one Discord card per failing check, drawn by
# admin.tyrode.dev. dev-01 and the CI hosts (fleet/ci-hosts.nix) run it: dev-01
# watches every CI host's sshd and each CI host watches dev-01's, so a dead
# machine is reported by a survivor. The logic is
# modules/nixos/operator-alerts.py; docs/hosts.md#operator-alerts says what it
# checks, how to read the state and what the operator does once.
#
# Each machine signs with its own Ed25519 key, a Clan var (as machine-metrics does): the
# private half is placed root-only and handed to the unit as a systemd credential, so it is
# never in the store or an argument; the public half is committed
# (vars/per-machine/<host>/operator-alerts/public-key) and registered in the admin's
# NOTIFY_INGEST_PUBLIC_KEYS as `<host>-alerts:<host>:1:<public key>`. The key can send
# notifications as that host and nothing else: unlike the bot token it replaces, it cannot
# read the operator's messages or act as the bot.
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
  credential = "/run/secrets/vars/${generator}/private-key";
  reported = config.clan.core.vars.generators.${generator}.files.private-key.path;
  # The autoscaler's state directory: its pending record, and the controller heartbeat and planned-disarm marker
  # beside it, are read from here and nowhere else.
  operatorHome = config.users.users.${hosts.${hostId}.username}.home;
  autoscaleState = "${operatorHome}/.local/state/myparcelle-wsl-autoscale";

  cfg = {
    host = hostId;
    endpoint = "https://admin.tyrode.dev/api/notify/ingest";
    keyId = "${hostId}-alerts";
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
    wslPending = {
      user = hosts.${hostId}.username;
      file = "${autoscaleState}/pending.json";
      unit = "myparcelle-wsl-autoscale.service";
      line = "PC wait outage";
    };
    # The controller left disarmed with the PC on, from the heartbeat record the autoscaler keeps in its state
    # directory. Read-only: the check never arms the controller, and reads the planned-disarm marker for
    # existence only; its alert travels with the same signed delivery as every other check.
    wslController.directory = autoscaleState;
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
    text =
      "#!${pkgs.python3.withPackages (p: [ p.cryptography ])}/bin/python3\n"
      + builtins.readFile ./operator-alerts.py;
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

  # One key per machine, generated by clan (no prompt, nothing shared): a key that leaks from a
  # CI host, which runs pull-request code, speaks for that host alone and is revoked by removing
  # its entry from the admin.
  clan.core.vars.generators.${generator} = {
    files.private-key = {
      secret = true;
      owner = "root";
      group = "root";
      mode = "0400";
    };
    files.public-key.secret = false;
    runtimeInputs = [
      pkgs.openssl
      pkgs.coreutils
    ];
    script = ''
      openssl genpkey -algorithm ed25519 -out "$out/private-key"
      openssl pkey -in "$out/private-key" -pubout -outform DER | tail -c 32 | base64 -w0 >"$out/public-key"
    '';
  };

  systemd.services.operator-alerts = {
    description = "Scan this machine's health and send the operator an alert on change";
    # A change here must not run a scan in the middle of an activation.
    restartIfChanged = false;
    path = [ config.systemd.package ] ++ lib.optional (hostId == "dev-01") pkgs.openssh;
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${script}/libexec/atyrode/operator-alerts ${configFile}";
      LoadCredential = "private-key:${credential}";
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
