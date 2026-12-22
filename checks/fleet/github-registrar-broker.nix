# The CI hosts' runner registrar on dev-01 (modules/nixos/github-registrar-broker.nix):
# its behaviour against a fake GitHub (./github-registrar-broker-test.py: names pinned
# to the caller's host, labels from the broker's configuration, a foreign name or
# runner ID refused, the group's confinement read back, the hourly cap), and its
# wiring: dev-01 as declared serves ci-02 and ci-03 (with the
# prompted `github-registrar-app` generator, 0400 for `gh-registrar`), nothing at all
# when `appKeyFile` is null nor on any other host, and once all CI hosts are listed,
# one account, one socket and one forced command per CI host, from that host's own
# addresses, registering with the labels the CI host's own runner units mint with.
# ./github-registrar-broker-vm.nix runs the real service and sshd on a VM.
{
  lib,
  pkgs,
  nixosConfigs,
}:
let
  ciHosts = import ../../fleet/ci-hosts.nix;
  dev = nixosConfigs.dev-01;
  addressOf = name: import (../../fleet/machines + "/${name}/address.nix");
  key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICheckCheckCheckCheckCheckCheckCheckCheckChe registrar-fixture";
  keyFile = "/run/secrets/vars/github-registrar-app/private-key";
  off = dev.extendModules {
    modules = [
      {
        atyrode.githubRegistrarBroker = {
          appKeyFile = lib.mkForce null;
          clientId = lib.mkForce null;
        };
      }
    ];
  };
  enabled = dev.extendModules {
    modules = [
      {
        atyrode.githubRegistrarBroker = {
          appKeyFile = lib.mkForce keyFile;
          clientId = lib.mkForce "123456";
          hosts = lib.mkForce (
            lib.genAttrs ciHosts (_: {
              publicKey = key;
            })
          );
        };
      }
    ];
  };
  withoutId = dev.extendModules {
    modules = [
      {
        atyrode.githubRegistrarBroker = {
          appKeyFile = lib.mkForce keyFile;
          clientId = lib.mkForce null;
          hosts = lib.mkForce (
            lib.genAttrs ciHosts (_: {
              publicKey = key;
            })
          );
        };
      }
    ];
  };
  withoutKeys = dev.extendModules {
    modules = [
      {
        atyrode.githubRegistrarBroker = {
          appKeyFile = lib.mkForce keyFile;
          clientId = lib.mkForce "123456";
          hosts = lib.mkForce (
            lib.genAttrs ciHosts (_: {
              publicKey = null;
            })
          );
        };
      }
    ];
  };
  appGenerator = dev.config.clan.core.vars.generators.github-registrar-app;
  failing = c: map (a: a.message) (lib.filter (a: !a.assertion) c.config.assertions);

  configOf =
    c:
    builtins.fromJSON (
      builtins.unsafeDiscardStringContext (
        builtins.readFile (
          lib.last (
            lib.splitString " " c.config.systemd.services.github-registrar-broker.serviceConfig.ExecStart
          )
        )
      )
    );
  config = configOf enabled;
  agentsConfigOf =
    c:
    builtins.fromJSON (
      builtins.unsafeDiscardStringContext (
        builtins.readFile (
          lib.last (lib.splitString " " c.config.systemd.services.github-agent-broker.serviceConfig.ExecStart)
        )
      )
    );
  registrarOf = name: lib.findFirst (r: r.host == name) null config.registrars;
  accountOf = name: enabled.config.users.users."ci-reg-${name}";
  socketOf = name: enabled.config.systemd.sockets."github-registrar-broker-${name}";

  # What a CI host's own runner units mint with, slot by slot (ci-host-slot-capacity.nix reads them so too).
  prefix = "myparcelle-ci-runner-";
  mintedBy =
    name:
    lib.mapAttrs'
      (
        unit: service:
        lib.nameValuePair (lib.removePrefix prefix unit) (
          builtins.fromJSON (
            lib.removeSuffix "'" (
              lib.removePrefix "'" (
                builtins.unsafeDiscardStringContext (
                  lib.last (lib.splitString " " (builtins.elemAt service.serviceConfig.ExecStartPre 2))
                )
              )
            )
          )
        )
      )
      (lib.filterAttrs (unit: _: lib.hasPrefix prefix unit) nixosConfigs.${name}.config.systemd.services);
  sameLabels = lib.all (name: (registrarOf name).slots == mintedBy name) ciHosts;

  others = lib.filterAttrs (name: _: name != "dev-01") nixosConfigs;
  python = pkgs.python3.withPackages (p: [ p.cryptography ]);
