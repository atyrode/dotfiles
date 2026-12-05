"""Debounce, recovery, deferral and the real network collectors of operator-alerts."""

import contextlib
import http.client
import http.server
import io
import importlib.util
import socket
import subprocess
import sys
import tempfile
import threading
import urllib.error
from types import SimpleNamespace
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("operator_alerts", sys.argv[1])
oa = importlib.util.module_from_spec(spec)
spec.loader.exec_module(oa)

CFG = {
    "host": "t-01",
    "failuresBeforeAlert": 2,
    "reminderSeconds": 86400,
    "maxMessagesPerHour": 3,
    "ignoreUnits": [],
    "urls": [],
    "peers": [],
}


class Harness:
    def __init__(self, cfg=CFG):
        self.cfg, self.state, self.sent, self.results, self.owned = cfg, {}, [], {}, []
        self.fail_send = None
        self.now = 1_000_000.0

    def sender(self, text):
        if self.fail_send:
            raise self.fail_send
        self.sent.append(text)

    def tick(self, results, owned=(), minutes=5):
        self.now += minutes * 60
        status = oa.run(self.cfg, self.state, self.sender, lambda cfg: (results, list(owned)), self.now)
        return status


def expect(cond, what):
    if not cond:
        raise SystemExit(f"FAIL: {what}")


# Alert only on the second consecutive failure; a single blip is silent.
h = Harness()
h.tick({"http:a": "HTTP 503"})
expect(h.sent == [], "one failure must not alert")
h.tick({"http:a": None})
h.tick({"http:a": "HTTP 503"})
expect(h.sent == [], "a pass resets the count")
h.tick({"http:a": "HTTP 503"})
expect(h.sent == ["\U0001f534 **t-01** \u00b7 A unreachable (HTTP 503)\nFailing for 5 min"], f"alert on 2nd consecutive: {h.sent}")
h.tick({"http:a": "HTTP 503"})
expect(len(h.sent) == 1, "an open alert is not repeated before the reminder")
h.tick({"http:a": None})
expect(h.sent[1:] == ["\U0001f7e2 **t-01** \u00b7 A recovered\nWas failing for 15 min"], f"recovery message: {h.sent}")
h.tick({"http:a": None})
expect(len(h.sent) == 2 and h.state["checks"] == {}, "recovered state is dropped, silent after")

# Daily reminder while still failing.
h = Harness()
for _ in range(2):
    h.tick({"x": "down"})
h.tick({"x": "down"}, minutes=24 * 60)
expect(len(h.sent) == 2 and "Failing for 24 h 5 min" in h.sent[1], "reminder after a day")

# A vanished unit under an owned prefix recovers; an unreported key from a failed probe does not.
h = Harness()
for _ in range(2):
    h.tick({"unit:system:a.service": "failed", "units:system": None}, ["unit:system:"])
expect(len(h.sent) == 1, "unit alert")
h.tick({"units:system": None}, ["unit:system:"])
expect(len(h.sent) == 2 and "`a.service` recovered" in h.sent[1], "vanished unit recovers")
h = Harness()
for _ in range(2):
    h.tick({"unit:system:a.service": "failed"}, ["unit:system:"])
h.tick({"units:system": "cannot list failed system units (OSError)"}, [])
expect(len(h.sent) == 1 and h.state["checks"]["unit:system:a.service"]["alerting"], "unknown is not recovery")

# Several changes of one scan share one DM.
h = Harness()
for _ in range(2):
    h.tick({"a": "x", "b": "y"})
expect(len(h.sent) == 1 and "a: x" in h.sent[0] and "b: y" in h.sent[0], "one message per scan")

# A failed send defers the alert instead of losing it, and exits non-zero.
h = Harness()
h.fail_send = urllib.error.HTTPError("u", 500, "e", {}, None)
h.tick({"a": "x"})
expect(h.tick({"a": "x"}) == 1 and h.sent == [], "send failure reported")
expect(not h.state["checks"]["a"]["alerting"], "alert not committed without delivery")
h.fail_send = None
h.tick({"a": "x"})
expect(len(h.sent) == 1 and h.state["checks"]["a"]["alerting"], "deferred alert goes out later")
h.fail_send = OSError("down")
h.tick({"a": None})
expect(h.state["checks"]["a"]["alerting"], "recovery not committed without delivery")
h.fail_send = None
h.tick({"a": None})
expect(len(h.sent) == 2 and "a recovered" in h.sent[1], "deferred recovery goes out later")

