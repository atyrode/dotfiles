# The agents' GitHub token broker: its behaviour against a fake GitHub
# (./github-agent-broker-test.py), and its wiring on dev-01: the App key is
# readable by the broker's own user alone, the sockets by the operator alone,
# the key never in a command line, nothing runs before the App's Client ID is
# set, and no other host carries any of it.
{
  lib,
  pkgs,
  nixosConfigs,
}:
let
  dev = nixosConfigs.dev-01;
  withApp = dev.extendModules {
    modules = [ { atyrode.githubAgentBroker.clientId = "Iv23liCheck"; } ];
  };
  inherit (withApp.config.systemd) services sockets;
  service = services.github-agent-broker;
  socket = sockets.github-agent-broker-tyrode-dev;
  key = dev.config.clan.core.vars.generators.github-agent-app;
  operator = (import ../../fleet/hosts.nix).dev-01.username;
  others = lib.filterAttrs (name: _: name != "dev-01") nixosConfigs;
  config = builtins.fromJSON (
    builtins.unsafeDiscardStringContext (
      builtins.readFile (lib.last (lib.splitString " " service.serviceConfig.ExecStart))
    )
  );
  python = pkgs.python3.withPackages (p: [ p.cryptography ]);
in
assert lib.assertMsg (
  !key.share
  && key.prompts.private-key.type == "multiline-hidden"
  && key.files.private-key.owner == "gh-broker"
  && key.files.private-key.mode == "0400"
) "the App key is a per-machine prompted var, 0400 for gh-broker alone";
assert lib.assertMsg (
  !(dev.config.environment.etc ? "github-agent-broker/owners")
  && withApp.config.environment.etc."github-agent-broker/owners".text == "tyrode-dev\n"
) "the agents' gh learns the enrolled accounts from /etc, once the App exists";
assert lib.assertMsg (
  !(dev.config.systemd.services ? github-agent-broker)
  && !(dev.config.systemd.sockets ? github-agent-broker-tyrode-dev)
) "no broker runs before the App's Client ID is set";
assert lib.assertMsg (
  service.serviceConfig.User == "gh-broker"
  && service.serviceConfig.NoNewPrivileges
  && service.serviceConfig.ProtectHome
  && !(lib.hasInfix "secrets" service.serviceConfig.ExecStart)
  && config.keyFile == "/run/secrets/vars/github-agent-app/private-key"
  && config.clientId == "Iv23liCheck"
) "the broker runs as gh-broker and reads the key by path, never from its command line";
assert lib.assertMsg (
  socket.socketConfig.ListenStream == "/run/github-agent-broker/tyrode-dev.sock"
  && socket.socketConfig.FileDescriptorName == "tyrode-dev"
  && socket.socketConfig.Service == "github-agent-broker.service"
  && service.serviceConfig.Sockets == [ "github-agent-broker-tyrode-dev.socket" ]
  && socket.socketConfig.SocketUser == operator
  && socket.socketConfig.SocketMode == "0600"
  && socket.unitConfig.ConditionPathExists == config.keyFile
) "one socket per account, the operator's alone, and none without the key";
assert lib.assertMsg (lib.all (
  c: !(c.config.clan.core.vars.generators ? github-agent-app) && !(c.config.users.users ? gh-broker)
) (lib.attrValues others)) "only dev-01 holds the agents' App key";
pkgs.runCommand "check-github-agent-broker" { } ''
  ${python}/bin/python3 ${./github-agent-broker-test.py} ${../../modules/nixos/github-agent-broker.py}
  mkdir "$out"
''
