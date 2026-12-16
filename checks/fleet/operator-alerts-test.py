"""Debounce, recovery, deferral and the real network collectors of operator-alerts."""

import contextlib
import http.client
import http.server
import io
import importlib.util
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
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
        self.messages = []
        self.fail_send = None
        self.now = 1_000_000.0
        self.ran, self.asked, self.accounts = True, [], {"alex"}

    def recovered(self, key, since, deadline):
        self.asked.append((key, since, deadline))
        return self.ran

    def sender(self, text, messages=()):
        if self.fail_send:
            raise self.fail_send
        self.sent.append(text)
        self.messages.extend(messages)

    def tick(self, results, owned=(), minutes=5):
        self.now += minutes * 60
        with patch.object(oa, "account_missing", lambda name: name not in self.accounts):
            return oa.run(self.cfg, self.state, self.sender, lambda cfg: (results, list(owned)), self.now, self.recovered)


def instant_of(seconds):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(seconds))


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

# A vanished unit under an owned prefix recovers once a run is proven; an unreported key from a failed probe does not.
# The proof is asked for from the microsecond the failed list showed the failure, not from the scan's start.
h = Harness()
for _ in range(2):
    h.tick({"unit:system:a.service": oa.Failure("failed", 1_234_900_000), "units:system": None}, ["unit:system:"])
expect(len(h.sent) == 1, "unit alert")
h.tick({"units:system": None}, ["unit:system:"])
expect(len(h.sent) == 2 and "`a.service` recovered" in h.sent[1], "vanished unit recovers")
expect([a[:2] for a in h.asked] == [("unit:system:a.service", 1_234_900_000)], f"success asked since the sighting: {h.asked}")
h = Harness()
for _ in range(2):
    h.tick({"unit:system:a.service": "failed"}, ["unit:system:"])
h.tick({"units:system": "cannot list failed system units (OSError)"}, [])
expect(len(h.sent) == 1 and ("card" in h.state["checks"]["unit:system:a.service"]), "unknown is not recovery")

# A failed state cleared without a run (reload, re-exec or reset-failed during an activation) is not a recovery:
# the alert stays open, keeps its reminders, and closes on the first successful run after the last sighting.
h = Harness()
h.ran = False
for _ in range(2):
    seen = int(h.now * 1e6) + 300_000_007  # the listing came back 7 µs into the scan
    h.tick({"unit:user:alex:s.service": oa.Failure("failed", seen), "units:user:alex": None}, ["unit:user:alex:"])
h.tick({"units:user:alex": None}, ["unit:user:alex:"])
h.tick({"units:user:alex": None}, ["unit:user:alex:"])
expect(len(h.sent) == 1 and ("card" in h.state["checks"]["unit:user:alex:s.service"]), f"cleared state without a run is silent: {h.sent}")
expect([a[:2] for a in h.asked] == [("unit:user:alex:s.service", seen)] * 2, f"the window stays at the last real sighting: {h.asked}")
expect(len({a[2] for a in h.asked[:1]}) == 1 and h.asked[0][2] != h.asked[1][2], "each scan has its own probe deadline")
h.tick({"units:user:alex": None}, ["unit:user:alex:"], minutes=24 * 60)
expect(len(h.sent) == 2 and "`s.service` failed" in h.sent[1] and "Failing for" in h.sent[1], f"the unproven unit is still reminded: {h.sent}")
h.ran = True
h.tick({"units:user:alex": None}, ["unit:user:alex:"])
expect(len(h.sent) == 3 and "`s.service` recovered" in h.sent[2], f"a successful run recovers it: {h.sent}")
# All of one scan's probes share one deadline.
h = Harness()
h.ran = False
for _ in range(2):
    h.tick({"unit:system:a.service": "failed", "unit:system:b.service": "failed"}, ["unit:system:"])
h.tick({}, ["unit:system:"])
expect(len(h.asked) == 2 and h.asked[0][2] == h.asked[1][2], f"one probe budget per scan: {h.asked}")
# A single unalerted failure that clears is a blip and needs no proof.
h = Harness()
h.ran = False
h.tick({"unit:system:a.service": "failed"}, ["unit:system:"])
h.tick({}, ["unit:system:"])
expect(h.sent == [] and h.asked == [] and h.state["checks"] == {}, "an unalerted blip is dropped")

# An alert from before `observed` was kept is closed only by a run after the upgrade scan, never by an older success.
h = Harness()
h.ran = False
h.state["checks"] = {"unit:system:a.service": {"fails": 9, "alerting": True, "notified": 1_000_100.0, "since": 999_000.0, "detail": "failed", "shown": "failed"}}
h.tick({}, ["unit:system:"])
upgrade = int(h.now * 1e6)
expect(h.sent == [] and [a[:2] for a in h.asked] == [("unit:system:a.service", upgrade)], f"migrated alert waits for a run after this scan: {h.asked}")
h.tick({}, ["unit:system:"])
expect([a[1] for a in h.asked] == [upgrade, upgrade], "the migration cutoff does not slide")
h.ran = True
h.tick({}, ["unit:system:"])
expect(len(h.sent) == 1 and "`a.service` recovered" in h.sent[0], f"closed once a run is proven: {h.sent}")

# A user unit whose manager is not running is unknown, unless its account is confirmed removed.
user_alert = lambda: {"checks": {"unit:user:gone:s.service": {"fails": 9, "alerting": True, "notified": 1_000_100.0, "since": 999_000.0, "detail": "failed", "shown": "failed"}}}
h = Harness()
h.state = user_alert()
h.accounts.add("gone")
h.tick({"units:user:alex": None}, ["unit:user:alex:"])
expect(h.sent == [] and h.asked == [] and ("card" in h.state["checks"]["unit:user:gone:s.service"]), "no manager, account present: left as it was")
h.accounts.discard("gone")
h.tick({"units:user:alex": None}, ["unit:user:alex:"])
expect(len(h.sent) == 1 and "`s.service` recovered" in h.sent[0] and h.asked == [], f"removed account ends its alerts: {h.sent}")

# A legacy alert gets its cutoff on the first scan even when its manager could not be listed.
h = Harness()
h.ran = False
h.state["checks"] = {"unit:system:a.service": {"fails": 9, "alerting": True, "notified": 1_000_100.0, "since": 999_000.0, "detail": "failed", "shown": "failed"}}
h.tick({"units:system": "cannot list failed system units (OSError)"}, [])
upgrade = int(h.now * 1e6)
expect(h.state["checks"]["unit:system:a.service"]["observed"] == upgrade and h.asked == [], "cutoff set on the upgrade scan, no probe without a listing")
h.tick({"units:system": None}, ["unit:system:"])
expect(h.asked[0][1] == upgrade, f"a success after the first scan but before the listing came back counts: {h.asked}")

# Probes that always time out must not starve the others: the least recently probed unit goes first.
class Clock:
    now = 0.0
clock = Clock()
def slow(key, since, deadline):
    h.asked.append(key)
    left = deadline - clock.now
    clock.now += min(30, left)  # The probe times out at 30 s, or when the shared deadline cuts it.
    return None if left < 30 else False
h = Harness()
h.recovered = slow
alerts = {f"unit:system:{n}.service": "failed" for n in "abc"}
for _ in range(2):
    h.tick({**alerts, "units:system": None}, ["unit:system:"])
h.asked.clear()
with patch.object(oa.time, "monotonic", lambda: clock.now):
    scans = []
    for _ in range(3):
        clock.now = 0.0
        h.tick({"units:system": None}, ["unit:system:"])
        scans.append(list(h.asked))
        h.asked.clear()
expect(all(len(scan) == 2 for scan in scans), f"45 s of 30 s probes is two per scan: {scans}")
expect(scans[0] == ["unit:system:a.service", "unit:system:b.service"], f"first scan: {scans}")
expect(scans[1] == ["unit:system:b.service", "unit:system:c.service"], f"the probe that was cut short and the deferred one go first next scan: {scans}")
expect(scans[2][0] == "unit:system:c.service" and set(sum(scans, [])) == set(alerts), f"and the rest take turns: {scans}")
expect(all("card" in e for e in h.state["checks"].values() if "fails" in e and e["fails"]), "units left unproven stay open")

# A probe that started first, with a full budget, and still overran it (20 s + 26 s) is slow itself: it must not go
# first every scan and leave the fast unit behind it unprobed forever.
clock = Clock()
def first_is_slow(key, since, deadline):
    h.asked.append(key)
    if key.endswith("a.service"):
        clock.now += min(46, deadline - clock.now)
        return None if clock.now >= deadline else False
    clock.now += 1
    return False
h = Harness()
h.recovered = first_is_slow
two = {f"unit:system:{n}.service": "failed" for n in "ab"}
for _ in range(2):
    h.tick({**two, "units:system": None}, ["unit:system:"])
h.asked.clear()
with patch.object(oa.time, "monotonic", lambda: clock.now):
    scans = []
    for _ in range(2):
        clock.now = 0.0
        h.tick({"units:system": None}, ["unit:system:"])
        scans.append(list(h.asked))
        h.asked.clear()
expect(scans[0] == ["unit:system:a.service"], f"the slow first probe spends the budget: {scans}")
expect(scans[1][0] == "unit:system:b.service", f"the fast unit it starved goes first next scan, the slow one does not: {scans}")

# 10 s + 20 s + 20 s: the second probe started with more than a probe's worth of budget but ran into the deadline
# because the first one went before it, so it goes first next scan; the third was never reached.
clock = Clock()
def ten_twenty_twenty(key, since, deadline):
    h.asked.append(key)
    if key.endswith("a.service"):
        clock.now += 10
        return False
    clock.now += min(40, deadline - clock.now)
    return None if clock.now >= deadline else False
