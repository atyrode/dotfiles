# A slot-shaped unit (the CI host's real lease gate, unit and state directory
# names; a stub job) must stay down on its own automatic restart while its
# lease exists, and the gate must not stop a normal one-job restart or an
# operator's start once the lease is released. systemd re-checks
# `ConditionPathExists` only on a start from inactive, so `Restart=always`
# alone restarts a slot whose teardown left the lease.
{
  lib,
  pkgs,
  slot,
}:
let
  unit = "myparcelle-ci-slot-gate";
  stateName = "myparcelle-ci-slot-1";
  lease = "/var/lib/${stateName}/lease";
  starts = "/var/tmp/slot-starts";
  quarantine = "/var/tmp/slot-leave-lease";
  # `or [ ]`: a module that loses its ExecCondition fails this test by
  # behaviour, not by a missing attribute.
  gate = slot.serviceConfig.ExecCondition or [ ];
  coreutils = lib.getExe' pkgs.coreutils;
  # Production's order: the lease is persisted before the job starts and
  # released by ExecStopPost unless verification failed (here: the marker).
  reserve = pkgs.writeShellScript "slot-reserve" ''
    ${coreutils "echo"} start >>${starts}
    ${coreutils "touch"} "$STATE_DIRECTORY/lease"
  '';
  release = pkgs.writeShellScript "slot-release" ''
    [[ -e ${quarantine} ]] || ${coreutils "rm"} -f "$STATE_DIRECTORY/lease"
  '';
in
pkgs.testers.runNixOSTest {
  name = "ci-slot-lease-gate";
  requiredFeatures.kvm = false;
  nodes.machine = _: {
    systemd.services.${unit} = {
      unitConfig.ConditionPathExists = slot.unitConfig.ConditionPathExists;
      startLimitIntervalSec = 0;
      serviceConfig = {
        StateDirectory = stateName;
        ExecCondition = gate;
        ExecStartPre = reserve;
        ExecStart = "${coreutils "sleep"} infinity";
        ExecStopPost = release;
        Restart = "always";
        RestartSec = 1;
      };
    };
  };
  testScript = ''
    unit = "${unit}.service"

    def starts():
        return int(machine.succeed("wc -l < ${starts}").strip())

    def state():
        return machine.succeed(f"systemctl show -p ActiveState --value {unit}").strip()

    def kill_main():
        machine.succeed(f"systemctl kill --signal=SIGKILL --kill-whom=main {unit}")

    machine.start()
    machine.wait_for_unit("multi-user.target")

    # No lease: the slot starts, and persists the lease first.
    machine.succeed(f"systemctl start {unit}")
    assert starts() == 1 and state() == "active"
    machine.succeed("test -e ${lease}")

    # Teardown could not be verified: the lease stays when the main process
    # dies, and Restart=always must not bring the slot back.
    machine.succeed("touch ${quarantine}")
    kill_main()
    machine.sleep(8)  # several RestartSec periods, a start included on a slow guest
    machine.succeed("test -e ${lease}")
    assert state() == "inactive" and starts() == 1, (state(), starts())

    # Boot and manual starts honour the lease too.
    machine.succeed(f"systemctl start {unit}")
    assert state() == "inactive" and starts() == 1, (state(), starts())

    # Operator releases the lease: the slot starts again.
    machine.succeed("rm ${quarantine} ${lease}")
    machine.succeed(f"systemctl start {unit}")
    assert starts() == 2 and state() == "active", (state(), starts())

    # A verified teardown releases the lease, and the one-job restart works.
    kill_main()
    machine.wait_until_succeeds("test \"$(wc -l < ${starts})\" = 3", timeout=120)
    machine.wait_until_succeeds(f"test \"$(systemctl show -p ActiveState --value {unit})\" = active", timeout=60)
    machine.succeed("test -e ${lease}")
  '';
}