# Exercise the receipt observation and message lifecycle, not the live SSH or
# Discord endpoints. A healthy held/off pool is quiet; a lost connection or
# old WSL controller does not close an incident on the dev-01 side.
wsl_cfg = {**CFG, "wslReceipt": {"user": "fixture", "command": ["fixture-status", "--status"]}}
h = Harness(wsl_cfg)
off = "WSL burst off: 0 active slots; operator hold=no; configured slots=0\n"
held = off.replace("hold=no", "hold=yes")
on = "WSL burst on: 3 active slots; operator hold=no; configured slots=3\n"


def receipt_scan(stdout, stderr, *, error=None, minutes=5):
    with (
        patch.object(oa.pwd, "getpwnam", return_value=SimpleNamespace(pw_uid=1000, pw_gid=1000, pw_dir="/fixture")),
        patch.object(oa.subprocess, "run", return_value=SimpleNamespace(stdout=stdout, stderr=stderr), side_effect=error),
    ):
        results, owned = oa.check_wsl_receipt(wsl_cfg)
    return h.tick(results, owned, minutes=minutes)


def produce_receipt_status(stdout, stage):
    with tempfile.TemporaryDirectory() as state:
        result = subprocess.run(
            ["bash", "-eu", "-c", """
                store_dir=$1
                source "$2"
                if [[ $4 != idle ]]; then
                  record_start_block stale 2 nat-routes
                fi
                case $4 in
                  cancelled) cancel_start_blocks ;;
                  recovered) rm "$store_dir/start-blocked-2" ;;
                esac
                printf '%s\\n' "$3"
                printf '%s\\n' 'attest: PASS at fixture; private fixture log' >&2
                start_report "$3" >&2
            """, "fixture", state, sys.argv[2], stdout.rstrip("\n"), stage],
            capture_output=True, check=True, text=True,
        )
    return result.stdout, result.stderr


for output in (off, held):
    idle = produce_receipt_status(output, "idle")
    receipt_scan(*idle)
    receipt_scan(*idle)
expect(h.sent == [], "an intentional off or hold is not a failure")
details = produce_receipt_status(off, "stale")
receipt_scan(*details)
receipt_scan(*details)
expect(
    len(h.sent) == 1 and "saved isolation receipt no longer matches" in h.sent[0]
    and "ci-burst status" in h.sent[0] and "sudo ci-burst attest" in h.sent[0]
    and "private fixture log" not in h.sent[0] and "nat-routes" not in h.sent[0],
    f"actionable and sanitized receipt alert: {h.sent}",
)
receipt_scan(*details, minutes=25 * 60)
receipt_scan(*produce_receipt_status(held, "stale"))
receipt_scan(held, "Receipt admission: clear\n")  # Transitional controller
receipt_scan("WSL burst ", "Receipt admission: clear\n")
receipt_scan(on + "\n", "Receipt admission: clear\n")
receipt_scan("", "", error=oa.subprocess.TimeoutExpired("fixture-status", 25))
receipt_scan(off, "attest: PASS at fixture; no new status marker\n")
expect(len(h.sent) == 1, "identical failures, holds, and unknown observations do not send duplicates or false recovery")
gpu_stopped = on.replace("3 active slots", "2 active slots").rstrip("\n") + "; GPU stopped and unassigned\n"
recovered = produce_receipt_status(gpu_stopped, "recovered")
receipt_scan(*recovered)
expect(len(h.sent) == 2 and "no longer reports a receipt-blocked start or restore" in h.sent[1], "recovery announced")
receipt_scan(*recovered)
expect(len(h.sent) == 2, "recovery is not repeated")
h = Harness(wsl_cfg)
receipt_scan(*details)
receipt_scan(*details)
cancelled = produce_receipt_status(on, "cancelled")
receipt_scan(*cancelled)
receipt_scan(*cancelled)
expect(
    len(h.sent) == 2 and "cancelled, not verified" in h.sent[1] and "CI stopped" not in h.sent[1] and "\U0001f7e2" not in h.sent[1],
    "held stop closes an alerted incident without claiming verification",
)

