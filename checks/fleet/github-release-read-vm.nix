# The real ci-01 client and decision helper, sshd, forced command and broker.
# Only the SSH client uses a build-time fixture key. The SSH host key, App key
# and runner API credential are made inside the two disposable guests.
{ pkgs }:
let
  inherit (pkgs) lib;
  address = import ../../fleet/machines/ci-01/address.nix;
  slots = import ../../modules/nixos/myparcelle-ci-slots.nix {
    inherit lib;
    host = (import ../../fleet/hosts.nix).ci-01;
    hostId = "ci-01";
  };
  identity = pkgs.runCommand "release-read-fixture-key" { nativeBuildInputs = [ pkgs.openssh ]; } ''
    mkdir "$out"
    ssh-keygen -q -t ed25519 -N "" -C fixture -f "$out/id"
  '';
  python = pkgs.python3.withPackages (p: [ p.cryptography ]);
  appKey = "/run/fixture/private-key";
  keyFile = "/root/ci-read-key";
  knownHosts = "/root/read-known-hosts";
  tokenFile = "/run/runner-api-credential";
  # The host's separate runner authority must see only the runner inventory.
  runnerApi = pkgs.writeText "release-read-runner-api.py" ''
    import secrets
    import time
    from http.server import BaseHTTPRequestHandler, HTTPServer
    from pathlib import Path

    token = secrets.token_hex(24)
    Path("${tokenFile}").write_text(token + "\n")

    class Runners(BaseHTTPRequestHandler):
        def do_GET(self):
            if (self.path != "/repos/tyrode-dev/myParcelle/actions/runners?per_page=100"
                    or self.headers.get("Authorization") != "Bearer " + token):
                Path("/run/unexpected-runner-request").touch()
                self.send_error(403)
                return
            Path("/run/inventory-read").touch()
            body = b'{"total_count":0,"runners":[]}'
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("X-RateLimit-Remaining", "4900")
            self.send_header("X-RateLimit-Reset", str(int(time.time()) + 3600))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *_):
            pass

    HTTPServer(("127.0.0.1", 8080), Runners).serve_forever()
  '';
  quiet = {
    virtualisation.vlans = [ 1 ];
    virtualisation.qemu.consoles = lib.mkForce [ "ttyS0" ];
    boot.consoleLogLevel = lib.mkForce 3;
  };
