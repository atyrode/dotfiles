"""The CI hosts' admission drain (modules/nixos/myparcelle-ci-drain.bash) against a
fake GitHub (a local HTTP server) and a fake systemctl that records its calls:
what `on` stops, leaves and refuses to guess about, what `status` reports,
what `wait` waits for, what `off` restarts, and that the token reaches
GitHub in a header and nowhere else.

    python3 ci-host-drain-test.py SCRIPT ROOT PORT
"""

import fcntl
import glob
import json
import os
import shutil
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SCRIPT, ROOT, PORT = sys.argv[1], sys.argv[2], int(sys.argv[3])
SLOTS = range(1, 7)
TOKEN = "ghp_" + os.urandom(16).hex()
FLAG = f"{ROOT}/var/lib/myparcelle-ci-drain/drain"
TOKEN_FILE = f"{ROOT}/token"
FAKE = f"{ROOT}/fake"
REPO = "tyrode-dev/myParcelle"

# What the fake GitHub answers per runner id, and what reached it.
runners = {}
requests = []
leaks = []


def scan_processes():
    """Where the token must never be: any process's argv or environment."""
    needle = TOKEN.encode()
    for kind in ("cmdline", "environ"):
        for path in glob.glob(f"/proc/[0-9]*/{kind}"):
            try:
                with open(path, "rb") as f:
                    if needle in f.read():
                        leaks.append(path)
            except OSError:
                pass


class Handler(BaseHTTPRequestHandler):
    def handle_any(self):
        scan_processes()
        prefix = f"/repos/{REPO}/actions/runners/"
        assert self.path.startswith(prefix), self.path
        rid = int(self.path[len(prefix):])
        requests.append((self.command, rid, self.headers.get("Authorization")))
        answer = runners.get(rid, {}).get(self.command, (404, {"message": "Not Found"}))
        if isinstance(answer, list):  # successive answers, the last one stays
            answer = answer.pop(0) if len(answer) > 1 else answer[0]
        status, payload = answer
        body = json.dumps(payload).encode() if payload is not None else b""
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    do_GET = do_DELETE = handle_any

    def log_message(self, *_):
        pass


def serve():
    server = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


server = serve()


def reset():
    shutil.rmtree(ROOT + "/var", ignore_errors=True)
    shutil.rmtree(ROOT + "/run", ignore_errors=True)
    shutil.rmtree(FAKE, ignore_errors=True)
    shutil.rmtree(ROOT + "/logs", ignore_errors=True)
    os.makedirs(ROOT + "/logs")
    os.makedirs(ROOT + "/var/lib")
    os.makedirs(ROOT + "/run")
    os.makedirs(FAKE)
    with open(TOKEN_FILE, "w") as f:
        f.write(TOKEN + "\n")
    runners.clear()
    del requests[:], leaks[:]
    for slot in SLOTS:
        unit(slot, "inactive", "dead")


def unit(slot, active, sub, runner=None, **extra):
    """A slot's unit in the fake systemd, and its runtime directory."""
    name = f"myparcelle-ci-runner-{slot}.service"
    with open(f"{FAKE}/{name}.json", "w") as f:
        json.dump({"ActiveState": active, "SubState": sub, **extra}, f)
    directory = f"{ROOT}/run/myparcelle-ci-runner-{slot}"
    os.makedirs(directory, exist_ok=True)
    if runner is not None:
        with open(f"{directory}/runner-id", "w") as f:
            f.write(f"{runner}\n")
    elif os.path.exists(f"{directory}/runner-id"):
        os.unlink(f"{directory}/runner-id")


IDLE_LOG = "[RUNNER 2026-12-09 22:35:19Z INFO Runner] Listening for Jobs\n"
JOB_LOG = IDLE_LOG + "[WORKER 2026-12-09 22:35:20Z INFO Worker] Version: 2.338.2\n"


def runner_log(slot, text):
    """What the slot's runner container has logged; None: the log cannot be read."""
    path = f"{ROOT}/logs/{slot}"
    if text is None:
        if os.path.exists(path):
            os.unlink(path)
    else:
        with open(path, "w") as f:
            f.write(text)


def registered(slot, runner, delete, busy=None, log=IDLE_LOG, get=None, **extra):
    """An active slot holding a runner: GitHub's answers for deleting and reading it
    (busy: one answer for every read, or a list of successive ones) and its log."""
    unit(slot, "active", "running", runner=runner, **extra)
    runners[runner] = {"DELETE": delete}
    if busy is not None:
        reads = busy if isinstance(busy, list) else [busy]
        runners[runner]["GET"] = [(200, {"id": runner, "busy": b}) for b in reads]
    if get is not None:
        runners[runner]["GET"] = get
    runner_log(slot, log)


def lease(slot):
    os.makedirs(f"{ROOT}/var/lib/myparcelle-ci-slot-{slot}")
    open(f"{ROOT}/var/lib/myparcelle-ci-slot-{slot}/lease", "w").close()


def drain_on():
    os.makedirs(os.path.dirname(FLAG), exist_ok=True)
    open(FLAG, "w").close()