h = Harness()
h.recovered = ten_twenty_twenty
three = {f"unit:system:{n}.service": "failed" for n in "abc"}
for _ in range(2):
    h.tick({**three, "units:system": None}, ["unit:system:"])
h.asked.clear()
with patch.object(oa.time, "monotonic", lambda: clock.now):
    scans = []
    for _ in range(2):
        clock.now = 0.0
        h.tick({"units:system": None}, ["unit:system:"])
        scans.append(list(h.asked))
        h.asked.clear()
expect(scans[0] == ["unit:system:a.service", "unit:system:b.service"], f"a (10 s) then b (cut at the deadline): {scans}")
expect(scans[1][0] == "unit:system:b.service", f"b, cut short by a's time, goes first next scan: {scans}")

# account_missing tells a missing entry from a failed lookup; pwd.getpwnam cannot.
expect(oa.account_missing("no-such-account-zz9") is True, "an unknown name is missing")
expect(oa.account_missing("root") is False, "root exists")
def lookup(code):
    fake = SimpleNamespace(getpwnam_r=lambda *args: code)
    return patch.object(oa.ctypes, "CDLL", lambda name: fake)
import errno
for code, want in [(0, True), (errno.ENOENT, False), (errno.ESRCH, False), (errno.EBADF, False), (errno.EPERM, False), (errno.EIO, False), (errno.ENOMEM, False), (errno.ERANGE, False)]:
    with lookup(code):
        # The fake leaves the result pointer NULL, as a missing entry does.
        expect(oa.account_missing("x") is want, f"getpwnam_r status {code}: {oa.account_missing('x')} != {want}")
# ERANGE is retried with a bigger buffer, up to a cap; a lookup that answers once the buffer is big enough is believed.
sizes = []
def needs_room(name, entry, buffer, size, result):
    sizes.append(size)
    return errno.ERANGE if size < 100_000 else 0
with patch.object(oa.ctypes, "CDLL", lambda name: SimpleNamespace(getpwnam_r=needs_room)):
    expect(oa.account_missing("x") is True and sizes == [16384, 32768, 65536, 131072], f"ERANGE grows the buffer: {sizes}")
sizes.clear()
with patch.object(oa.ctypes, "CDLL", lambda name: SimpleNamespace(getpwnam_r=lambda *a: (sizes.append(a[3]), errno.ERANGE)[1])):
    expect(oa.account_missing("x") is False and sizes[-1] == oa.PASSWD_BUFFER_LIMIT, f"ERANGE past the cap is an error: {sizes}")

# unit_recovered: a real start after the last sighting, or a unit that no longer exists; any probe failure is no.
calls = []
def fake_run(answers):
    def run(command, **kwargs):
        calls.append((command, kwargs))
        answer = answers.pop(0)
        if isinstance(answer, Exception):
            raise answer
        return SimpleNamespace(stdout=answer)
    return run
def jobs(*entries, field="USER_INVOCATION_ID"):
    """Journal JSON lines: (timestamp, invocation id) is a finished start job; a third item "skip" makes it the
    UNIT_SKIPPED notice systemd logs for a failed ExecCondition=, any other text is the job's message."""
    return "".join(
        json.dumps({
            "__REALTIME_TIMESTAMP": str(e[0]), field: e[1],
            "MESSAGE_ID": oa.UNIT_SKIPPED if e[2:] == ("skip",) else oa.JOB_FINISHED,
            "MESSAGE": e[2] if e[2:] and e[2] != "skip" else "Finished s.",
        }) + "\n"
        for e in entries
    )
far = oa.time.monotonic() + 3600
user = SimpleNamespace(pw_uid=1234, pw_gid=100)
with patch.object(oa.pwd, "getpwnam", return_value=user):
    with patch.object(oa.subprocess, "run", fake_run(["loaded\n", jobs((1_300_000_000, "abc"))])):
        expect(oa.unit_recovered("unit:user:alex:s.service", 1_234_900_000, far), "a start with an invocation after the sighting recovers")
    show, journal = calls
    expect(show[0][:2] == ["systemctl", "--user"] and show[1]["user"] == 1234, f"user manager asked as the user: {show}")
    expect(
        all(t in journal[0] for t in ["@634", "_UID=1234", "USER_UNIT=s.service", f"MESSAGE_ID={oa.JOB_FINISHED}", "JOB_RESULT=done", "JOB_TYPE=start"]),
        f"journal match: {journal}",
    )
    for what, lines in [
        ("a skipped start (unmet condition: same job result, no invocation)", jobs((1_300_000_000, ""))),
        ("a start finished before the sighting, in the same second", jobs((1_234_100_000, "abc"))),
        ("a start at the very microsecond of the sighting", jobs((1_234_900_000, "abc"))),
        ("a skipped start after a real one before the sighting", jobs((1_000_000_000, "abc"), (1_300_000_000, ""))),
        # ExecCondition= fails after the invocation id was allocated: the same job result, and a skip notice for the invocation.
        ("a skipped start that has an invocation id (ExecCondition=)", jobs((1_299_999_000, "cond", "skip"), (1_300_000_000, "cond"))),
        ("a skip notice from just before the sighting still rules its job out", jobs((1_234_000_000, "cond", "skip"), (1_235_000_000, "cond"))),
        ("no job at all", ""),
    ]:
        with patch.object(oa.subprocess, "run", fake_run(["loaded\n", lines])):
            expect(not oa.unit_recovered("unit:user:alex:s.service", 1_234_900_000, far), f"{what} is no recovery")
    with patch.object(oa.subprocess, "run", fake_run(["loaded\n", jobs((1_234_900_001, "abc"))])):
        expect(oa.unit_recovered("unit:user:alex:s.service", 1_234_900_000, far), "one microsecond after the sighting counts")
    calls.clear()
    with patch.object(oa.subprocess, "run", fake_run(["loaded\n", jobs((1_300_000_000, "cond", "skip"), (1_300_000_001, "cond"), (1_400_000_000, "real"))])):
        expect(oa.unit_recovered("unit:user:alex:s.service", 1_234_900_000, far), "a real start after a skipped one recovers")
    expect(
        all(t in calls[1][0] for t in ["+", f"MESSAGE_ID={oa.UNIT_SKIPPED}", "--output-fields=USER_INVOCATION_ID,MESSAGE_ID,MESSAGE"]) and "@634" in calls[1][0],
        f"skip notices are fetched with the jobs, from before the sighting: {calls[1][0]}",
    )
    expect("--output-fields=USER_INVOCATION_ID,MESSAGE_ID,MESSAGE" in calls[1][0], f"the job text is fetched: {calls[1][0]}")
    # A Condition*= that fails on a unit systemd still has loaded logs the skipped job under the retained invocation
    # id of its last run, with no skip notice (checked on systemd 262.2 against a failed unit): only its text differs.
    for what, text in [
        ("a retained-id skip (unmet condition check)", "s.service skipped, unmet condition check ConditionPathExists=/x"),
        ("a retained-id skip (no trigger condition)", "s.service skipped, no trigger condition checks were met"),
        ("an ExecCondition= skip", "Condition check resulted in s.service being skipped."),
        ("a job whose text is not a start's", "Reloaded s.service."),
        ("a skip of a unit described as Finished", "Finished goods skipped, unmet condition check ConditionPathExists=/x"),
    ]:
        with patch.object(oa.subprocess, "run", fake_run(["loaded\n", jobs((1_300_000_000, "kept", text))])):
            expect(not oa.unit_recovered("unit:user:alex:s.service", 1_234_900_000, far), f"{what} is no recovery")
    with patch.object(oa.subprocess, "run", fake_run(["loaded\n", jobs((1_300_000_000, "kept", "s.service skipped, unmet condition check ConditionPathExists=/x"), (1_400_000_000, "new", "Started s."))])):
        expect(oa.unit_recovered("unit:user:alex:s.service", 1_234_900_000, far), "a retained-id skip does not hide a later real start")
    for what, text in [
        ("a mount", "Mounted /var/lib/x."), ("a socket", "Listening on Foo Socket."), ("an automount", "Set up automount Arbitrary Executable File Formats File System Automount Point."),
        ("a swap", "Activated swap /dev/disk/by-label/swap."), ("a target", "Reached target Multi-User System."),
    ]:
        with patch.object(oa.subprocess, "run", fake_run(["loaded\n", jobs((1_300_000_000, "abc", text))])):
            expect(oa.unit_recovered("unit:user:alex:s.service", 1_234_900_000, far), f"{what} that started is a recovery")
    for what, text in [
        ("a mount", "x.mount skipped, unmet condition check ConditionPathExists=/x"),
        ("a socket", "Listening on Foo Socket skipped, no trigger condition checks were met."),
        ("a retained-id mount skip described as Mounted", "Mounted data skipped, unmet condition check ConditionPathExists=/x"),
    ]:
        with patch.object(oa.subprocess, "run", fake_run(["loaded\n", jobs((1_300_000_000, "abc", text))])):
            expect(not oa.unit_recovered("unit:user:alex:s.service", 1_234_900_000, far), f"a skipped {what} is no recovery")
    with patch.object(oa.subprocess, "run", fake_run(["loaded\n", jobs((1_300_000_000, "abc", "Started Description with the word skipped, in it."))])):
        expect(oa.unit_recovered("unit:user:alex:s.service", 1_234_900_000, far), "a start of a unit described with 'skipped' still counts")
    with patch.object(oa.subprocess, "run", fake_run(["loaded\n", "not json\n"])):
        expect(not oa.unit_recovered("unit:user:alex:s.service", 1, far), "an unreadable journal answer does not recover")
    with patch.object(oa.subprocess, "run", fake_run(["not-found\n"])):
        expect(oa.unit_recovered("unit:user:alex:s.service", 1, far), "a unit file that is gone has nothing left to fail")
    with patch.object(oa.subprocess, "run", fake_run(["loaded\n", subprocess.CalledProcessError(1, "journalctl")])):
        expect(not oa.unit_recovered("unit:user:alex:s.service", 1, far), "a failing journalctl does not recover")
    with patch.object(oa.subprocess, "run", fake_run([OSError("no systemctl")])):
        expect(not oa.unit_recovered("unit:user:alex:s.service", 1, far), "a missing systemctl does not recover")
    # The budget: nothing starts after the deadline, and a probe never gets more than what is left of it.
    calls.clear()
    with patch.object(oa.subprocess, "run", fake_run([])):
        expect(oa.unit_recovered("unit:user:alex:s.service", 1, oa.time.monotonic() - 1) is None and calls == [], "a spent budget runs no probe and says it was cut short")
    # Cut short is what happened, not what was planned: a command that timed out on the deadline's remainder, or no
    # time left for the next one; a command that used its whole 30 s was refused.
    tick = iter([0.0, 44.0])
    with patch.object(oa.subprocess, "run", fake_run(["loaded\n", subprocess.TimeoutExpired("journalctl", 1)])), patch.object(oa.time, "monotonic", lambda: next(tick, 44.0)):
        expect(oa.unit_recovered("unit:user:alex:s.service", 1, 45.0) is None, "the journal query timing out on the remainder is cut short")
    with patch.object(oa.subprocess, "run", fake_run([subprocess.TimeoutExpired("systemctl", 5)])):
        expect(oa.unit_recovered("unit:user:alex:s.service", 1, oa.time.monotonic() + 5) is None, "systemctl timing out on the remainder is cut short")
    with patch.object(oa.subprocess, "run", fake_run([subprocess.TimeoutExpired("systemctl", 30)])):
        expect(oa.unit_recovered("unit:user:alex:s.service", 1, far) is False, "a probe that used its whole 30 s is refused, not cut short")
    clock2 = iter([0.0, 50.0])
    with patch.object(oa.subprocess, "run", fake_run(["loaded\n"])), patch.object(oa.time, "monotonic", lambda: next(clock2, 50.0)):
        expect(oa.unit_recovered("unit:user:alex:s.service", 1, 45.0) is None, "no time left for the journal query is cut short")
    calls.clear()
    with patch.object(oa.subprocess, "run", fake_run(["loaded\n", jobs((2_000_000_000, "abc"))])):
        expect(oa.unit_recovered("unit:user:alex:s.service", 1, oa.time.monotonic() + 5), "within budget")
    expect(all(0 < c[1]["timeout"] <= 5 for c in calls), f"probe timeouts capped by the budget: {[c[1]['timeout'] for c in calls]}")
