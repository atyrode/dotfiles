# The declared fleet has no reader. Exercise the opt-in with a fixture public
# key and run the actual packaged broker against the Python check's local API.
{
  lib,
  pkgs,
  nixosConfigs,
}:
let
  dev = nixosConfigs.dev-01;
  ciHosts = import ../../fleet/ci-hosts.nix;
  address = import ../../fleet/machines/ci-01/address.nix;
  key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICheckCheckCheckCheckCheckCheckCheckCheckChe fixture";
  keyFile = "/run/secrets/vars/github-release-read-app/private-key";
  withReader =
    publicKey:
    (dev.extendModules {
      modules = [
        {
          atyrode.githubReleaseRead = {
            clientId = "4711";
            inherit publicKey;
          };
        }
      ];
    }).config;
  enabled = withReader key;
  withoutKey = withReader null;
  disabled =
    machine:
    let
      c = machine.config;
      ssh = c.services.openssh;
      allowed = ssh.settings.AllowUsers or null;
    in
    !(c.clan.core.vars.generators ? github-release-read-app)
    && !(c.systemd.services ? github-release-read)
    && !(c.systemd.sockets ? github-release-read)
    && !(c.users.users ? gh-release-read)
    && !(c.users.users ? ci-read-ci-01)
    && !(c.users.groups ? gh-release-read)
    && !(c.users.groups ? ci-read-ci-01)
    && !(lib.hasInfix "ci-read-ci-01" ssh.extraConfig)
    && !(lib.isList allowed && lib.any (lib.hasPrefix "ci-read-") allowed);

  generator = enabled.clan.core.vars.generators.github-release-read-app;
  secret = generator.files.private-key;
  service = enabled.systemd.services.github-release-read.serviceConfig;
  socket = enabled.systemd.sockets.github-release-read;
  account = enabled.users.users.ci-read-ci-01;
  keys = account.openssh.authorizedKeys.keys;
  forced = lib.elemAt (lib.splitString "\"" (lib.head keys)) 3;
  ssh = enabled.services.openssh;
  keyType = dev.options.atyrode.githubReleaseRead.publicKey.type;
  start = lib.splitString " " service.ExecStart;
  broker = lib.head start;
  config = builtins.fromJSON (
    builtins.unsafeDiscardStringContext (builtins.readFile (lib.last start))
  );
  python = pkgs.python3.withPackages (p: [ p.cryptography ]);
in
assert lib.assertMsg (
  dev.config.atyrode.githubReleaseRead.clientId == null
  && lib.all disabled (lib.attrValues nixosConfigs)
  && lib.all (
    name:
    let
      c = nixosConfigs.${name}.config;
      release = c.myparcelle.ciHost.releaseFirst;
    in
    release.mode == "off"
    && !release.readAccess
    && release.readCommand == null
    && !(c.clan.core.vars.generators ? myparcelle-ci-release-read)
  ) ciHosts
) "no shipped machine declares the release reader or CI access to it";
assert lib.assertMsg (
  lib.all (a: a.assertion) enabled.assertions
  && lib.any (
    a: !a.assertion && lib.hasPrefix "githubReleaseRead requires" a.message
  ) withoutKey.assertions
  && !(keyType.check "restrict ${key}")
  && !(keyType.check "${key}\n${key}")
) "enabling the reader needs exactly one bare public key from ci-01";
assert lib.assertMsg (
  !generator.share
  && generator.prompts.private-key.type == "multiline-hidden"
  && secret.secret
  && secret.owner == "gh-release-read"
  && secret.group == "gh-release-read"
  && secret.mode == "0400"
  && enabled.users.users.gh-release-read.isSystemUser
  && enabled.users.users.gh-release-read.group == "gh-release-read"
  && service.User == "gh-release-read"
  && service.Group == "gh-release-read"
  && service.NoNewPrivileges
  && service.ProtectHome
  && !(lib.hasInfix "secrets" service.ExecStart)
  && lib.hasSuffix "/libexec/atyrode/github-agent-broker" broker
  && config.keyFile == keyFile
  && config.clientId == "4711"
  && config.api == "https://api.github.com"
  && config.upstreams == { "api.github.com" = config.api; }
  && config.owners == { tyrode-dev = [ "myParcelle" ]; }
  && config.floor.reserve == 1000
  && !config.agentSockets
  && !(config ? reviewer || config ? pcPool || config ? registrars)
  && !(enabled.systemd.services ? github-registrar-broker)
  &&
    enabled.systemd.services.github-agent-broker.serviceConfig.ExecStart
    == dev.config.systemd.services.github-agent-broker.serviceConfig.ExecStart
) "only the reader process gets the App key; the agents and registrars are independent";
assert lib.assertMsg (
  service.Sockets == [ "github-release-read.socket" ]
  && socket.unitConfig.ConditionPathExists == keyFile
  && socket.socketConfig.ListenStream == "/run/github-release-read/read-ci-01.sock"
  && socket.socketConfig.FileDescriptorName == "read-ci-01"
  && socket.socketConfig.Service == "github-release-read.service"
  && socket.socketConfig.SocketUser == "ci-read-ci-01"
  && socket.socketConfig.SocketMode == "0600"
  && config.releaseRead.callerUser == "ci-read-ci-01"
  && config.releaseRead.requestsPerHour == 400
) "one socket for the SSH UID alone, only with the key placed, capped at 400 calls per hour";
assert lib.assertMsg (
  account.isSystemUser
  && account.group == "ci-read-ci-01"
  && account.extraGroups == [ ]
  && account.openssh.authorizedKeys.keyFiles == [ ]
  && lib.hasPrefix "/nix/store/" forced
  && lib.hasSuffix "/libexec/atyrode/ci-read-ci-01" forced
  && keys == [ ''restrict,from="${address.ipv4}/32,${address.ipv6}/128",command="${forced}" ${key}'' ]
  && lib.count (lib.hasPrefix "ci-read-") ssh.settings.AllowUsers == 2
  && lib.elem "ci-read-ci-01@${address.ipv4}" ssh.settings.AllowUsers
  && lib.elem "ci-read-ci-01@${address.ipv6}" ssh.settings.AllowUsers
  && lib.hasInfix ''
    Match User ci-read-ci-01
      AuthenticationMethods publickey
      ForceCommand ${builtins.unsafeDiscardStringContext forced}
      DisableForwarding yes
      PermitTTY no
      PermitUserRC no
  '' ssh.extraConfig
) "only ci-01's addresses and key may execute the forced command, without a shell or forwarding";
pkgs.runCommand "check-github-release-read" { } ''
  ${python}/bin/python3 ${./github-release-read-test.py} ${broker}
  mkdir "$out"
''
