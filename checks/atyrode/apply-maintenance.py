"""Drive the interactive maintenance offers of apply through a real terminal.

Each scenario sources the production libraries, runs one offer the way
apply_config does, and answers its prompt on a pseudo-terminal -- or on no
terminal at all -- so the checks see what an operator or an unattended run sees.
"""

import json
import os
from pathlib import Path
import select
import shlex
import signal
import subprocess
import sys
import tempfile
import time

library = Path(sys.argv[1]).resolve()
bash = sys.argv[2]

DOCKER = {"scope": "system", "service": "docker.service", "action": "restart", "protected": True,
          "reason": "restart", "impact": "it runs the containers on this machine and stopping it interrupts them",
          "drainable": True}
OWNER = {"scope": "system", "service": "tern-workspace-daemon.service", "action": "restart", "protected": True,
         "reason": "restart", "impact": "it hosts live Tern workspace sessions", "drainable": True}
USER_DOCKER = {"scope": "user", "service": "docker.service", "action": "restart", "protected": True,
               "reason": "restart", "impact": "it runs the hub's containers", "drainable": True}
OWN_USER_DOCKER = {**USER_DOCKER, "user": "alex"}
SSHD = {"scope": "system", "service": "sshd.service", "action": "stop", "protected": True,
        "reason": "stop", "impact": "it is how SSH logins arrive", "drainable": False}


def refusal(effect):
    return f"{effect['scope']}:{effect['service']} is a protected service and this would {effect['action']} it"


def blocked(*effects, extra=(), ssh=None):
    document = {"status": "blocked", "fingerprint": "", "effects": list(effects),
                "reasons": [refusal(e) for e in effects] + list(extra)}
    if ssh:
        document["sshRemovalFingerprint"] = ssh
    return document


def safe(fingerprint):
    return {"status": "safe", "fingerprint": fingerprint, "effects": [], "reasons": []}


systemctl_source = '''#!%s
import os, sys
from pathlib import Path
root = Path(os.environ["FIXTURE_ROOT"])
args = sys.argv[1:]
scope = "user" if "--user" in args else "system"
args = [a for a in args if a != "--user"]
verb = args[0]
units = [a for a in args[1:] if not a.startswith("-") and a != "--"]
log = root / "systemctl.log"
def note(text):
    with log.open("a") as handle:
        handle.write(text + "\\n")
active = root / "active"
if verb == "show":
    if os.environ.get("FIXTURE_SHOW_FAILS") == "1":
        sys.exit(1)
    if "--property=TriggeredBy" in args:
        print(os.environ.get("FIXTURE_TRIGGERS", "") if units == ["docker.service"] else "")
    sys.exit(0)
if verb in ("stop", "start"):
    note(f"{scope} {verb} {' '.join(units)}")
    if verb == "start" and os.environ.get("FIXTURE_START_FAILS") == "1":
        sys.exit(1)
    if verb == "start" and os.environ.get("FIXTURE_SLOW") == "1":
        import time
        time.sleep(1)
    for unit in units:
        if verb == "stop":
            (active / unit).unlink(missing_ok=True)
        else:
            (active / unit).touch()
    sys.exit(0)
if verb == "is-active":
    if (root / "bus-down").exists():
        sys.exit(1)
    sys.exit(0 if (active / units[-1]).exists() else 3)
if verb == "is-enabled":
    if os.environ.get("FIXTURE_UNWANTED") == "1":
        print("disabled")
        sys.exit(1)
    print("enabled")
    sys.exit(0)
if verb == "reboot":
    note(f"{scope} reboot")
    sys.exit(0)
sys.exit(64)
''' % sys.executable

