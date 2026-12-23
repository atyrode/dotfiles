# The agents' GitHub token broker: its behaviour against a fake GitHub
# (./github-agent-broker-test.py), and its wiring on dev-01: the App key is
# readable by the broker's own user alone, the sockets by the operator alone,
# the key never in a command line, nothing runs without the App's Client ID,
# its repository allowlist and floors, the reviewer App's route off by default
# (dev-01 as declared) and nowhere before its App ID is set, and no other host
# carries any of it.
# ./github-agent-credential-test.bash runs the resolver myParcelle's guard
# calls against a fake broker.
{
  lib,
  pkgs,
  nixosConfigs,
}:
let
  dev = nixosConfigs.dev-01;
  withApp = dev.extendModules {
    modules = [
      {
        atyrode.githubAgentBroker.clientId = "Iv23liCheck";
        # GitHub account names are case-insensitive: the broker uses lower case.
        atyrode.githubAgentBroker.repositories = {
          Tyrode-Dev = [ "myParcelle" ];
          atyrode = [ "dotfiles" ];
        };
        atyrode.githubAgentBroker.pcPool.runnerGroupId = null;
      }
    ];
  };
  withoutApp = dev.extendModules {
    modules = [ { atyrode.githubAgentBroker.clientId = null; } ];
  };
  # The PC registrar, once the PC's group exists.
  registrarKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICheckCheckCheckCheckCheckCheckCheckCheckChe wsl-pc-registrar";
  withPool = withApp.extendModules {
    modules = [
      {
        atyrode.githubAgentBroker.pcPool = {
          runnerGroupId = lib.mkForce 7;
          registrarPublicKey = registrarKey;
        };
      }
    ];
  };
  poolConfig =
    (builtins.fromJSON (
      builtins.unsafeDiscardStringContext (
        builtins.readFile (
          lib.last (
            lib.splitString " " withPool.config.systemd.services.github-agent-broker.serviceConfig.ExecStart
          )
        )
      )
    )).pcPool;
  poolSocket = withPool.config.systemd.sockets.github-agent-broker-pc-pool;
  registrarUser = withPool.config.users.users.wsl-pc-registrar;
  registrarPam =
    withPool.config.security.pam.services.sshd.rules.session.skip-wsl-pc-registrar-systemd;
  withPoolNoPam = withPool.extendModules {
    modules = [ { security.pam.services.sshd.startSession = lib.mkForce false; } ];
  };
  wslAddress = (import ../../fleet/wsl-tern-host.nix).address;
  brokers = "/tmp/check-github-agent-credential";
  credential = import ../../modules/nixos/github-agent-credential.nix {
    inherit pkgs brokers;
    enrolled = "${brokers}-owners";
    configs = "${brokers}-gh";
  };
  inherit (withApp.config.systemd) services sockets;
  service = services.github-agent-broker;
  socket = sockets.github-agent-broker-tyrode-dev;
  key = dev.config.clan.core.vars.generators.github-agent-app;
  operator = (import ../../fleet/hosts.nix).dev-01.username;
  others = lib.filterAttrs (name: _: name != "dev-01") nixosConfigs;
  brokerConfigOf =
    c:
    builtins.fromJSON (
      builtins.unsafeDiscardStringContext (
        builtins.readFile (
          lib.last (lib.splitString " " c.config.systemd.services.github-agent-broker.serviceConfig.ExecStart)
        )
      )
    );
  config = builtins.fromJSON (
    builtins.unsafeDiscardStringContext (
      builtins.readFile (lib.last (lib.splitString " " service.serviceConfig.ExecStart))
    )
  );
  # The reviewer App's route is off by default; its enabled path is checked against this explicit fixture App ID alone
  # (never an App ID of dev-01's), so no check turns the route on by inheriting it.
  withReviewer = withApp.extendModules {
    modules = [ { atyrode.githubAgentBroker.reviewer.appId = "123456"; } ];
  };
  reviewerConfig = withReviewer.config;
  reviewerSocket = reviewerConfig.systemd.sockets.github-agent-broker-reviewer;
  reviewerKey = reviewerConfig.clan.core.vars.generators.github-reviewer-app;
  reviewerBroker =
    (builtins.fromJSON (
      builtins.unsafeDiscardStringContext (
        builtins.readFile (
          lib.last (
            lib.splitString " " reviewerConfig.systemd.services.github-agent-broker.serviceConfig.ExecStart
          )
        )
      )
    )).reviewer;
  # Its App ID alone, without the agents' App: still nothing.
  reviewerOnly = withoutApp.extendModules {
    modules = [ { atyrode.githubAgentBroker.reviewer.appId = "123456"; } ];
  };
  python = pkgs.python3.withPackages (p: [ p.cryptography ]);
