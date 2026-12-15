# The Clan pieces the WSL CI module reads in isolated NixOS tests: the var options, and the `fleet` WireGuard
# interface that Clan's wireguard service declares on the guest with dev-01 as its one peer (the module reads that
# peer's endpoint port and marks the interface). The tests run no tunnel: the declaration stays, its units do not, and
# a test that needs the link brings up its own.
{ lib, ... }:
let
  var =
    machine: generator: file:
    lib.removeSuffix "\n" (
      builtins.readFile (../../vars/per-machine + "/${machine}/${generator}/${file}/value")
    );
  controller = "dev-01";
  # Clan's wireguard service: the controller's endpoint on its default port.
  endpoint = "${controller}.${(import ../../fleet/machines/dev-01/address.nix).domain}:51820";
in
{
  options.clan.core.vars.generators = lib.mkOption {
    default = { };
    type = lib.types.attrsOf (
      lib.types.submodule (
        { name, ... }:
        let
          generator = name;
        in
        {
          freeformType = lib.types.attrsOf lib.types.anything;
          options.files = lib.mkOption {
            default = { };
            type = lib.types.attrsOf (
              lib.types.submodule (
                { name, ... }:
                {
                  freeformType = lib.types.attrsOf lib.types.anything;
                  options.path = lib.mkOption {
                    type = lib.types.str;
                    default = "/run/secrets/vars/${generator}/${name}";
                  };
                }
              )
            );
          };
        }
      )
    );
  };

  config = {
    networking.wireguard.interfaces.fleet = {
      privateKeyFile = "/run/secrets/vars/wireguard-keys-fleet/privatekey";
      peers = [
        {
          name = controller;
          publicKey = var controller "wireguard-keys-fleet" "publickey";
          inherit endpoint;
          allowedIPs = [ ];
        }
      ];
    };
    systemd.services."wireguard-fleet".enable = false;
    systemd.services."wireguard-fleet-peer-${controller}".enable = false;
  };
}
