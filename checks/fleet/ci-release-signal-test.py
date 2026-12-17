"""The release-first helper (modules/nixos/myparcelle-ci-release-signal.bash)
against a fake GitHub (a local HTTP server), a fake systemctl, a fake
systemd-run and a fake runner log: the decision at mint time (modes, A/B by
head-SHA parity, covered demand, the cap, the host-bound rule), the surplus
check (rank, signal age, drain, log checks, the removal race), ETags and the
call budget, fail-open, and that the only endpoints it ever reaches are the
runs list, the jobs list of a run, the runner list and the single-runner read
and delete of the removal protocol, each with its own token.

    python3 ci-release-signal-test.py ROOT PORT NAME=HELPER...
"""

import fcntl
import glob
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit

ROOT, PORT = sys.argv[1], int(sys.argv[2])
HELPERS = dict(arg.split("=", 1) for arg in sys.argv[3:])
REPO = "tyrode-dev/myParcelle"
SIGNAL_TOKEN = "github_pat_" + os.urandom(41).hex()[:82]
REGISTRAR_TOKEN = "ghp_" + os.urandom(16).hex()
STATE = f"{ROOT}/var/lib/myparcelle-ci-release-first"
RUN = f"{ROOT}/release-run"
DRAIN = f"{ROOT}/var/lib/myparcelle-ci-drain"
FAKE = f"{ROOT}/fake"
SIGNAL_TOKEN_FILE = f"{ROOT}/signal-token"
REGISTRAR_TOKEN_FILE = f"{ROOT}/registrar-token"

POOL = ["self-hosted", "linux", "x64", "ci-shared"]
HOST_BOUND = ["self-hosted", "linux", "x64", "ci-shared", "ci-01", "ci-01-host"]
PROD_IMAGE = ["self-hosted", "linux", "x64", "ci-shared", "ci-01-host", "ci-01-production-image"]
EVEN, ODD = "a" * 39 + "2", "b" * 39 + "3"

# What the fake GitHub holds, what it was asked, and where it was asked wrongly.
data = {}
requests = []
violations = []
leaks = []

ALLOWED = [
    ("GET", re.compile(rf"^/repos/{REPO}/actions/runs\?event=workflow_dispatch&status=(queued|in_progress)&per_page=100$"), "signal"),
    ("GET", re.compile(rf"^/repos/{REPO}/actions/runs/[1-9][0-9]*/jobs\?filter=latest&per_page=100$"), "signal"),
    ("GET", re.compile(rf"^/repos/{REPO}/actions/runners\?per_page=100$"), "registrar"),
    ("GET", re.compile(rf"^/repos/{REPO}/actions/runners/[1-9][0-9]*$"), "registrar"),
    ("DELETE", re.compile(rf"^/repos/{REPO}/actions/runners/[1-9][0-9]*$"), "registrar"),
]


def scan_processes():
    """Where neither token may be: any process's argv or environment."""
    for needle in (SIGNAL_TOKEN.encode(), REGISTRAR_TOKEN.encode()):
        for kind in ("cmdline", "environ"):
            for path in glob.glob(f"/proc/[0-9]*/{kind}"):
                try:
                    with open(path, "rb") as f:
                        if needle in f.read():
                            leaks.append(path)
                except OSError:
                    pass


def probe_drain():
    """What `drain on` meets while a refresh is in flight: its lock must be free, and a drain may begin."""
    if data.get("probe_drain"):
        with open(f"{DRAIN}/lock", "a") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                data.setdefault("lock_free", []).append(True)
                fcntl.flock(lock, fcntl.LOCK_UN)
            except OSError:
                data.setdefault("lock_free", []).append(False)
    if data.get("drain_begins"):
        open(f"{DRAIN}/drain", "w").close()


