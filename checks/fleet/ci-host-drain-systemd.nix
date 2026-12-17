# The CI hosts' admission drain under a real systemd: a unit shaped like a
# runner slot, with the shipped gates of ci-01's slot 1 (its conditions,
# ExecCondition, Restart and RestartSec) and the shipped drain helper against
# a fake GitHub. Evaluating a condition says nothing about a restart: systemd
# tests Condition*= only on a start from inactive, not on the Restart= restart
# after a job, which is the start the drain exists to stop. This test runs it:
# a job ends with the flag set and the slot stays down without minting again; a
# manual restart and a reboot with the flag set leave it down; `off` starts it.
# Mints are counted by the unit's ExecStartPre, the step that registers a runner.
{
  pkgs,
  nixosConfigs,
}:
let
  slot = nixosConfigs.ci-01.config.systemd.services.myparcelle-ci-runner-1;
  flag = "/var/lib/myparcelle-ci-drain/drain";
  unit = "myparcelle-ci-runner-1.service";
  port = 8099;

  fakeGithub = pkgs.writeText "fake-github.py" ''
    import json, os
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

    class Handler(BaseHTTPRequestHandler):
        def answer(self, status, payload=None):
            body = json.dumps(payload).encode() if payload is not None else b""
            self.send_response(status)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            if self.path.endswith("/actions/runners/701"):
                self.answer(200, {"id": 701, "busy": os.path.exists("/var/lib/fake-github/busy")})
            else:
                self.answer(404, {"message": "Not Found"})

        def do_DELETE(self):
            self.answer(204 if self.path.endswith("/actions/runners/701") else 404)

        def log_message(self, *_):
            pass

    ThreadingHTTPServer(("127.0.0.1", ${toString port}), Handler).serve_forever()
  '';

  mint = pkgs.writeShellScript "fake-mint" ''
    echo mint >>/var/lib/fake-mints
    echo 701 >"$RUNTIME_DIRECTORY/runner-id"
  '';
  job = pkgs.writeShellScript "fake-job" ''
    while [ ! -e /run/fake-job-done ]; do sleep 0.2; done
  '';
  runnerLog = pkgs.writeShellScript "fake-runner-log" ''
    echo '[RUNNER 2026-12-09 22:35:19Z INFO Runner] Listening for Jobs'
  '';
  drain = import ../../modules/nixos/myparcelle-ci-drain.nix {
    inherit pkgs;
    slots = [ 1 ];
    repository = "tyrode-dev/myParcelle";
    tokenFile = "/etc/fake-token";
    inherit flag;
    apiBase = "http://127.0.0.1:${toString port}";
    runnerLog = "${runnerLog}";
    pollSeconds = 1;
    startWaitSeconds = 20;
  };
  command = "${drain}/libexec/atyrode/myparcelle-ci-drain";
in
pkgs.testers.runNixOSTest {
  name = "ci-host-drain-systemd";
  requiredFeatures.kvm = false;
  nodes.machine = _: {
    environment.etc."fake-token".text = "ghp_fixture\n";
    systemd.services.fake-github = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        ExecStart = "${pkgs.python3}/bin/python3 ${fakeGithub}";
        StateDirectory = "fake-github";
      };
    };
    systemd.services.myparcelle-ci-runner-1 = {
      wantedBy = [ "multi-user.target" ];
      # The shipped gates, verbatim.
      # (The evaluated unitConfig also holds the unit's ordering on Docker and nftables.)
      unitConfig.ConditionPathExists = slot.unitConfig.ConditionPathExists;
      inherit (slot) startLimitIntervalSec;
      serviceConfig = {
        inherit (slot.serviceConfig)
          ExecCondition
          Restart
          RestartSec
          RuntimeDirectory
          RuntimeDirectoryMode
          ;
        ExecStartPre = "${mint}";
        ExecStart = "${job}";
      };
    };
  };
  testScript = ''
    unit = "${unit}"
    command = "${command}"

    def mints():
        return int(machine.succeed("wc -l </var/lib/fake-mints"))

    def state():
        return machine.succeed(f"systemctl show -p ActiveState --value {unit}").strip()

    def stays_down(for_seconds=13):
        # More than two RestartSec: a slot that restarts would have minted again.
        machine.sleep(for_seconds)
        assert state() == "inactive", state()

    machine.start()
    machine.wait_for_unit("multi-user.target")
    machine.wait_for_unit("fake-github.service")
    machine.wait_for_unit(unit)
    assert mints() == 1
    machine.succeed(f"{command} status | grep -Fx 'slot 1: idle-registered'")

    # A slot running a job is left to finish; when the job ends the automatic
    # restart must not mint a registration.
    machine.succeed("touch /var/lib/fake-github/busy")
    assert "running a job" in machine.succeed(f"{command} on")
    machine.succeed(f"{command} status | grep -Fx 'slot 1: running-job'")
    machine.succeed("touch /run/fake-job-done")
    machine.wait_until_succeeds(f"test \"$(systemctl show -p ActiveState --value {unit})\" = inactive", timeout=60)
    stays_down()
    assert mints() == 1
    machine.succeed(f"{command} wait --timeout 30")
    machine.succeed(f"{command} status | grep -Fx 'slot 1: inactive-by-drain'")

    # A manual restart is skipped, not failed, and stays down.
    machine.succeed(f"systemctl restart {unit}")
    stays_down(3)
    assert mints() == 1

    # So is a start at boot.
    machine.shutdown()
    machine.start()
    machine.wait_for_unit("multi-user.target")
    stays_down(5)
    assert mints() == 1
    machine.succeed(f"{command} status | grep -Fx 'slot 1: inactive-by-drain'")

    # `off` starts it again.
    machine.succeed(f"{command} off")
    machine.wait_until_succeeds(f"systemctl is-active {unit}", timeout=60)
    assert mints() == 2

    # An idle slot is deleted at GitHub and stopped; it stays down.
    machine.succeed("rm /var/lib/fake-github/busy")
    assert "slot stopped" in machine.succeed(f"{command} on")
    stays_down(8)
    assert mints() == 2
    machine.succeed(f"{command} wait --timeout 30")
    machine.succeed(f"{command} off")
    machine.wait_until_succeeds(f"systemctl is-active {unit}", timeout=60)
    assert mints() == 3
  '';
}