in
assert lib.assertMsg
  (
    !(off.config.systemd.services ? github-registrar-broker)
    && !(lib.any (name: off.config.systemd.sockets ? "github-registrar-broker-${name}") ciHosts)
    && !(off.config.users.users ? gh-registrar)
    && !(lib.any (
      name: off.config.users.users ? "ci-reg-${name}" || off.config.users.groups ? "ci-reg-${name}"
    ) ciHosts)
    && !(lib.any (u: lib.hasPrefix "ci-reg-" u) (
      map (entry: lib.head (lib.splitString "@" entry)) off.config.services.openssh.settings.AllowUsers
    ))
    && !(lib.hasInfix "ci-reg-" off.config.services.openssh.extraConfig)
    && !(off.config.clan.core.vars.generators ? github-registrar-app)
    && off.config.atyrode.githubRegistrarBroker.appKeyFile == null
  )
  "no CI registrar when appKeyFile is null: no service, socket, account, group, sshd rule or generator";
assert lib.assertMsg
  (
    dev.config.atyrode.githubRegistrarBroker.appKeyFile == keyFile
    && dev.config.atyrode.githubRegistrarBroker.clientId == "Iv23liGkGCoubQ1MuT2S"
    &&
      lib.attrNames dev.config.atyrode.githubRegistrarBroker.hosts == [
        "ci-02"
        "ci-03"
      ]
    && !appGenerator.share
    && appGenerator.prompts.private-key.type == "multiline-hidden"
    && appGenerator.files.private-key.secret
    && appGenerator.files.private-key.owner == "gh-registrar"
    && appGenerator.files.private-key.group == "gh-registrar"
    && appGenerator.files.private-key.mode == "0400"
    && dev.config.users.users ? ci-reg-ci-02
    && dev.config.users.users ? ci-reg-ci-03
    && !(dev.config.users.users ? ci-reg-ci-01)
    && dev.config.systemd.sockets ? github-registrar-broker-ci-02
    && dev.config.systemd.sockets ? github-registrar-broker-ci-03
    && !(dev.config.systemd.sockets ? github-registrar-broker-ci-01)
    && failing dev == [ ]
  )
  "dev-01 as declared serves ci-02 and ci-03, not ci-01, with the prompted github-registrar-app key";