setup = f'''
set -uo pipefail
test_hooks=1
EX_USAGE=64 EX_DATAERR=65 EX_NOINPUT=66 EX_UNAVAILABLE=69 EX_SOFTWARE=70
RUN_LOG=""
NARRATE_NAME=atyrode
for module in narrate core git disruption apply maintenance; do
  . {shlex.quote(str(library))}/$module.sh
done
die() {{ printf 'atyrode: %s\\n' "$2" >&2; exit "$1"; }}
log_event() {{ :; }}
step_abandon_plan() {{ :; }}
actual_user() {{ printf 'alex\\n'; }}
paint() {{ shift; printf '%s' "$*"; }}
# What an operator's sudo does to the command it is given.
sudo() {{ [[ "$1" == -- ]] && shift; "$@"; }}
# Stands in for the analyzer after the units were stopped: safe once docker is down.
disruption_analyze() {{
  if [[ -e "$FIXTURE_ROOT/active/docker.service" ]]; then cat "$FIXTURE_ROOT/still-blocked"; else cat "$FIXTURE_ROOT/after-stop"; fi
}}
disruption_render() {{ printf 'rendered: %s\\n' "$(jq -r .status <<<"$1")" >&2; }}
host=fixture activation=nixos current=/c candidate=/n expected_user=alex
json=0 dry=0 plan=0 expected_disruption="" acknowledge_ssh_removal="" scopes=() original_args=(wsl --ref abc)
maintenance_eligible=${{FIXTURE_ELIGIBLE:-1}}
report="$(cat "$FIXTURE_ROOT/report")"
'''


class Run:
    def __init__(self, root, name, scenario, answers=b"", tty=True, extra_env=None):
        self.root = root
        env = dict(os.environ, FIXTURE_ROOT=str(root), NO_COLOR="1", ATYRODE_SYSTEMCTL=str(root / "systemctl"),
                   HOME=str(root))
        env.pop("_ATYRODE_TEST_TTY", None)
        env.update(extra_env or {})
        script = setup + scenario
        if tty:
            terminal, slave = os.openpty()
            os.write(terminal, answers)
            stdin = stdout = slave
        else:
            terminal = slave = None
            stdin = subprocess.DEVNULL
            stdout = subprocess.PIPE
        process = subprocess.Popen([bash, "-c", script, name], env=env, stdin=stdin, stdout=stdout,
                                   stderr=stdout if tty else subprocess.STDOUT, start_new_session=True)
        if tty:
            os.close(slave)
        self.process, self.terminal = process, terminal
        self.output = b""
        self.pump(lambda: False)

    def pump(self, until, timeout=20):
        deadline = time.monotonic() + timeout
        source = self.terminal if self.terminal is not None else self.process.stdout.fileno()
        while time.monotonic() < deadline:
            if self.process.poll() is not None:
                break
            if select.select([source], [], [], 0.05)[0]:
                try:
                    chunk = os.read(source, 65536)
                except OSError:
                    break
                self.output += chunk
            if until():
                return
        # drain what is left
        while True:
            try:
                if not select.select([source], [], [], 0.2)[0]:
                    break
                chunk = os.read(source, 65536)
            except OSError:
                break
            if not chunk:
                break
            self.output += chunk

    def finish(self):
        self.pump(lambda: False)
        status = self.process.wait(timeout=20)
        if self.terminal is not None:
            os.close(self.terminal)
        return status, self.output.decode(errors="replace").replace("\r", "")


def fixture(root, report, after_stop=None, still_blocked=None, running=("docker.service", "docker.socket")):
    for child in ("active",):
        (root / child).mkdir(exist_ok=True)
    for unit in running:
        (root / "active" / unit).touch()
    (root / "systemctl").write_text(systemctl_source)
    (root / "systemctl").chmod(0o755)
    (root / "report").write_text(json.dumps(report))
    (root / "after-stop").write_text(json.dumps(after_stop or safe("f" * 64)))
    (root / "still-blocked").write_text(json.dumps(still_blocked or report))
    (root / "systemctl.log").write_text("")


def log(root):
    return (root / "systemctl.log").read_text().splitlines()


DRAIN = '''
trap 'apply_exit_cleanup' EXIT
maintenance_drain_protected
printf 'expected=%s status=%s\\n' "$expected_disruption" "$(jq -r .status <<<"$report")" >&2
'''
DRAIN_AND_ACTIVATE = DRAIN + '''
maintenance_restore wanted
trap - EXIT
'''

