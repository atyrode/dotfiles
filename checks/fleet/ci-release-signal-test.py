"""The release-first helper (modules/nixos/myparcelle-ci-release-signal.bash)
against a fake reader, runner API (a local HTTP server), a fake systemctl, a fake
systemd-run and a fake runner log: the decision at mint time (modes, A/B by
head-SHA parity, covered demand, the cap, the host-bound rule), the surplus
check (rank, signal age, drain, log checks, the removal race), ETags and the
call budget, fail-open, and the separation between reader commands and the
authenticated runner inventory, single-runner read and delete.

    python3 ci-release-signal-test.py ROOT PORT NAME=HELPER...
"""

import base64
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
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit

ROOT, PORT = sys.argv[1], int(sys.argv[2])
HELPERS = dict(arg.split("=", 1) for arg in sys.argv[3:])
REPO = "tyrode-dev/myParcelle"
PRIVATE = os.urandom(24).hex()
RUNNER_TOKEN = os.urandom(32).hex()
STATE = f"{ROOT}/var/lib/myparcelle-ci-release-first"
RUN = f"{ROOT}/release-run"
DRAIN = f"{ROOT}/var/lib/myparcelle-ci-drain"
FAKE = f"{ROOT}/fake"
RUNNER_TOKEN_FILE = f"{ROOT}/runner-token"

POOL = ["self-hosted", "linux", "x64", "ci-shared"]
HOST_BOUND = ["self-hosted", "linux", "x64", "ci-shared", "ci-01", "ci-01-host"]
PROD_IMAGE = ["self-hosted", "linux", "x64", "ci-shared", "ci-01-host", "ci-01-production-image"]
EVEN, ODD = "a" * 39 + "2", "b" * 39 + "3"
RUNNERS = f"/repos/{REPO}/actions/runners"

# What the fake GitHub holds, what it was asked, and where it was asked wrongly.
data = {}
requests = []
violations = []
leaks = []

ALLOWED = [
    ("GET", re.compile(rf"^/repos/{REPO}/actions/runners\?per_page=100$")),
    ("GET", re.compile(rf"^/repos/{REPO}/actions/runners/[1-9][0-9]*$")),
    ("DELETE", re.compile(rf"^/repos/{REPO}/actions/runners/[1-9][0-9]*$")),
]


