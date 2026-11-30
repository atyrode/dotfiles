# The fleet reporter runs on dev-01 only, in rehearsal, with values read from
# this repository: the tunnels it reports are the ones dev-01 configures, the
# Tern workspace host is the account and binary of the real daemon, and every
# reported unit exists. Turning rehearsal off is one option and still
# satisfies the reporter's own assertions.
{
  lib,
  pkgs,
  nixosConfigs,
}:
let
  dev = nixosConfigs.dev-01;
  inherit (dev) config;
  cfg = config.services.fleet-status;
  daemon = config.systemd.services.tern-workspace-daemon;
  workspace = import ../../fleet/tern-workspace.nix;
  overlay = (import ../../fleet/mac-tern-host.nix).interface;

  # Only a failing assertion's message is read: some modules' messages do not
  # evaluate when their assertion holds.
  failing = c: map (a: a.message) (builtins.filter (a: !a.assertion) c.assertions);

  sending =
    (dev.extendModules { modules = [ { services.fleet-status.rehearsal = lib.mkForce false; } ]; })
    .config;

  others = lib.filterAttrs (name: _: name != "dev-01") nixosConfigs;
  reporterOff = c: !((c.services or { }) ? fleet-status) || !c.services.fleet-status.enable;

  host = cfg.ternHosts.workspace;
  units = map (lib.removeSuffix ".service") cfg.systemUnits;
in
assert lib.assertMsg (cfg.enable && cfg.rehearsal) "dev-01 runs the fleet reporter in rehearsal";
assert lib.assertMsg (
  failing config == [ ]
) "fleet-status assertions fail on dev-01: ${toString (failing config)}";
assert lib.assertMsg (
  failing sending == [ ]
) "fleet-status assertions fail with rehearsal off: ${toString (failing sending)}";
assert lib.assertMsg (lib.all (c: reporterOff c.config) (
  builtins.attrValues others
)) "only dev-01 runs the fleet reporter";
assert lib.assertMsg (
  cfg.host == "dev-01" && cfg.endpoint == "https://admin.tyrode.dev/api/fleet-status/ingest"
) "dev-01 reports as itself to the admin's ingest route";
assert lib.assertMsg (
  lib.sort builtins.lessThan (builtins.attrNames cfg.peerTable.wireguard)
  == lib.sort builtins.lessThan [
    overlay
    workspace.interface
  ]
  && config.networking.wireguard.interfaces ? ${overlay}
  && config.systemd.services ? "wireguard-${workspace.interface}"
) "the reported tunnels are the ones dev-01 configures";
assert lib.assertMsg (
  lib.length (builtins.attrNames cfg.peerTable.wireguard.${overlay})
  == lib.length config.networking.wireguard.interfaces.${overlay}.peers + 1
) "every overlay peer, and the Windows runtime peer, is named";
assert lib.assertMsg (
  host.user == daemon.serviceConfig.User
  && daemon.serviceConfig.ExecStart == "${host.binary} daemon"
  && host.environment.TERN_DAEMON_SOCKET == daemon.environment.TERN_DAEMON_SOCKET
  && !(lib.hasPrefix "/home/" host.binary)
  && !host.readsHome
) "the Tern collector runs as the workspace daemon's account, with its binary and socket";
assert lib.assertMsg (lib.all (
  unit: config.systemd.services ? ${unit}
) units) "every reported unit is declared on dev-01: ${toString units}";
assert lib.assertMsg (
  builtins.elem "d /var/lib/fleet-status 0700 root root -" config.systemd.tmpfiles.rules
  && builtins.dirOf cfg.signingKeyFile == "/var/lib/fleet-status"
) "the signing key's directory is declared root-only";
pkgs.runCommand "check-fleet-status" { } ''
  touch "$out"
''