with tempfile.TemporaryDirectory(prefix="apply-maintenance-") as temporary:
    base = Path(temporary)
    counter = [0]

    def sandbox():
        counter[0] += 1
        root = base / str(counter[0])
        root.mkdir()
        return root

    # --- protected services: yes -------------------------------------------------
    root = sandbox()
    fixture(root, blocked(DOCKER, OWNER))
    (root / "active" / "tern-workspace-daemon.service").touch()
    run = Run(root, "yes", DRAIN_AND_ACTIVATE, b"y\n", extra_env={"FIXTURE_TRIGGERS": "docker.socket"})
    status, text = run.finish()
    assert status == 0, text
    assert "system:docker.service -- it runs the containers on this machine and stopping it interrupts them." in text, text
    assert "system:tern-workspace-daemon.service -- it hosts live Tern workspace sessions." in text, text
    assert text.count("Stop them now so the update can restart them? [y/N]") == 1, text
    assert "expected=" + "f" * 64 + " status=safe" in text, text
    assert log(root) == [
        "system stop docker.socket docker.service",
        "system stop tern-workspace-daemon.service",
        "system start docker.socket docker.service",
        "system start tern-workspace-daemon.service",
    ], log(root)
    assert "started again: system:docker.service system:tern-workspace-daemon.service" in text, text
    assert (root / "active" / "docker.service").exists()

    # A unit the new generation no longer wants, or one the switch itself started, is not started twice.
    root = sandbox()
    fixture(root, blocked(DOCKER))
    run = Run(root, "unwanted", DRAIN_AND_ACTIVATE, b"y\n", extra_env={"FIXTURE_UNWANTED": "1"})
    status, text = run.finish()
    assert status == 0 and log(root) == ["system stop docker.service"], (text, log(root))
    assert "left stopped, the new generation does not run them: system:docker.service" in text, text

    # --- protected services: no ----------------------------------------------------
    root = sandbox()
    fixture(root, blocked(DOCKER))
    run = Run(root, "no", DRAIN + '''
disruption_enforce "$report" "$expected_disruption" /n "" "$(maintenance_protected_hint "$report")" ""
''', b"n\n", extra_env={"FIXTURE_TRIGGERS": "docker.socket"})
    status, text = run.finish()
    assert status == 69, (status, text)
    assert log(root) == [], log(root)
    assert "sudo systemctl stop docker.socket docker.service" in text, text
    assert text.rstrip().splitlines()[-1].startswith("then apply again") or "then apply again" in text, text

    # --- unattended: unchanged refusal, plus the commands --------------------------
    root = sandbox()
    fixture(root, blocked(OWN_USER_DOCKER))
    run = Run(root, "unattended", DRAIN + '''
disruption_enforce "$report" "$expected_disruption" /n "" "$(maintenance_protected_hint "$report")" ""
''', tty=False)
    status, text = run.finish()
    assert status == 69, (status, text)
    assert "Stop them now" not in text and log(root) == [], (text, log(root))
    assert "systemctl --user stop docker.service" in text, text
    assert "activation refused: it would disrupt a protected service" in text, text

    # --- never offered when anything else is wrong ----------------------------------
    for label, report, kwargs in (
        ("unknown", {**blocked(DOCKER), "reasons": [refusal(DOCKER), "system:x.service: unreadable"],
                     "effects": [DOCKER, {"scope": "system", "service": "x.service", "action": "unknown",
                                          "protected": True, "reason": "unreadable"}]}, {}),
        ("scope", blocked(DOCKER, extra=["system:other.service would be restarted but is outside the requested scope"]), {}),
        ("ssh removal", blocked(DOCKER, extra=["system:sshd.socket drops a declared ListenStream endpoint"]), {}),
        ("sshd", blocked(SSHD), {}),
        ("launchd", blocked({**DOCKER, "scope": "launchd"}), {}),
    ):
        root = sandbox()
        fixture(root, report)
        run = Run(root, label, DRAIN, b"y\n")
        status, text = run.finish()
        assert status == 0 and "Stop them now" not in text and log(root) == [], (label, text, log(root))
    root = sandbox()
    fixture(root, blocked(DOCKER))
    run = Run(root, "scoped", 'scopes=(system:docker.service) maintenance_eligible=0\n' + DRAIN, b"y\n")
    status, text = run.finish()
    assert "Stop them now" not in text and log(root) == [], (text, log(root))

    # --- failures after the stop start everything again -------------------------------
    root = sandbox()
    fixture(root, blocked(DOCKER, OWNER), after_stop=blocked(DOCKER))
    (root / "active" / "tern-workspace-daemon.service").touch()
    run = Run(root, "failure", '''
trap 'apply_exit_cleanup' EXIT
maintenance_drain_protected
die 70 'activation failed'
''', b"y\n")
    # The re-preview stays blocked: the drain itself fails and starts them again.
    status, text = run.finish()
    assert status == 69, (status, text)
    assert log(root) == [
        "system stop docker.service", "system stop tern-workspace-daemon.service",
        "system start docker.service", "system start tern-workspace-daemon.service"], (log(root), text)
    assert "still not safe" in text and "started again: system:docker.service system:tern-workspace-daemon.service" in text, text

    root = sandbox()
    fixture(root, blocked(DOCKER))
    run = Run(root, "activation-fails", DRAIN + "die 70 'nh failed while activating'\n", b"y\n")
    status, text = run.finish()
    assert status == 70, (status, text)
    assert log(root) == ["system stop docker.service", "system start docker.service"], (log(root), text)
    assert "started again: system:docker.service" in text, text

    root = sandbox()
    fixture(root, blocked(DOCKER))
    run = Run(root, "start-fails", DRAIN + "die 70 'nh failed while activating'\n", b"y\n",
              extra_env={"FIXTURE_START_FAILS": "1"})
    status, text = run.finish()
    assert status == 70, (status, text)
    assert "could not be started: system:docker.service" in text, text
    assert "start it with: sudo systemctl start docker.service" in text, text

    root = sandbox()
    fixture(root, blocked(DOCKER))
    run = Run(root, "interrupt", DRAIN + "kill -INT $$; sleep 5\n", b"y\n")
    status, text = run.finish()
    assert status == 130, (status, text)
    assert log(root) == ["system stop docker.service", "system start docker.service"], (log(root), text)

    root = sandbox()
    fixture(root, blocked(DOCKER))
    run = Run(root, "terminate", DRAIN + "kill -TERM $$; sleep 5\n", b"y\n")
    status, text = run.finish()
    assert status == 143 and log(root) == ["system stop docker.service", "system start docker.service"], (status, log(root), text)

    # --- SSH access removal ------------------------------------------------------------
    ack = "a" * 64
    ssh_report = {"status": "blocked", "fingerprint": "", "effects": [],
                  "reasons": ["system:sshd.socket drops a declared ListenStream endpoint"], "sshRemovalFingerprint": ack}
    ssh_scenario = '''
maintenance_confirm_ssh_removal
printf 'ack=%s\\n' "$acknowledge_ssh_removal" >&2
disruption_enforce "$report" "$expected_disruption" /n "$acknowledge_ssh_removal" "" "$(maintenance_ssh_hint "$report")"
printf 'enforced\\n' >&2
'''
    root = sandbox()
    fixture(root, ssh_report)
    status, text = Run(root, "ssh-yes", ssh_scenario, b"y\n").finish()
    assert status == 0 and f"ack={ack}" in text and "enforced" in text, (status, text)
    assert "  - system:sshd.socket drops a declared ListenStream endpoint" in text, text
    assert text.count("Remove this SSH access? [y/N]") == 1, text
    root = sandbox()
    fixture(root, ssh_report)
    status, text = Run(root, "ssh-no", ssh_scenario, b"n\n").finish()
    assert status == 69 and "ack=\n" in text and "enforced" not in text, (status, text)
    assert f"atyrode apply wsl --ref abc --acknowledge-ssh-removal {ack}" in text, text
    root = sandbox()
    fixture(root, ssh_report)
    status, text = Run(root, "ssh-unattended", ssh_scenario, tty=False).finish()
    assert status == 69 and "Remove this SSH access?" not in text and "ack=\n" in text, (status, text)

    # --- reboot ---------------------------------------------------------------------------
    def kernels(root, booted, running):
        for name, kernel in (("booted", booted), ("running", running)):
            system = root / name
            system.mkdir()
            target = root / f"kernel-{kernel}"
            target.touch()
            (system / "kernel").symlink_to(target)
        return {"_ATYRODE_TEST_BOOTED_SYSTEM": str(root / "booted"), "_ATYRODE_TEST_CURRENT_SYSTEM": str(root / "running")}

    reboot = "maintenance_reboot_offer nixos\n"
    root = sandbox()
    fixture(root, safe("1" * 64))
    status, text = Run(root, "reboot-yes", reboot, b"y\n", extra_env=kernels(root, "old", "new")).finish()
    assert status == 0 and "A reboot is needed to run the new kernel." in text, text
    assert text.count("Reboot now? [y/N]") == 1 and log(root) == ["system reboot"], (text, log(root))
    root = sandbox()
    fixture(root, safe("1" * 64))
    status, text = Run(root, "reboot-no", reboot, b"\n", extra_env=kernels(root, "old", "new")).finish()
    assert "Reboot now? [y/N]" in text and log(root) == [], (text, log(root))
    root = sandbox()
    fixture(root, safe("1" * 64))
    status, text = Run(root, "reboot-unattended", reboot, tty=False, extra_env=kernels(root, "old", "new")).finish()
    assert "A reboot is needed to run the new kernel." in text and "Reboot now?" not in text and log(root) == [], (text, log(root))
    root = sandbox()
    fixture(root, safe("1" * 64))
    status, text = Run(root, "reboot-same", reboot, b"y\n", extra_env=kernels(root, "same", "same")).finish()
    assert "reboot" not in text.lower() and log(root) == [], (text, log(root))
    root = sandbox()
    fixture(root, safe("1" * 64))
    status, text = Run(root, "reboot-wsl", "maintenance_reboot_offer nixos-wsl\n", b"y\n",
                       extra_env=kernels(root, "old", "new")).finish()
    assert "reboot" not in text.lower() and log(root) == [], (text, log(root))

    # --- WSL CI burst ----------------------------------------------------------------------
    burst = '''
marker="$FIXTURE_ROOT/atyrode-wsl-ci-enabled"
if maintenance_drain_ci "$marker"; then echo drained >&2; else echo refused >&2; fi
'''
    drain_command = {"ATYRODE_CI_BURST": ""}
    for name, answer, expected in (("burst-yes", b"y\n", "drained"), ("burst-no", b"n\n", "refused")):
        root = sandbox()
        fixture(root, safe("1" * 64))
        (root / "atyrode-wsl-ci-enabled").touch()
        (root / "ci-burst").write_text(f'#!/bin/sh\necho "$@" >> "{root}/ci-burst.log"\nrm -f "{root}/atyrode-wsl-ci-enabled"\n')
        (root / "ci-burst").chmod(0o755)
        status, text = Run(root, name, burst, answer, extra_env={"ATYRODE_CI_BURST": str(root / "ci-burst")}).finish()
        assert expected in text and text.count("Drain CI now (ci-burst off) and continue? [y/N]") == 1, text
        assert (root / "ci-burst.log").exists() == (expected == "drained"), text
        assert (root / "atyrode-wsl-ci-enabled").exists() == (expected == "refused"), text
    root = sandbox()
    fixture(root, safe("1" * 64))
    (root / "atyrode-wsl-ci-enabled").touch()
    status, text = Run(root, "burst-unattended", burst, tty=False).finish()
    assert "refused" in text and "Drain CI" not in text and (root / "atyrode-wsl-ci-enabled").exists(), text

    # --- eligibility is decided once, from the invocation --------------------------------
    # A run bound to a fingerprint or a scope, or producing structured output,
    # never prompts, for any of the four offers, even on a terminal.
    for label, report, scenario in (
        ("drain", blocked(DOCKER), DRAIN),
        ("ssh", ssh_report, "maintenance_confirm_ssh_removal\nprintf 'ack=%s\\n' \"$acknowledge_ssh_removal\" >&2\n"),
        ("ci", safe("1" * 64), burst),
        ("reboot", safe("1" * 64), reboot),
    ):
        root = sandbox()
        fixture(root, report)
        (root / "atyrode-wsl-ci-enabled").touch()
        (root / "ci-burst").write_text("#!/bin/sh\nexit 0\n")
        (root / "ci-burst").chmod(0o755)
        env = {"FIXTURE_ELIGIBLE": "0", "ATYRODE_CI_BURST": str(root / "ci-burst"), **kernels(root, "old", "new")}
        status, text = Run(root, f"ineligible-{label}", scenario, b"y\n", extra_env=env).finish()
        for prompt in ("Stop them now", "Remove this SSH access", "Drain CI now", "Reboot now"):
            assert prompt not in text, (label, text)
        assert log(root) == [] and not (root / "ci-burst.log").exists(), (label, text, log(root))
        assert (root / "atyrode-wsl-ci-enabled").exists(), (label, text)

    # Production builds need a real stdin terminal; the override is for test builds.
    root = sandbox()
    fixture(root, safe("1" * 64))
    (root / "atyrode-wsl-ci-enabled").touch()
    status, text = Run(root, "production-pipe", "test_hooks=0\n" + burst, tty=False,
                       extra_env={"_ATYRODE_TEST_TTY": "1"}).finish()
    assert "refused" in text and "Drain CI" not in text and (root / "atyrode-wsl-ci-enabled").exists(), text

    # --- recovery -------------------------------------------------------------------------
    # A signal in the middle of recovery does not abandon the units after it.
    root = sandbox()
    fixture(root, blocked(DOCKER, OWNER))
    (root / "active" / "tern-workspace-daemon.service").touch()
    status, text = Run(root, "signal-in-recovery", DRAIN + "(sleep 0.4; kill -TERM $$) &\ndie 70 'activation failed'\n", b"y\n",
                       extra_env={"FIXTURE_SLOW": "1"}).finish()
    assert status == 70, (status, text)
    assert log(root)[-2:] == ["system start docker.service", "system start tern-workspace-daemon.service"], (log(root), text)

    # Sockets are judged on their own: a socket the switch left down is started
    # even though its service came back, and failure recovery starts only what ran.
    root = sandbox()
    fixture(root, blocked(DOCKER))
    status, text = Run(root, "socket-left-down", DRAIN + ": > \"$FIXTURE_ROOT/active/docker.service\"\nmaintenance_restore wanted\n", b"y\n",
                       extra_env={"FIXTURE_TRIGGERS": "docker.socket"}).finish()
    assert log(root) == ["system stop docker.socket docker.service", "system start docker.socket"], (log(root), text)
    root = sandbox()
    fixture(root, blocked(DOCKER), running=("docker.service",))
    status, text = Run(root, "socket-was-down", DRAIN + "die 70 'activation failed'\n", b"y\n",
                       extra_env={"FIXTURE_TRIGGERS": "docker.socket"}).finish()
    assert log(root) == ["system stop docker.service", "system start docker.service"], (log(root), text)

    # A manager that cannot say what triggers a unit is not guessed at.
    root = sandbox()
    fixture(root, blocked(DOCKER))
    status, text = Run(root, "triggers-unreadable", DRAIN, b"y\n", extra_env={"FIXTURE_SHOW_FAILS": "1"}).finish()
    assert "Stop them now" not in text and log(root) == [] and "will not stop it for you" in text, (text, log(root))

    # A state that cannot be read after activation is a failed restore, not an unwanted unit.
    root = sandbox()
    fixture(root, blocked(DOCKER))
    status, text = Run(root, "bus-down", DRAIN + "touch \"$FIXTURE_ROOT/bus-down\"\nmaintenance_restore wanted\necho \"restore=$?\" >&2\n", b"y\n").finish()
    assert "restore=1" in text and "could not be started: system:docker.service (its state could not be read)" in text, text
    assert "left stopped" not in text, text

    # A user unit named without an account is every live manager's: only the sole manager is drained.
    global_user = {**USER_DOCKER}
    for label, others, offered in (("sole", [], True), ("other-manager", ["4242"], False)):
        root = sandbox()
        fixture(root, blocked(global_user))
        run_dir = root / "run-user"
        run_dir.mkdir()
        for entry in [str(os.getuid()), *others]:
            (run_dir / entry).mkdir()
        status, text = Run(root, f"user-{label}", DRAIN, b"n\n", extra_env={"_ATYRODE_TEST_RUN_USER_DIR": str(run_dir)}).finish()
        assert ("Stop them now" in text) == offered, (label, text)
    # ...while a unit the report ties to this account needs no such proof.
    root = sandbox()
    fixture(root, blocked({**USER_DOCKER, "user": "alex"}))
    run_dir = root / "run-user"
    run_dir.mkdir()
    (run_dir / "4242").mkdir()
    status, text = Run(root, "user-own", DRAIN, b"n\n", extra_env={"_ATYRODE_TEST_RUN_USER_DIR": str(run_dir)}).finish()
    assert "Stop them now" in text, text

    # --- reboot inside a supervised job is requested, not performed -------------------------
    root = sandbox()
    fixture(root, safe("1" * 64))
    status, text = Run(root, "reboot-job", f"apply_job_worker=1 apply_job_directory={shlex.quote(str(root))}\n" + reboot, b"y\n",
                       extra_env=kernels(root, "old", "new")).finish()
    assert (root / "reboot-requested").exists() and log(root) == [], (text, log(root))

print("apply maintenance: protected-service drain and restore, CI drain, SSH removal and reboot prompts passed")