# Flapping cannot flood: at most maxMessagesPerHour per rolling hour, the rest deferred.
h = Harness()
with contextlib.redirect_stderr(io.StringIO()):
    for _ in range(40):
        h.tick({"a": "x"}, minutes=1)
        h.tick({"a": "x"}, minutes=1)
        h.tick({"a": None}, minutes=1)
expect(len(h.sent) <= 3 * 2 + 3 and len(h.sent) >= 3, f"rate limit holds ({len(h.sent)} sent in 2 h)")

# Message format: one readable block per change.
h = Harness()
probe = {"unit:system:alert-probe.service": "failed"}
h.tick(probe, ["unit:system:"])
h.tick(probe, ["unit:system:"])
expect(
    h.sent == ["\U0001f534 **t-01** \u00b7 `alert-probe.service` failed\nSystem unit\nCheck: `journalctl -u 'alert-probe.service' -n 50`"],
    f"system unit alert: {h.sent}",
)
h.tick({}, ["unit:system:"], minutes=3)
expect(h.sent[1] == "\U0001f7e2 **t-01** \u00b7 `alert-probe.service` recovered\nWas failing for 8 min", f"unit recovery: {h.sent[1]}")

h = Harness()
user = {"unit:user:alex:wsl.service": "failed"}
h.tick(user, ["unit:user:alex:"])
h.tick(user, ["unit:user:alex:"])
expect(
    h.sent == ["\U0001f534 **t-01** \u00b7 `wsl.service` failed\nUser unit (alex)\nCheck: `journalctl _UID=$(id -u alex) _SYSTEMD_USER_UNIT='wsl.service' -n 50`"],
    f"user unit alert: {h.sent}",
)

h = Harness()
for _ in range(2):
    h.tick({"http:fleet": "HTTP 502", "peer:ci-01": "port open, no SSH banner", "units:system": "cannot list failed system units (OSError)"})
expect(
    h.sent == ["\n\n".join([
        "\U0001f534 **t-01** \u00b7 Fleet unreachable (HTTP 502)\nFailing for 5 min",
        "\U0001f534 **t-01** \u00b7 ci-01: port open, no SSH banner\nFailing for 5 min",
        "\U0001f534 **t-01** \u00b7 Cannot list failed units (system): OSError\nFailing for 5 min",
    ])],
    f"non-unit alerts, one block each: {h.sent}",
)
expect(all("journalctl" not in m for m in h.sent), "no journalctl hint for probes")

# State written before `since` existed: an open alert keeps its duration from when it alerted.
h = Harness()
h.state = {"checks": {"http:fleet": {"fails": 9, "alerting": True, "notified": h.now - 1800, "detail": "HTTP 503"}}}
h.tick({"http:fleet": None}, minutes=0)
expect(h.sent == ["\U0001f7e2 **t-01** \u00b7 Fleet recovered\nWas failing for 30 min"], f"legacy state: {h.sent}")
h = Harness()
h.state = {"checks": {"http:fleet": {"fails": 1, "alerting": False, "notified": 0, "detail": "HTTP 503"}}}
h.tick({"http:fleet": "HTTP 503"})
expect(len(h.sent) == 1, "legacy counting entry without since does not crash and alerts")

# A user-manager listing failure names its scope; an unreachable peer keeps the wrapper.
h = Harness()
for _ in range(2):
    h.tick({"units:user:myparcelle-ci": "cannot list failed user units of myparcelle-ci (CalledProcessError)", "peer:dev-01": "unreachable (TimeoutError)"})
expect("Cannot list failed units (user myparcelle-ci): CalledProcessError" in h.sent[0] and "dev-01 unreachable (TimeoutError)" in h.sent[0], f"scope/peer titles: {h.sent}")

# Too many changes for one message: the rest stay pending and the message says so.
h = Harness()
many = {f"unit:system:{'x' * 120}{i}.service": "failed" for i in range(40)}
for _ in range(2):
    h.tick(many, ["unit:system:"])