class Handler(BaseHTTPRequestHandler):
    def handle_any(self):
        scan_processes()
        if self.command == "GET" and "per_page" in self.path:
            probe_drain()
        auth = self.headers.get("Authorization")
        kind = {f"Bearer {SIGNAL_TOKEN}": "signal", f"Bearer {REGISTRAR_TOKEN}": "registrar"}.get(auth, "unknown")
        requests.append((self.command, self.path, kind, self.headers.get("If-None-Match")))
        wanted = [k for m, rx, k in ALLOWED if m == self.command and rx.match(self.path)]
        if not wanted:
            violations.append(f"{self.command} {self.path}: not an allowed endpoint")
            return self.answer(404, {"message": "Not Found"})
        if wanted[0] != kind:
            violations.append(f"{self.command} {self.path}: sent with the {kind} token, belongs to {wanted[0]}")
            return self.answer(401, {"message": "Bad credentials"})
        url = urlsplit(self.path)
        path = url.path[len(f"/repos/{REPO}/actions/"):]
        if path == "runs":
            status = re.search(r"status=([a-z_]+)", url.query).group(1)
            return self.listing(f"runs:{status}", {"total_count": 0, "workflow_runs": data.get("runs", {}).get(status, [])})
        if path.startswith("runs/"):
            rid = int(path.split("/")[1])
            return self.listing(f"jobs:{rid}", {"total_count": 0, "jobs": data.get("jobs", {}).get(rid, [])})
        if path == "runners":
            return self.listing("runners", {"total_count": 0, "runners": data.get("runners", [])})
        rid = int(path.split("/")[1])
        runner = next((r for r in data.get("runners", []) if r["id"] == rid), None)
        if self.command == "DELETE":
            code = data.get("delete", {}).get(rid, 204 if runner else 404)
            if code // 100 == 2:
                data["runners"] = [r for r in data["runners"] if r["id"] != rid]
                data.setdefault("deleted", []).append(rid)
                after = data.get("log_after_delete", {}).get(rid)
                if after:
                    with open(after[0], "w") as f:
                        f.write(after[1])
            return self.answer(code, None if code == 204 else {"message": "refused"})
        if runner is None:
            return self.answer(404, {"message": "Not Found"})
        return self.answer(200, {"id": rid, "busy": runner["busy"]})

    def listing(self, key, payload):
        override = data.get("fail", {}).get(key.split(":")[0]) or data.get("fail", {}).get(key)
        if override:
            if override == "garbage":
                return self.answer(200, None, raw=b"<html>not json</html>")
            return self.answer(override, {"message": "failure"})
        body = json.dumps(payload).encode()
        etag = '"' + hashlib.md5(body).hexdigest() + '"' if data.get("etags", True) else None
        if etag and self.headers.get("If-None-Match") == etag:
            return self.answer(304, None, etag=etag)
        return self.answer(200, None, raw=body, etag=etag)

    def answer(self, code, payload, raw=None, etag=None):
        body = raw if raw is not None else (json.dumps(payload).encode() if payload is not None else b"")
        self.send_response(code)
        if etag:
            self.send_header("ETag", etag)
        if data.get("ratelimit"):
            self.send_header("X-RateLimit-Remaining", str(data["ratelimit"][0]))
            self.send_header("X-RateLimit-Reset", str(data["ratelimit"][1]))
        self.send_header("Content-Length", str(0 if code == 304 else len(body)))
        self.end_headers()
        if code != 304:
            self.wfile.write(body)

    do_GET = do_DELETE = handle_any

    def log_message(self, *_):
        pass


server = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
threading.Thread(target=server.serve_forever, daemon=True).start()


def reset():
    for directory in (STATE, RUN, DRAIN, FAKE, f"{ROOT}/logs", f"{ROOT}/run"):
        shutil.rmtree(directory, ignore_errors=True)
        os.makedirs(directory)
    for path, token in ((SIGNAL_TOKEN_FILE, SIGNAL_TOKEN), (REGISTRAR_TOKEN_FILE, REGISTRAR_TOKEN)):
        with open(path, "w") as f:
            f.write(token + "\n")
    data.clear()
    data.update({"runs": {}, "jobs": {}, "runners": []})
    del requests[:], violations[:], leaks[:]


# --- fixtures ----------------------------------------------------------------


def workflow_run(rid, sha, status="queued", title="check full qualification (suite shards: 4)", branch=None, path=".github/workflows/check.yml", event="workflow_dispatch"):
    return {
        "id": rid, "head_sha": sha, "head_branch": branch or f"release-check/{sha}", "path": path,
        "event": event, "status": status, "display_title": title,
    }


def job(name, labels, status="queued", conclusion=None):
    return {"name": name, "labels": labels, "status": status, "conclusion": conclusion}


def add_run(run, jobs=()):
    data["runs"].setdefault(run["status"], []).append(run)
    data["jobs"][run["id"]] = list(jobs)


