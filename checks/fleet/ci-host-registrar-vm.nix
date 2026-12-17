# A CI host with the registrar on (myparcelle.ciHost.registrar, ../../modules/nixos/myparcelle-ci-registrar.nix),
# against dev-01's real registrar (../../modules/nixos/github-registrar-broker.nix: its forced command,
# sockets and broker) and a fake GitHub (./github-registrar-broker-fake.py), over real SSH with a pinned
# host key. The host side is the shipped one: the registrar command, the mint and forget steps of ci-03's
# slot 2 and the admission drain command built as the host builds it (only systemctl, the runner log and
# the addresses are stand-ins). It shows that:
#   - a mint registers a runner named `ci-03-2-<epoch>` with the labels dev-01 holds for ci-03's slot 2, and
#     leaves its ID and JIT configuration where the slot reads them; find and list show it; forget deletes it;
#   - `drain on` removes an idle slot's runner through the verbs (list, delete) and stops the slot;
#   - a registrar that cannot be reached (sshd down, or the broker's socket gone) makes `drain on` exit 75
#     with "registrar unreachable", changing nothing, and the slot retry: a unit with the slot's own restart
#     settings keeps trying to mint, registers nothing while it fails, starts its job once the registrar
#     is back, and leaves exactly one runner behind that its stop removes.
{
  lib,
  pkgs,
  nixosConfigs,
}:
let
  host = "ci-03";
  fixtureKeyFor =
    name:
    pkgs.runCommand "ci-host-registrar-${name}-fixture-key" { nativeBuildInputs = [ pkgs.openssh ]; } ''
      mkdir "$out"
      ssh-keygen -q -t ed25519 -N "" -C fixture -f "$out/id"
    '';
  hostKey = fixtureKeyFor "dev-01-host";
  clientKey = fixtureKeyFor host;
  appKey =
    pkgs.runCommand "ci-host-registrar-fixture-app-key" { nativeBuildInputs = [ pkgs.openssl ]; }
      ''
        mkdir "$out"
        openssl genrsa -out "$out/key.pem" 2048
        openssl rsa -in "$out/key.pem" -pubout -out "$out/public.pem"
      '';
  python = pkgs.python3.withPackages (p: [ p.cryptography ]);

  # The host as it ships, with the registrar on and dev-01 named as the test network names it.
  ciConfig = nixosConfigs.${host}.extendModules {
    modules = [
      {
        myparcelle.ciHost.registrar = {
          enable = true;
          host = "dev";
          # Software emulation (no KVM on a CI builder): a session on dev takes longer than the host's 30 s.
          boundSeconds = 110;
          hostKey = lib.removeSuffix "\n" (builtins.readFile "${hostKey}/id.pub");
        };
      }
    ];
  };
  registrar = ciConfig.config.myparcelle.ciHost.registrar;
  slot = ciConfig.config.systemd.services.myparcelle-ci-runner-2;
  mintStep = builtins.elemAt (lib.toList slot.serviceConfig.ExecStartPre) 2;
  stopStep = builtins.head (
    lib.splitString " " (lib.head (lib.toList slot.serviceConfig.ExecStopPost))
  );

  fakeSystemctl = pkgs.writeShellScript "fake-systemctl" ''
    case $1 in
      show)
        echo ActiveState=active
        echo SubState=running
        ;;
      stop) echo "''${*: -1}" >>/run/fake-systemctl-stopped ;;
      *) exit 1 ;;
    esac
  '';
  idleLog = pkgs.writeShellScript "fake-runner-log" ''
    echo '[RUNNER 2026-12-09 22:35:19Z INFO Runner] Listening for Jobs'
  '';
  drain = import ../../modules/nixos/myparcelle-ci-drain.nix {
    inherit pkgs;
    slots = [ 3 ];
    repository = "tyrode-dev/myParcelle";
    registrar = { inherit (registrar) command keyFile; };
    flag = "/var/lib/myparcelle-ci-drain/drain";
    systemctl = "${fakeSystemctl}";
    runnerLog = "${idleLog}";
    pollSeconds = 1;
    startWaitSeconds = 20;
  };

  # One start of the slot's mint step, as its unit runs it: root, with the slot's runtime directory.
  mint = pkgs.writeShellScript "mint" ''
    export RUNTIME_DIRECTORY="$1"
    export STATE_DIRECTORY="$1-state"
    mkdir -p -m 0700 "$STATE_DIRECTORY"
    mkdir -p -m 0700 "$RUNTIME_DIRECTORY"
    exec ${mintStep}
  '';
  # The slot's unit as far as the registrar is concerned: its restart settings, its mint step first, and a job.
  slotLike = {
    description = "a slot of ${host}, with its restart settings and its registrar mint";
    unitConfig = {
      inherit (slot.unitConfig) StartLimitIntervalSec;
    };
    serviceConfig = {
      inherit (slot.serviceConfig)
        Restart
        RestartSec
        RuntimeDirectory
        RuntimeDirectoryMode
        StateDirectory
        StateDirectoryMode
        ;
      ExecStartPre = mintStep;
      # The slot's stop forgets what it minted (its stop step does it after verifying cleanup, which needs the engine).
      ExecStopPost = pkgs.writeShellScript "forget" ''
        exec "$(${pkgs.gnugrep}/bin/grep -o '/nix/store/[^ ]*myparcelle-ci-forget-runner/bin/myparcelle-ci-forget-runner' ${stopStep})"
      '';
      ExecStart = pkgs.writeShellScript "job" ''
        touch /run/job-started
        exec sleep infinity
      '';
    };
  };

  # A broker that takes a request and answers nothing: the forced command's curl sees an empty reply.
  muteBroker = pkgs.writeText "mute-broker.py" ''
    import os
    import socket

    path = "/run/github-registrar-broker/registrar-ci-03.sock"
    server = socket.socket(socket.AF_UNIX)
    server.bind(path)
    os.chmod(path, 0o666)
    server.listen()
    while True:
        peer, _ = server.accept()
        peer.recv(100)
        peer.close()
  '';

  seconds = 120;
  quiet = {
    virtualisation.qemu.consoles = lib.mkForce [ "ttyS0" ];
    boot.consoleLogLevel = lib.mkForce 3;
  };
