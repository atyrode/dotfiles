# dev-01 reports its tunnels, its Tern workspace and its main units to the
# admin's fleet page through the fleet reporter (input `fleet-reporter`,
# option set `services.fleet-status`). Every value is read from this
# repository: the Tern workspace's account, binary and environment from its
# own daemon unit, the tunnels and their peers from the files and Clan vars
# that configure them, the units from the modules that declare them.
#
# Rehearsal: the same units collect, assemble, validate and sign with a
# throwaway key, the sender has no network, and nothing is sent;
# `fleet-status-rehearsal-result` prints the verdict. Normal sending is the
# one change that removes `rehearsal`, once the signing key exists at
# `signingKeyFile` and its public half is registered with the admin (see
# docs/hosts.md). The endpoint, key id and key path are set already so that
# rehearsal runs with the masks normal sending will have.
{
  config,
  hostId,
  lib,
  ...
}:
let
  workspace = import ../../fleet/tern-workspace.nix;
  macTern = import ../../fleet/mac-tern-host.nix;
  overlay = macTern.interface;

  daemon = config.systemd.services.tern-workspace-daemon;
  ternBinary = lib.removeSuffix " daemon" daemon.serviceConfig.ExecStart;

  # Clan's overlay names no peer: its keys are the public vars Clan reads.
  publicVar =
    machine: generator: file:
    lib.trim (builtins.readFile (../../vars/per-machine + "/${machine}/${generator}/${file}/value"));
  overlayKeyPath = machine: ../../vars/per-machine + "/${machine}/wireguard-keys-${overlay}";
  overlayMachines = builtins.filter (machine: builtins.pathExists (overlayKeyPath machine)) (
    builtins.attrNames (builtins.readDir ../../vars/per-machine)
  );
  overlayNames = lib.listToAttrs (
    map (
      machine: lib.nameValuePair (publicVar machine "wireguard-keys-${overlay}" "publickey") machine
    ) overlayMachines
  );
  overlayPeers =
    lib.listToAttrs (
      map (
        peer:
        lib.nameValuePair peer.publicKey {
          name =
            overlayNames.${peer.publicKey}
              or (throw "fleet-status: no machine owns the ${overlay} peer key ${peer.publicKey}");
        }
      ) config.networking.wireguard.interfaces.${overlay}.peers
    )
    # The Windows workstation is a runtime peer of the overlay (mac-tern-fleet.nix).
    // {
      ${macTern.clientWireGuardPublicKey}.name = "windows";
    };

  ternPeers = lib.filterAttrs (_: peer: peer.publicKey != null) workspace.peers;
in
{
  services.fleet-status = {
    enable = true;
    rehearsal = true;

    endpoint = "https://admin.tyrode.dev/api/fleet-status/ingest";
    host = hostId;
    keyId = "${hostId}-1";
    # Made on this machine, never in the store or the repository (docs/hosts.md).
    signingKeyFile = "/var/lib/fleet-status/signing-key";

    # The owner's choice for this machine: session names and the device
    # labels clients report are sent (the admin must list the key id in
    # FLEET_INGEST_SESSION_NAME_KEYS, or it refuses every snapshot).
    sessionNames = "names";

    # Machine and service facts come from the fleet's separate inventory; the
    # reporter keeps the tunnels and the Tern host. These two are the only
    # units this repository singles out on dev-01: SSH is protected
    # (fleet/service-protection.json) and the workspace daemon is its one
    # declared session owner (X-Atyrode-SessionOwner).
    systemUnits = [
      "sshd"
      "tern-workspace-daemon"
    ];

    ternHosts.workspace = {
      user = daemon.serviceConfig.User;
      binary = ternBinary;
      environment = {
        inherit (daemon.environment)
          HOME
          NIX_LD
          NIX_LD_LIBRARY_PATH
          TERN_CONFIG_DIR
          TERN_DAEMON_SOCKET
          XDG_RUNTIME_DIR
          ;
      };
      # The binary and the daemon's state live under /var/lib, not /home.
      readsHome = false;
    };

    peerTable = {
      wireguard = {
        ${workspace.interface} = lib.mapAttrs' (
          name: peer: lib.nameValuePair peer.publicKey { inherit name; }
        ) ternPeers;
        ${overlay} = overlayPeers;
      };
      overlay = lib.mapAttrs' (name: peer: lib.nameValuePair peer.address name) workspace.peers;
    };

    denyAddresses = [
      "${publicVar hostId "wireguard-network-${overlay}" "prefix"}::/56"
      "${workspace.serverAddress}/32"
    ]
    ++ lib.mapAttrsToList (_: peer: "${peer.address}/32") workspace.peers;
  };

  # The key's own directory, root-only; the module hides it from the sender.
  systemd.tmpfiles.rules = [ "d /var/lib/fleet-status 0700 root root -" ];
}