def pool_jobs(n, status="queued"):
    return [job(f"suite-shard ordinary {i + 1}", POOL, status) for i in range(n)]


def runner(rid, name, busy=False, labels=("self-hosted", "linux", "x64", "ci-shared", "ci-release-first")):
    data["runners"].append({"id": rid, "name": name, "busy": busy, "status": "online", "labels": [{"name": n} for n in labels]})


def helper(variant, *args):
    done = subprocess.run(
        [HELPERS[variant], *args],
        capture_output=True,
        text=True,
        env={"PATH": os.environ["PATH"], "FAKE": FAKE, "HOME": ROOT},
    )
    for text in (done.stdout, done.stderr):
        for token in (SIGNAL_TOKEN, REGISTRAR_TOKEN):
            assert token not in text, "a token reached the helper's output"
    return done.returncode, done.stdout, done.stderr


def decide(variant, slot):
    code, out, err = helper(variant, "decide", str(slot))
    assert code == 0, (code, out, err)
    assert out.strip() in ("release", "normal"), out
    return out.strip(), err


def calls(name):
    path = f"{FAKE}/{name}.log"
    if not os.path.exists(path):
        return []
    with open(path) as f:
        return [line.split() for line in f]


def requested(kind=None):
    return [(m, p) for m, p, k, _ in requests if kind in (None, k)]


def cache():
    with open(f"{RUN}/signal.json") as f:
        return json.load(f)


def age_cache(**ages):
    """Backdate the cache: at (the last attempt) and ok_at (the last success) by seconds."""
    current = cache()
    now = int(time.time())
    for key, seconds in ages.items():
        current[key] = now - seconds
    with open(f"{RUN}/signal.json", "w") as f:
        json.dump(current, f)


def runner_dir(slot, rid):
    os.makedirs(f"{ROOT}/run/myparcelle-ci-runner-{slot}", exist_ok=True)
    with open(f"{ROOT}/run/myparcelle-ci-runner-{slot}/runner-id", "w") as f:
        f.write(f"{rid}\n")


IDLE_LOG = "[RUNNER 2026-12-17 08:00:00Z INFO Runner] Listening for Jobs\n"
JOB_LOG = IDLE_LOG + "[WORKER 2026-12-17 08:00:01Z INFO Worker] Version: 2.338.2\n"


def runner_log(slot, text=IDLE_LOG):
    with open(f"{ROOT}/logs/{slot}", "w") as f:
        f.write(text)


def idle_release_runners(*slots, base=500):
    """An idle release-first runner in each slot, as the runner list shows it, minted by this host."""
    for slot in slots:
        runner(base + slot, f"ci-01-{slot}-rf-17000000{slot}")
        runner_dir(slot, base + slot)
        runner_log(slot)


def minted():
    path = f"{RUN}/mints"
    return open(path).read() if os.path.exists(path) else ""


def events():
    path = f"{STATE}/events"
    if not os.path.exists(path):
        return []
    with open(path) as f:
        return [line.split()[1] for line in f]


def clean():
    assert violations == [], violations
    assert leaks == [], leaks


def case(text):
    print(f"-- {text}")
    reset()


# --- off: inert --------------------------------------------------------------
case("off answers normal without reading anything or leaving a file")
add_run(workflow_run(1, EVEN), pool_jobs(3))
assert decide("off", 1) == ("normal", "")
assert requests == [] and os.listdir(RUN) == [], requests
assert helper("off", "disarm", "1")[0] == 0 and calls("systemctl") == []
clean()

# --- decisions ---------------------------------------------------------------
case("a queued qualification with its head SHA on the A side: release-first, the timer armed, the mint recorded")
add_run(workflow_run(1, EVEN), pool_jobs(3) + [job("typecheck-lanes 1", HOST_BOUND, "in_progress")])
answer, err = decide("queued", 1)
assert answer == "release", (answer, err)
assert "slot 1: release-first (queued 3, pre-arm 0, host-bound waiting 0, covered 0" in err, err
assert "run 1 (aaaaaaaaaaaa" in err and "ON (head-SHA parity)" in err, err
assert [(m, p.split("?")[0].replace(f"/repos/{REPO}/actions/", "")) for m, p in requested()] == [
    ("GET", "runs"), ("GET", "runs"), ("GET", "runs/1/jobs"), ("GET", "runners"),
], requests
assert [k for _, _, k, _ in requests] == ["signal", "signal", "signal", "registrar"], requests
timer = calls("systemd-run")
assert len(timer) == 1 and "--unit=myparcelle-ci-release-first-1" in timer[0] and timer[0][-2:] == ["recheck", "1"], timer
assert "--on-active=30s" in timer[0] and "--on-unit-active=30s" in timer[0], timer
assert open(f"{RUN}/mints").read().split()[1] == "1"
clean()

