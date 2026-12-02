# Hourly restic backup of what a rebuild of dev-01 cannot recreate, to a
# dedicated Cellar bucket whose credential cannot delete anything (nixpkgs'
# `services.restic.backups`; ADR 0008's Data row). The session archive
# (modules/shared/omp-session-archive.nix) is a separate, user-level job and
# stays so: it carries no host keys.
#
# What is in, and why a rebuild would not bring it back:
#   - the SSH host key (every client pins its fingerprint), the Tern
#     workspace's state and native host key (every enrolled client re-pairs
#     without it), ACME and Caddy state, the fleet-status signing key
#     (registered with the admin by hand);
#   - systemd's credential.secret and the sealed production dumps it opens: the
#     dumps are undecryptable on a rebuilt host;
#   - snapshots of the OMP and Mnemopi SQLite databases, taken with
#     `sqlite3 .backup` as the owning user, because a copy of a live WAL
#     database is not a consistent database;
#   - hand-placed credentials a login or a clan var cannot reissue: ~/.ssh
#     (the deploy keys), the Cloudflare Access token, the myParcelle env files
#     and the CI runner's tokens.
# Tool logins (gh, clever, codex, claude), caches and sessions are out: a login
# flow reissues the former and the session archive already holds the latter.
#
# The credential cannot delete, by construction on the bucket and by habit in
# the job: the bucket policy (docs/secrets.md) grants list, read and write only,
# and nothing here runs `forget`, `prune` or `unlock`; `--no-lock` keeps
# backup from needing the one delete restic would otherwise issue to release
# its lock. restic is told only the repository; it is created once by the
# operator (`restic-dev-01-state init`), so a mistyped locator never becomes a
# second, empty repository.
{
  config,
  host,
  lib,
  pkgs,
  ...
}:
let
  inherit (host) homeDirectory username;

  generator = "dev-01-state-backup";
  bucket = "tyrode-dev-01-state";
  stage = "/var/lib/dev-01-state-backup";

  # Stated from sops-nix's fixed layout and asserted against clan's answer once
  # there is one, for the reason modules/shared/omp-session-archive.nix gives.
  placed = name: "/run/secrets/vars/${generator}/${name}";
  agrees =
    name:
    let
      reported = config.clan.core.vars.generators.${generator}.files.${name}.path;
    in
    {
      assertion = reported == "/no-such-path" || reported == placed name;
      message = "${generator} expects ${placed name}, but sops-nix places it at ${reported}";
    };

  # Only what exists is named: restic refuses a backup with a missing source.
  fixedPaths = [
    "/etc/ssh/ssh_host_ed25519_key"
    "/etc/ssh/ssh_host_ed25519_key.pub"
    "/var/lib/systemd/credential.secret"
    "/var/lib/fleet-status/signing-key"
    "/var/lib/tern-workspace"
    "/var/lib/tern-workspace-native"
    "/var/lib/private/tern-workspace-caddy"
    "/var/lib/acme"
    "/var/lib/caddy"
    "/var/lib/myparcelle-ci-runners/clever-oauth.json"
    "/var/lib/myparcelle-ci-runners/github-token"
    "${homeDirectory}/.ssh"
    "${homeDirectory}/.config/cloudflare"
    "${homeDirectory}/.config/atyrode/myparcelle-dev.env"
    "${homeDirectory}/.config/atyrode/myparcelle-dev-cellar.env"
    "${homeDirectory}/.config/atyrode/myparcelle-google.env"
    "${homeDirectory}/.local/share/myparcelle-backup-keys"
    "${homeDirectory}/.local/state/myparcelle-production-backups"
    stage
  ];

  databases = {
    "agent.db" = "${homeDirectory}/.omp/agent/agent.db";
    "history.db" = "${homeDirectory}/.omp/agent/history.db";
    "mnemopi.db" = "${homeDirectory}/.omp/agent/memories/mnemopi/mnemopi.db";
  };

  # `.backup` is run by the database's owner: a root connection to a WAL
  # database that nothing has open would create root-owned -wal/-shm files
  # beside it. The staging directory is overwritten in place each run, so the
  # repository deduplicates it and a failure leaves the previous snapshot.
  snapshotDatabases = ''
    #!${pkgs.runtimeShell}
    set -eu
    install -d -m 0700 -o ${username} ${stage}/sqlite
    ${lib.concatStrings (
      lib.mapAttrsToList (name: path: ''
        if [ -f ${lib.escapeShellArg path} ]; then
          ${pkgs.util-linux}/bin/runuser -u ${username} -- ${pkgs.sqlite}/bin/sqlite3 \
            ${lib.escapeShellArg path} ".timeout 30000" ".backup '${stage}/sqlite/${name}'"
        fi
      '') databases
    )}
  '';

  listPaths = ''
    #!${pkgs.runtimeShell}
    for path in ${lib.escapeShellArgs fixedPaths}; do
      if [ -e "$path" ]; then
        printf '%s\n' "$path"
      fi
    done
  '';

  runtime = {
    RESTIC_REPOSITORY_FILE = placed "repository";
    RESTIC_PASSWORD_FILE = placed "password";
    RESTIC_CACHE_DIR = "/var/cache/restic-checks-dev-01-state";
  };