def run(*args):
    done = subprocess.run(
        [SCRIPT, *args],
        capture_output=True,
        text=True,
        env={"PATH": os.environ["PATH"], "FAKE_SYSTEMCTL": FAKE},
    )
    return done.returncode, done.stdout, done.stderr


def calls(verb=None):
    path = f"{FAKE}/calls.jsonl"
    if not os.path.exists(path):
        return []
    with open(path) as f:
        every = [json.loads(line) for line in f]
    return [c for c in every if verb is None or c["argv"][0] == verb]


def touched(verb):
    """The slots a verb was sent to, in order."""
    return [int(c["argv"][-1].split("-")[-1].split(".")[0]) for c in calls(verb)]


def flag_set():
    return os.path.exists(FLAG)


def requested():
    return [(m, rid) for m, rid, _ in requests]


reset()

# --- on: an idle slot's runner is read, deleted and, once GitHub accepts, stopped;
# a busy one is never deleted and left to finish.
registered(1, 101, (204, None), busy=False)
registered(2, 102, (422, {"message": "Bad request - Runner is running a job"}), busy=True)
unit(4, "inactive", "dead")
unit(5, "activating", "auto-restart")
registered(6, 106, (204, None), busy=False)
code, out, err = run("on")
assert code == 0, (code, out, err)
assert flag_set()
assert touched("stop") == [1, 6], calls()
assert sorted(requested()) == [("DELETE", 101), ("DELETE", 106), ("GET", 101), ("GET", 102), ("GET", 106)], requests
assert all(auth == f"Bearer {TOKEN}" for _, _, auth in requests), requests
assert "slot 1: runner 101 removed from GitHub; slot stopped" in out, out
assert "slot 2: running a job" in out, out
assert "slot 4: already inactive" in out and "slot 5: between jobs" in out, out
assert "drained:" in out and err == "", (out, err)
# The token reached GitHub in a header and nowhere else: not a process's argv
# or environment (sampled while each request was in flight), not an output,
# not the environment of anything the script ran.
assert not leaks, f"the token reached a process argv or environment: {leaks}"
assert TOKEN not in out + err
assert TOKEN not in json.dumps(calls())

# --- on: what GitHub will not confirm is never guessed: left running, reported, nonzero.
reset()
registered(1, 101, (204, None), busy=False)
registered(2, 102, (500, {"message": "boom"}), busy=[False, False])
registered(3, 103, (204, None), get=(403, {"message": "Resource not accessible"}))
registered(4, 104, (404, {"message": "Not Found"}), busy=[False, False])  # 404 is not "already gone": it also means no access
registered(5, 105, (422, {"message": "Runner is running a job"}), busy=[False, True])  # a job arrived meanwhile
code, out, err = run("on")
assert code == 1, (code, out, err)
assert touched("stop") == [1], calls()
assert "slot 2: GitHub answered HTTP 500 removing runner 102" in err, err
assert "slot 3: GitHub answered HTTP 403 reading runner 103" in err, err
assert ("DELETE", 103) not in requested(), requests
assert "slot 4: GitHub answered HTTP 404 removing runner 104" in err, err
assert "slot 5: running a job (GitHub refused to remove runner 105, HTTP 422)" in out, out
assert "not drained: 3 slot(s)" in err and flag_set(), err

# A job that reached the runner before its removal was accepted is not stopped.
reset()
registered(1, 101, (204, None), busy=False, log=JOB_LOG)
code, out, err = run("on")
assert code == 0 and touched("stop") == [], (code, out, err)
assert "slot 1: a job reached runner 101 before GitHub removed it; left running to finish" in err, err

# A log that cannot be read rules nothing out: the slot is left, and a second `on`
# (GitHub now answers 404 for the removed runner) finishes without asking again.
reset()
registered(1, 101, (204, None), busy=False, log=None)
code, out, err = run("on")
assert code == 1 and touched("stop") == [] and "its log cannot be read" in err, (code, out, err)
assert os.path.exists(f"{os.path.dirname(FLAG)}/removed-1")
runners[101] = {}
runner_log(1, IDLE_LOG)
del requests[:]
code, out, err = run("on")
assert code == 0 and touched("stop") == [1] and requests == [], (code, out, err, requests)
assert "was removed from GitHub by an earlier on" in out, out
assert not os.path.exists(f"{os.path.dirname(FLAG)}/removed-1")

# A stop that fails after an accepted deletion is an error too, and is remembered.
reset()
registered(1, 101, (204, None), busy=False, stop_fails=True)
code, out, err = run("on")
assert code == 1 and "stopping the unit failed" in err, (code, out, err)
assert run("off")[0] == 0  # the remembered removal goes with the flag
assert not os.path.exists(f"{os.path.dirname(FLAG)}/removed-1")

# A GitHub that does not answer is no acceptance.
reset()
registered(1, 101, (204, None), busy=False)
server.shutdown()
server.server_close()
code, out, err = run("on")
assert code == 1 and touched("stop") == [] and "HTTP 000 reading runner 101" in err, (code, out, err)
server = serve()