calls.clear()
with patch.object(oa.subprocess, "run", fake_run(["loaded\n", jobs((5, "abc"), field="INVOCATION_ID")])):
    expect(oa.unit_recovered("unit:system:a.service", 1, far), "system unit recovers on a start with an INVOCATION_ID")
expect("UNIT=a.service" in calls[1][0] and "--output-fields=INVOCATION_ID,MESSAGE_ID,MESSAGE" in calls[1][0] and "user" not in calls[0][1], f"system units are matched by UNIT and asked as root: {calls}")
with patch.object(oa.pwd, "getpwnam", side_effect=KeyError("gone")):
    expect(not oa.unit_recovered("unit:user:gone:s.service", 1, far), "unit_recovered itself never takes a missing account as proof")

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
expect([q["phase"] for q in h.state["checks"]["a"]["queue"]] == ["opened"], "alert stays queued without delivery")
h.fail_send = None
h.tick({"a": "x"})
expect(len(h.sent) == 1 and "queue" not in h.state["checks"]["a"] and "card" in h.state["checks"]["a"], "deferred alert goes out later")
h.fail_send = OSError("down")
h.tick({"a": None})
expect([q["phase"] for q in h.state["checks"]["a"]["queue"]] == ["resolved"], "recovery stays queued without delivery")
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
recovered = produce_receipt_status(on, "recovered")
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
delivered = lambda: sum(1 for e in h.state["checks"].values() if "card" in e and not e.get("queue"))
open_alerts = delivered()
expect(0 < open_alerts < 40, f"only the listed ones are delivered ({open_alerts})")
h.tick(many, ["unit:system:"])
expect(len(h.sent) == 2, "the pending rest goes out on the next scan")
expect(delivered() > open_alerts, "pending alerts commit later")

# The ingest client: signed schema 2, and the plain schema 1 form on a 422.
import base64
import re
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

key = Ed25519PrivateKey.generate()
pem = key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption())
ingest = oa.Ingest("https://admin.example.invalid/api/notify/ingest", "t-01-alerts", pem)
posts = []


class Answer:
    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False


def fake_urlopen(statuses):
    def urlopen(request, timeout=0):
        posts.append(request)
        status = statuses.pop(0) if statuses else 200
        if status != 200:
            raise urllib.error.HTTPError(request.full_url, status, "refused", {}, io.BytesIO(b""))
        return Answer()

    return urlopen


card = {
    "kind": "notify.host-check", "dedupeKey": "k", "class": "immediate", "severity": "critical", "title": "t", "lines": ["l"],
    "alert": {"summary": "s", "source": {"system": "dotfiles", "host": "t-01"}, "links": [{"label": "Run", "url": "https://x.invalid/r", "kind": "run"}]},
}
with patch.object(oa.urllib.request, "urlopen", fake_urlopen([])):
    ingest.send("text", [card])
request = posts[0]
sent = json.loads(request.data)
expect(sent["schema"] == 2 and sent["messages"] == [card], "an alert goes out as schema 2")
signed = f"socle.ingest/v1\n{ingest.endpoint}\nt-01-alerts\n{request.headers['X-socle-timestamp']}\n".encode() + request.data
key.public_key().verify(base64.b64decode(request.headers["X-socle-signature"]), signed)
expect(request.headers["X-socle-key"] == "t-01-alerts" and "Authorization" not in request.headers, "signed headers, no bearer")
posts.clear()
with patch.object(oa.urllib.request, "urlopen", fake_urlopen([422])):
    ingest.send("text", [card])
expect([json.loads(r.data)["schema"] for r in posts] == [2, 1], "a 422 is retried once as schema 1")
expect("alert" not in json.loads(posts[1].data)["messages"][0] and json.loads(posts[1].data)["messages"][0]["link"]["url"] == "https://x.invalid/r", "schema 1 keeps the plain form and the first link")
expect(int(posts[1].headers["X-socle-timestamp"]) > int(posts[0].headers["X-socle-timestamp"]), "timestamps strictly increase")
posts.clear()
with patch.object(oa.urllib.request, "urlopen", fake_urlopen([500])):
    try:
        ingest.send("text", [card])
        expect(False, "a 500 must raise")
    except urllib.error.HTTPError as error:
        expect(error.code == 500 and len(posts) == 1, "any other failure raises, without a retry")
try:
    oa.Ingest("http://admin.example.invalid/x", "t-01-alerts", pem)
    expect(False, "an insecure endpoint must be refused")
except ValueError:
    pass

# One card per failing check: the opening, the reminder and the recovery share an episode, as structured messages.
h = Harness()
h.tick({"unit:system:ovnfs.service": "failed"})
h.tick({"unit:system:ovnfs.service": "failed"})
opened = h.messages[-1]
expect(opened["severity"] == "critical" and opened["kind"] == "notify.host-check", f"opened message: {opened}")
expect(opened["alert"]["episode"]["phase"] == "opened" and re.fullmatch(r"[a-z0-9][a-z0-9:._-]{0,79}", opened["alert"]["episode"]["id"]), "an opened episode with a valid id")
expect(opened["alert"]["next"] == {"text": "Read why it failed.", "command": "journalctl -u 'ovnfs.service' -n 50", "where": "on t-01"}, f"next step: {opened['alert']['next']}")
expect(opened["alert"]["source"] == {"system": "dotfiles", "component": "System unit", "host": "t-01"}, f"source: {opened['alert']['source']}")
h.tick({"unit:system:ovnfs.service": "failed"}, minutes=24 * 60)
reminder = h.messages[-1]
expect(reminder["alert"]["episode"]["phase"] == "ongoing" and reminder["alert"]["episode"]["since"] == opened["alert"]["episode"]["since"], "a reminder keeps the episode and its start")
h.tick({"unit:system:ovnfs.service": None}, minutes=10)
closed = h.messages[-1]
expect(closed["severity"] == "info" and closed["alert"]["episode"]["phase"] == "resolved", "a recovery resolves it")
expect(closed["alert"]["episode"]["id"] == opened["alert"]["episode"]["id"] and closed["alert"]["episode"]["since"] == opened["alert"]["episode"]["since"], "the same episode id and start")
expect(len({m["dedupeKey"] for m in h.messages}) == len(h.messages) and all(len(m["dedupeKey"]) <= 120 for m in h.messages), "distinct keys within the ingest's 120")
for m in h.messages:
    expect(len(m["title"]) <= 80 and all(len(line) <= 200 for line in m["lines"]) and len(m["lines"]) <= 3, "the plain form fits the ingest's bounds")
    expect(not re.search(r"[`<>]", json.dumps(m)), "no markup or angle brackets reach the ingest")

