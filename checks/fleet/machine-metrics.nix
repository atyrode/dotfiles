# The machine-metrics collector's measures and signature (./machine-metrics-test.py), and its wiring: dev-01, the CI
# hosts and WSL each post once a minute with their own key id and Clan key, only dev-01 reads the CI-status relay, and
# the key reaches the unit as a path, never in the command line.
{
  lib,
  pkgs,
  nixosConfigs,
}:
let
  hosts = [
    "dev-01"
    "wsl"
  ]
  ++ import ../../fleet/ci-hosts.nix;
  service = name: nixosConfigs.${name}.config.systemd.services.machine-metrics;
  config =
    name:
    builtins.fromJSON (
      builtins.unsafeDiscardStringContext (
        builtins.readFile (lib.last (lib.splitString " " (service name).serviceConfig.ExecStart))
      )
    );
  others = lib.filterAttrs (name: _: !(builtins.elem name hosts)) nixosConfigs;
in
assert lib.assertMsg
  (lib.all (
    name:
    let
      c = config name;
    in
    c.host == name
    && c.keyId == "${name}-metrics"
    && c.endpoint == "https://admin.tyrode.dev/api/machines/ingest"
    && c.signingKeyFile == "/run/secrets/vars/machine-metrics/private-key"
    && nixosConfigs.${name}.config.systemd.timers.machine-metrics.timerConfig.OnCalendar == "*:*:30"
    && nixosConfigs.${name}.config.clan.core.vars.generators ? machine-metrics
    && builtins.pathExists ../../vars/per-machine/${name}/machine-metrics/public-key/value
  ) hosts)
  "machine-metrics must post once a minute from dev-01, the CI hosts and WSL, each with its own key";
assert lib.assertMsg (lib.all (c: !((c.config.systemd.services or { }) ? machine-metrics)) (
  lib.attrValues others
)) "machine-metrics runs on dev-01, the CI hosts and WSL only";
assert lib.assertMsg (lib.all (
  name: (config name) ? relayStatus == (name == "dev-01")
) hosts) "only dev-01 reads the CI-status relay";
pkgs.runCommand "check-machine-metrics"
  { nativeBuildInputs = [ (pkgs.python3.withPackages (p: [ p.cryptography ])) ]; }
  ''
    python3 ${./machine-metrics-test.py} ${../../modules/nixos/machine-metrics.py}
    mkdir "$out"
  ''