case("the B side of the parity: normal, the assignment logged, no jobs read")
add_run(workflow_run(2, ODD), pool_jobs(3))
answer, err = decide("queued", 1)
assert answer == "normal" and "run 2 (bbbbbbbbbbbb" in err and "OFF (head-SHA parity)" in err, (answer, err)
assert not any("/jobs" in p for _, p in requested()), requests
assert calls("systemd-run") == []
clean()

case("every qualification is on when the host says so")
add_run(workflow_run(2, ODD), pool_jobs(2))
assert decide("queued-all", 1)[0] == "release"
clean()

case("not a qualification: another branch, a sha mismatch, another workflow, another title")
add_run(workflow_run(3, EVEN, branch="release-check/deadbeef"), pool_jobs(2))
add_run(workflow_run(4, EVEN, branch="hotfix/1.2.3"), pool_jobs(2))
add_run(workflow_run(5, EVEN, path=".github/workflows/review-remote.yml"), pool_jobs(2))
add_run(workflow_run(6, EVEN, title="check daily"), pool_jobs(2))
assert decide("queued", 1)[0] == "normal"
assert not any("/jobs" in p for _, p in requested()), requests
clean()

case("jobs that fit no release-first label are not demand: the host-bound ones only gate")
add_run(workflow_run(1, EVEN), [job("typecheck-lanes 1", HOST_BOUND), job("production-image", PROD_IMAGE), job("keycloak", HOST_BOUND)])
answer, err = decide("queued", 1)
assert answer == "normal", (answer, err)
assert cache()["demand"] == 0 and cache()["h"] == 3, cache()
clean()

case("an idle release-first runner of any host covers one queued job; a mint newer than the cache covers one more")
add_run(workflow_run(1, EVEN), pool_jobs(3))
runner(601, "ci-02-1-rf-17000000")
assert decide("queued", 1)[0] == "release"      # 3 queued, 1 covered
assert decide("queued", 2)[0] == "release"      # slot 1's mint is not listed yet: 2 covered
assert decide("queued", 3)[0] == "normal"       # 3 covered
clean()

case("a stale runner of this very slot does not cover its own replacement")
add_run(workflow_run(1, EVEN), pool_jobs(1))
runner(602, "ci-01-2-rf-17000000")
assert decide("queued", 2)[0] == "release"
clean()

case("slot 4, the emergency flag and a missing token never register release-first, and ask nothing")
add_run(workflow_run(1, EVEN), pool_jobs(3))
assert decide("queued", 4)[0] == "normal"
os.makedirs(STATE, exist_ok=True)
open(f"{STATE}/off", "w").close()
assert decide("queued", 1)[0] == "normal"
os.unlink(f"{STATE}/off")
assert requests == [], requests
os.unlink(SIGNAL_TOKEN_FILE)
for _ in range(2):
    answer, err = decide("queued", 1)
    assert answer == "normal"
assert requests == [] and open(f"{RUN}/last-reason").read().startswith("no release-first signal token"), requests
clean()

case("the cap, and the host-bound rule that lowers it to one slot")
variant = "queued-cap2"
add_run(workflow_run(1, EVEN), pool_jobs(6))
runner(701, "ci-01-1-rf-17000000", busy=True)
assert decide(variant, 2)[0] == "release"       # one other release-first slot, cap 2
runner(702, "ci-01-3-rf-17000000", busy=True)
age_cache(at=60)
os.unlink(f"{RUN}/mints")
answer, err = decide(variant, 2)
assert answer == "normal" and "at the cap (2 of 2 on ci-01)" in err, (answer, err)
clean()
reset()
add_run(workflow_run(1, EVEN), pool_jobs(6) + [job("typecheck-lanes 1", HOST_BOUND)])
runner(701, "ci-01-1-rf-17000000", busy=True)
answer, err = decide("queued", 2)
assert answer == "normal" and "at the cap (1 of 1 on ci-01)" in err, (answer, err)
clean()
reset()
add_run(workflow_run(1, EVEN), pool_jobs(6) + [job("typecheck-lanes 1", HOST_BOUND)])
assert decide("queued", 2)[0] == "release"      # the first one per host is still allowed
clean()