# Quiet checks arrive as warnings, so only critical ones ring; a failing key with odd characters still gets a valid episode id.
h = Harness()
h.tick({"fleet-host:ci-02": "not enrolled", "http:PortalHub collector": "HTTP 503: collector silent"})
h.tick({"fleet-host:ci-02": "not enrolled", "http:PortalHub collector": "HTTP 503: collector silent"})
by_id = {m["alert"]["episode"]["id"]: m for m in h.messages}
severity_of = lambda prefix: [m["severity"] for i, m in by_id.items() if i.startswith(prefix)]
expect(severity_of("ops:t-01:fleet-host:ci-02-") == ["warning"] and severity_of("ops:t-01:http:portalhub-collector-") == ["critical"], f"severities {sorted(by_id)}")

# Two checks that normalise or truncate alike are two episodes: the admin folds messages of one id and start into one card.
def episode_id(key):
    return oa.ingest_message("t-01", key, "failed", 1_000_000.0, 1_000_600.0, "opened")["alert"]["episode"]["id"]

ids = [episode_id(k) for k in ("unit:system:foo@bar.service", "unit:system:foo-bar.service", "unit:system:" + "x" * 150 + "a", "unit:system:" + "x" * 150 + "b")]
expect(len(set(ids)) == 4 and all(re.fullmatch(r"[a-z0-9][a-z0-9:._-]{0,79}", i) for i in ids), f"episode ids {ids}")

# An opening the admin never received is not lost with the failure: it is retried unchanged, and the recovery follows once it
# is accepted, on the same episode. A unit that only dropped out of the failed list (reset-failed) is no recovery before
# a start of it is proven, pending opening or not.
h = Harness()
h.fail_send = urllib.error.HTTPError("u", 503, "down", {}, None)
h.ran = False
with contextlib.redirect_stderr(io.StringIO()):
    h.tick({"unit:system:ovnfs.service": "failed"}, ("unit:system:",))
    h.tick({"unit:system:ovnfs.service": "failed"}, ("unit:system:",))
    expect(h.messages == [], "nothing delivered while the admin is down")
    h.tick({}, ("unit:system:",))
    expect(h.messages == [] and h.asked, "no proof of a start: still failing, and the proof was asked for")
h.fail_send = None
h.tick({}, ("unit:system:",))
expect([m["alert"]["episode"]["phase"] for m in h.messages] == ["opened"], f"the opening goes first: {h.messages}")
h.tick({}, ("unit:system:",))
expect(len(h.messages) == 1, "still no recovery without a proven start")
h.ran = True
h.tick({}, ("unit:system:",))
expect([m["alert"]["episode"]["phase"] for m in h.messages] == ["opened", "resolved"], "then the recovery")
expect(h.messages[0]["alert"]["episode"]["id"] == h.messages[1]["alert"]["episode"]["id"] and h.messages[0]["alert"]["episode"]["since"] == h.messages[1]["alert"]["episode"]["since"], "of the same episode")
h.tick({}, ("unit:system:",))
expect(len(h.messages) == 2 and h.state["checks"] == {}, "delivered once, then forgotten")

# A recovery the admin refused is retried as planned (the same card closes, `until` does not move); a failure seen meanwhile
# is a new run of failures that starts counting again, and the refused recovery does not leave B's repeat count behind.
h = Harness()
h.tick({"a": "A"})
h.tick({"a": "A"})
opened = h.messages[-1]
h.tick({"a": "B"})
h.fail_send = urllib.error.HTTPError("u", 503, "down", {}, None)
attempts = []
with contextlib.redirect_stderr(io.StringIO()):
    h.tick({"a": None})
    h.tick({"a": "B"}, minutes=30)
h.fail_send = None
h.tick({"a": "B"})
closed = h.messages[1]
expect(closed["alert"]["episode"]["phase"] == "resolved" and closed["alert"]["episode"]["since"] == opened["alert"]["episode"]["since"], f"closure keeps the opened start: {closed['alert']['episode']}")
expect([m["alert"]["episode"]["phase"] for m in h.messages] == ["opened", "resolved", "opened"], f"B's second sighting opens a new episode, no reminder: {[m['alert']['episode']['phase'] for m in h.messages]}")
expect(h.messages[2]["alert"]["episode"]["since"] > closed["alert"]["episode"]["since"], "a new run of failures starts a new episode")
h = Harness()
h.tick({"a": "A"})
h.tick({"a": "A"})
h.tick({"a": "B"})
h.fail_send = urllib.error.HTTPError("u", 503, "down", {}, None)
with contextlib.redirect_stderr(io.StringIO()):
    h.tick({"a": None})
h.fail_send = None
h.tick({"a": None})
expect(h.messages[-1]["alert"]["episode"]["phase"] == "resolved" and h.messages[-1]["alert"]["episode"]["until"] == instant_of(h.now - 300), "a retried recovery keeps its `until`")

# A lost acknowledgement with a changed detail: the retry is the very payload the admin may already hold; the changed detail
# is judged after it, as its own transition.
h = Harness()
sent = []


def accepted_but_lost(text, messages):
    sent.append(json.dumps(messages, sort_keys=True))
    raise OSError("lost")


h.sender = accepted_but_lost
with contextlib.redirect_stderr(io.StringIO()):
    h.tick({"a": "A"})
    h.tick({"a": "A"})
    h.tick({"a": "B"}, minutes=10)
expect(len(sent) == 2 and sent[0] == sent[1], "the retry is the same payload")
h.sender = Harness.sender.__get__(h)
h.tick({"a": "B"})
opened_a, changed = h.messages
expect(opened_a["alert"]["episode"]["phase"] == "opened" and opened_a["alert"]["summary"].endswith("A"), f"what was sent is what is delivered: {opened_a}")
expect(changed["alert"]["episode"]["phase"] == "ongoing" and any("A" in f["value"] for f in changed["alert"]["facts"] if f["name"] == "Previously"), f"then the changed detail: {changed}")

# Transitions overlap while the admin is out: each is queued whole with the time observed and the identity of its own episode,
# and they go out in order, one a run. A pass while the opening waits, a new run of failures before it is acknowledged:
h = Harness({**CFG, "maxMessagesPerHour": 50})
phases = lambda: [(m["alert"]["episode"]["phase"], m["alert"]["episode"]["since"]) for m in h.messages]
h.fail_send = urllib.error.HTTPError("u", 503, "down", {}, None)
times = []
with contextlib.redirect_stderr(io.StringIO()):
    for result in ("A", "A", None, "A"):
        h.tick({"a": result})
        times.append(h.now)
h.fail_send = None
for result in ("A", "A", "A"):
    h.tick({"a": result})
first, second, third = h.messages
expect([m["alert"]["episode"]["phase"] for m in h.messages] == ["opened", "resolved", "opened"], f"in order: {phases()}")
expect(first["alert"]["episode"]["since"] == second["alert"]["episode"]["since"] == instant_of(times[1] - 300), "the closure keeps the card's start")
expect(second["alert"]["episode"]["until"] == instant_of(times[2]), "and the time the pass was seen")
expect(third["alert"]["episode"]["since"] == instant_of(times[3]), "the new run of failures is a new episode")

# Fail, fail, pass while a closure is still undelivered: nothing is suppressed.
h = Harness({**CFG, "maxMessagesPerHour": 50})
h.fail_send = urllib.error.HTTPError("u", 503, "down", {}, None)
with contextlib.redirect_stderr(io.StringIO()):
    for result in ("A", "A", None, "A", "A", None):
        h.tick({"a": result})
h.fail_send = None
for _ in range(5):
    h.tick({"a": None})
expect([m["alert"]["episode"]["phase"] for m in h.messages] == ["opened", "resolved", "opened", "resolved"], f"both runs are reported: {phases()}")
expect(h.messages[0]["alert"]["episode"]["since"] != h.messages[2]["alert"]["episode"]["since"] and h.state["checks"] == {}, "as two episodes, then forgotten")

# Messages go out whether or not this scan saw the check: a probe that is unavailable, or a manager that is stopped, does not
# strand them once the admin is back.
h = Harness()
h.fail_send = urllib.error.HTTPError("u", 503, "down", {}, None)
with contextlib.redirect_stderr(io.StringIO()):
    h.tick({"a": "A"})
    h.tick({"a": "A"})
h.fail_send = None
h.tick({})
expect([m["alert"]["episode"]["phase"] for m in h.messages] == ["opened"], f"delivered without an observation: {h.messages}")

# A long refusal by the admin (nothing of it is at the admin) does not pile up a reminder per change: the newest one waiting behind the head replaces the older,
# keeping what the card showed before them.
h = Harness({**CFG, "maxMessagesPerHour": 50})
h.fail_send = urllib.error.HTTPError("u", 401, "unregistered", {}, None)
with contextlib.redirect_stderr(io.StringIO()):
    for detail in "AABBCCDD":
        h.tick({"a": detail})
expect([q["phase"] for q in h.state["checks"]["a"]["queue"]] == ["opened", "ongoing"], "one reminder waits behind the opening")
h.fail_send = None
h.tick({"a": "D"})
h.tick({"a": "D"})
last = h.messages[-1]
expect([m["alert"]["episode"]["phase"] for m in h.messages] == ["opened", "ongoing"] and last["alert"]["summary"].endswith("D"), f"{h.messages}")
expect(any("A" in f["value"] for f in last["alert"]["facts"] if f["name"] == "Previously"), f"it keeps what the admin last showed: {last['alert']['facts']}")

# A change still says what the admin showed before it: an A reminder that went out with a lost answer stays, then B twice.
h = Harness({**CFG, "maxMessagesPerHour": 50})
h.fail_send = urllib.error.HTTPError("u", 503, "down", {}, None)
with contextlib.redirect_stderr(io.StringIO()):
    h.tick({"a": "A"})
    h.tick({"a": "A"})
    h.tick({"a": "A"}, minutes=24 * 60)
    h.tick({"a": "B"})
    h.tick({"a": "B"})
