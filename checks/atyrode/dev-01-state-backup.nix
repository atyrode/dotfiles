{
  lib,
  pkgs,
  clanMachine,
}:

let
  inspect = builtins.unsafeDiscardStringContext;
  backup = clanMachine.services.restic.backups.dev-01-state;
  service = clanMachine.systemd.services.restic-backups-dev-01-state;
  timer = clanMachine.systemd.timers.restic-backups-dev-01-state;
  checkService = clanMachine.systemd.services.restic-check-dev-01-state;
  checkTimer = clanMachine.systemd.timers.restic-check-dev-01-state;
  notesCopy = clanMachine.systemd.services.dev-01-notes-copy;
  generator = clanMachine.clan.core.vars.generators.dev-01-state-backup;
  passwordGenerator = clanMachine.clan.core.vars.generators.dev-01-state-backup-password;
  commands = lib.concatStringsSep "\n" (
    lib.toList service.serviceConfig.ExecStart ++ lib.toList checkService.serviceConfig.ExecStart
  );
  productionDumpSuffix = "/.local/state/myparcelle-production-backups";
  backupKeySuffix = "/.local/share/myparcelle-backup-keys";
in
assert lib.assertMsg (lib.any (lib.hasSuffix productionDumpSuffix) backup.exclude)
  "dev-01-state backup must exclude ${productionDumpSuffix}";
assert lib.assertMsg (
  backup.paths == null || !(lib.any (lib.hasSuffix productionDumpSuffix) backup.paths)
) "dev-01-state backup paths must not include ${productionDumpSuffix}";
assert lib.assertMsg (
  !(lib.hasInfix "myparcelle-production-backups" backup.dynamicFilesFrom)
) "dev-01-state dynamicFilesFrom must not reference myparcelle-production-backups";
assert lib.assertMsg (
  lib.hasInfix "/var/lib/systemd/credential.secret" backup.dynamicFilesFrom
  && lib.hasInfix backupKeySuffix backup.dynamicFilesFrom
) "dev-01-state dynamicFilesFrom must retain decryption key paths";
pkgs.runCommand "check-dev-01-state-backup"
  {
    nativeBuildInputs = [
      pkgs.jq
      pkgs.python3
      pkgs.restic
    ];
  }
  ''
    # No job issues a repository-changing command: no forget, prune, unlock,
    # init or rewrite, so the credential's only delete is restic's own lock.
    commands=${lib.escapeShellArg (inspect commands)}
    case "$commands" in
      *" forget "*|*" prune "*|*" unlock"*|*" init"*|*" rewrite "*)
        echo 'a state-backup job issues a repository-changing command' >&2; exit 1 ;;
    esac
    # restic honours --no-lock on check, not on backup; the check must not lock.
    printf '%s\n' "$commands" | grep -F ' check ' | grep -Fq -e '--no-lock'
    printf '%s\n' "$commands" | grep -F ' backup ' | grep -Fq -e '--no-lock' && {
      echo 'backup is given --no-lock, which restic ignores outside --dry-run' >&2; exit 1; }
    test ${lib.escapeShellArg (toString (backup.pruneOpts == [ ]))} = 1
    test ${lib.escapeShellArg (toString backup.initialize)} = ""

    test ${lib.escapeShellArg (toString timer.timerConfig.OnCalendar)} = hourly
    test ${lib.escapeShellArg (toString timer.timerConfig.Persistent)} = 1
    test ${lib.escapeShellArg (toString checkTimer.timerConfig.OnCalendar)} = weekly
    case ${lib.escapeShellArg (inspect commands)} in
      *--read-data-subset=*) ;;
      *) echo 'the integrity check reads no pack data' >&2; exit 1 ;;
    esac

    python3 ${./dev-01-notes-copy-test.py} ${../../modules/nixos/dev-01-notes-copy.py}
    # It runs ahead of every backup, as the notes' owner, and can write nothing
    # but its own folder in the stage.
    test ${lib.escapeShellArg (toString notesCopy.wantedBy)} = restic-backups-dev-01-state.service
    test ${lib.escapeShellArg (toString notesCopy.before)} = restic-backups-dev-01-state.service
    test ${lib.escapeShellArg notesCopy.serviceConfig.User} = alex
    test ${lib.escapeShellArg notesCopy.serviceConfig.StateDirectory} = dev-01-state-backup/notes
    test ${lib.escapeShellArg notesCopy.serviceConfig.ProtectSystem} = strict

    # The generator is per machine (the set holds this host's keys, so the
    # password is not the fleet's) and renders three files from one prompt.
    test ${lib.escapeShellArg (toString (generator.share or false))} = ""
    test ${lib.escapeShellArg (toString (lib.attrNames generator.files))} = 'environment repository'
    # The password has a generator of its own, so renewing the Cellar secret
    # never mints a new one for an existing repository.
    test ${lib.escapeShellArg (toString (lib.attrNames passwordGenerator.files))} = password
    test ${lib.escapeShellArg (toString (passwordGenerator.prompts == { }))} = 1
    test ${lib.escapeShellArg (toString (generator.dependencies == [ ]))} = 1

    # Run the generator on a fixture add-on environment: the locator names the
    # bucket, the credential is never an argument, and a paste lacking a key
    # is refused without being quoted.
    prompts="$TMPDIR/prompts"; gen="$TMPDIR/gen"
    mkdir -p "$prompts" "$gen"
    printf '%s' '{"CELLAR_ADDON_HOST":"cellar.example","CELLAR_ADDON_KEY_ID":"id1","CELLAR_ADDON_KEY_SECRET":"s3cr3t"}' >"$prompts/cellar-env"
    export prompts
    out="$gen" ${pkgs.bash}/bin/bash -eu ${pkgs.writeText "dev-01-state-backup-generator" generator.script}
    test "$(cat "$gen/repository")" = 's3:https://cellar.example/tyrode-dev-01-state/v1'
    grep -Fx "AWS_ACCESS_KEY_ID='id1'" "$gen/environment"
    grep -Fx "AWS_SECRET_ACCESS_KEY='s3cr3t'" "$gen/environment"
    test ! -e "$gen/password"
    out="$gen" ${pkgs.bash}/bin/bash -eu ${pkgs.writeText "dev-01-state-backup-password" passwordGenerator.script}
    test "$(wc -c <"$gen/password")" = 65
    printf '%s' '{"CELLAR_ADDON_HOST":"cellar.example"}' >"$prompts/cellar-env"
    if out="$gen" ${pkgs.bash}/bin/bash -eu ${pkgs.writeText "dev-01-state-backup-generator-2" generator.script} 2>"$TMPDIR/refusal"; then
      echo 'the generator accepted an add-on environment without a credential' >&2; exit 1
    fi
    grep -Fq 'cellar-env lacks CELLAR_ADDON_KEY_ID' "$TMPDIR/refusal"

    mkdir "$out"
  ''
