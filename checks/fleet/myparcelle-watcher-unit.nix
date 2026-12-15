# The production watcher's unit on dev-01 must fail loudly, never skip. A
# ConditionPathExists on a credential that was retired (the Discord bot file,
# tyrode-dev/myParcelle#4484) silenced it from 2026-12-08 14:21Z: a skipped
# oneshot never leaves inactive, so its timer was not re-armed and nothing
# reported it. A failed run is listed by `systemctl --user --failed`, which
# operator-alerts scans for every user manager.
{
  lib,
  pkgs,
  nixosConfigs,
}:
let
  config = nixosConfigs.dev-01.config;
  service = config.systemd.user.services.myparcelle-watcher;
  timer = config.systemd.user.timers.myparcelle-watcher;
  credentialChecks = lib.toList (service.serviceConfig.ExecStartPre or [ ]);
in
assert lib.assertMsg (
  !(service.unitConfig ? ConditionPathExists) && !(timer.unitConfig ? ConditionPathExists)
) "myparcelle-watcher must not be condition-skipped: a missing input has to fail the run, visibly";
assert lib.assertMsg (
  service.unitConfig.ConditionUser == config.atyrode.myparcelleDev.account
) "myparcelle-watcher runs in the dev account's user manager only";
assert lib.assertMsg (
  lib.length credentialChecks == 1
) "myparcelle-watcher needs exactly one ExecStartPre credential check";
pkgs.runCommand "check-myparcelle-watcher-unit" { } ''
  check=${lib.head credentialChecks}
  grep -q '/.config/myparcelle/tyrode-notify.env' "$check"
  if grep -rq 'discord-bot' "$check"; then
    echo "the watcher's credential check still names the retired Discord bot file" >&2
    exit 1
  fi
  # A missing credential exits non-zero, which is what makes the unit fail.
  if HOME=$TMPDIR/none sh "$check" 2>/dev/null; then
    echo "the credential check passed with no credential" >&2
    exit 1
  fi
  mkdir "$out"
''