case("the host-bound cap holds after a failed refresh: this host's mints count from the runner list's time")
add_run(workflow_run(1, EVEN), pool_jobs(6) + [job("typecheck-lanes 1", HOST_BOUND)])
assert decide("queued", 1)[0] == "release"      # the first one per host
age_cache(at=40, ok_at=10)
with open(f"{RUN}/mints", "w") as f:
    f.write(f"{int(time.time()) - 5} 1\n")      # after the list, before the failed attempt
data["fail"] = {"runs": 500}
answer, err = decide("queued", 2)
assert cache()["at"] > cache()["ok_at"] and "500" in cache()["error"], cache()
assert answer == "normal" and "at the cap (1 of 1 on ci-01)" in err, (answer, err)
clean()

case("pre-arm: the jobs a qualification has not published yet, only after its e2e-build asks the pool")
build = job("e2e-build", POOL)
add_run(workflow_run(1, EVEN), [build])
runner(601, "ci-02-1-rf-17000000")
runner(602, "ci-02-2-rf-17000000")
assert decide("queued", 1)[0] == "normal"       # queued only: the build is 1, covered 2
age_cache(at=60)
assert decide("prearm", 1)[0] == "release"
assert cache()["demand"] == 1 and cache()["prearm"] == 9, cache()
clean()
reset()
add_run(workflow_run(1, EVEN), [job("e2e-build", HOST_BOUND)])
runner(601, "ci-02-1-rf-17000000")
assert decide("prearm", 1)[0] == "normal" and cache()["prearm"] == 0, cache()
clean()
reset()
add_run(workflow_run(1, EVEN), [job("e2e-build", POOL, "completed", "failure")])
assert decide("prearm", 1)[0] == "normal" and cache()["prearm"] == 0, cache()
clean()
reset()
add_run(workflow_run(1, EVEN, title="check (suite shards: 2)"), [build] + [job(f"suite-shard ordinary {i}", POOL, "in_progress") for i in (1, 2)] + [job("engines", POOL, "in_progress")])
runner(601, "ci-02-1-rf-17000000")
assert decide("prearm", 1)[0] == "release", "2 shards x 2 stages + engines = 5, 3 listed"
assert cache()["prearm"] == 2, cache()
clean()
reset()
add_run(workflow_run(1, EVEN), [build, job("typecheck-lanes 1", HOST_BOUND)])
runner(601, "ci-02-1-rf-17000000")
answer, err = decide("prearm", 1)
assert answer == "normal", "waiting host-bound jobs: no pre-arm, the build is covered"
assert cache()["h"] == 1 and cache()["prearm"] == 9, cache()
clean()

# --- signal, budget, fail-open --------------------------------------------------
case("ETags: an unchanged list answers 304, which is not charged, and the same decision stands")
add_run(workflow_run(1, EVEN), pool_jobs(3))
assert decide("queued", 1)[0] == "release"
assert open(f"{RUN}/budget").read().split()[1] == "4"
age_cache(at=40)
assert decide("queued", 2)[0] == "release"
sent = [e for _, _, _, e in requests[4:]]
assert len(sent) == 4 and all(sent), requests
assert open(f"{RUN}/budget").read().split()[1] == "4", "a 304 answer is free"
clean()

case("the call budget: no call once the hour's allowance is spent")
data["etags"] = False
add_run(workflow_run(1, EVEN), pool_jobs(3))
assert decide("queued-budget", 1)[0] == "release"       # 4 calls of 4
before = len(requests)
age_cache(at=40)
assert decide("queued-budget", 2)[0] == "release"       # the signal is still fresh
assert len(requests) == before, "a refresh was attempted over budget"
assert "budget" in cache()["error"]
age_cache(at=100, ok_at=100)
answer, err = decide("queued-budget", 3)
assert answer == "normal" and len(requests) == before and "budget" in err, (answer, err)
clean()