in
pkgs.testers.runNixOSTest (
  { nodes, ... }:
  let
    host = nodes.dev.networking.primaryIPAddress;
    client = import ../../modules/nixos/myparcelle-ci-release-read-command.nix {
      inherit
        pkgs
        lib
        host
        keyFile
        knownHosts
        ;
    };
    readCommand = "${client}/libexec/atyrode/myparcelle-ci-release-read";
    signalArgs = {
      inherit pkgs readCommand tokenFile;
      host = "ci-01";
      repository = "tyrode-dev/myParcelle";
      mode = "queued";
      switchable = slots.releaseFirstSlots;
      cap = lib.length slots.heavySlotNumbers - 1;
      queueLabels = slots.releaseFirstLabels;
      normalLabels = lib.unique (lib.concatMap slots.runnerLabels slots.heavySlotNumbers);
      drainFlag = "/var/lib/myparcelle-ci-drain/drain";
      runnerLog = lib.getExe' pkgs.coreutils "false";
      apiBase = "http://127.0.0.1:8080";
      # Allow for software emulation across multiple real SSH sessions,
      # without changing the SSH timeout.
      callDeadlineSeconds = 75;
      timerSeconds = 600;
    };
    signal =
      cacheSeconds:
      import ../../modules/nixos/myparcelle-ci-release-signal.nix (
        signalArgs // { inherit cacheSeconds; }
      );
    generator = nodes.dev.clan.core.vars.generators.github-release-read-app;
    generate = pkgs.writeShellScript "generate-fixture-app-key" ''
      set -euo pipefail
      export PATH=${lib.makeBinPath generator.runtimeInputs}
      prompts=/run/fixture/prompts
      out=/run/fixture
      ${generator.script}
    '';
  in
  {
    name = "github-release-read";
    requiredFeatures.kvm = false;
    nodes = {
      ci = {
        imports = [ quiet ];
        environment.systemPackages = [ pkgs.openssh ];
        systemd.services.runner-api = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig = {
            UMask = "0077";
            ExecStart = "${pkgs.python3}/bin/python3 ${runnerApi}";
          };
        };
      };
      dev = {
        imports = [
          quiet
          ../../modules/nixos/github-release-read.nix
          {
            # Accept the module's Clan declaration without any fleet secrets.
            options.clan.core.vars.generators = lib.mkOption {
              type = lib.types.attrsOf lib.types.anything;
            };
          }
        ];
        _module.args.hostId = "dev-01";
        clan.core.vars.generators.github-release-read-app.files.private-key.path = appKey;
        atyrode.githubReleaseRead = {
          clientId = "4711";
          publicKey = lib.removeSuffix "\n" (builtins.readFile "${identity}/id.pub");
          appKeyFile = appKey;
          api = "http://127.0.0.1:8080";
        };
        # Avoid logind user-manager startup under software emulation.
        security.pam.services.sshd.startSession = lib.mkForce false;
        services.openssh = {
          enable = true;
          authorizedKeysInHomedir = false;
          settings = {
            PasswordAuthentication = false;
            KbdInteractiveAuthentication = false;
          };
          hostKeys = [
            {
              type = "ed25519";
              path = "/etc/ssh/ssh_host_ed25519_key";
            }
          ];
        };
        environment.systemPackages = [
          pkgs.curl
          pkgs.openssl
        ];
        systemd.services.fake-github.serviceConfig = {
          DynamicUser = true;
          ExecStart = "${python}/bin/python3 ${./github-release-read-test.py} --serve 8080 4711 /run/fixture/public.pem";
        };
      };
    };
    testScript = ''
      import base64
      import json
      import shlex

      reader = "${readCommand}"
      helper = "${signal 90}/libexec/atyrode/myparcelle-ci-release-signal"
      refresh = "${signal 0}/libexec/atyrode/myparcelle-ci-release-signal"
      timer = "myparcelle-ci-release-first-1.timer"
      socket = "/run/github-release-read/read-ci-01.sock"
      probe = (f"curl -q -s --max-time 60 --unix-socket {socket} -o /dev/null -w '%{{http_code}}' "
               "-H 'Host: github-agent-broker' -H 'Accept:' -H 'User-Agent:' 'http://broker/runs/queued?etag=-'")

      def ssh(command, source="${address.ipv4}", key="${keyFile}", account="ci-read-ci-01"):
          return ci.execute(
              f"timeout 30 ssh -F /dev/null -nT -4 -b {source} -i {key} -o IdentitiesOnly=yes "
              "-o BatchMode=yes -o StrictHostKeyChecking=yes -o GlobalKnownHostsFile=/dev/null "
              f"-o UserKnownHostsFile=${knownHosts} {account}@${host} {shlex.quote(command)} 2>&1"
          )

      def read(route, tag="-"):
          result = json.loads(ci.succeed(f"{reader} {route} {tag}"))
          assert set(result) == {"status", "etag", "remaining", "reset", "body"}
          assert result["remaining"] >= 1000 and result["reset"] > 0
          return result

      start_all()
      dev.wait_for_unit("sshd.service")
      ci.wait_for_unit("runner-api.service")
      ci.wait_for_open_port(8080)

      # Use the actual source restriction on an isolated VLAN. The guest's
      # ordinary VLAN address remains available to try the same key from elsewhere.
      ci.succeed("ip addr add ${address.ipv4}/32 dev eth1 && ip route add ${host}/32 dev eth1 src ${address.ipv4}")
      dev.succeed("ip route add ${address.ipv4}/32 via ${nodes.ci.networking.primaryIPAddress} dev eth1")
      ci.succeed('install -m 0400 ${identity}/id ${keyFile} && ssh-keygen -q -t ed25519 -N "" -f /root/other')

      # No listener without the App key. Run the real hidden-input generator
      # against a malformed input, then an ephemeral in-guest RSA key.
      dev.succeed(f"test ! -S {socket} && install -d -m 0755 /run/fixture && install -d -m 0700 /run/fixture/prompts")
      dev.succeed("echo invalid-fixture > /run/fixture/prompts/private-key")
      dev.fail("${generate} > /run/generator-output 2>&1")
      dev.succeed("test ! -e ${appKey} && ! grep -q invalid-fixture /run/generator-output")
      dev.succeed("openssl genrsa -out /run/fixture/prompts/private-key 2048 && ${generate} > /run/generator-output 2>&1")
      dev.succeed("test ! -s /run/generator-output && chown gh-release-read:gh-release-read ${appKey} && "
                  "openssl rsa -in ${appKey} -pubout -out /run/fixture/public.pem && chmod 0444 /run/fixture/public.pem && "
                  "rm /run/fixture/prompts/private-key")
      dev.fail("runuser -u ci-read-ci-01 -- test -r ${appKey}")
      dev.succeed("systemctl start fake-github.service github-release-read.socket")
      dev.wait_for_open_port(8080)
      assert dev.succeed(f"stat -c '%a %U' {socket}").strip() == "600 ci-read-ci-01"
      dev.fail("runuser -u gh-release-read -- " + probe)
      # Root can open the socket, but SO_PEERCRED still refuses it.
      assert dev.succeed(probe).strip() == "403"
      assert dev.succeed("runuser -u ci-read-ci-01 -- " + probe).strip() == "200"

      host_key = dev.succeed("cat /etc/ssh/ssh_host_ed25519_key.pub").strip()
      ci.succeed("printf '%s ' ${host} > ${knownHosts} && cat /root/other.pub >> ${knownHosts}")
      ci.fail(f"{reader} runs queued -")
      ci.succeed("printf '%s\\n' " + shlex.quote("${host} " + host_key) + " > ${knownHosts}")
      queued = read("runs queued")
      assert queued["status"] == 200 and queued["body"]["workflow_runs"][0]["id"] == 41
      assert read("runs in_progress")["body"]["workflow_runs"][0]["id"] == 42
      job = read("jobs 41")["body"]["jobs"][0]
      assert set(job) == {"name", "status", "labels", "conclusion"} and job["status"] == "queued"
      tag = base64.b64encode(queued["etag"].encode()).decode()
      assert "+" in tag
      unchanged = read("runs queued", tag)
      assert unchanged["status"] == 304 and unchanged["body"] is None

      # Bypass the client's validation: the SSH key itself carries no shell,
      # registrar, raw URL, header or arbitrary query capability.
      for command in (
          "", "id", "list", "mint ci-01-1-1797521133", "find ci-01-1-1797521133", "drain 41", "delete 41",
          "runs completed -", "jobs 0 -", "jobs 10000000000000000 -", "jobs 41 - extra", "runs queued -\nid",
          "jobs 41/logs -", "runs queued -&page=2", "runs queued IiJ=", "runs queued " + "A" * 516,
          "jobs 41 " + base64.b64encode(b'"x"\r\n').decode(),
      ):
          status, out = ssh(command)
          assert status == 64, (command, status, out)

      # The release helper sees the projected job and a separate empty runner
      # inventory and actually arms its surplus timer.
      assert ci.succeed(f"{helper} decide 1 2>/run/decision-log").strip() == "release"
      ci.succeed(f"test -e /run/inventory-read && systemctl is-active --quiet {timer} && {helper} disarm 1")

      # The same slot's previous mint does not count as covering its demand.
      # Losing the key must block a cached release; restoring it must re-arm
      # the slot from that same signal, without another inventory read.
      ci.succeed("rm /run/inventory-read && mv ${keyFile} ${keyFile}.away")
      assert ci.succeed(f"{helper} decide 1 2>>/run/decision-log").strip() == "normal"
      ci.fail(f"systemctl is-active --quiet {timer}")
      ci.succeed("mv ${keyFile}.away ${keyFile}")
      assert ci.succeed(f"{helper} decide 1 2>>/run/decision-log").strip() == "release"
      ci.succeed(f"test ! -e /run/inventory-read && systemctl is-active --quiet {timer} && {helper} disarm 1")

      # Force a refresh against the unavailable broker despite the young cache.
      dev.succeed("systemctl stop github-release-read.socket github-release-read.service")
      ci.fail(f"{reader} runs queued -")
      assert ci.succeed(f"{refresh} decide 1 2>>/run/decision-log").strip() == "normal"
      ci.fail(f"systemctl is-active --quiet {timer}")
      ci.succeed("test ! -e /run/unexpected-runner-request")

      for override in ({"source": "${nodes.ci.networking.primaryIPAddress}"}, {"key": "/root/other"}, {"account": "ci-reg-ci-01"}):
          status, out = ssh("runs queued -", **override)
          assert status == 255 and "Permission denied" in out, (override, status, out)
      logs = dev.succeed("journalctl -b --no-pager -u github-release-read.service")
      for marker in ("ghs_", "PRIVATE KEY", "Bearer ", "Authorization:"):
          assert marker not in logs, marker
    '';
  }
)
