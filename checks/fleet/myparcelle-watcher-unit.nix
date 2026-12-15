# The production watcher's unit on dev-01 must never be condition-skipped. A
# ConditionPathExists naming a credential that was retired (the Discord bot
# file, tyrode-dev/myParcelle#4484) made systemd skip every run silently from
# 2026-12-08 14:21Z: a skipped run is neither failed nor reported. Without the
# condition a missing input fails the run, which `systemctl --user --failed`
# lists and operator-alerts reports for every user manager.
{
  lib,
  pkgs,
  nixosConfigs,
}:
let
  config = nixosConfigs.dev-01.config;
  service = config.systemd.user.services.myparcelle-watcher;
  timer = config.systemd.user.timers.myparcelle-watcher;
in
assert lib.assertMsg (
  !(service.unitConfig ? ConditionPathExists) && !(timer.unitConfig ? ConditionPathExists)
) "myparcelle-watcher must not be condition-skipped: a missing input has to fail the run, visibly";
assert lib.assertMsg (lib.hasSuffix "scripts/watcher.ts" service.serviceConfig.ExecStart)
  "myparcelle-watcher must run scripts/watcher.ts";
assert lib.assertMsg (
  service.unitConfig.ConditionUser == config.atyrode.myparcelleDev.account
  && timer.unitConfig.ConditionUser == config.atyrode.myparcelleDev.account
) "myparcelle-watcher runs in the dev account's user manager only";
pkgs.runCommand "check-myparcelle-watcher-unit" { } "mkdir $out"