h.fail_send = None
h.tick({"a": "B"})
last = h.messages[-1]
expect([m["alert"]["episode"]["phase"] for m in h.messages] == ["opened", "ongoing", "ongoing"] and last["alert"]["summary"].endswith("B"), f"{[m['alert']['summary'] for m in h.messages]}")
expect(any(f["name"] == "Previously" and "A" in f["value"] for f in last["alert"]["facts"]), f"previous detail kept: {last['alert']['facts']}")

# State written before transitions were queued still owes what it owed: a failure that counted as an alert and never went
# out is an opening (a pass on the first scan after the upgrade does not delete it), and an alert whose pass was seen and
# never went out is a closure (a renewed failure does not suppress it).
h = Harness({**CFG, "maxMessagesPerHour": 50})
h.state = {"checks": {"a": {"fails": 2, "alerting": False, "notified": 0, "since": h.now - 600, "detail": "x"}}}
h.tick({"a": None})
expect([(m["alert"]["episode"]["phase"], m["alert"]["episode"]["since"]) for m in h.messages] == [("opened", instant_of(h.now - 300 - 600)), ("resolved", instant_of(h.now - 300 - 600))], f"{[m['alert']['episode'] for m in h.messages]}")
h = Harness({**CFG, "maxMessagesPerHour": 50})
h.state = {"checks": {"a": {"fails": 0, "alerting": True, "notified": h.now - 3600, "since": h.now - 7200, "detail": "x", "shown": "x"}}}
h.tick({"a": "x"})
expect([(m["alert"]["episode"]["phase"], m["alert"]["episode"]["since"]) for m in h.messages] == [("resolved", instant_of(h.now - 300 - 7200))], f"{[m['alert']['episode'] for m in h.messages]}")
h.tick({"a": "x"})
expect(h.messages[-1]["alert"]["episode"]["phase"] == "opened" and h.messages[-1]["alert"]["episode"]["since"] != h.messages[0]["alert"]["episode"]["since"], "and the renewed failure is its own episode")

# Checks take turns in a batch: one with a long queue does not hold the others back, and each stays in order.
h = Harness({**CFG, "maxMessagesPerHour": 50})
batches = []
real = Harness.sender.__get__(h)
h.sender = lambda text, messages=(): (batches.append(list(messages)), real(text, messages))[1]
names = [f"k{i}" for i in range(8)]
h.fail_send = urllib.error.HTTPError("u", 503, "down", {}, None)
with contextlib.redirect_stderr(io.StringIO()):
    for result in ("A", "A", None, "A", "A"):
        h.tick({n: result for n in names})
attempted = len(batches)
h.fail_send = None
h.tick({n: "A" for n in names})
first = batches[attempted]
h.tick({n: "A" for n in names})
expect(len(first) == 20 and {m["alert"]["episode"]["id"] for m in first} == {oa.ingest_message("t-01", n, "A", 0, 0, "opened")["alert"]["episode"]["id"] for n in names}, "every check is in the first batch")
for n in names:
    ident = oa.ingest_message("t-01", n, "A", 0, 0, "opened")["alert"]["episode"]["id"]
    order = [m["alert"]["episode"]["phase"] for m in h.messages if m["alert"]["episode"]["id"] == ident]
    expect(order == ["opened", "resolved", "opened"], f"{n}: {order}")

# A check that flaps while the admin is out keeps a bounded queue: the head stays, whole episodes behind it are shed, and what
# is left is still a consistent sequence. A healthy admin never lets it grow.
h = Harness({**CFG, "maxMessagesPerHour": 50})
h.fail_send = urllib.error.HTTPError("u", 503, "down", {}, None)
with contextlib.redirect_stderr(io.StringIO()):
    h.tick({"a": "A"})
    h.tick({"a": "A"})
    head = h.state["checks"]["a"]["queue"][0]["message"]
    for _ in range(40):
        for result in ("A", "A", None):
            h.tick({"a": result})
queue = h.state["checks"]["a"]["queue"]
expect(len(queue) <= oa.MAX_QUEUE and queue[0]["message"] is head, f"bounded, head kept ({len(queue)})")
expect([q["phase"] for q in queue][-1] == "resolved" and all(a["phase"] != b["phase"] for a, b in zip(queue, queue[1:])), f"still alternating: {[q['phase'] for q in queue]}")
h.fail_send = None
for _ in range(6):
    h.tick({"a": None})
expect(h.state["checks"] == {} and h.messages[0]["alert"]["episode"]["phase"] == "opened", "drains and is forgotten")
h = Harness({**CFG, "maxMessagesPerHour": 1000})
for _ in range(30):
    for result in ("A", "A", None):
        h.tick({"a": result}, minutes=5)
        expect(len(h.state["checks"].get("a", {}).get("queue", [])) == 0, "a healthy admin keeps nothing waiting")
expect(len(h.messages) == 60, f"{len(h.messages)}")

# Every opening the admin accepted, or may have, gets its closure: what went into a request that got no answer is never shed,
# whatever flaps behind it. A closure for an earlier card heads the queue, the next episode's opening is the last one marked and
# its own closure falls just outside the marked front: it still goes out.
h = Harness({**CFG, "maxMessagesPerHour": 1000})
h.tick({"a": "A"})
h.tick({"a": "A"})
h.fail_send = OSError("no answer")
with contextlib.redirect_stderr(io.StringIO()):
    for result in (None, "A", "A", None, "A", "A", None):
        h.tick({"a": result})
    for _ in range(30):
        for result in ("A", "A", None):
            h.tick({"a": result})
    queue = h.state["checks"]["a"]["queue"]
    expect(len(queue) <= oa.MAX_QUEUE, f"bounded ({len(queue)})")
    marked = [q for q in queue if q.get("attempted")]
    expect(len(marked) <= oa.ATTEMPT_PREFIX and queue[: len(marked)] == marked, "what was in a request is the front of the queue")
    owed = {q["since"] for q in marked if q["phase"] == "opened"}
    expect(all(any(q["since"] == since and q["phase"] == "resolved" for q in queue) for since in owed), "each marked opening still has its closure queued")
h.fail_send = None
for _ in range(8):
    h.tick({"a": None})
by_episode = {}
for m in h.messages:
    by_episode.setdefault(m["alert"]["episode"]["since"], []).append(m["alert"]["episode"]["phase"])
expect(all(phases == ["opened", "resolved"] for since, phases in by_episode.items() if len(phases) > 1) and all(len(p) == 2 for p in by_episode.values()), f"every opening that went out was closed once: {by_episode}")

# A request the admin refused for certain (a 4xx) admitted nothing: it marks nothing, so a check that flaps under an
# unregistered key does not pile up unsheddable messages.
h = Harness({**CFG, "maxMessagesPerHour": 1000})
h.fail_send = urllib.error.HTTPError("u", 401, "unregistered", {}, None)
with contextlib.redirect_stderr(io.StringIO()):
    for _ in range(40):
        for result in ("A", "A", None):
            h.tick({"a": result})
queue = h.state["checks"]["a"]["queue"]
expect(len(queue) <= oa.MAX_QUEUE and not any(q.get("attempted") for q in queue), f"bounded with nothing marked ({len(queue)})")

# A refusal clears only the marks its own request added: an earlier request that got no answer may be at the admin, and its
# opening keeps its closure while a check flaps under refusals.
h = Harness({**CFG, "maxMessagesPerHour": 1000})
h.fail_send = OSError("no answer")
with contextlib.redirect_stderr(io.StringIO()):
    h.tick({"a": "A"})
    h.tick({"a": "A"})
    first = h.state["checks"]["a"]["queue"][0]
    h.fail_send = urllib.error.HTTPError("u", 401, "unregistered", {}, None)
    for _ in range(40):
        for result in (None, "A", "A"):
            h.tick({"a": result})
queue = h.state["checks"]["a"]["queue"]
expect(queue[0] is first and first.get("attempted") and len(queue) <= oa.MAX_QUEUE, f"the earlier mark stays ({len(queue)})")
expect(any(q["since"] == first["since"] and q["phase"] == "resolved" for q in queue), "and so does the closure it owes")

# A reminder that was in a request is not replaced: opening A and change B went out with a lost answer, then change C is followed
# after B, not after A.
h = Harness({**CFG, "maxMessagesPerHour": 1000})
h.fail_send = OSError("no answer")
with contextlib.redirect_stderr(io.StringIO()):
    for detail in "AABBCC":
        h.tick({"a": detail})
h.fail_send = None
h.tick({"a": "C"})
expect([m["alert"]["episode"]["phase"] for m in h.messages] == ["opened", "ongoing", "ongoing"], f"{[m['alert']['summary'] for m in h.messages]}")
expect(any(f["name"] == "Previously" and f["value"].endswith("B") for f in h.messages[2]["alert"]["facts"]), f"{h.messages[2]['alert']['facts']}")

# State from before the queue: a change of detail that qualified and was never delivered is owed before a pass can discard it.
h = Harness({**CFG, "maxMessagesPerHour": 50})
h.state = {"checks": {"a": {"fails": 9, "alerting": True, "notified": h.now - 3600, "since": h.now - 7200, "detail": "B", "shown": "A", "repeats": 2}}}
h.tick({"a": None})
expect([m["alert"]["episode"]["phase"] for m in h.messages] == ["ongoing", "resolved"], f"{[m['alert']['episode'] for m in h.messages]}")
expect(h.messages[0]["alert"]["summary"].endswith("B") and any(f["name"] == "Previously" and f["value"].endswith("A") for f in h.messages[0]["alert"]["facts"]), "the owed change, after what the admin last showed")

# One-shot notices (a PC wake wait has no closure) are bounded too, oldest first.
h = Harness({**CFG, "maxMessagesPerHour": 1000})
h.fail_send = OSError("no answer")
with contextlib.redirect_stderr(io.StringIO()):
    for _ in range(60):
        h.tick({oa.WSL_PENDING_KEY: "x"})
        h.tick({oa.WSL_PENDING_KEY: None})