def scan_processes():
    """Neither runner credential nor private reader diagnostic belongs in argv or the environment."""
    for needle in (PRIVATE.encode(), RUNNER_TOKEN.encode()):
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
    def do_POST(self):
        scan_processes()
        probe_drain()
        encoded = self.rfile.read(int(self.headers["Content-Length"]))
        try:
            assert self.path == "/read" and "Authorization" not in self.headers
            kind, arg, tag, end = encoded.decode("ascii").split("\0")
            assert not end
            assert (kind == "runs" and arg in ("queued", "in_progress")) or (
                kind == "jobs" and re.fullmatch(r"[1-9][0-9]{0,15}", arg)
            )
            previous = None
            if tag != "-":
                assert len(tag) <= 512
                previous = base64.b64decode(tag, validate=True).decode("ascii")
                assert base64.b64encode(previous.encode()).decode() == tag
                assert re.fullmatch(r'(?:W/)?"[!#-~]*"', previous)
        except (ValueError, AssertionError):
            violations.append("invalid reader invocation")
            return self.answer(400, None)
        requests.append(("READ", f"{kind}/{arg}", "reader", tag))
        if kind == "runs":
            payload = {"workflow_runs": data["runs"].get(arg, [])}
        else:
            payload = {"jobs": data["jobs"].get(int(arg), [])}
        etag = ""
        if data.get("etags", True):
            digest = hashlib.sha256(json.dumps(payload).encode()).hexdigest()
            etag = data.get("read_etag", f'W/"{digest}"')
        unchanged = previous == etag
        remaining, reset = data["reader_quota"]
        reply = {
            "status": 304 if unchanged else 200,
            "body": None if unchanged else payload,
            "etag": "" if unchanged and data.get("omit_tag") else etag,
            "remaining": remaining,
            "reset": reset,
        }
        reply.update(data.get("override", {}).get(kind, {}))
        if data.get("omit"):
            del reply[data["omit"]]
        failure = data.get("fail", {}).get(kind)
        if failure == "garbage":
            return self.answer(200, None, raw=PRIVATE.encode())
        if failure == "partial":
            return self.answer(200, None, raw=json.dumps(reply).encode()[:-1])
        if failure == "multiple":
            return self.answer(200, None, raw=(json.dumps(reply) + "\n{}").encode())
        # A nonzero transport can still have emitted an otherwise good object.
        return self.answer(failure or 200, reply)

    def handle_any(self):
        scan_processes()
        if self.command == "GET" and "per_page" in self.path:
            probe_drain()
        auth = self.headers.get("Authorization")
        kind = "runner" if auth == f"Bearer {RUNNER_TOKEN}" else "unknown"
        requests.append((self.command, self.path, kind, self.headers.get("If-None-Match")))
        if not any(m == self.command and rx.fullmatch(self.path) for m, rx in ALLOWED):
            violations.append(f"{self.command} {self.path}: not an allowed endpoint")
            return self.answer(404, {"message": "Not Found"})
        if kind != "runner":
            violations.append("wrong credential on runner API")
            return self.answer(401, {"message": "Bad credentials"})
        url = urlsplit(self.path)
        path = url.path[len(f"/repos/{REPO}/actions/"):]
        if path == "runners":
            return self.listing("runners", data.get("runner_body", {
                "total_count": len(data["runners"]), "runners": data["runners"],
            }))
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
            return self.answer(code, None if code // 100 == 2 else {"message": "refused"})
        if failure := data.get("fail", {}).get("busy"):
            if failure == "disconnect":
                self.close_connection = True
                return
            return self.answer(failure, {"message": PRIVATE})
        if runner is None:
            return self.answer(404, {"message": "Not Found"})
        return self.answer(200, {"id": rid, "busy": runner["busy"]})

    def listing(self, key, payload):
        override = data.get("fail", {}).get(key)
        if override:
            if override == "garbage":
                return self.answer(200, None, raw=PRIVATE.encode())
            return self.answer(override, {"message": PRIVATE})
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
        quota = data["runner_quota"]
        if self.command == "DELETE":
            quota = data.get("delete_quota", quota)
        elif code == 304 and data.get("omit_runner_304_quota"):
            quota = None
        if quota is not None:
            if quota[0] is not None:
                self.send_header("X-RateLimit-Remaining", str(quota[0]))
            if quota[1] is not None:
                self.send_header("X-RateLimit-Reset", str(quota[1]))
        self.send_header("Content-Length", str(0 if code == 304 else len(body)))
        self.end_headers()
        if code != 304:
            self.wfile.write(body)

    do_GET = do_DELETE = handle_any

    def log_message(self, *_):
        pass


server = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
threading.Thread(target=server.serve_forever, daemon=True).start()


def place_reader_key():
    with open(f"{FAKE}/reader-key", "w") as f:
        f.write("present")


def reset():
    for directory in (STATE, RUN, DRAIN, FAKE, f"{ROOT}/logs", f"{ROOT}/run"):
        shutil.rmtree(directory, ignore_errors=True)
        os.makedirs(directory)
    with open(RUNNER_TOKEN_FILE, "w") as f:
        f.write(RUNNER_TOKEN + "\n")
    with open(f"{FAKE}/reader-diagnostic", "w") as f:
        f.write(PRIVATE)
    place_reader_key()
    data.clear()
    quota = (4500, int(time.time()) + 600)
    data.update(runs={}, jobs={}, runners=[], reader_quota=quota, runner_quota=quota)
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
    data["runs"].setdefault(run.pop("status"), []).append(run)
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
        for token in (PRIVATE, RUNNER_TOKEN):
            assert token not in text, "private data reached the helper's output"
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


def check_charges(reader, runner, variant="queued"):
    limit = {"queued-budget": 4, "queued-budget6": 6}.get(variant, 600)
    code, out, err = helper(variant, "status")
    assert code == 0, (out, err)
    assert f"calls charged this hour: {reader + runner} of {limit} (reader {reader}, runner {runner})" in out, out


def check_removal(*methods, variant="queued", removed=False):
    """Recheck slot 1 without a refresh: assert the entire exchange and the local outcome."""
    before = len(requests)
    code, out, err = helper(variant, "recheck", "1")
    assert code == 0, (out, err)
    assert requested()[before:] == [(method, f"{RUNNERS}/501") for method in methods], requests
    restarts = [c for c in calls("systemctl") if c[0] == "restart"]
    if removed:
        assert data.get("deleted") == [501] and "surplus-removed" in events(), (events(), err)
        assert restarts == [["restart", "--no-block", "myparcelle-ci-runner-1.service"]], restarts
    else:
        assert not data.get("deleted") and not restarts, (data.get("deleted"), restarts)


def clean():
    assert violations == [], violations
    assert leaks == [], leaks
    for directory in (STATE, RUN):
        for path in glob.glob(f"{directory}/*"):
            with open(path, "rb") as f:
                contents = f.read()
                assert PRIVATE.encode() not in contents and RUNNER_TOKEN.encode() not in contents, path


def case(text):
    print(f"-- {text}")
    reset()


# --- off: inert --------------------------------------------------------------
case("off answers normal without reading anything or leaving a file")
add_run(workflow_run(1, EVEN), pool_jobs(3))
assert decide("off", 1) == ("normal", "")
idle_release_runners(1)
assert helper("off", "recheck", "1")[0] == 0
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
assert requests == [
    ("READ", "runs/queued", "reader", "-"),
    ("READ", "runs/in_progress", "reader", "-"),
    ("READ", "jobs/1", "reader", "-"),
    ("GET", f"/repos/{REPO}/actions/runners?per_page=100", "runner", None),
], requests
timer = calls("systemd-run")
assert len(timer) == 1 and "--unit=myparcelle-ci-release-first-1" in timer[0] and timer[0][-2:] == ["recheck", "1"], timer
assert "--on-active=30s" in timer[0] and "--on-unit-active=30s" in timer[0], timer
assert open(f"{RUN}/mints").read().split()[1] == "1"
clean()

case("the B side of the parity: normal, the assignment logged, no jobs read")
add_run(workflow_run(2, ODD), pool_jobs(3))
answer, err = decide("queued", 1)
assert answer == "normal" and "run 2 (bbbbbbbbbbbb" in err and "OFF (head-SHA parity)" in err, (answer, err)
assert not any(p.startswith("jobs/") for _, p in requested()), requests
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
assert not any(p.startswith("jobs/") for _, p in requested()), requests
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

case("slot 4, the emergency flag and missing access register normally without reading anything")
add_run(workflow_run(1, EVEN), pool_jobs(3))
assert decide("queued", 4)[0] == "normal"
os.makedirs(STATE, exist_ok=True)
open(f"{STATE}/off", "w").close()
assert decide("queued", 1)[0] == "normal"
os.unlink(f"{STATE}/off")
assert requests == [], requests
for variant in ("queued-no-reader", "queued-missing", "queued-registrar"):
    assert decide(variant, 1)[0] == "normal"
assert open(f"{RUN}/last-reason").read().startswith("no release-first reader")
os.unlink(RUNNER_TOKEN_FILE)
assert decide("queued", 1)[0] == "normal"
assert requests == [] and calls("systemd-run") == [], requests
clean()

case("a leftover runner credential cannot be used for emergency removal on the registrar path")
idle_release_runners(1)
open(f"{STATE}/off", "w").close()
assert helper("queued-registrar", "recheck", "1")[0] == 0
assert requests == [] and calls("systemctl") == []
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
assert cache()["at"] > cache()["ok_at"] and "read failed" in cache()["error"], cache()
assert answer == "normal" and "read failed" in err, (answer, err)
assert len(calls("systemd-run")) == 1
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
case("two qualifying runs share the five calls and both contribute to demand")
add_run(workflow_run(1, EVEN), pool_jobs(1))
add_run(workflow_run(2, EVEN, "in_progress"), pool_jobs(1))
runner(501, "ci-02-1-rf-17000000")
assert decide("queued", 1)[0] == "release"
assert cache()["demand"] == 2 and len(requests) == 5
assert requested("reader")[-2:] == [("READ", "jobs/1"), ("READ", "jobs/2")]
clean()

case("the two-run bound never turns a partial view into demand")
for rid in (1, 2, 3):
    add_run(workflow_run(rid, EVEN), pool_jobs(2))
assert decide("queued", 1)[0] == "normal" and "too many" in cache()["error"]
assert requested() == [("READ", "runs/queued"), ("READ", "runs/in_progress")]
clean()

case("ETags: an unchanged list answers 304, which is not charged, and the same decision stands")
add_run(workflow_run(1, EVEN), pool_jobs(3))
data["read_etag"] = 'W/"~~?~~~"'
data["omit_tag"] = True
assert decide("queued", 1)[0] == "release"
assert open(f"{RUN}/budget").read().split()[1] == "4"
age_cache(at=40)
data["omit_runner_304_quota"] = True
assert decide("queued", 2)[0] == "release"
sent = [e for _, _, _, e in requests[4:]]
expected = base64.b64encode(data["read_etag"].encode()).decode()
assert "+" in expected and "/" in expected
assert sent[:3] == [expected] * 3 and sent[3].startswith('"'), requests
assert open(f"{RUN}/budget").read().split()[1] == "4", "a 304 answer is free"
clean()

for observation in ("expired", "missing"):
    case(f"an {observation} runner quota forces one unconditional inventory, then free 304s resume")
    add_run(workflow_run(1, EVEN), pool_jobs(3))
    data["omit_runner_304_quota"] = True
    assert decide("queued", 1)[0] == "release"
    if observation == "missing":
        os.unlink(f"{RUN}/ratelimit-runner")
    else:
        with open(f"{RUN}/ratelimit-runner", "w") as f:
            f.write("4500 1\n")
    age_cache(at=40)
    assert decide("queued", 2)[0] == "release"
    assert len(requests) == 8 and requests[-1][3] is None
    assert "5 of 600 (reader 3, runner 2)" in helper("queued", "status")[1]
    age_cache(at=40)
    assert decide("queued", 3)[0] == "release"
    assert len(requests) == 12 and requests[-1][3] is not None
    assert "5 of 600 (reader 3, runner 2)" in helper("queued", "status")[1]
    clean()

case("a 16-digit run id and a 512-character base64 strong validator cross the command intact")
add_run(workflow_run(1234567890123456, EVEN, "in_progress"), pool_jobs(3))
data["read_etag"] = '"' + "a" * 382 + '"'
assert decide("queued", 1)[0] == "release"
age_cache(at=40)
assert decide("queued", 2)[0] == "release"
tag = base64.b64encode(data["read_etag"].encode()).decode()
assert ("READ", "jobs/1234567890123456", "reader", tag) in requests
clean()

case("an absent validator makes the next request unconditional")
data["etags"] = False
add_run(workflow_run(1, EVEN), pool_jobs(3))
assert decide("queued", 1)[0] == "release"
age_cache(at=40)
assert decide("queued", 2)[0] == "release"
assert [entry[3] for entry in requests[4:]] == ["-", "-", "-", None]
assert "8 of 600 (reader 6, runner 2)" in helper("queued", "status")[1]
clean()

for source, expected_calls in (("reader", 1), ("runner", 4)):
    case(f"low {source} quota on 304 stops the refresh, costs nothing and blocks further calls")
    add_run(workflow_run(1, EVEN), pool_jobs(4))
    assert decide("queued", 1)[0] == "release"
    age_cache(at=40)
    data[f"{source}_quota"] = (999, int(time.time()) + 600)
    assert decide("queued", 2)[0] == "normal"
    assert "quota" in cache()["error"] and len(requests) == 4 + expected_calls
    assert "4 of 600 (reader 3, runner 1)" in helper("queued", "status")[1]
    age_cache(at=40)
    assert decide("queued", 3)[0] == "normal" and len(requests) == 4 + expected_calls
    clean()

case("the final inventory call cannot slip below the runner floor or overwrite the reader floor")
data["reader_quota"] = (1001, int(time.time()) + 600)
data["runner_quota"] = (999, int(time.time()) + 600)
add_run(workflow_run(1, EVEN), pool_jobs(4))
assert decide("queued", 1)[0] == "normal" and len(requests) == 4
assert "runner" in cache()["error"] and "quota" in cache()["error"]
assert "4 of 600 (reader 3, runner 1)" in helper("queued", "status")[1]
clean()

for description, patch in (
    ("HTTP status in place of success", {"status": 403}),
    ("string status", {"status": "200"}),
    ("no cached body for 304", {"status": 304, "body": None}),
    ("missing list", {"body": {}}),
    ("truncated source list", {"body": {"workflow_runs": [], "total_count": 1}}),
    ("negative quota", {"remaining": -1}),
    ("boolean quota", {"remaining": True}),
    ("fractional quota", {"remaining": 3000.5}),
    ("string reset", {"reset": "9999999999"}),
    ("expired observation", {"reset": 1}),
    ("unquoted tag", {"etag": "bad"}),
    ("multiline tag", {"etag": f'"tag"\n{PRIVATE}'}),
    ("embedded control", {"etag": '"abc\u0000def"'}),
    ("oversized tag", {"etag": '"' + "a" * 383 + '"'}),
    ("unexpected field", {"message": PRIVATE}),
):
    case(f"refuse an invalid reader response: {description}")
    add_run(workflow_run(1, EVEN), pool_jobs(3))
    data["override"] = {"runs": patch}
    assert decide("queued", 1)[0] == "normal" and len(requests) == 1
    assert cache()["error"] and not minted() and not calls("systemd-run")
    clean()

for field in ("etag", "remaining", "reset", "body"):
    case(f"a conditional response without {field} cannot reuse a young cache")
    add_run(workflow_run(1, EVEN), pool_jobs(4))
    assert decide("queued", 1)[0] == "release"
    age_cache(at=40)
    data["omit"] = field
    assert decide("queued", 2)[0] == "normal" and len(requests) == 5
    assert cache()["error"] and len(calls("systemd-run")) == 1
    clean()

for bad in ({"etag": '"other"'}, {"body": {"workflow_runs": []}}):
    case("a 304 must match its validator and carry no body")
    add_run(workflow_run(1, EVEN), pool_jobs(3))
    assert decide("queued", 1)[0] == "release"
    data["override"] = {"runs": bad}
    age_cache(at=40)
    assert decide("queued", 2)[0] == "normal" and len(requests) == 5
    clean()

for rid in (0, -1, 10**16, "1; id", 1.5):
    case("a malformed run id beside a good run cannot trigger a jobs read")
    add_run(workflow_run(1, EVEN), pool_jobs(3))
    add_run(workflow_run(rid, EVEN), pool_jobs(1))
    assert decide("queued", 1)[0] == "normal"
    assert requested() == [("READ", "runs/queued")]
    clean()

for jobs in (
    pool_jobs(101),
    pool_jobs(3) + [job("next", None)],
    pool_jobs(3) + [job("next", POOL, "unknown")],
    pool_jobs(3) + [{"name": "next", "labels": HOST_BOUND, "status": "queued"}],
):
    case("a partial or malformed jobs page makes all its demand unusable")
    add_run(workflow_run(1, EVEN), jobs)
    assert decide("queued", 1)[0] == "normal" and len(requests) == 3
    assert not calls("systemd-run") and cache()["error"]
    clean()

for listing in (
    {"total_count": 1, "runners": []},
    {"total_count": 0},
    {"total_count": 1, "runners": [{"id": 501, "name": "runner", "labels": []}]},
):
    case("a missing or incomplete runner list is not an empty pool")
    add_run(workflow_run(1, EVEN), pool_jobs(3))
    data["runner_body"] = listing
    assert decide("queued", 1)[0] == "normal" and len(requests) == 4
    assert cache()["error"] and not minted()
    clean()

for quota in (None, (5000, None), ("bad", 2000000000), (5000, 1)):
    case("a 200 inventory requires both valid quota headers")
    add_run(workflow_run(1, EVEN), pool_jobs(3))
    data["runner_quota"] = quota
    assert decide("queued", 1)[0] == "normal" and cache()["error"]
    clean()

case("a 304 inventory with only one quota field cannot reuse the previous observation")
add_run(workflow_run(1, EVEN), pool_jobs(3))
assert decide("queued", 1)[0] == "release"
age_cache(at=40)
data["runner_quota"] = (5000, None)
assert decide("queued", 2)[0] == "normal" and cache()["error"]
clean()

case("the call budget: no call once the hour's allowance is spent")
data["etags"] = False
add_run(workflow_run(1, EVEN), pool_jobs(3))
assert decide("queued-budget", 1)[0] == "normal"       # the final inventory spent call 4 of 4
assert len(requests) == 4 and requested("runner") == [("GET", f"{RUNNERS}?per_page=100")]
check_charges(3, 1, "queued-budget")
assert decide("queued-budget", 2)[0] == "normal" and len(requests) == 4
assert not minted() and not calls("systemd-run")
before = len(requests)
age_cache(at=40)
assert decide("queued-budget", 2)[0] == "normal"       # a young signal cannot override the budget
assert len(requests) == before, "a refresh was attempted over budget"
assert "budget" in cache()["error"]
age_cache(at=100, ok_at=100)
answer, err = decide("queued-budget", 3)
assert answer == "normal" and len(requests) == before and "budget" in cache()["error"], (answer, err)
clean()

case("two jobs pages exhaust the allowance before the final inventory")
for rid in (1, 2):
    add_run(workflow_run(rid, EVEN), pool_jobs(2))
assert decide("queued-budget", 1)[0] == "normal"
assert requested() == [("READ", "runs/queued"), ("READ", "runs/in_progress"), ("READ", "jobs/1"), ("READ", "jobs/2")]
check_charges(4, 0, "queued-budget")
clean()

case("the host bounds a reader that never replies and charges the failed attempt")
add_run(workflow_run(1, EVEN), pool_jobs(3))
open(f"{FAKE}/hang", "w").close()
started = time.monotonic()
assert decide("queued-timeout", 1)[0] == "normal" and cache()["error"]
assert time.monotonic() - started < 5
assert "1 of 600 (reader 1, runner 0)" in helper("queued", "status")[1]
clean()

case("no second call starts once the refresh deadline has passed")
add_run(workflow_run(1, EVEN), pool_jobs(3))
open(f"{FAKE}/delay", "w").close()
assert decide("queued-deadline", 1)[0] == "normal" and "deadline" in cache()["error"]
assert requested() == [("READ", "runs/queued")]
clean()

for endpoint, failure in (("runs", "partial"), ("jobs", "multiple"), ("jobs", 500), ("runners", 500)):
    case(f"{endpoint} {failure} revokes the last good signal immediately, even during the retry window")
    add_run(workflow_run(1, EVEN), pool_jobs(5))
    assert decide("queued", 1)[0] == "release"
    data["fail"] = {endpoint: failure}
    age_cache(at=40, ok_at=10)
    assert decide("queued", 2)[0] == "normal" and cache()["error"]
    assert "calls charged this hour: 5 of" in helper("queued", "status")[1]
    before = len(requests)
    del data["fail"]
    assert decide("queued", 3)[0] == "normal" and len(requests) == before
    assert len(calls("systemd-run")) == 1 and len(minted().splitlines()) == 1
    age_cache(at=40)
    assert decide("queued", 2)[0] == "release" and cache()["error"] is None
    clean()

case("GitHub's own remaining quota below the floor stops the calls")
data["etags"] = False
add_run(workflow_run(1, EVEN), pool_jobs(3))
assert decide("queued", 1)[0] == "release"
data["reader_quota"] = (500, int(time.time()) + 600)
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
assert ("DELETE", f"/repos/{REPO}/actions/runners/502") in requested("runner")
assert all(k == "runner" for _, p, k, _ in requests if "/actions/runners" in p)
check_charges(3, 5)       # one inventory and two busy GET / DELETE pairs
clean()

for endpoint in ("runs", "jobs", "runners"):
    case(f"lost {endpoint} revokes a young rank decision but does not block emergency removal")
    add_run(workflow_run(1, EVEN), [])
    idle_release_runners(1)
    assert decide("queued", 2)[0] == "normal"
    assert cache()["demand"] == 0 and cache()["idle_rf"][0]["id"] == 501
    age_cache(at=40, ok_at=10)
    data["jobs"][1] = pool_jobs(1)
    data["fail"] = {endpoint: 500}
    assert helper("queued", "recheck", "1")[0] == 0 and cache()["error"]
    assert helper("queued", "recheck", "1")[0] == 0
    assert not data.get("deleted") and not calls("systemctl")
    open(f"{STATE}/off", "w").close()
    assert helper("queued", "recheck", "1")[0] == 0
    assert data.get("deleted") == [501]
    clean()

case("a failed first observation is not evidence of five minutes without a signal")
idle_release_runners(1)
data["fail"] = {"runs": "partial"}
assert helper("queued", "recheck", "1")[0] == 0 and cache()["error"]
assert not data.get("deleted") and not calls("systemctl")
clean()

case("loss of the reader itself blocks use of cached demand and cached rank")
add_run(workflow_run(1, EVEN), pool_jobs(4))
assert decide("queued", 1)[0] == "release"
assert decide("queued-missing", 2)[0] == "normal" and len(requests) == 4
idle_release_runners(1)
data["jobs"][1] = []
age_cache(at=40)
assert decide("queued", 2)[0] == "normal" and cache()["demand"] == 0
assert helper("queued-missing", "recheck", "1")[0] == 0
assert not data.get("deleted")
open(f"{STATE}/off", "w").close()
check_removal("GET", "DELETE", variant="queued-missing", removed=True)
clean()

case("a cached mint requires a placed reader key; restoring it needs no network round trip")
add_run(workflow_run(1, EVEN), pool_jobs(4))
assert decide("queued", 1)[0] == "release"
os.unlink(f"{FAKE}/reader-key")
assert decide("queued", 2)[0] == "normal" and len(calls("systemd-run")) == 1
place_reader_key()
assert decide("queued", 2)[0] == "release"
assert len(requests) == 4 and len(calls("systemd-run")) == 2
clean()

for recovery in ("restored", "emergency", "expired"):
    case(f"no cached rank removal without the reader key; cleanup when {recovery}")
    add_run(workflow_run(1, EVEN), [])
    idle_release_runners(1)
    assert decide("queued", 2)[0] == "normal" and cache()["demand"] == 0
    os.unlink(f"{FAKE}/reader-key")
    assert helper("queued", "recheck", "1")[0] == 0
    assert not data.get("deleted") and not calls("systemctl") and len(requests) == 4
    if recovery == "restored":
        place_reader_key()
    elif recovery == "emergency":
        open(f"{STATE}/off", "w").close()
    else:
        age_cache(at=40, ok_at=400)
    assert helper("queued", "recheck", "1")[0] == 0
    assert data.get("deleted") == [501] and len(requested("reader")) == 3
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
data["runner_quota"] = (1001, int(time.time()) + 600)
check_removal("GET", "DELETE", removed=True)
assert not calls("reader"), "emergency cleanup must not invoke even the reader's key check"
check_charges(0, 2)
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
assert requested("runner")[1:] == [(method, f"{RUNNERS}/501") for method in ("GET", "DELETE", "GET")]
check_charges(3, 4)
clean()

# --- the removal protocol shares the signal's budget --------------------------
case("the last inventory exhausts the budget before a surplus runner's busy GET")
add_run(workflow_run(1, EVEN), [])
idle_release_runners(1)
assert helper("queued-budget", "recheck", "1")[0] == 0
assert requested("runner") == [("GET", f"{RUNNERS}?per_page=100")]
assert not data.get("deleted") and not any(c[0] == "restart" for c in calls("systemctl"))
check_charges(3, 1, "queued-budget")
clean()

case("a refused DELETE can spend the final call, but its diagnostic GET cannot follow")
add_run(workflow_run(1, EVEN), [])
idle_release_runners(1)
assert decide("queued-budget6", 2)[0] == "normal" and cache()["error"] is None
data["delete"] = {501: 422}
check_removal("GET", "DELETE", variant="queued-budget6")
check_charges(3, 3, "queued-budget6")
clean()

case("a post-refusal GET spends the last call, leaving none for the next timer")
idle_release_runners(1)
assert decide("queued-budget6", 2)[0] == "normal" and cache()["error"] is None
data["delete"] = {501: 422}
check_removal("GET", "DELETE", "GET", variant="queued-budget6")
open(f"{STATE}/off", "w").close()
check_removal(variant="queued-budget6")
check_charges(2, 4, "queued-budget6")
clean()

case("three concurrent emergency timers share one remaining call: one busy GET, no DELETE")
idle_release_runners(1, 2, 3)
assert decide("queued-budget", 1)[0] == "normal" and cache()["error"] is None
check_charges(2, 1, "queued-budget")
open(f"{STATE}/off", "w").close()
start = threading.Barrier(3)


def timer(slot):
    start.wait(timeout=5)
    return helper("queued-budget", "recheck", str(slot))


with ThreadPoolExecutor(max_workers=3) as timers:
    for code, out, err in timers.map(timer, (1, 2, 3)):
        assert code == 0, (out, err)
assert requested()[3:] in [[("GET", f"{RUNNERS}/{rid}")] for rid in (501, 502, 503)], requests
assert not data.get("deleted") and not any(c[0] == "restart" for c in calls("systemctl"))
check_charges(2, 2, "queued-budget")
clean()

for variant, status, quota in (("queued-budget6", 202, None), ("queued", 204, (1000, int(time.time()) + 600))):
    case(f"DELETE {status} stands even with no further allowance; cached demand cannot mint")
    add_run(workflow_run(1, EVEN), pool_jobs(4))
    idle_release_runners(1)
    assert decide(variant, 2)[0] == "release"
    open(f"{STATE}/off", "w").close()
    data["delete"] = {501: status}
    data["delete_quota"] = quota
    check_removal("GET", "DELETE", variant=variant, removed=True)
    os.unlink(f"{STATE}/off")
    assert decide(variant, 3)[0] == "normal" and len(requests) == 6
    assert len(calls("systemd-run")) == 1 and len(minted().splitlines()) == 1
    check_charges(3, 3, variant)
    clean()

for failure in (None, 403, 429):
    case(f"a busy GET answering {failure or 'busy'} is charged even without quota")
    idle_release_runners(1)
    open(f"{STATE}/off", "w").close()
    data["runners"][0]["busy"] = True
    data["fail"] = {"busy": failure}
    data["runner_quota"] = None
    check_removal("GET")
    check_charges(0, 1)
    clean()


def expire_runner_window():
    """Backdate only the reset, retaining the original allowance and any pending debit."""
    path = f"{RUN}/ratelimit-runner"
    with open(path) as f:
        fields = f.read().split()
    reset = int(fields[1])
    fields[1] = "1"
    with open(path, "w") as f:
        f.write(" ".join(fields) + "\n")
    return reset


for first in ("disconnected busy GET", "cold inventory", "inventory after reset"):
    case(f"no live runner quota: {first} without usable headers blocks a second probe for a full hour")
    idle_release_runners(1, 2)
    if first == "inventory after reset":
        assert decide("queued", 3)[0] == "normal" and cache()["error"] is None
        expire_runner_window()
        age_cache(at=40)
    before = len(requested("runner"))
    started = int(time.time())
    if first == "disconnected busy GET":
        open(f"{STATE}/off", "w").close()
        data["fail"] = {"busy": "disconnect"}
        check_removal("GET")
        reader = 0
    else:
        data["runner_quota"] = None
        data["fail"] = {"runners": 500}
        assert decide("queued", 3)[0] == "normal" and cache()["error"]
        assert requests[-1] == ("GET", f"{RUNNERS}?per_page=100", "runner", None), requests
        open(f"{STATE}/off", "w").close()
        reader = 2       # the second refresh's unchanged reader lists are free
    assert len(requested("runner")) == before + 1
    del data["fail"]
    data["runner_quota"] = (4500, int(time.time()) + 600)
    attempts = len(requests)
    assert helper("queued", "recheck", "2")[0] == 0
    assert len(requests) == attempts and not data.get("deleted"), requests
    assert not any(c[0] == "restart" for c in calls("systemctl"))
    check_charges(reader, before + 1)
    assert started + 3600 <= expire_runner_window() <= int(time.time()) + 3600
    check_removal("GET", "DELETE", removed=True)
    check_charges(reader, before + 3)
    clean()

until = int(time.time()) + 600
case("a busy GET disconnected before any reply spends the last runner call")
idle_release_runners(1)
data["runner_quota"] = (1001, until)
assert decide("queued", 2)[0] == "normal" and cache()["error"] is None
data["fail"] = {"busy": "disconnect"}
check_removal("GET")
del data["fail"]
open(f"{STATE}/off", "w").close()
check_removal()
check_charges(2, 2)
clean()

for status, quota in ((204, None), (204, (4500, 1)), (422, None)):
    case(f"DELETE {status} with quota {quota} spends the last runner call; a second emergency timer must wait for reset")
    idle_release_runners(1, 2)
    open(f"{STATE}/off", "w").close()
    data["runner_quota"] = (1001, until)
    data["delete"] = {501: status}
    data["delete_quota"] = quota
    check_removal("GET", "DELETE", removed=status == 204)
    assert helper("queued", "recheck", "2")[0] == 0
    assert len(requests) == 2, requests
    restarts = [c[-1] for c in calls("systemctl") if c[0] == "restart"]
    assert restarts == (["myparcelle-ci-runner-1.service"] if status == 204 else []), restarts
    check_charges(0, 2)
    clean()

case("a headerless busy GET leaves room for a fresh inventory, not a cached mint or conditional inventory")
idle_release_runners(1)
add_run(workflow_run(1, EVEN), pool_jobs(4))
data["runner_quota"] = (1003, until)
assert decide("queued", 2)[0] == "release"
open(f"{STATE}/off", "w").close()
data["runner_quota"] = None
check_removal("GET")
os.unlink(f"{STATE}/off")
assert decide("queued", 3)[0] == "normal" and len(requests) == 5
assert len(calls("systemd-run")) == 1 and len(minted().splitlines()) == 1
age_cache(at=40)
data["runner_quota"] = (1001, until)
assert decide("queued", 3)[0] == "release"
assert requests[-1] == ("GET", f"{RUNNERS}?per_page=100", "runner", None), requests
check_charges(3, 3)
clean()

case("a valid inventory 304 without headers leaves the last runner call available for a busy GET")
idle_release_runners(1)
data["runner_quota"] = (1001, until)
assert decide("queued", 2)[0] == "normal" and cache()["error"] is None
age_cache(at=40)
data["omit_runner_304_quota"] = True
data["runner_quota"] = (1000, until)
assert helper("queued", "recheck", "1")[0] == 0
assert requests[-2][3] and requested()[-2:] == [("GET", f"{RUNNERS}?per_page=100"), ("GET", f"{RUNNERS}/501")], requests
assert not data.get("deleted") and not any(c[0] == "restart" for c in calls("systemctl"))
check_charges(2, 2)
clean()

for quota in ((1000, until), (999, until), None, (4500, None), ("bad", until), (4500, 1)):
    case(f"busy GET quota {quota} cannot authorize DELETE, even after a healthy inventory")
    idle_release_runners(1)
    assert decide("queued", 2)[0] == "normal" and cache()["error"] is None
    data["runner_quota"] = quota
    check_removal("GET")
    check_charges(2, 2)
    clean()

for refusal, quota in ((403, (1000, until)), (429, (0, until)), (422, None), (422, ("bad", until)), (422, (4500, 1))):
    case(f"DELETE {refusal} with quota {quota} cannot authorize a diagnostic GET")
    idle_release_runners(1)
    open(f"{STATE}/off", "w").close()
    data["delete"] = {501: refusal}
    data["delete_quota"] = quota
    check_removal("GET", "DELETE")
    if refusal in (403, 429):
        check_removal()       # the live floor still applies on the next timer
    check_charges(0, 2)
    clean()

for variant, initial, failure, quota in (
    ("queued-budget", 4500, {"runs": 500}, None),
    ("queued", 4500, {"runners": 429}, (1000, until)),
    ("queued", 1001, {"runners": 500}, None),
):
    case(f"{variant}: {failure} reaches the cap or runner floor; neither stale nor emergency may spend")
    data["runner_quota"] = (initial, until)
    idle_release_runners(1)
    assert decide(variant, 2)[0] == "normal" and cache()["error"] is None
    age_cache(at=40, ok_at=400)
    data["fail"] = failure
    data["runner_quota"] = quota
    if variant == "queued-budget":
        refresh = [("READ", "runs/queued")]
    else:
        # Two free reader 304s, then the last runner call (even if it returned no headers).
        refresh = [("READ", "runs/queued"), ("READ", "runs/in_progress"), ("GET", f"{RUNNERS}?per_page=100")]
    assert helper(variant, "recheck", "1")[0] == 0 and cache()["error"]
    assert requested()[3:] == refresh, requests
    check_removal(variant=variant)
    open(f"{STATE}/off", "w").close()
    check_removal(variant=variant)
    if variant == "queued-budget":
        check_charges(3, 1, variant)
    else:
        check_charges(2, 2, variant)
    clean()

for remaining in (999, 1000):
    case(f"App quota {remaining} revokes a young rank decision but does not block emergency cleanup")
    idle_release_runners(1)
    assert decide("queued", 2)[0] == "normal" and cache()["error"] is None
    age_cache(at=40, ok_at=40)
    data["reader_quota"] = (remaining, until)
    data["etags"] = False
    assert decide("queued", 2)[0] == "normal" and "quota" in cache()["error"]
    assert requested()[3:] == [("READ", "runs/queued")]
    check_removal()
    open(f"{STATE}/off", "w").close()
    check_removal("GET", "DELETE", removed=True)
    check_charges(3, 3)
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
assert code == 0 and "calls charged this hour: 4 of 600 (reader 3, runner 1)" in out, out
clean()

print("ok")