in
pkgs.testers.runNixOSTest (
  { nodes, ... }:
  {
    name = "ci-host-registrar";
    requiredFeatures.kvm = false;
    nodes = {
      ci =
        { ... }:
        {
          imports = [ quiet ];
          virtualisation.vlans = [ 1 ];
          environment.systemPackages = [
            pkgs.jq
            pkgs.openssh
          ];
          systemd.services.slot-like = slotLike // {
            # The restart is the test's to watch, not the boot's.
            wantedBy = lib.mkForce [ ];
          };
        };
      dev =
        { nodes, ... }:
        {
          imports = [
            quiet
            ../../modules/nixos/github-registrar-broker.nix
          ];
          virtualisation.vlans = [ 1 ];
          atyrode.githubRegistrarBroker = {
            appKeyFile = "/etc/registrar-fixture/key.pem";
            clientId = "4711";
            api = "http://127.0.0.1:8080";
            hosts.${host} = {
              ipv4 = nodes.ci.networking.primaryIPAddress;
              ipv6 = nodes.ci.networking.primaryIPv6Address;
              publicKey = lib.removeSuffix "\n" (builtins.readFile "${clientKey}/id.pub");
            };
          };
          # A forced-command account needs no logind session (see github-registrar-broker-vm.nix).
          security.pam.services.sshd.startSession = lib.mkForce false;
          services.openssh = {
            enable = true;
            settings = {
              PasswordAuthentication = false;
              KbdInteractiveAuthentication = false;
            };
            # The key the CI host pins.
            hostKeys = [
              {
                type = "ed25519";
                path = "/etc/registrar-fixture/ssh_host_ed25519_key";
              }
            ];
          };
          environment.etc = {
            "registrar-fixture/key.pem" = {
              source = "${appKey}/key.pem";
              user = "gh-registrar";
              group = "gh-registrar";
              mode = "0400";
            };
            "registrar-fixture/ssh_host_ed25519_key" = {
              source = "${hostKey}/id";
              mode = "0600";
            };
          };
          systemd.services.fake-github = {
            wantedBy = [ "multi-user.target" ];
            before = [ "github-registrar-broker.service" ];
            serviceConfig.ExecStart = "${python}/bin/python3 ${./github-registrar-broker-fake.py} 8080 ${appKey}/public.pem";
          };
          environment.systemPackages = [ pkgs.curl ];
        };
    };
    testScript =
      let
        labels = builtins.toJSON nodes.dev.atyrode.githubRegistrarBroker.hosts.${host}.slots."2";
      in
      ''
        import json
        import re

        command = "${registrar.command}"
        key = "${registrar.keyFile}"
        drain = "${drain}/libexec/atyrode/myparcelle-ci-drain"

        def fake():
            return json.loads(dev.succeed("curl -s http://127.0.0.1:8080/_fake/state"))

        def runners():
            return {entry["id"]: entry for entry in fake()["runners"]}

        start_all()
        dev.wait_for_unit("fake-github.service")
        dev.wait_for_unit("sshd.service")
        dev.wait_for_unit("github-registrar-broker-${host}.socket")
        dev.wait_for_open_port(8080)
        ci.wait_for_unit("multi-user.target")
        # sops-nix places it on a host: root, 0400.
        ci.succeed(f"install -D -m 0400 ${clientKey}/id {key}")

        # --- mint: the slot's own step. The name is the host's, the labels are dev-01's for the slot.
        mint = "${mint}"
        ci.succeed(f"{mint} /run/slot-2")
        runner = ci.succeed("cat /run/slot-2/runner-id").strip()
        assert re.fullmatch(r"[1-9][0-9]*", runner), runner
        assert ci.succeed("cat /run/slot-2/jitconfig").strip() == "SklUQ09ORklH"
        assert ci.succeed("stat -c %a /run/slot-2/runner-id /run/slot-2/jitconfig").split() == ["600", "600"]
        registered = runners()
        assert list(registered) == [int(runner)], registered
        name = registered[int(runner)]["name"]
        assert re.fullmatch(r"${host}-2-[0-9]{10}", name), name
        assert [label["name"] for label in registered[int(runner)]["labels"]] == json.loads('${labels}'), registered
        # No GitHub token is declared, none is placed, and nothing on the host speaks to GitHub: the host's
        # only credential is the registrar key.
        ci.fail("ls /run/secrets/vars/myparcelle-ci-github-token")

        # --- find and list: the same runner, read whole.
        found = json.loads(ci.succeed(f"{command} find {name}"))
        assert [entry["id"] for entry in found["runners"]] == [int(runner)], found
        listed = json.loads(ci.succeed(f"{command} list"))
        assert [entry["id"] for entry in listed["runners"]] == [int(runner)], listed
        # A name that is not this host's is refused by the forced command, and the exit status says so.
        status, out = ci.execute(f"{command} find ci-01-2-1797521133 2>&1")
        assert status == 64 and "Only mint NAME" in out, (status, out)

        # --- forget: the slot's own stop step removes what it minted; a repeat is harmless (404, ignored).
        forget = ci.succeed("grep -o '/nix/store/[^ ]*myparcelle-ci-forget-runner/bin/myparcelle-ci-forget-runner' ${stopStep}").strip()
        ci.succeed(f"RUNTIME_DIRECTORY=/run/slot-2 {forget}")
        assert runners() == {}, runners()
        ci.succeed(f"RUNTIME_DIRECTORY=/run/slot-2 {forget}")

        # --- drain on: an idle slot's runner goes through the verbs, then the slot is stopped.
        ci.succeed(f"{mint} /run/myparcelle-ci-runner-3")
        runner = int(ci.succeed("cat /run/myparcelle-ci-runner-3/runner-id"))
        assert list(runners()) == [runner]
        status, out = ci.execute(f"{drain} status 2>&1")
        assert status == 0 and "slot 3: idle-registered" in out, (status, out)
        status, out = ci.execute(f"{drain} on 2>&1")
        assert status == 0 and f"slot 3: runner {runner} removed from GitHub; slot stopped" in out, (status, out)
        assert runners() == {}, runners()
        assert ci.succeed("cat /run/fake-systemctl-stopped").strip() == "myparcelle-ci-runner-3.service"
        ci.succeed(f"{drain} off")

        # --- the registrar unreachable: first its broker's socket (sshd answers, the forced command cannot
        # reach the broker), then sshd itself.
        ci.succeed(f"{mint} /run/myparcelle-ci-runner-3")
        runner = int(ci.succeed("cat /run/myparcelle-ci-runner-3/runner-id"))
        before = runners()
        ci.succeed("rm -f /run/fake-systemctl-stopped")
        for outage, down, up in (
            ("the broker", "systemctl stop github-registrar-broker-${host}.socket github-registrar-broker.service", "systemctl start github-registrar-broker-${host}.socket"),
            ("sshd", "systemctl stop sshd.service", "systemctl start sshd.service"),
        ):
            dev.succeed(down)
            status, out = ci.execute(f"{drain} on 2>&1")
            assert status == 75 and "registrar unreachable" in out, (outage, status, out)
            ci.fail("test -e /var/lib/myparcelle-ci-drain/drain")
            ci.fail("test -e /run/fake-systemctl-stopped")
            status, out = ci.execute(f"{mint} /run/slot-down 2>&1")
            assert status != 0 and "did not register" in out, (outage, status, out)
            ci.fail("test -e /run/slot-down/runner-id || test -e /run/slot-down/jitconfig")
            dev.succeed(up)
            dev.wait_for_unit("sshd.service")
            dev.wait_for_unit("github-registrar-broker-${host}.socket")
        assert runners() == before, (before, runners())

        # A broker that takes the request and answers nothing (the forced command's curl: empty reply) may have
        # made it: the command says 124, not 75; a mint counts it as a failure, and waits (5 s the first time).
        dev.succeed("systemctl stop github-registrar-broker-${host}.socket github-registrar-broker.service")
        dev.succeed("mkdir -p /run/github-registrar-broker")
        dev.succeed("systemd-run --unit=mute-broker ${python}/bin/python3 ${muteBroker}")
        dev.wait_until_succeeds("test -S /run/github-registrar-broker/registrar-ci-03.sock")
        status, out = ci.execute(f"{command} list 2>&1")
        assert status == 124, (status, out)
        status, out = ci.execute(f"{mint} /run/slot-mute 2>&1")
        assert status == 1 and "(exit 124)" in out and "waits 5 s" in out, (status, out)
        assert ci.succeed("cat /run/slot-mute-state/mint-failures").strip() == "1"
        dev.succeed("systemctl stop mute-broker.service; rm -f /run/github-registrar-broker/registrar-ci-03.sock")
        dev.succeed("systemctl start github-registrar-broker-${host}.socket")
        ci.succeed(f"{mint} /run/slot-mute")
        ci.fail("test -e /run/slot-mute-state/mint-failures")
        ci.succeed("cat /run/slot-mute/runner-id")
        ci.succeed(f"RUNTIME_DIRECTORY=/run/slot-mute {forget}")
        assert runners() == before, (before, runners())

        # The unit's own restart: while the registrar is down, the mint step fails every restart and the job
        # never starts; nothing registers. Once it is back, the next restart mints and the job starts.
        dev.succeed("systemctl stop sshd.service")
        ci.succeed("systemctl start --no-block slot-like.service")
        ci.wait_until_succeeds("test $(journalctl -u slot-like.service --no-pager | grep -c 'did not register') -ge 3", timeout=${toString seconds})
        ci.fail("test -e /run/job-started")
        assert runners() == before, runners()
        dev.succeed("systemctl start sshd.service")
        ci.wait_until_succeeds("test -e /run/job-started", timeout=${toString seconds})
        names = sorted(entry["name"] for entry in runners().values())
        assert len(names) == len(before) + 1 and all(re.fullmatch(r"${host}-[23]-[0-9]{10}", n) for n in names), names
        # Its stop takes the slot's runner back.
        ci.succeed("systemctl stop slot-like.service")
        assert runners() == before, runners()

        # What the registrar's forced command logged names the mints, never a JIT configuration.
        journal = dev.succeed("journalctl -b --no-pager -u github-registrar-broker.service")
        assert "SklUQ09ORklH" not in journal and "BEGIN" not in journal
      '';
  }
)