expect(len(h.sent) == 1 and len(h.sent[0]) <= 2000 and "\u2026and " in h.sent[0], f"truncated: {len(h.sent[0])}")
open_alerts = sum(e["alerting"] for e in h.state["checks"].values())
expect(0 < open_alerts < 40, f"only the listed ones are marked alerting ({open_alerts})")
h.tick(many, ["unit:system:"])
expect(len(h.sent) == 2, "the pending rest goes out on the next scan")
expect(sum(e["alerting"] for e in h.state["checks"].values()) > open_alerts, "pending alerts commit later")

# Discord client: create (or fetch) the DM channel, then post to it.
calls = []


class Fake(oa.Discord):
    def call(self, path, body):
        calls.append((path, body))
        return {"id": "dm"} if path == "/users/@me/channels" else {}


Fake({"bot_token": "t", "user_id": "42"}).send("m")
expect(calls == [("/users/@me/channels", {"recipient_id": "42"}), ("/channels/dm/messages", {"content": "m", "allowed_mentions": {"parse": []}})], "DM created then posted, mentions off")

# A refused DM is logged clearly, not retried, and stays pending.
h = Harness()
h.fail_send = urllib.error.HTTPError("u", 403, "forbidden", {}, None)
err = io.StringIO()
with contextlib.redirect_stderr(err):
    h.tick({"a": "x"})
    h.tick({"a": "x"})
expect("send failed: HTTPError 403" in err.getvalue() and "refused the DM" in err.getvalue(), "403 is visible")
h.fail_send = http.client.IncompleteRead(b"")
with contextlib.redirect_stderr(io.StringIO()):
    expect(h.tick({"a": "x"}) == 1, "HTTPException counts as a send failure")

# Real collectors against loopback services.
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200 if self.path == "/ok" else 503)
        self.end_headers()

    def log_message(self, *args):
        pass


server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
threading.Thread(target=server.serve_forever, daemon=True).start()
base = f"http://127.0.0.1:{server.server_port}"
got, _ = oa.check_http({"urls": [{"name": "ok", "url": base + "/ok"}, {"name": "bad", "url": base + "/healthz"}]})
expect(got == {"http:ok": None, "http:bad": "HTTP 503"}, f"http collector {got}")

ssh = socket.socket()
ssh.bind(("127.0.0.1", 0))
ssh.listen(4)
silent = socket.socket()
silent.bind(("127.0.0.1", 0))
silent.listen(4)
closed = socket.socket()
closed.bind(("127.0.0.1", 0))
closed_port = closed.getsockname()[1]
closed.close()


def greet():
    while True:
        conn, _ = ssh.accept()
        conn.sendall(b"SSH-2.0-test\r\n")
        conn.close()


def mute():
    while True:
        conn, _ = silent.accept()
        conn.sendall(b"HTTP/1.1 400\r\n")
        conn.close()


threading.Thread(target=greet, daemon=True).start()
threading.Thread(target=mute, daemon=True).start()
peers = [
    {"name": "up", "address": "127.0.0.1", "port": ssh.getsockname()[1]},
    {"name": "mute", "address": "127.0.0.1", "port": silent.getsockname()[1]},
    {"name": "down", "address": "127.0.0.1", "port": closed_port},
]
got, _ = oa.check_peers({"peers": peers})
expect(got["peer:up"] is None and "no SSH banner" in got["peer:mute"] and "unreachable" in got["peer:down"], f"peer collector {got}")

# The real parser over canned `systemctl --failed --plain` output honours the ignore list.
canned = (
    "a.service loaded failed failed Thing A\n"
    "gone.service loaded failed failed Parked unit\n"
    "b.mount   loaded failed failed Mount B\n"
)
expect(
    oa.parse_failed(canned, ["gone.service"]) == {"a.service": "failed", "b.mount": "failed"},
    "parse_failed ignores listed units",
)
expect(oa.parse_failed("", []) == {}, "no failed units")
oa.systemctl_failed = lambda ignore, user=None: oa.parse_failed(canned, ignore)
got, owned = oa.check_system_units({"ignoreUnits": ["gone.service"]})
expect(got == {"units:system": None, "unit:system:a.service": "failed", "unit:system:b.mount": "failed"} and owned == ["unit:system:"], f"units {got}")
print("operator-alerts: ok")
