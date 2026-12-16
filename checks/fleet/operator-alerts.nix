# The alert scan's decision logic against a fake sender, and its wiring: only
# dev-01 and the CI hosts declare the credential and the timer, dev-01 watches
# every CI host and each CI host watches dev-01, and the credential reaches
# the unit as a systemd credential, never in the command line.
{
  lib,
  pkgs,
  nixosConfigs,
}:
let
  scan = name: nixosConfigs.${name}.config.systemd.services.operator-alerts;
  timer = name: nixosConfigs.${name}.config.systemd.timers.operator-alerts;
  generators = name: nixosConfigs.${name}.config.clan.core.vars.generators;
  ciHosts = import ../../fleet/ci-hosts.nix;
  hosts = [ "dev-01" ] ++ ciHosts;
  others = lib.filterAttrs (name: _: !(builtins.elem name hosts)) nixosConfigs;
  carries = c: (c.config.systemd.services or { }) ? operator-alerts;
  wired = lib.all (
    name:
    (generators name) ? operator-alerts
    && !(generators name).operator-alerts.share
    && (timer name).timerConfig.OnUnitInactiveSec == "5min"
    && lib.hasPrefix "private-key:/run/secrets/vars/operator-alerts/" (scan name)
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
  "operator-alerts must be a per-machine signing key plus a 5-minute timer on dev-01 and the CI hosts";
assert lib.assertMsg (lib.all (c: !(carries c)) (
  lib.attrValues others
)) "operator-alerts runs on dev-01 and the CI hosts only";
assert lib.assertMsg (
  map (p: p.address) (config "dev-01").peers == map (name: "${name}.tyrode.dev") ciHosts
  && lib.all (name: map (p: p.address) (config name).peers == [ "dev-01.tyrode.dev" ]) ciHosts
) "dev-01 must watch every CI host's sshd and each CI host dev-01's";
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
  && lib.all (name: (config name).urls == [ ]) ciHosts
) "the public endpoints are probed from dev-01 only";
assert lib.assertMsg (
  (config "dev-01").wslReceipt.user == (import ../../fleet/hosts.nix).dev-01.username
  && lib.last (config "dev-01").wslReceipt.command == "--status"
  && lib.all (name: !(config name ? wslReceipt)) ciHosts
) "WSL receipt observations run only as the key owner on dev-01 and request only status";
assert lib.assertMsg (
  (config "dev-01").wslController.directory == builtins.dirOf (config "dev-01").wslPending.file
  && lib.hasSuffix "/.local/state/myparcelle-wsl-autoscale" (config "dev-01").wslController.directory
  && lib.all (name: !(config name ? wslController)) ciHosts
) "the controller check reads the autoscaler's state directory on dev-01 only";
assert lib.assertMsg (
  (config "dev-01").fleetEnrollment.user == (import ../../fleet/hosts.nix).dev-01.username
  &&
    map (h: h.hostname) (config "dev-01").fleetEnrollment.hosts
    == map (name: "${name}.tyrode.dev") hosts
  && lib.all (name: !(config name ? fleetEnrollment)) ciHosts
) "dev-01 alone compares itself and every CI host with Fleet's host list";
pkgs.runCommand "check-operator-alerts"
  { nativeBuildInputs = [ (pkgs.python3.withPackages (p: [ p.cryptography ])) ]; }
  ''
    python3 ${./operator-alerts-test.py} ${../../modules/nixos/operator-alerts.py} \
      ${../../modules/nixos/myparcelle-ci-wsl-report.sh}
    mkdir "$out"
  ''