case("GitHub's own remaining quota below the floor stops the calls")
data["etags"] = False
add_run(workflow_run(1, EVEN), pool_jobs(3))
assert decide("queued", 1)[0] == "release"
data["ratelimit"] = (500, int(time.time()) + 600)
age_cache(at=40, ok_at=100)
before = len(requests)
answer, err = decide("queued", 2)         # the first call answers with the low count, the rest are not made
assert answer == "normal" and len(requests) == before + 1 and "quota" in err, (answer, err)
age_cache(at=40)
decide("queued", 3)
assert len(requests) == before + 1, "a call was made below the quota floor"
clean()

for failure in (500, 403, 429, "garbage"):
    for endpoint in ("runs", "jobs", "runners"):
        case(f"fail open: {endpoint} answers {failure}")
        add_run(workflow_run(1, EVEN), pool_jobs(3))
        data["fail"] = {endpoint: failure}
        answer, err = decide("queued", 1)
        assert answer == "normal", (answer, err)
        assert calls("systemd-run") == [] and not os.path.exists(f"{RUN}/mints")
        clean()

case("fail open: nobody answers")
add_run(workflow_run(1, EVEN), pool_jobs(3))
started = time.time()
assert decide("queued-unreachable", 1)[0] == "normal"
assert time.time() - started < 25
clean()

case("fail open: a signal older than 90 seconds is not used")
add_run(workflow_run(1, EVEN), pool_jobs(3))
assert decide("queued", 1)[0] == "release"
data["fail"] = {"runs": 500}
age_cache(at=40, ok_at=100)
assert decide("queued", 2)[0] == "normal"
clean()

case("fail open: the timer cannot be armed")
add_run(workflow_run(1, EVEN), pool_jobs(3))
open(f"{FAKE}/systemd-run-fails", "w").close()
assert decide("queued", 1)[0] == "normal"
assert minted() == ""
clean()

# --- surplus: recheck --------------------------------------------------------------
case("surplus is rank based: only the excess of idle release-first runners goes")
add_run(workflow_run(1, EVEN), pool_jobs(1))
idle_release_runners(1, 2, 3)
for slot in (1, 2, 3):
    code, out, err = helper("queued", "recheck", str(slot))
    assert code == 0, (out, err)
assert data.get("deleted") == [502, 503], data.get("deleted")
assert [c[0] for c in calls("systemctl") if c[0] == "restart"] == ["restart", "restart"]
assert ("restart", "--no-block", "myparcelle-ci-runner-2.service") in [tuple(c) for c in calls("systemctl")]
assert "surplus-removed" in events()
assert not any(c[0] == "stop" and c[1].endswith(".service") for c in calls("systemctl")), "a recheck must not stop itself"
assert ("DELETE", f"/repos/{REPO}/actions/runners/502") in requested("registrar")
assert all(k == "registrar" for _, p, k, _ in requests if "/actions/runners" in p)
clean()

case("surplus: no queued job and no pre-arm term, every idle release-first runner goes")
add_run(workflow_run(1, EVEN, "in_progress"), [])
idle_release_runners(1, 2)
for slot in (1, 2):
    helper("queued", "recheck", str(slot))
assert data.get("deleted") == [501, 502]
clean()

case("surplus: the full pre-arm term counts even while host-bound jobs wait")
add_run(workflow_run(1, EVEN), [job("e2e-build", POOL, "in_progress"), job("typecheck-lanes 1", HOST_BOUND)])
idle_release_runners(1, 2, 3)
for slot in (1, 2, 3):
    helper("prearm", "recheck", str(slot))
assert data.get("deleted", []) == [] and cache()["h"] == 1 and cache()["prearm"] == 9, (data.get("deleted"), cache())
clean()

case("surplus: a runner not in the list, and a busy one, is never removed")
add_run(workflow_run(1, EVEN, "in_progress"), [])
runner_dir(1, 801)
runner_log(1)
runner(802, "ci-01-2-rf-17000000", busy=True)
runner_dir(2, 802)
runner_log(2)
for slot in (1, 2):
    helper("queued", "recheck", str(slot))
assert data.get("deleted", []) == []
assert not any(m == "DELETE" for m, _ in requested())
clean()