in
assert lib.assertMsg (
  !key.share
  && key.prompts.private-key.type == "multiline-hidden"
  && key.files.private-key.owner == "gh-broker"
  && key.files.private-key.mode == "0400"
) "the App key is a per-machine prompted var, 0400 for gh-broker alone";
assert lib.assertMsg (
  !(withoutApp.config.environment.etc ? "github-agent-broker/owners")
  && !(withoutApp.config.environment.etc ? "github-agent-broker/credential")
  && withApp.config.environment.etc."github-agent-broker/owners".text == "atyrode\ntyrode-dev\n"
  &&
    lib.hasInfix "http_unix_socket: /run/github-agent-broker/tyrode-dev.sock\n"
      withApp.config.environment.etc."github-agent-broker/gh/tyrode-dev/config.yml".text
  && lib.hasSuffix "/libexec/atyrode/github-agent-credential" (
    toString withApp.config.environment.etc."github-agent-broker/credential".source
  )
) "the guard learns the enrolled accounts and the resolver from /etc, once the App exists";
# dev-01 lists first the account a call naming none most likely means: the one with the most repositories.
assert lib.assertMsg (
  dev.config.environment.etc."github-agent-broker/owners".text == "tyrode-dev\natyrode\n"
) "the resolver's guess is the organisation";
assert lib.assertMsg (
  !(withoutApp.config.systemd.services ? github-agent-broker)
  && !(withoutApp.config.systemd.sockets ? github-agent-broker-tyrode-dev)
) "no broker runs without the App's Client ID";
assert lib.assertMsg (
  service.serviceConfig.User == "gh-broker"
  && service.serviceConfig.NoNewPrivileges
  && service.serviceConfig.ProtectHome
  && !(lib.hasInfix "secrets" service.serviceConfig.ExecStart)
  && config.keyFile == "/run/secrets/vars/github-agent-app/private-key"
  && config.clientId == "Iv23liCheck"
) "the broker runs as gh-broker and reads the key by path, never from its command line";
assert lib.assertMsg (
  config.owners == {
    tyrode-dev = [ "myparcelle" ];
    atyrode = [ "dotfiles" ];
  }
  &&
    config.floor == {
      reserve = 500;
      emergency = 100;
    }
) "the broker allows only the listed repositories, and keeps the 500/100 floors";
assert lib.assertMsg (
  socket.socketConfig.ListenStream == "/run/github-agent-broker/tyrode-dev.sock"
  && socket.socketConfig.FileDescriptorName == "tyrode-dev"
  && socket.socketConfig.Service == "github-agent-broker.service"
  &&
    service.serviceConfig.Sockets == [
      "github-agent-broker-atyrode.socket"
      "github-agent-broker-tyrode-dev.socket"
    ]
  && socket.socketConfig.SocketUser == operator
  && socket.socketConfig.SocketMode == "0600"
  && socket.unitConfig.ConditionPathExists == config.keyFile
) "one socket per account, the operator's alone, and none without the key";
assert lib.assertMsg (lib.all (
  c: !(c.config.clan.core.vars.generators ? github-agent-app) && !(c.config.users.users ? gh-broker)
) (lib.attrValues others)) "only dev-01 holds the agents' App key";
assert lib.assertMsg (
  !(withApp.config.systemd.sockets ? github-agent-broker-pc-pool)
  && !(withApp.config.users.users ? wsl-pc-registrar)
  && !(config ? pcPool)
) "no PC registrar before the PC's group exists";
assert lib.assertMsg (
  poolSocket.socketConfig.ListenStream == "/run/github-agent-broker/pc-pool.sock"
  && poolSocket.socketConfig.FileDescriptorName == "pc-pool"
  && poolSocket.socketConfig.SocketUser == "wsl-pc-registrar"
  && poolSocket.socketConfig.SocketMode == "0600"
  && lib.elem "github-agent-broker-pc-pool.socket" withPool.config.systemd.services.github-agent-broker.serviceConfig.Sockets
  && poolConfig.group == 7
  && poolConfig.callerUser == "wsl-pc-registrar"
  && poolConfig.repositoryId == 1244832303
) "the PC registrar's socket is its account's alone, for the PC's group";
assert lib.assertMsg
  (
    registrarUser.isSystemUser
    && lib.length registrarUser.openssh.authorizedKeys.keys == 1
    && lib.hasPrefix ''restrict,from="${wslAddress}/128",command="/nix/store/'' (
      lib.head registrarUser.openssh.authorizedKeys.keys
    )
    && lib.hasSuffix ''/bin/wsl-pc-registrar" ${registrarKey}'' (
      lib.head registrarUser.openssh.authorizedKeys.keys
    )
    && lib.elem "wsl-pc-registrar@${wslAddress}" withPool.config.services.openssh.settings.AllowUsers
    && lib.hasInfix "Match User wsl-pc-registrar\n  ForceCommand /nix/store/" withPool.config.services.openssh.extraConfig
    && lib.hasInfix "DisableForwarding yes\n  PermitTTY no\n" withPool.config.services.openssh.extraConfig
    && registrarPam.enable
    && registrarPam.order == withPool.config.security.pam.services.sshd.rules.session.systemd.order - 1
    && registrarPam.control == "[success=1 default=ignore]"
    && lib.hasSuffix "/lib/security/pam_succeed_if.so" registrarPam.modulePath
    &&
      registrarPam.args == [
        "quiet"
        "user"
        "="
        "wsl-pc-registrar"
      ]
    && !(withApp.config.security.pam.services.sshd.rules.session ? skip-wsl-pc-registrar-systemd)
    && !(withPoolNoPam.config.security.pam.services.sshd.rules.session ? skip-wsl-pc-registrar-systemd)
  )
  "the registrar's account: WSL's key alone, from WSL's fleet address, one forced command, no TTY, forwarding, or logind session";