# --- on: a slot still starting has no registration yet; it is handled once it mints one.
reset()
unit(
    3, "activating", "start-pre",
    script=[
        {"ActiveState": "activating", "SubState": "start-pre"},
        {"ActiveState": "activating", "SubState": "start-pre"},
        {"ActiveState": "active", "SubState": "running", "write": {f"{ROOT}/run/myparcelle-ci-runner-3/runner-id": "303\n"}},
    ],
)
runners[303] = {"GET": (200, {"busy": False}), "DELETE": (204, None)}
runner_log(3, IDLE_LOG)
code, out, err = run("on")
assert code == 0, (code, out, err)
assert touched("stop") == [3] and requested() == [("GET", 303), ("DELETE", 303)], (calls(), requests)

# ... or, if it never does, `on` refuses to call the host drained, and stops nothing.
reset()
unit(3, "activating", "start-pre")
code, out, err = run("on")
assert code == 1 and touched("stop") == [] and "slot 3: still starting" in err and flag_set(), (code, out, err)

# --- on refused before any change: no token, or another on/off running.
reset()
os.unlink(TOKEN_FILE)
code, out, err = run("on")
assert code == 2 and not flag_set() and calls() == [] and requests == [], (code, out, err)
reset()
os.makedirs(os.path.dirname(FLAG), exist_ok=True)
with open(os.path.dirname(FLAG) + "/lock", "w") as held:
    fcntl.flock(held, fcntl.LOCK_EX)
    code, out, err = run("on")
    assert code == 2 and "another on or off" in err and not flag_set() and calls() == [], (code, out, err)
    code, out, err = run("off")
    assert code == 2 and "another on or off" in err and calls() == [], (code, out, err)

# --- status.
reset()
drain_on()
registered(2, 102, (204, None), busy=True)
registered(3, 103, (204, None), busy=False)
unit(4, "inactive", "dead")
lease(4)
unit(5, "activating", "auto-restart")
registered(6, 106, (204, None))
runners[106]["GET"] = (500, {"message": "boom"})
code, out, err = run("status")
assert code == 0 and err == "", (code, out, err)
assert out.splitlines() == [
    "drain: on",
    "slot 1: inactive-by-drain",
    "slot 2: running-job",
    "slot 3: idle-registered",
    "slot 4: quarantined",
    "slot 5: restarting",
    "slot 6: other (GitHub answered HTTP 500 for runner 106)",
], out
assert [m for m, _ in requested()] == ["GET"] * 3 and calls("stop") == [] and calls("start") == [], (requests, calls())
os.unlink(FLAG)
code, out, err = run("status")
assert out.splitlines()[:2] == ["drain: off", "slot 1: inactive"], out
unit(3, "activating", "start-pre")
assert "slot 3: starting" in run("status")[1]
unit(3, "active", "running")  # a unit that claims to run with no registration is reported, not guessed
assert "slot 3: other (unit is active (running) without a runner registration)" in run("status")[1]

# --- wait.
reset()
code, out, err = run("wait", "--timeout", "1")
assert code == 2 and "run on first" in err, (code, out, err)  # nothing would ever become inactive
drain_on()
assert run("wait", "--timeout", "1")[0] == 0
unit(
    2, "active", "running",
    script=[{"ActiveState": "active", "SubState": "running"}] * 3
    + [
        {"ActiveState": "deactivating", "SubState": "stop-sigterm"},
        {"ActiveState": "activating", "SubState": "auto-restart"},
        {"ActiveState": "inactive", "SubState": "dead"},
    ],
)
started = time.monotonic()
code, out, err = run("wait", "--timeout", "30")
assert code == 0 and "every slot is inactive" in out, (code, out, err)
assert time.monotonic() - started < 25
unit(5, "active", "running")  # a job that does not end
code, out, err = run("wait", "--timeout", "1")
assert code == 1 and "not yet inactive: 5" in err, (code, out, err)
for bad in (["--timeout"], ["--timeout", "soon"], ["--timeout", "-1"], ["--now"], ["extra"]):
    assert run("wait", *bad)[0] == 2, bad

# --- off: the flag goes, then the slots the drain left inactive start; others are left alone.
reset()
drain_on()
unit(2, "active", "running", runner=102)
unit(3, "inactive", "dead")
lease(3)
unit(4, "activating", "auto-restart")
unit(5, "inactive", "dead", start_fails=True)
code, out, err = run("off")
assert code == 1 and not flag_set(), (code, out, err)
assert touched("start") == [1, 5, 6], calls()
assert all(c["argv"][:2] == ["start", "--no-block"] for c in calls("start")), calls()
assert "slot 3: quarantined (lease present); not started" in out and "slot 5: start failed" in err, (out, err)
assert calls("stop") == [] and requests == []
reset()
code, out, err = run("off")
assert code == 0 and touched("start") == [1, 2, 3, 4, 5, 6], (code, out, err)  # nothing to undo is not an error

# --- usage.
for args in ((), ("drain",), ("on", "now"), ("status", "-v")):
    assert run(*args)[0] == 2, args
assert run("--help")[0] == 0

assert not leaks, f"the token reached a process argv or environment: {leaks}"
print("ci-host-drain: ok")