case("surplus: a lagging signal decides nothing; a missing one does after five minutes")
add_run(workflow_run(1, EVEN), pool_jobs(1))
idle_release_runners(1)
helper("queued", "recheck", "1")        # one queued job, rank 0: kept, and the cache is filled
assert data.get("deleted", []) == []
data["jobs"][1] = []
data["fail"] = {"runs": 500}
age_cache(at=40, ok_at=150)
helper("queued", "recheck", "1")
assert data.get("deleted", []) == [], "a refresh that merely lags is not evidence"
age_cache(at=40, ok_at=400)
helper("queued", "recheck", "1")
assert data.get("deleted") == [501], data.get("deleted")
clean()

case("surplus: the emergency flag removes the idle runner whatever the demand")
add_run(workflow_run(1, EVEN), pool_jobs(5))
idle_release_runners(1)
os.makedirs(STATE, exist_ok=True)
open(f"{STATE}/off", "w").close()
helper("queued", "recheck", "1")
assert data.get("deleted") == [501]
clean()

case("surplus: the drain flag skips the check without a call; the drain's lock stops only the removal")
add_run(workflow_run(1, EVEN, "in_progress"), [])
idle_release_runners(1)
os.makedirs(DRAIN, exist_ok=True)
open(f"{DRAIN}/drain", "w").close()
helper("queued", "recheck", "1")
assert requests == [] and data.get("deleted", []) == []
os.unlink(f"{DRAIN}/drain")
with open(f"{DRAIN}/lock", "w") as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    helper("queued", "recheck", "1")
assert data.get("deleted", []) == [] and not any(m == "DELETE" for m, _ in requested())
clean()

case("surplus: a drain that starts during the refresh is not refused, and a drain begun by then keeps the runner")
add_run(workflow_run(1, EVEN, "in_progress"), [])
idle_release_runners(1)
data["probe_drain"] = True
helper("queued", "recheck", "1")
assert data.get("lock_free") and all(data["lock_free"]), data.get("lock_free")
assert data.get("deleted") == [501], data.get("deleted")
clean()
reset()
add_run(workflow_run(1, EVEN, "in_progress"), [])
idle_release_runners(1)
data["drain_begins"] = True
helper("queued", "recheck", "1")
assert data.get("deleted", []) == [] and not any(m == "DELETE" for m, _ in requested())
assert not any(c[0] == "restart" for c in calls("systemctl"))
clean()

case("surplus: a job in the runner's log leaves it alone and disarms the timer; an unreadable log decides nothing")
add_run(workflow_run(1, EVEN, "in_progress"), [])
idle_release_runners(1, 2)
runner_log(1, JOB_LOG)
os.unlink(f"{ROOT}/logs/2")
for slot in (1, 2):
    helper("queued", "recheck", str(slot))
assert requests == [] and data.get("deleted", []) == []
assert ["stop", "myparcelle-ci-release-first-1.timer"] in calls("systemctl")
assert not any(c[0] == "stop" and "-2." in c[1] for c in calls("systemctl"))
clean()

case("surplus: a job that reaches the runner as GitHub removes it leaves it running and counts the race")
add_run(workflow_run(1, EVEN, "in_progress"), [])
idle_release_runners(1)
data["log_after_delete"] = {501: (f"{ROOT}/logs/1", JOB_LOG)}
code, out, err = helper("queued", "recheck", "1")
assert data.get("deleted") == [501] and "removal-race" in events() and "surplus-removed" not in events(), events()
assert not any(c[0] == "restart" for c in calls("systemctl"))
assert "a job reached runner 501" in err, err
clean()

case("surplus: GitHub refusing the removal leaves the runner")
add_run(workflow_run(1, EVEN, "in_progress"), [])
idle_release_runners(1)
data["delete"] = {501: 422}
helper("queued", "recheck", "1")
assert data.get("deleted", []) == [] and not any(c[0] == "restart" for c in calls("systemctl"))
clean()

case("disarm stops the timer; a slot without a runner directory disarms itself")
armed = helper("queued", "disarm", "3")
assert ["stop", "myparcelle-ci-release-first-3.timer"] in calls("systemctl")
helper("queued", "recheck", "3")
assert len([c for c in calls("systemctl") if c[0] == "stop"]) == 2
clean()

case("status names the mode, the flag and the budget, and no token")
add_run(workflow_run(1, EVEN), pool_jobs(2))
decide("queued", 1)
code, out, err = helper("queued", "status")
assert code == 0 and "mode: queued" in out and "calls charged this hour: 4 of" in out, out
clean()

print("ok")