in
{
  assertions = map agrees [
    "repository"
    "password"
    "environment"
  ];

  # Per machine, not shared: the set holds this host's keys, so the repository
  # has its own password, minted here, and its own credential, the scoped key
  # of the second Cellar add-on that the bucket policy names (never the
  # add-on key that owns the bucket). The add-on environment is typed once at
  # `clan vars generate` and travels only through clan's $prompts file.
  clan.core.vars.generators.${generator} = {
    prompts."cellar-env" = {
      description = "the JSON of `clever addon env <backup cellar add-on> --format json`: the add-on the bucket policy grants, not the one that owns the bucket";
      type = "multiline-hidden";
    };

    files."repository".secret = true;
    files."password".secret = true;
    files."environment".secret = true;

    runtimeInputs = [ pkgs.jq ];

    script = ''
      for key in CELLAR_ADDON_HOST CELLAR_ADDON_KEY_ID CELLAR_ADDON_KEY_SECRET; do
        jq -e --arg key "$key" '.[$key] | strings | length > 0' "$prompts/cellar-env" >/dev/null 2>&1 ||
          { echo "${generator}: cellar-env lacks $key" >&2; exit 1; }
      done
      jq -r '"s3:https://\(.CELLAR_ADDON_HOST)/${bucket}/v1"' "$prompts/cellar-env" >"$out/repository"
      jq -r '
        "AWS_ACCESS_KEY_ID=" + (.CELLAR_ADDON_KEY_ID | @sh),
        "AWS_SECRET_ACCESS_KEY=" + (.CELLAR_ADDON_KEY_SECRET | @sh)
      ' "$prompts/cellar-env" >"$out/environment"
      od -An -v -tx1 -N32 /dev/urandom | tr -d ' \n' >"$out/password"
      printf '\n' >>"$out/password"
    '';
  };

  services.restic.backups.dev-01-state = {
    repositoryFile = placed "repository";
    passwordFile = placed "password";
    environmentFile = placed "environment";
    initialize = false;
    backupPrepareCommand = snapshotDatabases;
    dynamicFilesFrom = listPaths;
    exclude = [ "*.sock" ];
    extraBackupArgs = [
      "--no-lock"
      "--exclude-caches"
      "--tag dev-01-state"
    ];
    timerConfig = {
      OnCalendar = "hourly";
      RandomizedDelaySec = "10m";
      Persistent = true;
    };
  };

  # Weekly integrity check, reading a tenth of the pack data. Unlocked, like the
  # backup, so the credential never needs delete.
  systemd.services.restic-check-dev-01-state = {
    description = "Verify the dev-01 state backup repository";
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    environment = runtime;
    serviceConfig = {
      Type = "oneshot";
      EnvironmentFile = placed "environment";
      CacheDirectory = "restic-checks-dev-01-state";
      CacheDirectoryMode = "0700";
      ExecStart = "${lib.getExe pkgs.restic} check --no-lock --read-data-subset=10%";
    };
  };
  systemd.timers.restic-check-dev-01-state = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "weekly";
      RandomizedDelaySec = "6h";
      Persistent = true;
    };
  };
}