assert lib.assertMsg (lib.all (
  c:
  !(c.config.systemd.services ? github-registrar-broker)
  && !(c.config.users.users ? gh-registrar)
  && !(c.config.clan.core.vars.generators ? github-registrar-app)
) (lib.attrValues others)) "no other host carries the registrar";
assert lib.assertMsg (
  failing withoutId
  == [ "githubRegistrarBroker.appKeyFile is set, but not the registrar App's clientId" ]
  && lib.length (failing withoutKeys) == 1
  && lib.hasPrefix "the CI registrar needs each host's key" (lib.head (failing withoutKeys))
  && failing enabled == [ ]
) "naming the key without the App's ID, or without each host's SSH key, is refused";
assert lib.assertMsg (
  enabled.config.users.users.gh-registrar.isSystemUser
  && enabled.config.users.users.gh-registrar.group == "gh-registrar"
  && enabled.config.systemd.services.github-registrar-broker.serviceConfig.User == "gh-registrar"
  && enabled.config.systemd.services.github-registrar-broker.serviceConfig.NoNewPrivileges
  && enabled.config.systemd.services.github-registrar-broker.serviceConfig.ProtectHome
  && !(lib.hasInfix "secrets" enabled.config.systemd.services.github-registrar-broker.serviceConfig.ExecStart)
  && config.keyFile == keyFile
  && config.clientId == "123456"
  && config.agentSockets == false
  &&
    config.owners == {
      tyrode-dev = [ "myParcelle" ];
    }
) "the registrar is its own service and user, reading the key by path, serving no agent";
assert lib.assertMsg (
  enabled.config.systemd.services.github-registrar-broker.serviceConfig.Sockets
  == map (name: "github-registrar-broker-${name}.socket") ciHosts
  && !(enabled.config.systemd.services ? github-agent-broker-registrar)
  # The agents' broker keeps its own sockets, key and routes, with no registrar in its configuration.
  &&
    enabled.config.systemd.services.github-agent-broker.serviceConfig.ExecStart
    == dev.config.systemd.services.github-agent-broker.serviceConfig.ExecStart
  && !(agentsConfigOf enabled ? registrars)
  && !(lib.any (s: lib.hasInfix "registrar" s) (
    lib.attrNames (
      lib.filterAttrs (n: _: lib.hasPrefix "github-agent-broker-" n) enabled.config.systemd.sockets
    )
  ))
) "the agents' broker and its sockets are untouched by the registrar";
assert lib.assertMsg (lib.all
  (
    name:
    let
      socket = socketOf name;
      registrar = registrarOf name;
    in
    socket.socketConfig.ListenStream == "/run/github-registrar-broker/registrar-${name}.sock"
    && socket.socketConfig.FileDescriptorName == "registrar-${name}"
    && socket.socketConfig.Service == "github-registrar-broker.service"
    && socket.socketConfig.SocketUser == "ci-reg-${name}"
    && socket.socketConfig.SocketMode == "0600"
    && socket.unitConfig.ConditionPathExists == keyFile
    && registrar.socket == "registrar-${name}"
    && registrar.callerUser == "ci-reg-${name}"
    && registrar.group == "ci-hosts"
    && registrar.owner == "tyrode-dev"
    && registrar.repositoryId == 1244832303
    && registrar.requestsPerHour == 600
    && registrar.confinedFor == 60
  )
  ciHosts
) "one socket per CI host, its account's alone, for the ci-hosts group, 600 requests an hour";
assert lib.assertMsg
  (lib.all (
    name:
    let
      account = accountOf name;
      address = addressOf name;
      entry = lib.head account.openssh.authorizedKeys.keys;
    in
    account.isSystemUser
    && lib.length account.openssh.authorizedKeys.keys == 1
    && lib.hasPrefix ''restrict,from="${address.ipv4},${address.ipv6}",command="/nix/store/'' entry
    && lib.hasSuffix ''/bin/ci-registrar-${name}" ${key}'' entry
    && lib.elem "ci-reg-${name}@${address.ipv4}" enabled.config.services.openssh.settings.AllowUsers
    && lib.elem "ci-reg-${name}@${address.ipv6}" enabled.config.services.openssh.settings.AllowUsers
    && lib.hasInfix "Match User ci-reg-${name}\n  ForceCommand /nix/store/" enabled.config.services.openssh.extraConfig
    && lib.hasInfix "/bin/ci-registrar-${name}\n  DisableForwarding yes\n  PermitTTY no\n  PermitUserRC no\n" enabled.config.services.openssh.extraConfig
  ) ciHosts)
  "each account: its host's key alone, from its host's two addresses, one forced command, no TTY or forwarding";
assert lib.assertMsg (
  # Slot by slot, the labels the broker registers with are those the CI host's own units mint with; ci-03 has no slot 4.
  sameLabels
  && !((registrarOf "ci-03").slots ? "4")
  && (registrarOf "ci-01").slots ? "4"
  &&
    (registrarOf "ci-01").releaseFirst.slots == [
      1
      2
      3
    ]
  &&
    lib.all (label: !(lib.hasPrefix "ci-01" label) && label != "ci-compare")
      (registrarOf "ci-01").releaseFirst.labels
) "the broker's labels come from the host's own slot lists, the release-first set apart";
pkgs.runCommand "check-github-registrar-broker"
  {
    nativeBuildInputs = [ pkgs.python3 ];
  }
  ''
    ${python}/bin/python3 ${./github-registrar-broker-test.py} ${../../modules/nixos/github-agent-broker.py} ${./github-registrar-broker-fake.py}
    mkdir "$out"
  ''
