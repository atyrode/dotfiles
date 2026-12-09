# Machine metrics: once a minute this machine posts one signed sample of its CPU, load, memory, disks, network, GPU,
# busiest processes (short names only, never a command line) and myParcelle runner units to the admin's machines page
# (website admin/pages/machines, admin.tyrode.dev/machines), which keeps the history and draws it. dev-01, the CI hosts
# (fleet/ci-hosts.nix) and WSL run it. The logic is ./machine-metrics.py; docs/hosts.md#machine-metrics says how a key
# is registered and how to read a host's state.
#
# Each machine signs with its own Ed25519 key, a Clan var: the private half is placed for the unit's account
# alone (0400), the public half is
# committed (vars/per-machine/<host>/machine-metrics/public-key) and registered in the admin's
# MACHINES_INGEST_PUBLIC_KEYS as `<host>-metrics:<host>:1:<public key>`. The key can sign this host's samples and
# nothing else.
{
  config,
  hostId,
  lib,
  pkgs,
  ...
}:
let
  generator = "machine-metrics";
  keyFile = "/run/secrets/vars/${generator}/private-key";
  reported = config.clan.core.vars.generators.${generator}.files.private-key.path;
  hosts = import ../../fleet/hosts.nix;
  # Never root. On dev-01 the operator, who owns the relay's snapshot it reads (and is root-equivalent there already);
  # elsewhere a system account of its own. /proc's process entries, statvfs and systemd's unit list need no privilege.
  user = if hostId == "dev-01" then hosts.${hostId}.username else "machine-metrics";
  group = config.users.users.${user}.group;

  cfg = {
    endpoint = "https://admin.tyrode.dev/api/machines/ingest";
    host = hostId;
    keyId = "${hostId}-metrics";
    signingKeyFile = keyFile;
    # The myParcelle runner slots: dev-01's and the CI hosts' units, and the PC's slot instances.
    runnerUnits = [
      "myparcelle-ci-runner-*"
      "myparcelle-ci-wsl-slot@*"
    ];
  }
  // lib.optionalAttrs (hostId == "wsl") {
    # WSL's NVIDIA bridge, present when Windows has an NVIDIA driver.
    nvidiaSmi = "/usr/lib/wsl/lib/nvidia-smi";
  }
  // lib.optionalAttrs (hostId == "dev-01") {
    # The CI-status relay's snapshot (myParcelle docs/workflows/DELIVERY.md § CI status relay): counts of pull
    # requests and runs, read from the file, never from GitHub.
    relayStatus = "${hosts.${hostId}.homeDirectory}/.local/state/myparcelle/ci-status/status.json";
  };

  script = pkgs.writeTextFile {
    name = "atyrode-machine-metrics";
    destination = "/libexec/atyrode/machine-metrics";
    executable = true;
    text =
      "#!${pkgs.python3.withPackages (p: [ p.cryptography ])}/bin/python3\n"
      + builtins.readFile ./machine-metrics.py;
  };
  configFile = pkgs.writeText "machine-metrics.json" (builtins.toJSON cfg);
in
{
  assertions = [
    {
      assertion = reported == "/no-such-path" || reported == keyFile;
      message = "machine-metrics expects its key at ${keyFile}, but sops-nix places it at ${reported}";
    }
  ];

  clan.core.vars.generators.${generator} = {
    files.private-key = {
      secret = true;
      owner = user;
      inherit group;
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

  systemd.services.machine-metrics = {
    description = "Post one minute of this machine's metrics to the admin's machines page";
    restartIfChanged = false;
    path = [ config.systemd.package ];
    serviceConfig = {
      Type = "oneshot";
      User = user;
      Group = group;
      ExecStart = "${script}/libexec/atyrode/machine-metrics ${configFile}";
      # The per-minute counters the next run measures from (ProtectSystem=strict leaves only this writable).
      StateDirectory = "machine-metrics";
      StateDirectoryMode = "0700";
      TimeoutStartSec = "50s";
      Nice = 10;
      CapabilityBoundingSet = [ "" ];
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      # dev-01 reads the relay's snapshot in the operator's home; nothing else reads a home.
      ProtectHome = if hostId == "dev-01" then "read-only" else true;
      ProtectKernelModules = true;
      ProtectKernelTunables = true;
      ProtectControlGroups = true;
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
        "AF_UNIX"
      ];
    };
  };

  users = lib.mkIf (user == "machine-metrics") {
    users.machine-metrics = {
      isSystemUser = true;
      group = "machine-metrics";
    };
    groups.machine-metrics = { };
  };

  systemd.timers.machine-metrics = {
    description = "Machine metrics, once a minute";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      # Half past each minute: the admin files a sample under the minute it arrives in, far from either edge.
      OnCalendar = "*:*:30";
      AccuracySec = "1s";
    };
  };
}