queue = h.state["checks"][oa.WSL_PENDING_KEY]["queue"]
expect(len(queue) <= oa.MAX_QUEUE and all(q["phase"] == "opened" for q in queue), f"one-shot notices bounded ({len(queue)})")

# The batch starts after the check served last: checks that sort first and keep refilling cannot hold a later one out of every
# batch.
h = Harness({**CFG, "failuresBeforeAlert": 1, "maxMessagesPerHour": 10_000})
early = [f"k{i:02d}" for i in range(23)]
for step in range(30):
    h.tick({**{n: ("A" if step % 2 == 0 else None) for n in early}, **({"zlate": "A"} if step == 0 else {})})
expect(any(m["alert"]["episode"]["id"].startswith("ops:t-01:zlate-") for m in h.messages), "the last check is served though twenty-three before it keep refilling")

# State from before the queue: a cancellation that never went out must not become a green recovery.
h = Harness({**CFG, "maxMessagesPerHour": 50})
h.state = {"checks": {oa.WSL_RECEIPT_KEY: {"fails": 0, "alerting": True, "notified": h.now - 3600, "since": h.now - 7200, "detail": "blocked"}}}
h.tick({oa.WSL_RECEIPT_KEY: None})
expect([m["title"] for m in h.messages] == ["WSL CI receipt-blocked start or restore cancelled"] and h.messages[0]["severity"] == "info" and "alert" in h.messages[0], f"{h.messages}")
expect("recovered" not in json.dumps(h.messages) and "no longer reports" not in json.dumps(h.messages), "no claim of a clear receipt")

# A cancelled WSL receipt is queued like any other transition: refused, then another block, it is neither lost nor does it
# hide the new opening.
h = Harness({**CFG, "maxMessagesPerHour": 50})
receipt = oa.WSL_RECEIPT_KEY
h.tick({receipt: "x"})
h.tick({receipt: "x"})
h.fail_send = urllib.error.HTTPError("u", 503, "down", {}, None)
with contextlib.redirect_stderr(io.StringIO()):
    h.tick({receipt: oa.WSL_RECEIPT_CANCELLED})
    h.tick({receipt: "x"})
    h.tick({receipt: "x"})
h.fail_send = None
h.tick({receipt: "x"})
h.tick({receipt: "x"})
titles = [m["title"] for m in h.messages]
expect(len(titles) == 3 and "cancelled" in titles[1] and "blocked" in titles[2], f"cancellation, then the new opening: {titles}")

# A retry after a lost acknowledgement carries the transition's own dedupe key, not one made from the time of the retry.
h = Harness()
attempts = []


def lost(text, messages):
    attempts.extend(messages)
    raise OSError("lost")


h.sender = lost
with contextlib.redirect_stderr(io.StringIO()):
    for _ in range(3):
        h.tick({"a": "x"})
expect(len(attempts) == 2 and attempts[0]["dedupeKey"] == attempts[1]["dedupeKey"], f"retried opening keys {[a['dedupeKey'] for a in attempts]}")

# The timestamp floor outlives a run: a restart, or a clock set back, must not repeat one, and it is stored before the request.
import time

events = []
floor = int(time.time()) + 10_000
resumed = oa.Ingest("https://admin.example.invalid/api/notify/ingest", "t-01-alerts", pem, floor, lambda stamp: events.append(("persist", stamp)))
posts.clear()


def watching(request, timeout=0):
    events.append(("post", int(request.headers["X-socle-timestamp"])))
    return Answer()


with patch.object(oa.urllib.request, "urlopen", watching):
    resumed.send("text", [card])
expect(events == [("persist", floor + 1), ("post", floor + 1)], f"floor kept and stored first: {events}")

# On a 422 the plain form keeps the host (there is no source header) and the next step, WSL wake instructions included.
wsl = oa.ingest_message("t-01", oa.WSL_RECEIPT_KEY, "x", 1_000_000.0, 1_000_600.0, "opened", text=oa.block("t-01", oa.WSL_RECEIPT_KEY, "x", 600))
expect(wsl["alert"]["next"]["command"] == "ci-burst status" and "WSL console" in wsl["alert"]["next"]["where"] and "t-01" in wsl["alert"]["next"]["where"], f"WSL next step {wsl['alert']['next']}")
fallback = oa.schema1(wsl)
expect(fallback["title"].startswith("t-01 \u00b7 ") and len(fallback["title"]) <= 80 and len(fallback["lines"]) <= 3 and "alert" not in fallback, f"schema 1 form {fallback}")
expect("ci-burst attest" in fallback["lines"][-1] and "ci-burst status" in fallback["lines"][-1], f"schema 1 keeps the instructions: {fallback['lines']}")

# A refused signature is logged clearly, not retried, and stays pending.
h = Harness()
h.fail_send = urllib.error.HTTPError("u", 401, "unauthorized", {}, None)
err = io.StringIO()
with contextlib.redirect_stderr(err):
    h.tick({"a": "x"})
    h.tick({"a": "x"})
expect("send failed: HTTPError 401" in err.getvalue() and "key is not registered" in err.getvalue(), "401 is visible")
h.fail_send = http.client.IncompleteRead(b"")
with contextlib.redirect_stderr(io.StringIO()):
    expect(h.tick({"a": "x"}) == 1, "HTTPException counts as a send failure")

# Real collectors against loopback services. BODIES maps a path to the
# status and body it answers; unknown paths answer a bare 503.
BODIES = {"/ok": (200, b'{"ok":true}')}


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        status, body = BODIES.get(self.path, (503, b""))
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
threading.Thread(target=server.serve_forever, daemon=True).start()
base = f"http://127.0.0.1:{server.server_port}"
got, _ = oa.check_http({"urls": [{"name": "ok", "url": base + "/ok"}, {"name": "bad", "url": base + "/healthz"}]})
expect(got == {"http:ok": None, "http:bad": "HTTP 503"}, f"http collector {got}")


def failing(reason, padding=0):
    body = json.dumps({"ok": False, "reason": reason, "since": 1, "pad": "p" * padding, "note": "body-marker"})
    return (503, body.encode())


def scan_reason(path, body, declared=True):
    BODIES[path] = body
    site = {"name": "PortalHub collector", "url": base + path}
    if declared:
        site["reason"] = "json"
    return oa.check_http({"urls": [site]})[0]["http:PortalHub collector"]


# A declared reason replaces the status; anything else falls back to it.
expect(scan_reason("/r", failing("collector silent")) == "HTTP 503: collector silent", "reason read")
expect(scan_reason("/r", failing("database at 4.1 of 5 GB")) == "HTTP 503: database at 4.1 of 5 GB", "storage reason read")
expect(scan_reason("/r", failing("collector silent"), declared=False) == "HTTP 503", "undeclared check ignores the body")
for bad in ("**silent**", "<b>down</b>", "x" * 61, "", "silent\n", "down: now", "@everyone", 7, None, ["down"]):
    expect(scan_reason("/r", failing(bad)) == "HTTP 503", f"invalid reason ignored: {bad!r}")
at_limit = failing("off the island")
at_limit = failing("off the island", oa.REASON_BODY_LIMIT - len(at_limit[1]))
expect(len(at_limit[1]) == oa.REASON_BODY_LIMIT and scan_reason("/r", at_limit) == "HTTP 503: off the island", "4 KiB body read")
oversized = b'{"ok": false, "reason": "off the island"}' + b" " * oa.REASON_BODY_LIMIT
expect(scan_reason("/r", (503, oversized)) == "HTTP 503", "oversized body ignored, even when its prefix parses")
deep = b"[" * 2048 + b"]" * 2048
for raw in (b"collector silent", b"<html>collector silent</html>", b'{"reason": "collector silent"', b"\xff\xfe{", deep, b'"collector silent"'):
    expect(scan_reason("/r", (503, raw)) == "HTTP 503", f"non-JSON or non-object body ignored: {raw[:20]!r}")

# Lifecycle: the alert names the reason; a new reason while failing is sent
# once it holds for failuresBeforeAlert runs, a blip of another reason is not;
# the daily reminder and recovery are unchanged.
h = Harness()


def reason_tick(body, minutes=5):
    return h.tick({"http:PortalHub collector": scan_reason("/healthz/collector", body)}, minutes=minutes)


reason_tick(failing("collector silent"))
reason_tick(failing("collector silent"))
expect(h.sent == ["\U0001f534 **t-01** \u00b7 PortalHub collector: collector silent\nFailing for 5 min"], f"reason alert: {h.sent}")
reason_tick(failing("off the island"))
expect(len(h.sent) == 1, "one run of a new reason sends nothing")
expect(h.state["checks"]["http:PortalHub collector"]["detail"] == "HTTP 503: off the island", "the new reason is stored")
reason_tick(failing("collector silent"))
reason_tick(failing("off the island"))
expect(len(h.sent) == 1, "a reason flapping run by run sends nothing")
reason_tick(failing("off the island"))
expect(
    h.sent[1:] == ["\U0001f534 **t-01** \u00b7 PortalHub collector: off the island\nFailing for 25 min\nPreviously: PortalHub collector: collector silent"],
    f"a held new reason is sent: {h.sent}",
)
reason_tick(failing("off the island"))
reason_tick(failing("off the island"), minutes=23 * 60)
expect(len(h.sent) == 2, "a sent reason is not repeated, and resets the reminder clock")
reason_tick(failing("off the island"), minutes=55)
expect(h.sent[2:] == ["\U0001f534 **t-01** \u00b7 PortalHub collector: off the island\nFailing for 24 h 25 min"], f"reminder carries the reason: {h.sent}")
reason_tick((503, b"not json"))
reason_tick((503, b"not json"))
expect(
    h.sent[3:] == ["\U0001f534 **t-01** \u00b7 PortalHub collector unreachable (HTTP 503)\nFailing for 24 h 35 min\nPreviously: PortalHub collector: off the island"],
    f"a lost reason is a change too: {h.sent}",
)
reason_tick((200, b'{"ok":true}'))
expect(h.sent[4:] == ["\U0001f7e2 **t-01** \u00b7 PortalHub collector recovered\nWas failing for 24 h 40 min"], f"reason recovery: {h.sent}")
expect(h.state["checks"] == {}, "recovery drops the change tracking")

