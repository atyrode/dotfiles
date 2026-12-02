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
  generator = clanMachine.clan.core.vars.generators.dev-01-state-backup;
  commands = lib.concatStringsSep "\n" (
    lib.toList service.serviceConfig.ExecStart ++ lib.toList checkService.serviceConfig.ExecStart
  );
in
pkgs.runCommand "check-dev-01-state-backup"
  {
    nativeBuildInputs = [
      pkgs.jq
      pkgs.restic
    ];
  }
  ''
    # The credential cannot delete, so nothing the jobs run may need to: no
    # forget, prune, unlock or init, and no lock to release.
    commands=${lib.escapeShellArg (inspect commands)}
    case "$commands" in
      *" forget "*|*" prune "*|*" unlock"*|*" init"*|*" rewrite "*)
        echo 'a state-backup job issues a repository-changing command' >&2; exit 1 ;;
    esac
    for job in backup check; do
      printf '%s\n' "$commands" | grep -F " $job " | grep -Fq -e '--no-lock' ||
        { echo "restic $job takes a lock, which releasing needs delete for" >&2; exit 1; }
    done
    test ${lib.escapeShellArg (toString (backup.pruneOpts == [ ]))} = 1
    test ${lib.escapeShellArg (toString backup.initialize)} = ""

    test ${lib.escapeShellArg (toString timer.timerConfig.OnCalendar)} = hourly
    test ${lib.escapeShellArg (toString timer.timerConfig.Persistent)} = 1
    test ${lib.escapeShellArg (toString checkTimer.timerConfig.OnCalendar)} = weekly
    case ${lib.escapeShellArg (inspect commands)} in
      *--read-data-subset=*) ;;
      *) echo 'the integrity check reads no pack data' >&2; exit 1 ;;
    esac

    # The generator is per machine (the set holds this host's keys, so the
    # password is not the fleet's) and renders three files from one prompt.
    test ${lib.escapeShellArg (toString (generator.share or false))} = ""
    test ${lib.escapeShellArg (toString (lib.attrNames generator.files))} = 'environment password repository'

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
    test "$(wc -c <"$gen/password")" = 65
    printf '%s' '{"CELLAR_ADDON_HOST":"cellar.example"}' >"$prompts/cellar-env"
    if out="$gen" ${pkgs.bash}/bin/bash -eu ${pkgs.writeText "dev-01-state-backup-generator-2" generator.script} 2>"$TMPDIR/refusal"; then
      echo 'the generator accepted an add-on environment without a credential' >&2; exit 1
    fi
    grep -Fq 'cellar-env lacks CELLAR_ADDON_KEY_ID' "$TMPDIR/refusal"

    mkdir "$out"
  ''
