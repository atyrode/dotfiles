# The alert scan's decision logic against a fake sender, and its wiring: only
# dev-01 and ci-01 declare the credential and the timer, each watches the
# other, and the credential reaches the unit as a systemd credential, never
# in the command line.
{
  lib,
  pkgs,
  nixosConfigs,
}:
let
  scan = name: nixosConfigs.${name}.config.systemd.services.operator-alerts;
  timer = name: nixosConfigs.${name}.config.systemd.timers.operator-alerts;
  generators = name: nixosConfigs.${name}.config.clan.core.vars.generators;
  hosts = [
    "dev-01"
    "ci-01"
  ];
  others = lib.filterAttrs (name: _: !(builtins.elem name hosts)) nixosConfigs;
  carries = c: (c.config.systemd.services or { }) ? operator-alerts;
  wired = lib.all (
    name:
    (generators name) ? operator-alerts
    && (generators name).operator-alerts.share
    && (timer name).timerConfig.OnUnitInactiveSec == "5min"
    && lib.hasPrefix "discord.json:/run/secrets/vars/operator-alerts/" (scan name)
    .serviceConfig.LoadCredential
    && !(lib.hasInfix "secrets" (scan name).serviceConfig.ExecStart)
  ) hosts;
  config =
    name:
    builtins.fromJSON (
      builtins.unsafeDiscardStringContext (
        builtins.readFile (lib.last (lib.splitString " " (scan name).serviceConfig.ExecStart))
      )
    );
in
assert lib.assertMsg wired
  "operator-alerts must be a shared credential plus a 5-minute timer on dev-01 and ci-01";
assert lib.assertMsg (lib.all (c: !(carries c)) (
  lib.attrValues others
)) "operator-alerts runs on dev-01 and ci-01 only";
assert lib.assertMsg (
  (builtins.elemAt (config "dev-01").peers 0).address == "ci-01.tyrode.dev"
  && (builtins.elemAt (config "ci-01").peers 0).address == "dev-01.tyrode.dev"
) "dev-01 and ci-01 must watch each other's sshd";
assert lib.assertMsg (
  map (u: u.name) (config "dev-01").urls == [
    "fleet"
    "admin"
    "PortalHub collector"
    "PortalHub storage"
  ]
  &&
    map (u: u.reason or null) (config "dev-01").urls == [
      null
      null
      "json"
      "json"
    ]
  && (config "ci-01").urls == [ ]
) "the public endpoints are probed from dev-01 only";
assert lib.assertMsg (
  (config "dev-01").wslReceipt.user == (import ../../fleet/hosts.nix).dev-01.username
  && lib.last (config "dev-01").wslReceipt.command == "--status"
  && !(config "ci-01" ? wslReceipt)
) "WSL receipt observations run only as the key owner on dev-01 and request only status";
pkgs.runCommand "check-operator-alerts" { nativeBuildInputs = [ pkgs.python3 ]; } ''
  python3 ${./operator-alerts-test.py} ${../../modules/nixos/operator-alerts.py} \
    ${../../modules/nixos/myparcelle-ci-wsl-report.sh}
  mkdir "$out"
''