# A change counts against maxMessagesPerHour and is deferred, not lost.
h = Harness()
h.state["sent"] = [h.now + 60, h.now + 120]
reason_tick(failing("collector silent"), minutes=1)
reason_tick(failing("collector silent"), minutes=1)
expect(len(h.sent) == 1, "alert uses the last slot")
with contextlib.redirect_stderr(io.StringIO()):
    reason_tick(failing("off the island"), minutes=1)
    reason_tick(failing("off the island"), minutes=1)
expect(len(h.sent) == 1 and [q["phase"] for q in h.state["checks"]["http:PortalHub collector"]["queue"]] == ["ongoing"], "change deferred by the rate limit")
reason_tick(failing("off the island"), minutes=60)
expect(len(h.sent) == 2 and "off the island" in h.sent[1] and "Previously: PortalHub collector: collector silent" in h.sent[1], f"deferred change sent: {h.sent}")

# An open alert from state written before `shown` existed is not re-sent for its stored detail.
h = Harness()
h.state = {"checks": {"http:PortalHub collector": {"fails": 259, "alerting": True, "notified": h.now - 3600, "since": h.now - 7200, "detail": "HTTP 503: off the island"}}}
for _ in range(3):
    reason_tick(failing("off the island"))
expect(h.sent == [], f"legacy open alert stays quiet: {h.sent}")
reason_tick(failing("prtl silent"))
reason_tick(failing("prtl silent"))
expect(
    h.sent == ["\U0001f534 **t-01** \u00b7 PortalHub collector: prtl silent\nFailing for 2 h 25 min\nPreviously: PortalHub collector: off the island"],
    f"legacy open alert re-alerts on a change: {h.sent}",
)
h = Harness()
reason_tick((503, b"<html>down</html>"))
reason_tick((503, b"<html>down</html>"))
expect(h.sent == ["\U0001f534 **t-01** \u00b7 PortalHub collector unreachable (HTTP 503)\nFailing for 5 min"], f"fallback wording: {h.sent}")
expect(all("body-marker" not in m and "html" not in m for m in h.sent), "no other body content in messages")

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

# A PC CI wait: the autoscaler's record becomes one message per outage, which says what to do; nothing while it lasts,
# nothing when it ends. More than two outages a day over seven days: no message each, one Monday line.
pending_cfg = {**CFG, "wslPending": {"user": "fixture", "file": "/fixture/pending.json",
                                     "unit": "myparcelle-wsl-autoscale.service", "line": "PC wait outage"}}


def pending_scan(h, record, outages=0, minutes=5):
    with tempfile.TemporaryDirectory() as directory:
        path = f"{directory}/pending.json"
        if record is not None:
            with open(path, "w") as handle:
                json.dump(record, handle)
        cfg = {**pending_cfg, "wslPending": {**pending_cfg["wslPending"], "file": path}}
        journal = SimpleNamespace(returncode=0 if outages else 1, stdout="PC wait outage: …\n" * outages)
        with (
            patch.object(oa.pwd, "getpwnam", return_value=SimpleNamespace(pw_uid=1000)),
            patch.object(oa.subprocess, "run", return_value=journal),
        ):
            got = oa.check_wsl_pending(cfg)
    return h.tick(*got, minutes=minutes)


def fresh(cause):
    return {"cause": cause, "status": "wsl unreachable", "updated": oa.time.time()}


h = Harness(pending_cfg)
pending_scan(h, None)
expect(h.sent == [], "no record, no message")
pending_scan(h, fresh("unreachable"), outages=1)
expect(len(h.sent) == 1 and "PC CI work has waited 5 min" in h.sent[0] and "Wake the PC" in h.sent[0],
       f"first scan of an outage alerts with what to do: {h.sent}")
for _ in range(3):
    pending_scan(h, fresh("start"), outages=1)
pending_scan(h, fresh("unreachable"), outages=1, minutes=24 * 60)
expect(len(h.sent) == 1, f"nothing while it lasts, not even a changed cause or a day: {h.sent}")
pending_scan(h, None, outages=1)
expect(len(h.sent) == 1 and h.state["checks"] == {}, "its end is silent")
pending_scan(h, fresh("start"), outages=2)
expect(len(h.sent) == 2 and "`ci-burst status`" in h.sent[1], "the next outage is a new message")
# A record the autoscaler stopped rewriting says nothing either way.
h = Harness(pending_cfg)
pending_scan(h, {**fresh("unreachable"), "updated": 0})
expect(h.sent == [] and h.state["checks"] == {}, "stale record is unknown")
# Frequent outages: none sent one by one; one line on Monday, once per week.
h = Harness(pending_cfg)
h.now = 1797206400.0 - 600  # Monday 14 December 2026 00:00 UTC, less two scans.
pending_scan(h, fresh("unreachable"), outages=15)
expect(h.sent == [], f"Sunday: no message for a frequent outage: {h.sent}")
pending_scan(h, fresh("unreachable"), outages=15)
expect(len(h.sent) == 1 and "15 outages in the last 7 days" in h.sent[0], f"Monday line: {h.sent}")
pending_scan(h, fresh("unreachable"), outages=15)
expect(len(h.sent) == 1, "one Monday line a week")
# Fleet enrollment: each declared host must be in the read-only account's host list.
fleet_cfg = {**CFG, "fleetEnrollment": {"user": "fixture", "command": ["fleetctl", "get", "hosts", "--json"],
                                        "hosts": [{"name": "dev-01", "hostname": "dev-01.example"},
                                                  {"name": "ci-02", "hostname": "ci-02.example"}]}}


def listing(*names, warning=True, code=0, error=None):
    lines = (["Warning: Version mismatch."] if warning else []) + [
        json.dumps({"kind": "host", "spec": {"hostname": name, "status": "online"}}) for name in names]
    return SimpleNamespace(returncode=code, stdout="\n".join(lines) + "\n", stderr=""), error


def fleet_scan(h, answer, minutes=5):
    result, error = answer
    with (
        patch.object(oa.pwd, "getpwnam", return_value=SimpleNamespace(pw_uid=1000, pw_gid=1000, pw_dir="/fixture")),
        patch.object(oa.subprocess, "run", return_value=result, side_effect=error),
    ):
        results, owned = oa.check_fleet_enrollment(fleet_cfg)
    return h.tick(results, owned, minutes=minutes)


h = Harness(fleet_cfg)
fleet_scan(h, listing("dev-01.example", "ci-02.example"))
expect(h.sent == [] and h.state["checks"] == {}, "every declared host enrolled is quiet")
fleet_scan(h, listing("dev-01.example"))
expect(h.sent == [], "one missing scan does not alert")
fleet_scan(h, listing("dev-01.example"))
expect(len(h.sent) == 1 and "ci-02 is not enrolled in Fleet" in h.sent[0]
       and "atyrode fleet register-secrets" in h.sent[0], f"second missing scan alerts with the remedy: {h.sent}")
# A failed listing is its own alert and never closes the host's.
for _ in range(2):
    fleet_scan(h, listing(code=1))
expect(len(h.sent) == 2 and "Cannot list Fleet hosts: exit 1" in h.sent[1], f"listing failure: {h.sent}")
expect(("card" in h.state["checks"]["fleet-host:ci-02"]), "an unknown listing is not a recovery")
fleet_scan(h, listing(error=subprocess.TimeoutExpired("fleetctl", 60)))
fleet_scan(h, listing("dev-01.example", "ci-02.example"))
expect(len(h.sent) == 3 and "ci-02 in Fleet recovered" in h.sent[2]
       and "Fleet host listing recovered" in h.sent[2], f"enrollment and listing recover together: {h.sent}")
# The PC controller left disarmed with the PC on: only the controller's own delivered, fresh heartbeat can open or close
# the alert, the alert is one warning per incident, and everything unknown leaves things as they were.
MISSING = object()
controller_cfg = {**CFG, "wslController": {"directory": "/fixture"}}


def controller_record(now, armed=False, held=None, age=0, **over):
    observed = int(now) - age
    record = {"stamp": int(now), "failed": None, "observed": observed, "armed": armed,
              "disarmedSince": None if armed or held is None else observed - held}
    record.update(over)
    return {key: value for key, value in record.items() if value is not MISSING}


def controller_scan(h, fields=None, *, raw=None, marker=None, kind=None, minutes=5):
    """One scan over a heartbeat record built from `fields` (None: no file), or the bytes `raw`, or a `kind` of file."""
    now = h.now + minutes * 60
    with tempfile.TemporaryDirectory() as directory:
        path = f"{directory}/heartbeat.json"
        if kind == "directory":
            os.mkdir(path)
        elif kind == "fifo":
            os.mkfifo(path)  # Opening it for reading would block a scan until someone writes.
        elif kind == "symlink":
            with open(f"{directory}/real.json", "w") as handle:
                json.dump(controller_record(now, **fields), handle)
            os.symlink(f"{directory}/real.json", path)
        elif raw is not None:
            with open(path, "wb") as handle:
                handle.write(raw)
        elif fields is not None:
            with open(path, "w") as handle:
                json.dump(controller_record(now, **fields), handle)
        if marker == "file":
            with open(f"{directory}/planned-disarm", "w") as handle:
                handle.write("armed")  # What it says changes nothing: only that it exists.
        elif marker == "dangling":
            os.symlink(f"{directory}/nowhere", f"{directory}/planned-disarm")
        results, owned = oa.check_wsl_controller({**controller_cfg, "wslController": {"directory": directory}}, now)
        return h.tick(results, owned, minutes=minutes)


