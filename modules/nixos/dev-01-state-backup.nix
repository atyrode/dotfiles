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
#   - systemd's credential.secret and myparcelle-backup-keys (decryption keys).
#     Encrypted production DB dumps (~/.local/state/myparcelle-production-backups)
#     are intentionally EXCLUDED from this repository: a single compromise of
#     the tyrode-dev-01-state bucket/credential and password must never yield
#     both the ciphertext and the keys that decrypt it.
#   - snapshots of the OMP and Mnemopi SQLite databases, taken with
#     `sqlite3 .backup` as the owning user, because a copy of a live WAL
#     database is not a consistent database;
#   - hand-placed credentials a login or a clan var cannot reissue: ~/.ssh
#     (the deploy keys), the Cloudflare Access token, the myParcelle env files
#     and the CI runner's tokens;
#   - the text of the agents' working notes, which no repository holds. They
#     are never backed up as they lie there: dev-01-notes-copy.py puts a copy
#     into the stage, masked, because nothing can be deleted afterwards.
# Tool logins (gh, clever, codex, claude), caches and sessions are out: a login
# flow reissues the former and the session archive already holds the latter.
# One deliberate exception: the myparcelle-dev account's gh login
# (~/.config/gh/hosts.yml), a fine-grained token no login flow can reissue.
#
# Retention and pruning plan:
#   - `dev-01-state` stays append-only (no `forget`, `prune` or `unlock`).
#     Excluding encrypted production dumps drops ongoing growth to ~13 MB/day
#     from SQLite snapshots (~5 GB/year). If listing `v1/locks/` ever slows,
#     the bucket owner can apply an offline lifecycle rule there
#     (`NoncurrentVersionExpiration` + `ExpiredObjectDeleteMarker`).
#   - Any future backup job for `~/.local/state/myparcelle-production-backups`
#     must use a separate bucket, separate owner/writer add-on credentials, and
#     a separate restic password generator, with its own owner-managed
#     retention/pruning policy.
#   - Historical snapshots written to `tyrode-dev-01-state/v1` before this
#     exclusion still contain both keys and dumps; separating them going
#     forward does not scrub prior snapshots.
#
# The credential cannot delete data, by construction on the bucket and by habit
# in the job: the bucket is owned by an add-on whose key no fleet machine holds,
# its policy (docs/hosts.md) lets this credential list, read and write, plus
# delete under `locks/` only (restic's backup takes a lock and must release
# it; with versioning that leaves a delete marker and destroys nothing), and
# nothing here runs `forget`, `prune` or `unlock`. The repository is created
# once by the operator (`restic-dev-01-state init`), so a mistyped locator
# never becomes a second, empty repository.
#
# The hosted-dev Keycloak database is out because its realm is provisioned from
# the myParcelle repository (`hosted-dev-identity.mjs`) and holds no state that
# script does not recreate.
{
  config,
  host,
  lib,
  pkgs,
  ...
}:
let
  inherit (host) homeDirectory username;
  devHome = "/home/myparcelle-dev";

  generator = "dev-01-state-backup";
  passwordGenerator = "${generator}-password";
  bucket = "tyrode-dev-01-state";
  stage = "/var/lib/dev-01-state-backup";

  # Stated from sops-nix's fixed layout and asserted against clan's answer once
  # there is one, for the reason modules/shared/omp-session-archive.nix gives.
  placed = generator': name: "/run/secrets/vars/${generator'}/${name}";
  agrees =
    generator': name:
    let
      reported = config.clan.core.vars.generators.${generator'}.files.${name}.path;
    in
    {
      assertion = reported == "/no-such-path" || reported == placed generator' name;
      message = "${generator'} expects ${placed generator' name}, but sops-nix places it at ${reported}";
    };

  # Decryption keys stay in dev-01-state; encrypted production DB dumps are
  # explicitly excluded below so a single bucket/credential compromise cannot
  # expose both ciphertext and the keys that decrypt it.
  keyPaths = [
    "/var/lib/systemd/credential.secret"
    "${homeDirectory}/.local/share/myparcelle-backup-keys"
  ];
  productionDumpDir = "${homeDirectory}/.local/state/myparcelle-production-backups";

  # Only what exists is named: restic refuses a backup with a missing source.
  fixedPaths = [
    "/etc/ssh/ssh_host_ed25519_key"
    "/etc/ssh/ssh_host_ed25519_key.pub"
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
    # myParcelle's unattended services run as their own account
    # (modules/nixos/myparcelle-dev-account.nix); the files below are its.
    "${devHome}/.config/gh/hosts.yml"
    "${devHome}/.config/atyrode/myparcelle-dev.env"
    "${devHome}/.config/atyrode/myparcelle-dev-cellar.env"
    "${devHome}/.config/atyrode/myparcelle-google.env"
    "${devHome}/.config/myparcelle"
    "${devHome}/.config/systemd/user"
    # The operator's own agent installations and units.
    "${homeDirectory}/.config/myparcelle"
    "${homeDirectory}/.config/systemd/user"
    "${homeDirectory}/.posthog/credentials.json"
    stage
  ]
  ++ keyPaths;

  # A folder's own files, or with "/**" those of every folder below it too.
  # Everything else there is left out: pictures, databases, raw evidence.
  notes = "${homeDirectory}/ratify";
  notePlaces = [
    "."
    "state"
    "state/moved"
    "state/moved/letters/**"
    "state/moved/orders/**"
    "state/moved/verdicts/**"
    "forms/**"
    "accepted/**"
  ];

  databases = {
    "agent.db" = "${homeDirectory}/.omp/agent/agent.db";
    "history.db" = "${homeDirectory}/.omp/agent/history.db";
    "mnemopi.db" = "${homeDirectory}/.omp/agent/memories/mnemopi/mnemopi.db";
  };

  # `.backup` is run by the database's owner: a root connection to a WAL
  # database that nothing has open would create root-owned -wal/-shm files
  # beside it. A snapshot is retaken once a day: the staging file is left alone
  # in between, so the hourly runs deduplicate it to nothing and the repository,
  # which is never pruned, grows by one set of databases a day, not one an hour.
  # A failure leaves the previous snapshot.
  snapshotDatabases = ''
    #!${pkgs.runtimeShell}
    set -eu
    install -d -m 0700 -o ${username} ${stage}/sqlite
    ${lib.concatStrings (
      lib.mapAttrsToList (name: path: ''
        if [ -f ${lib.escapeShellArg path} ] &&
          [ -z "$(${pkgs.findutils}/bin/find ${stage}/sqlite/${name} -mmin -1440 2>/dev/null)" ]; then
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
    RESTIC_REPOSITORY_FILE = placed generator "repository";
    RESTIC_PASSWORD_FILE = placed passwordGenerator "password";
    RESTIC_CACHE_DIR = "/var/cache/restic-checks-dev-01-state";
  };
in
{
  assertions = [
    (agrees generator "repository")
    (agrees generator "environment")
    (agrees passwordGenerator "password")
    {
      assertion =
        let
          backup = config.services.restic.backups.dev-01-state;
          configuredPaths = backup.paths;
        in
        !(builtins.elem productionDumpDir fixedPaths)
        && builtins.elem productionDumpDir backup.exclude
        && (configuredPaths == null || !(builtins.elem productionDumpDir configuredPaths));
      message = "dev-01-state backup must exclude ${productionDumpDir}: encrypted production DB dumps must not share a repository, credential, or password with decryption keys";
    }
    {
      assertion = lib.all (path: builtins.elem path fixedPaths) keyPaths;
      message = "dev-01-state backup must retain decryption keys (${lib.concatStringsSep ", " keyPaths})";
    }
  ];

  # Per machine, not shared: the set holds this host's keys, so the repository
  # has its own password and its own credential, the scoped key of the writer
  # add-on that the bucket policy names (never an owner key, which no fleet
  # machine holds). The password is a generator of its own, so renewing the
  # Cellar secret and regenerating the credential never mints a new password
  # for a repository that already exists. The add-on environment is typed once
  # at `clan vars generate` and travels only through clan's $prompts file.
  clan.core.vars.generators.${passwordGenerator} = {
    files."password".secret = true;
    script = ''
      od -An -v -tx1 -N32 /dev/urandom | tr -d ' \n' >"$out/password"
      printf '\n' >>"$out/password"
    '';
  };

  clan.core.vars.generators.${generator} = {
    prompts."cellar-env" = {
      description = "the JSON of `clever addon env <backup cellar add-on> --format json`: the add-on the bucket policy grants, not the one that owns the bucket";
      type = "multiline-hidden";
    };

    files."repository".secret = true;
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
    '';
  };

  services.restic.backups.dev-01-state = {
    repositoryFile = placed generator "repository";
    passwordFile = placed passwordGenerator "password";
    environmentFile = placed generator "environment";
    initialize = false;
    backupPrepareCommand = snapshotDatabases;
    dynamicFilesFrom = listPaths;
    exclude = [
      "*.sock"
      productionDumpDir
    ];
    extraBackupArgs = [
      "--exclude-caches"
      "--tag dev-01-state"
    ];
    timerConfig = {
      OnCalendar = "hourly";
      RandomizedDelaySec = "10m";
      Persistent = true;
    };
  };

  # Runs ahead of each backup. A failed copy is reported like any failed unit,
  # and the backup runs all the same, with the copy of the run before.
  systemd.services.dev-01-notes-copy = {
    description = "Copy the text of the working notes for the state backup";
    wantedBy = [ "restic-backups-dev-01-state.service" ];
    before = [ "restic-backups-dev-01-state.service" ];
    serviceConfig = {
      Type = "oneshot";
      # The backup waits for it, and a oneshot has no time limit of its own.
      TimeoutStartSec = "10min";
      User = username;
      StateDirectory = "dev-01-state-backup/notes";
      StateDirectoryMode = "0700";
      # It deletes what is gone from the notes: in its own folder, nowhere else.
      ProtectSystem = "strict";
      ProtectHome = "read-only";
      ExecStart = "${lib.getExe pkgs.python3} ${./dev-01-notes-copy.py} ${notes} ${stage}/notes ${lib.escapeShellArgs notePlaces}";
    };
  };

  # Weekly integrity check, reading a tenth of the pack data. Unlocked: a read
  # needs no lock, and `--no-lock` is honoured here.
  systemd.services.restic-check-dev-01-state = {
    description = "Verify the dev-01 state backup repository";
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    environment = runtime;
    serviceConfig = {
      Type = "oneshot";
      EnvironmentFile = placed generator "environment";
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