assert lib.assertMsg
  (
    lib.all (c: !(c.config.clan.core.vars.generators ? github-reviewer-app)) [
      dev
      withApp
      reviewerOnly
    ]
    && dev.config.atyrode.githubAgentBroker.reviewer.appId == null
    && !(dev.config.systemd.sockets ? github-agent-broker-reviewer)
    && !(dev.config.environment.etc ? "github-agent-broker/reviewer-review")
    && !(dev.config.environment.etc ? "github-agent-broker/gh/reviewer/config.yml")
    && !(brokerConfigOf dev ? reviewer)
    && !lib.elem "github-agent-broker-reviewer.socket" dev.config.systemd.services.github-agent-broker.serviceConfig.Sockets
    && !(withApp.config.systemd.sockets ? github-agent-broker-reviewer)
    && !(withApp.config.environment.etc ? "github-agent-broker/gh/reviewer/config.yml")
    && !(config ? reviewer)
    && !(reviewerOnly.config.systemd.services ? github-agent-broker)
    && !(reviewerOnly.config.systemd.sockets ? github-agent-broker-reviewer)
    && lib.all (a: a.assertion) dev.config.assertions
  )
  "no reviewer route, socket or key by default, or before its App ID is set (and the agents' App exists)";
assert lib.assertMsg (
  !reviewerKey.share
  && reviewerKey.prompts.private-key.type == "multiline-hidden"
  && reviewerKey.files.private-key.owner == "gh-broker"
  && reviewerKey.files.private-key.mode == "0400"
  &&
    reviewerBroker == {
      appId = "123456";
      keyFile = "/run/secrets/vars/github-reviewer-app/private-key";
      callerUser = "myparcelle-reviewer";
      owner = "tyrode-dev";
      repository = "myparcelle";
    }
) "the reviewer's own key, 0400 for gh-broker alone, for myParcelle alone";
assert lib.assertMsg
  (
    reviewerSocket.socketConfig.ListenStream == "/run/github-agent-broker/reviewer.sock"
    && reviewerSocket.socketConfig.FileDescriptorName == "reviewer"
    && reviewerSocket.socketConfig.SocketUser == "myparcelle-reviewer"
    && reviewerSocket.socketConfig.SocketMode == "0600"
    && reviewerSocket.unitConfig.ConditionPathExists == reviewerBroker.keyFile
    && lib.elem "github-agent-broker-reviewer.socket" reviewerConfig.systemd.services.github-agent-broker.serviceConfig.Sockets
    && !(reviewerConfig.environment.etc ? "github-agent-broker/gh/reviewer/config.yml")
    && reviewerConfig.environment.etc."github-agent-broker/owners".text == "atyrode\ntyrode-dev\n"
  )
  "the reviewer's socket is its dedicated caller's alone (not the operator's), and none without its key";
pkgs.runCommand "check-github-agent-broker"
  {
    nativeBuildInputs = [
      pkgs.git
      pkgs.python3
    ];
  }
  ''
    ${python}/bin/python3 ${./github-agent-broker-test.py} ${../../modules/nixos/github-agent-broker.py}
    bash ${./github-agent-credential-test.bash} ${credential}/libexec/atyrode/github-agent-credential ${brokers}
    mkdir "$out"
  ''
