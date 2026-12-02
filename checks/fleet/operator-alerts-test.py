"""Debounce, recovery, deferral and the real network collectors of operator-alerts."""

import contextlib
import http.server
import io
import importlib.util
import socket
import sys
import threading
import urllib.error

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

    def sender(self, channel, text):
        if self.fail_send:
            raise self.fail_send
        self.sent.append(text)
        return channel or "dm-1"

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
expect(len(h.sent) == 1 and "FAILING: http:a: HTTP 503" in h.sent[0] and h.sent[0].startswith("[t-01]"), "alert on 2nd consecutive")
h.tick({"http:a": "HTTP 503"})
expect(len(h.sent) == 1, "an open alert is not repeated before the reminder")
h.tick({"http:a": None})
expect(len(h.sent) == 2 and "recovered: http:a" in h.sent[1], "recovery message")
h.tick({"http:a": None})
expect(len(h.sent) == 2 and h.state["checks"] == {}, "recovered state is dropped, silent after")
expect(h.state["channel"] == "dm-1", "DM channel cached")

# Daily reminder while still failing.
h = Harness()
for _ in range(2):
    h.tick({"x": "down"})
h.tick({"x": "down"}, minutes=24 * 60)
expect(len(h.sent) == 2 and "still failing: x" in h.sent[1], "reminder after a day")

# A vanished unit under an owned prefix recovers; an unreported key from a failed probe does not.
h = Harness()
for _ in range(2):
    h.tick({"unit:system:a.service": "failed", "units:system": None}, ["unit:system:"])
expect(len(h.sent) == 1, "unit alert")
h.tick({"units:system": None}, ["unit:system:"])
expect(len(h.sent) == 2 and "recovered: unit:system:a.service" in h.sent[1], "vanished unit recovers")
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
expect(len(h.sent) == 2 and "recovered: a" in h.sent[1], "deferred recovery goes out later")

# Flapping cannot flood: at most maxMessagesPerHour per rolling hour, the rest deferred.
h = Harness()
with contextlib.redirect_stderr(io.StringIO()):
    for _ in range(40):
        h.tick({"a": "x"}, minutes=1)
        h.tick({"a": "x"}, minutes=1)
        h.tick({"a": None}, minutes=1)
expect(len(h.sent) <= 3 * 2 + 3 and len(h.sent) >= 3, f"rate limit holds ({len(h.sent)} sent in 2 h)")

# Discord client: DM channel is created once, recreated when the cached one is refused.
calls = []


class Fake(oa.Discord):
    def __init__(self):
        super().__init__({"bot_token": "t", "user_id": "42"})
        self.dead = {"old"}

    def call(self, path, body):
        calls.append(path)
        if path == "/users/@me/channels":
            assert body == {"recipient_id": "42"}
            return {"id": "new"}
        if path.split("/")[2] in self.dead:
            raise urllib.error.HTTPError("u", 404, "gone", {}, None)
        return {}


expect(Fake().send(None, "m") == "new" and calls == ["/users/@me/channels", "/channels/new/messages"], "channel created")
calls.clear()
expect(Fake().send("old", "m") == "new" and calls == ["/channels/old/messages", "/users/@me/channels", "/channels/new/messages"], "stale channel recreated")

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

# Ignored units never reach the results.
oa.systemctl_failed = lambda extra, ignore: {u: "d" for u in ["a.service", "myparcelle-wsl-autoscale.service"] if u not in ignore}
got, owned = oa.check_system_units({"ignoreUnits": ["myparcelle-wsl-autoscale.service"]})
expect(got == {"units:system": None, "unit:system:a.service": "failed (d)"} and owned == ["unit:system:"], f"units {got}")
print("operator-alerts: ok")