ELIGIBLE = {"held": 3600}
h = Harness(controller_cfg)
controller_scan(h)
controller_scan(h, {"armed": True})
controller_scan(h, {"held": 3599})
controller_scan(h, {"held": None})
expect(h.sent == [] and h.state.get("checks", {}) == {}, f"no heartbeat, an armed pool, a short hour or no episode: nothing: {h.sent}")
controller_scan(h, ELIGIBLE)
expect(len(h.sent) == 1 and len(h.messages) == 1, f"the hour is the alert: {h.sent}")
opened = h.messages[0]
expect(opened["severity"] == "warning" and opened["class"] == "immediate" and opened["title"] == "WSL CI controller disarmed with the PC on"
       and opened["alert"]["episode"]["phase"] == "opened" and "never arms it" in opened["alert"]["next"]["text"]
       and "button requests and autoscaling are off" in " ".join(opened["lines"]), f"the warning says what is lost and what to do: {opened}")
for minutes in (5, 5, 24 * 60, 5 * 24 * 60):
    controller_scan(h, ELIGIBLE, minutes=minutes)
expect(len(h.sent) == 1, f"one warning per incident, no repeat nor daily reminder: {h.sent}")

# What is not a fresh, delivered observation changes nothing: no recovery, no second warning.
unknowns = {
    "no file": dict(fields=None),
    "empty": dict(raw=b""),
    "not json": dict(raw=b"{"),
    "not an object": dict(raw=b"[]"),
    "oversized": dict(raw=b'{"x": "' + b"a" * 5000 + b'"}'),
    "deeply nested": dict(raw=b"[" * 4000),
    "deeply nested, closed": dict(raw=b"[" * 2000 + b"]" * 2000),
    "deeply nested objects, closed": dict(raw=b'{"a":' * 600 + b"1" + b"}" * 600),
    "reserved extra key": dict(fields={"armed": True, "prior": None}),
    "failed delivery": dict(fields={"armed": True, "failed": "OSError 404"}),
    "failed disarmed delivery": dict(fields=dict(ELIGIBLE, failed="OSError")),
    "stale armed": dict(fields={"armed": True, "age": 301}),
    "stale disarmed": dict(fields=dict(ELIGIBLE, age=301)),
    "from the future": dict(fields={"armed": True, "age": -1}),
    "disarmed from the future": dict(fields=dict(ELIGIBLE, age=-1)),
    "stamp missing": dict(fields={"armed": True, "stamp": MISSING}),
    "observed missing": dict(fields={"armed": True, "observed": MISSING}),
    "observed a float": dict(fields={"armed": True, "observed": 1_000_000.5}),
    "observed a bool": dict(fields={"armed": True, "observed": True}),
    "armed a string": dict(fields={"armed": "true"}),
    "armed a number": dict(fields={"armed": 1}),
    "armed missing": dict(fields={"armed": MISSING}),
    "armed with an episode": dict(fields={"armed": True, "disarmedSince": 999_000}),
    "since a string": dict(fields=dict(ELIGIBLE, disarmedSince="999000")),
    "since after its observation": dict(fields=dict(ELIGIBLE, disarmedSince=2_000_000)),
    "suppressed, not armed": dict(fields={"held": None}),
    "restarted episode": dict(fields={"held": 60}),
    "planned disarm": dict(fields=ELIGIBLE, marker="file"),
    "dangling planned disarm": dict(fields=ELIGIBLE, marker="dangling"),
    "directory": dict(kind="directory"),
    "fifo": dict(kind="fifo"),
    "symlink to a delivered record": dict(kind="symlink", fields={"armed": True}),
    "nested array": dict(raw=b'{"stamp": 1, "x": [[]]}'),
    "nested object": dict(raw=b'{"a":' * 700),
    "nested value in a delivered record": dict(fields={"armed": True, "x": [1]}),
    "stamp negative": dict(fields={"armed": True, "stamp": -1}),
    "stamp a float": dict(fields={"armed": True, "stamp": 1.5}),
    "stamp a bool": dict(fields={"armed": True, "stamp": True}),
    "stamp huge": dict(fields={"armed": True, "stamp": 10**400}),
    "failed missing": dict(fields={"armed": True, "failed": MISSING}),
    "failed missing, disarmed": dict(fields=dict(ELIGIBLE, failed=MISSING)),
    "since missing": dict(fields={"armed": True, "disarmedSince": MISSING}),
    "observed negative": dict(fields={"armed": True, "observed": -1}),
    "observed huge": dict(fields={"armed": True, "observed": 10**400}),
    "disarmed observed huge": dict(fields=dict(ELIGIBLE, observed=10**400)),
    "since negative": dict(fields={"disarmedSince": -100}),
    "since hugely negative": dict(fields={"disarmedSince": -(10**400)}),
    "since huge": dict(fields=dict(ELIGIBLE, disarmedSince=10**400)),
}
for name, scan in unknowns.items():
    controller_scan(h, **scan)
    expect(len(h.sent) == 1 and "card" in h.state["checks"]["wsl-controller"], f"{name}: neither a recovery nor a repeat: {h.sent}")
    # What the open alert is, is unchanged: the same card and nothing queued.
    expect(not h.state["checks"]["wsl-controller"].get("queue"), f"{name}: nothing new is queued")
# The hour starts again after a gap; the warning already delivered does not come back, with or without the hour.
controller_scan(h, {"held": 60})
controller_scan(h, ELIGIBLE)
expect(len(h.sent) == 1, f"a restarted hour does not repeat the delivered warning: {h.sent}")
# A planned disarm has no say in the recovery: only a fresh armed heartbeat closes the incident.
controller_scan(h, {"armed": True}, marker="file")
expect(len(h.sent) == 2 and "WSL CI controller is armed again" in h.sent[1] and "wsl-controller" not in h.state["checks"],
       f"armed again closes it once, a marked planned disarm notwithstanding: {h.sent}")
expect(h.messages[1]["alert"]["episode"]["phase"] == "resolved" and h.messages[1]["alert"]["episode"]["id"] == opened["alert"]["episode"]["id"]
       and h.messages[1]["severity"] == "info", f"the closure belongs to the opened incident: {h.messages[1]}")
controller_scan(h, {"armed": True})
expect(len(h.sent) == 2, "a second armed heartbeat closes nothing more")
controller_scan(h, ELIGIBLE)
expect(len(h.sent) == 3 and h.messages[2]["dedupeKey"] != opened["dedupeKey"]
       and h.messages[2]["alert"]["episode"]["since"] != opened["alert"]["episode"]["since"], f"a new incident after a confirmed recovery: {h.sent}")

# A planned disarm that is marked holds the warning back for as long as it stands; the hour, once its marker is gone, alerts.
h = Harness(controller_cfg)
for _ in range(3):
    controller_scan(h, ELIGIBLE, marker="file")
expect(h.sent == [] and h.state.get("checks", {}) == {}, "a planned disarm is no incident")
controller_scan(h, ELIGIBLE)
expect(len(h.sent) == 1, "without the marker, the same observation alerts")

# Fresh means observed within 300 seconds, inclusive.
h = Harness(controller_cfg)
controller_scan(h, dict(ELIGIBLE, age=301))
expect(h.sent == [], "301 seconds old is stale")
controller_scan(h, dict(ELIGIBLE, age=300))
expect(len(h.sent) == 1, f"300 seconds old is fresh: {h.sent}")

# An undelivered warning is retried unchanged, once, however many scans see the incident meanwhile.
h = Harness(controller_cfg)
h.fail_send = OSError("down")
with contextlib.redirect_stderr(io.StringIO()):
    expect(controller_scan(h, ELIGIBLE) == 1, "the failed send is reported")
    controller_scan(h, ELIGIBLE)
    controller_scan(h, {"held": 60})
h.fail_send = None
controller_scan(h, {"armed": True, "stamp": MISSING})
expect(len(h.messages) == 1 and h.messages[0]["alert"]["episode"]["phase"] == "opened", f"retried once, unchanged: {h.messages}")
controller_scan(h, {"armed": True})
expect([m["alert"]["episode"]["phase"] for m in h.messages] == ["opened", "resolved"], f"then closed once: {h.messages}")

# The signing stamp may run ahead of the clock (it only ever increases); that is not a future observation.
h = Harness(controller_cfg)
controller_scan(h, ELIGIBLE)
controller_scan(h, {"armed": True, "stamp": 2_000_000_000})
expect([m["alert"]["episode"]["phase"] for m in h.messages] == ["opened", "resolved"], f"a stamp ahead of the clock still recovers: {h.messages}")

# A host that does not run the check (the CI hosts) reports nothing, and the check never writes beside the record.
expect(oa.check_wsl_controller(CFG) == ({}, []), "no controller configured: nothing")
with tempfile.TemporaryDirectory() as directory:
    with open(f"{directory}/heartbeat.json", "w") as handle:
        json.dump(controller_record(1_000_000, **ELIGIBLE), handle)
    before = sorted(os.listdir(directory))
    oa.check_wsl_controller({"wslController": {"directory": directory}}, 1_000_000)
    expect(sorted(os.listdir(directory)) == before, "the check leaves the state directory as it found it")
print("operator-alerts: ok")
