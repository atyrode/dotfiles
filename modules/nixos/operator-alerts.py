"""Operator alerts: one scan of this machine's health, one ingest request at most.

Run by a systemd timer (modules/nixos/operator-alerts.nix); there is no
daemon. Each run collects check results, advances the debounce state kept in
the state directory, and sends the changes to the operator through the admin's
notification ingest (admin.tyrode.dev/api/notify/ingest, payload schema 2), signed
with this machine's own Ed25519 key: one alert card per failing check, edited when
it repeats and closed when it recovers (the admin owns the Discord side).

A check alerts after two consecutive failures and sends one "recovered" when
it passes again. A failed unit that merely disappears from the failed list
passes only when systemd's journal records a real start of it after the moment
the failed list last showed it failing (or the unit or its account no longer
exists): a reload, re-exec or reset-failed during an activation clears the
failed state without running the unit. An alert that stays open is repeated
daily, and sent again early when its failure detail changes and the new detail
holds for as many consecutive runs as a new alert needs. The signing key is
a file read from the systemd credential directory, never from argv.
Every check keeps its observations (the run of failures, its first time, the repeats of a detail) apart from
what it owes the admin: the open `card` as the admin will show it once everything planned has arrived, and a
`queue` of messages, each planned whole when its transition is seen (opening, change, recovery, cancellation) with
the time observed and the episode (`since`) it belongs to.

Invariants (checks/fleet/operator-alerts-test.py holds each one):

1. Observing and delivering are separate. A message is planned once, stored whole, and sent unchanged (same dedupe
   key) until the ingest answers for it; what the ingest accepted is that message, not what a later scan saw. A
   check is judged against its projected `card`, never against what happens to have been delivered.
2. Every opening the admin accepted, or may have (it was in a request that got no answer), gets exactly one closure,
   after it. Only whole episodes none of whose messages was ever in a request (`attempted`) are shed, and only an
   opening that really can be closed owes one: a one-shot notice (a PC wake wait) has no closure and owes nothing.
   A request the admin definitely refused (a 4xx) admitted nothing, so it clears the marks.
3. Queues are bounded. A request carries at most ATTEMPT_PREFIX messages of a check, so what is marked stays within the
   front of its queue; past MAX_QUEUE the unmarked complete episodes, then the oldest unmarked one-shot notices, are shed.
4. No check starves another. The batch is filled in turns across checks, each in order, from a cursor kept in the
   state, so a backlog of checks that sort first cannot hold a later critical one out of every batch.
5. A message goes out whether or not the check was seen this run, and state from before the queue owes what it owed.

Usage: operator-alerts CONFIG.json
"""

import ctypes
import base64
import errno
import hashlib
import http.client
import json
import os
import pwd
import re
import socket
import stat
import subprocess
import sys
import time
import urllib.error
import urllib.request

USER_AGENT = "operator-alerts (https://github.com/atyrode/dotfiles, 1)"
MESSAGE_LIMIT = 1900  # The plain form of a scan's changes, as logged and as the schema 1 text of a long scan.
MAX_BATCH = 20  # The ingest takes at most twenty messages a request.


# ---- collectors: each returns {key: failure detail or None for a pass} -----


def parse_failed(output, ignore):
    """{unit: active state} from `systemctl list-units --failed --plain --no-legend`."""
    units = {}
    for line in output.splitlines():
        fields = line.split(None, 4)
        if fields and fields[0] not in ignore:
            units[fields[0]] = fields[2] if len(fields) > 2 else "failed"
    return units


def manager_context(user):
    """subprocess.run arguments that reach `user`'s systemd manager (a pwd entry) as that user."""
    return {
        "user": user.pw_uid,
        "group": user.pw_gid,
        "extra_groups": [],
        "env": {"XDG_RUNTIME_DIR": f"/run/user/{user.pw_uid}", "PATH": os.environ.get("PATH", "")},
    }


class Failure(str):
    """A failure detail that remembers when the failed list showed it, in microseconds since the epoch."""

    def __new__(cls, text, observed):
        self = super().__new__(cls, text)
        self.observed = observed
        return self


def systemctl_failed(ignore, user=None):
    """{unit: Failure} of the system manager, or of `user`'s (a pwd entry).

    The user manager is asked as that user over its runtime directory, which
    opens no login session (a `--machine=user@.host` query would, and rewrite
    lastlog every scan). Each failure is stamped when the listing came back,
    so it is at or after the moment systemd reported the unit failed.
    """
    kwargs = {}
    command = ["systemctl", "list-units", "--failed", "--plain", "--no-legend", "--no-pager", "--full"]
    if user is not None:
        command.insert(1, "--user")
        kwargs = manager_context(user)
    out = subprocess.run(command, capture_output=True, text=True, timeout=30, check=True, **kwargs).stdout
    observed = time.time_ns() // 1000
    return {unit: Failure(state, observed) for unit, state in parse_failed(out, ignore).items()}


JOB_FINISHED = "39f53479d3a045ac8e11786248231fbf"  # systemd's MESSAGE_ID for a finished job: "Finished X." / "Started X."
UNIT_SKIPPED = "0e4284a0caca4bfc81c0bb6786972673"  # ... for "X: Skipped due to 'exec-condition'."
SKIP_LOOKBACK = 600  # Seconds before the sighting that a skip notice is still looked for: the condition may take a while.
PROBE_SECONDS = 30  # One probe; RECOVERY_SECONDS bounds all of a scan's, well under the unit's 3 minute start timeout.
RECOVERY_SECONDS = 45


PASSWD_BUFFER_LIMIT = 1 << 20


class _Passwd(ctypes.Structure):
    _fields_ = [
        ("pw_name", ctypes.c_char_p), ("pw_passwd", ctypes.c_char_p), ("pw_uid", ctypes.c_uint32),
        ("pw_gid", ctypes.c_uint32), ("pw_gecos", ctypes.c_char_p), ("pw_dir", ctypes.c_char_p),
        ("pw_shell", ctypes.c_char_p),
    ]


def account_missing(name):
    """True only when the name service says `name` has no account.

    pwd.getpwnam raises KeyError for a missing account and for a lookup that
    failed (an I/O error, a name service that is down), so it cannot confirm an
    absence. getpwnam_r returns 0 with a NULL result for a missing entry and a
    non-zero errno for a failure, which proves nothing. ERANGE (the buffer was
    too small) is retried with a larger one, up to PASSWD_BUFFER_LIMIT.
    """
    lookup = ctypes.CDLL(None).getpwnam_r
    lookup.argtypes = [ctypes.c_char_p, ctypes.POINTER(_Passwd), ctypes.c_char_p, ctypes.c_size_t, ctypes.POINTER(ctypes.POINTER(_Passwd))]
    lookup.restype = ctypes.c_int
    size = 16384
    while size <= PASSWD_BUFFER_LIMIT:
        entry, result, buffer = _Passwd(), ctypes.POINTER(_Passwd)(), ctypes.create_string_buffer(size)
        status = lookup(name.encode(), ctypes.byref(entry), buffer, size, ctypes.byref(result))
        if status != errno.ERANGE:
            return status == 0 and not result
        size *= 2
    return False


def account_removed(key):
    """Whether the account behind a `unit:user:NAME:UNIT` key is confirmed gone, not merely without a running manager."""
    return account_missing(key[len("unit:user:") :].partition(":")[0])


# How systemd words a finished start by unit type: services and scopes, mounts, sockets, automounts, swaps, targets,
# slices and devices.
START_TEXTS = (
    "Finished ", "Started ", "Mounted ", "Listening on ", "Set up automount ", "Activated swap ", "Reached target ",
    "Created slice ", "Found device ",
)
SKIP_TEXTS = (" skipped, unmet condition check ", " skipped, no trigger condition checks were met")


def real_start(message):
    """Whether the text of a finished start job is that of a start that ran ("Finished X.", "Mounted X." ...).

    A start skipped for a `Condition*=` that fails logs the same MESSAGE_ID,
    JOB_TYPE and JOB_RESULT, and on a unit systemd still has loaded (one that
    failed, say) the invocation id of its last run, with no skip notice and
    nothing else structured to tell it from a start; the text is the only
    difference. Both its fixed wordings are refused, and so is anything that
    does not open with a start's.
    """
    if not isinstance(message, str) or message.startswith("Condition check resulted in "):
        return False
    return message.startswith(START_TEXTS) and not any(text in message for text in SKIP_TEXTS)


class CutShort(Exception):
    """The shared probe budget ran out before a command could start."""


def unit_recovered(key, since, deadline):
    """Whether the failed unit behind `key` has run since `since`, or is gone.

    `key` is `unit:system:UNIT` or `unit:user:NAME:UNIT`; `since` is
    microseconds since the epoch; `deadline` is a time.monotonic() value after
    which no probe starts. systemd forgets a failed state on a reload, re-exec
    or reset-failed, and a unit that is clean again keeps no result, so its
    absence from the failed list proves nothing. The journal does: a start job
    that finished with `done` after `since`, carries an invocation id and is not
    a skip. A start skipped for an unmet condition is logged as the same job
    result: with no invocation id on an unloaded unit, with the retained id of
    the last run on a loaded one (see real_start), and with an `ExecCondition=`
    under a fresh id, where systemd logs a separate UNIT_SKIPPED notice for the
    invocation. A unit file that no longer exists has nothing left to fail.
    When a probe cannot run or the budget is spent, the answer is no: the alert
    stays open. A probe that ran into `deadline` (a command timed out with only
    what was left of the budget, or none was left for the next) answers None,
    also false, so the caller knows it was cut short and not refused.
    """
    kwargs, scope = {}, ["systemctl"]
    if key.startswith("unit:user:"):
        name, _, unit = key[len("unit:user:") :].partition(":")
        try:
            user = pwd.getpwnam(name)
        except KeyError:
            return False
        scope, kwargs = ["systemctl", "--user"], manager_context(user)
        match, invocation = [f"_UID={user.pw_uid}", f"USER_UNIT={unit}"], "USER_INVOCATION_ID"
    else:
        unit = key[len("unit:system:") :]
        match, invocation = [f"UNIT={unit}"], "INVOCATION_ID"

    def budget():
        remaining = min(PROBE_SECONDS, deadline - time.monotonic())
        if remaining <= 0:
            raise CutShort
        return remaining

    try:
        load = subprocess.run(
            scope + ["show", "--property=LoadState", "--value", unit],
            capture_output=True, text=True, timeout=budget(), check=True, **kwargs,
        ).stdout.strip()
        if load == "not-found":
            return True
        journal = subprocess.run(
            ["journalctl", "--no-pager", "--quiet", "--output=json", f"--output-fields={invocation},MESSAGE_ID,MESSAGE",
             "--since", f"@{max(0, since // 1_000_000 - SKIP_LOOKBACK)}",
             *match, f"MESSAGE_ID={JOB_FINISHED}", "JOB_RESULT=done", "JOB_TYPE=start",
             "+", *match, f"MESSAGE_ID={UNIT_SKIPPED}"],
            capture_output=True, text=True, timeout=budget(), check=True,
        ).stdout
        entries = [json.loads(line) for line in journal.splitlines()]
        skipped = {e.get(invocation) for e in entries if e.get("MESSAGE_ID") == UNIT_SKIPPED}
        for e in entries:
            # The run must end strictly after the sighting.
            if e.get("MESSAGE_ID") == JOB_FINISHED and int(e["__REALTIME_TIMESTAMP"]) > since:
                if e.get(invocation) and e[invocation] not in skipped and real_start(e.get("MESSAGE")):
                    return True
    except CutShort:
        return None
    except subprocess.TimeoutExpired as error:
        return None if error.timeout < PROBE_SECONDS else False
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError):
        return False
    return False


def check_system_units(cfg):
    key = "units:system"
    try:
        failed = systemctl_failed(cfg["ignoreUnits"])
    except (OSError, subprocess.SubprocessError) as error:
        return {key: f"cannot list failed system units ({type(error).__name__})"}, []
    results = {key: None}
    results.update({f"unit:system:{unit}": state for unit, state in failed.items()})
    return results, ["unit:system:"]


def user_managers():
    """pwd entries of every user with a running systemd user manager."""
    managers = []
    try:
        entries = sorted(os.listdir("/run/user"))
    except OSError:
        return managers
    for entry in entries:
        if entry.isdigit() and os.path.exists(f"/run/user/{entry}/systemd/private"):
            try:
                managers.append(pwd.getpwuid(int(entry)))
            except KeyError:
                pass
    return managers


def check_user_units(cfg):
    results, owned = {}, []
    for user in user_managers():
        name = user.pw_name
        probe = f"units:user:{name}"
        try:
            failed = systemctl_failed(cfg["ignoreUnits"], user)
        except (OSError, subprocess.SubprocessError) as error:
            results[probe] = f"cannot list failed user units of {name} ({type(error).__name__})"
            continue
        results[probe] = None
        for unit, detail in failed.items():
            results[f"unit:user:{name}:{unit}"] = detail
        owned.append(f"unit:user:{name}:")
    return results, owned


REASON_BODY_LIMIT = 4096
REASON = re.compile(r"[A-Za-z0-9 ,.'-]{1,60}")


def body_reason(error):
    """The `reason` of a JSON failure body, or None.

    At most REASON_BODY_LIMIT bytes are kept; a longer, unreadable or
    unparsable body, or a reason outside REASON, yields None. Nothing else of
    the body leaves this function, so no other content reaches a message or log.
    """
    try:
        body = error.read(REASON_BODY_LIMIT + 1)
        if len(body) > REASON_BODY_LIMIT:
            return None
        reason = json.loads(body).get("reason")
    except (OSError, ValueError, AttributeError, RecursionError, http.client.HTTPException):
        return None
    return reason if isinstance(reason, str) and REASON.fullmatch(reason) else None


def check_http(cfg):
    """A 2xx or 3xx answer passes. A check with `reason = "json"` reads a
    failure body for a short reason, kept as "HTTP <code>: <reason>"."""
    results = {}
    for site in cfg["urls"]:
        key = f"http:{site['name']}"
        request = urllib.request.Request(site["url"], headers={"User-Agent": USER_AGENT})
        try:
            with urllib.request.urlopen(request, timeout=20) as response:
                results[key] = None if 200 <= response.status < 400 else f"HTTP {response.status}"
        except urllib.error.HTTPError as error:
            with error:
                reason = body_reason(error) if site.get("reason") == "json" else None
            results[key] = f"HTTP {error.code}: {reason}" if reason else f"HTTP {error.code}"
        except (OSError, ValueError, http.client.HTTPException) as error:
            results[key] = f"unreachable ({type(error).__name__})"
    return results, []


def check_peers(cfg):
    """The peer's sshd greets: no login, no credential, no extra listener."""
    results = {}
    for peer in cfg["peers"]:
        key = f"peer:{peer['name']}"
        try:
            with socket.create_connection((peer["address"], peer["port"]), timeout=10) as sock:
                sock.settimeout(10)
                banner = sock.recv(16)
            results[key] = None if banner.startswith(b"SSH-") else "port open, no SSH banner"
        except OSError as error:
            results[key] = f"unreachable ({type(error).__name__})"
    return results, []


WSL_RECEIPT_KEY = "wsl-receipt"
WSL_RECEIPT_CANCELLED = object()
WSL_STATUS = re.compile(
    r"WSL burst (on|off|draining|stopped \(saved toggle not mounted\)): ([0-4]) active slots; "
    r"operator hold=(yes|no); configured slots=([0-4])\n"
)
WSL_RECEIPT_DETAILS = {
    "stale": "saved isolation receipt no longer matches the live policy",
    "missing": "isolation receipt is missing",
    "invalid": "isolation receipt is invalid",
    "unreadable": "live isolation policy could not be read",
}


def check_wsl_receipt(cfg):
    probe = cfg.get("wslReceipt")
    if probe is None:
        return {}, []
    try:
        user = pwd.getpwnam(probe["user"])
        result = subprocess.run(
            probe["command"], capture_output=True, text=True, timeout=25, check=True,
            user=user.pw_uid, group=user.pw_gid, extra_groups=[],
            env={"HOME": user.pw_dir, "PATH": os.environ.get("PATH", "")},
        )
    except (KeyError, OSError, UnicodeError, subprocess.SubprocessError):
        return {}, []  # Unreachable is not a recovery. No SSH or remote log goes to the admin.
    prefix = "Receipt admission: "
    codes = [line.removeprefix(prefix) for line in result.stderr.splitlines() if line.startswith(prefix)]
    status = WSL_STATUS.fullmatch(result.stdout)
    if not status or len(codes) != 1:
        return {}, []  # Older controller or incomplete status, not proof of recovery.
    code = codes[0]
    if code == "cancelled":
        return {WSL_RECEIPT_KEY: WSL_RECEIPT_CANCELLED}, []
    if status[3] == "yes":
        return {}, []  # A hold does not verify the receipt.
    if code == "clear":
        return {WSL_RECEIPT_KEY: None}, []
    if code in WSL_RECEIPT_DETAILS:
        return {WSL_RECEIPT_KEY: WSL_RECEIPT_DETAILS[code]}, []
    return {}, []


WSL_PENDING_KEY = "wsl-pending"
WSL_PENDING_WEEK = "wsl-pending-week"
# The autoscaler rewrites its record every two minutes: an older one means it stopped ticking, which its unit reports.
WSL_PENDING_STALE = 10 * 60
# More outages than two a day over seven days go into one Monday line instead of one message each.
WSL_PENDING_PER_WEEK = 14
WSL_PENDING_ACTIONS = {
    "unreachable": "dev-01 cannot reach WSL: the PC is off or asleep, or WSL stopped. Wake the PC and open the "
                   "atyrode-nixos terminal; the pool then starts by itself.",
    "start": "WSL answers, but no PC runner came online. At the WSL console, run `ci-burst status` and follow its line.",
}


def wsl_outages_this_week(probe):
    """`PC wait outage` lines the autoscaler logged in the last seven days, or None when the journal cannot say."""
    try:
        uid = pwd.getpwnam(probe["user"]).pw_uid
        result = subprocess.run(
            ["journalctl", f"_UID={uid}", f"_SYSTEMD_USER_UNIT={probe['unit']}", "--since=-7d",
             f"--grep=^{probe['line']}", "--output=cat", "--no-pager", "--quiet"],
            capture_output=True, text=True, timeout=25,
        )
    except (KeyError, OSError, UnicodeError, subprocess.SubprocessError):
        return None
    if result.returncode not in (0, 1):  # 1: no line matched.
        return None
    return sum(1 for line in result.stdout.splitlines() if line.strip())


def check_wsl_pending(cfg):
    """Work the PC can take that has waited five minutes with no PC runner online, from the autoscaler's record."""
    probe = cfg.get("wslPending")
    if probe is None:
        return {}, []
    results = {WSL_PENDING_WEEK: wsl_outages_this_week(probe)}
    try:
        with open(probe["file"]) as handle:
            record = json.load(handle)
        updated, action = float(record["updated"]), WSL_PENDING_ACTIONS[record["cause"]]
    except FileNotFoundError:
        return {**results, WSL_PENDING_KEY: None}, []
    except (OSError, KeyError, TypeError, ValueError):
        return results, []
    if time.time() - updated > WSL_PENDING_STALE:
        return results, []
    return {**results, WSL_PENDING_KEY: action}, []


WSL_CONTROLLER_KEY = "wsl-controller"
WSL_CONTROLLER_DETAIL = "PC on for over an hour with the controller disarmed: button requests and autoscaling are off"
# The controller's heartbeat record (written by the autoscaler in its state directory) says what it observed: a
# snapshot older than this, or from the future (the same host wrote it: no skew is allowed), proves nothing.
WSL_CONTROLLER_STALE = 5 * 60
WSL_CONTROLLER_HOUR = 60 * 60
WSL_CONTROLLER_LIMIT = 4096
WSL_CONTROLLER_MAX = 2**53  # Far past any Unix second, still exact in every comparison; larger integers are not records.
# Reported on the first scan that holds the proof (the controller has already waited the hour), and never repeated.
IMMEDIATE_KEYS = (WSL_PENDING_KEY, WSL_CONTROLLER_KEY)
NO_REPEAT_KEYS = (WSL_RECEIPT_KEY, WSL_PENDING_KEY, WSL_CONTROLLER_KEY)


# What a delivered heartbeat record holds, exactly: a record with any other key (a reserved or unfinished one) is not one.
WSL_CONTROLLER_FIELDS = frozenset(("stamp", "failed", "observed", "armed", "disarmedSince"))


def wsl_controller_record(path):
    """The heartbeat record: a JSON object in a small regular file, else None (anything else, even unreadable).

    The file is looked at before it is opened (a directory, FIFO, device or symlink is never opened) and again once it
    is: the descriptor is closed on every path, and no file's type can stop the scan.
    """
    try:
        if not stat.S_ISREG(os.lstat(path).st_mode):
            return None
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
    except OSError:
        return None
    try:
        if not stat.S_ISREG(os.fstat(descriptor).st_mode):
            return None
        raw = b""
        while len(raw) <= WSL_CONTROLLER_LIMIT:
            chunk = os.read(descriptor, WSL_CONTROLLER_LIMIT + 1 - len(raw))
            if not chunk:
                break
            raw += chunk
        if len(raw) > WSL_CONTROLLER_LIMIT:
            return None
        record = json.loads(raw)
    except (OSError, ValueError, RecursionError):
        return None
    finally:
        os.close(descriptor)
    return record if isinstance(record, dict) else None


def counter(value):
    """A whole, nonnegative number of seconds of a size the arithmetic below cannot overflow."""
    return type(value) is int and 0 <= value <= WSL_CONTROLLER_MAX


def wsl_controller_signal(record, now):
    """Return "armed" or "disarmed" for a delivered, fresh record that proves it, else None.

    Delivered means exactly WSL_CONTROLLER_FIELDS: `stamp` (which may run ahead of the clock) and `observed` whole
    nonnegative seconds, `failed` null, `armed` a boolean, `disarmedSince` null or whole nonnegative seconds. Fresh
    means `observed` is no later than `now` and at most WSL_CONTROLLER_STALE before it. Disarmed also needs an episode
    that has lasted an hour by that observation; an armed record carries no episode.
    """
    if record is None or record.keys() != WSL_CONTROLLER_FIELDS:
        return None
    stamp, failed, observed = record["stamp"], record["failed"], record["observed"]
    armed, since = record["armed"], record["disarmedSince"]
    if not counter(stamp) or failed is not None or not counter(observed) or type(armed) is not bool:
        return None
    if since is not None and not counter(since):
        return None
    # Compared, not subtracted: the clock is a float, and the observation may not be later than the scan.
    if not now - WSL_CONTROLLER_STALE <= observed <= now:
        return None
    if armed:
        return "armed" if since is None else None
    if since is None or since > observed or observed - since < WSL_CONTROLLER_HOUR:
        return None
    return "disarmed"


def planned_disarm_marked(path):
    """Whether the planned-disarm marker exists (its content is never read); a marker that cannot be told counts."""
    try:
        os.lstat(path)
    except FileNotFoundError:
        return False
    except OSError:
        return True
    return True


def check_wsl_controller(cfg, now=None):
    """The PC pool's controller left disarmed for an hour with the PC on, from its heartbeat record.

    Only a delivered, fresh armed heartbeat passes (the check's recovery); only a delivered, fresh disarmed one that
    is an hour into an eligible episode fails, unless a planned disarm is marked next to it. A missing, failed, stale,
    malformed, held, off, unreachable, unknown or draining observation, or one outside an episode, reports nothing:
    unknown is neither an alert nor a recovery. Nothing here arms the controller or reads the marker.
    """
    probe = cfg.get("wslController")
    if probe is None:
        return {}, []
    now = time.time() if now is None else now
    signal = wsl_controller_signal(wsl_controller_record(os.path.join(probe["directory"], "heartbeat.json")), now)
    if signal == "armed":
        return {WSL_CONTROLLER_KEY: None}, []
    if signal == "disarmed" and not planned_disarm_marked(os.path.join(probe["directory"], "planned-disarm")):
        return {WSL_CONTROLLER_KEY: WSL_CONTROLLER_DETAIL}, []
    return {}, []


FLEET_INVENTORY_KEY = "fleet-inventory"


def check_fleet_enrollment(cfg):
    """Each declared host is enrolled in Fleet, from the read-only account's host list.

    `fleetctl get hosts --json` runs as the account whose ~/.fleet/config holds
    that login and prints one JSON object per host (warnings on other lines are
    skipped). Only host names are read. A listing that fails is its own check
    and leaves the per-host checks as they were: unknown is not a recovery.
    """
    probe = cfg.get("fleetEnrollment")
    if probe is None:
        return {}, []
    try:
        user = pwd.getpwnam(probe["user"])
        result = subprocess.run(
            probe["command"], capture_output=True, text=True, timeout=60,
            user=user.pw_uid, group=user.pw_gid, extra_groups=[],
            env={"HOME": user.pw_dir, "PATH": os.environ.get("PATH", "")},
        )
    except (KeyError, OSError, UnicodeError, subprocess.SubprocessError) as error:
        return {FLEET_INVENTORY_KEY: f"cannot list Fleet hosts ({type(error).__name__})"}, []
    if result.returncode != 0:
        return {FLEET_INVENTORY_KEY: f"cannot list Fleet hosts (exit {result.returncode})"}, []
    enrolled = set()
    try:
        for line in result.stdout.splitlines():
            if line.startswith("{"):
                enrolled.add(json.loads(line)["spec"]["hostname"])
    except (ValueError, KeyError, TypeError):
        return {FLEET_INVENTORY_KEY: "cannot list Fleet hosts (unreadable answer)"}, []
    results = {FLEET_INVENTORY_KEY: None}
    for host in probe["hosts"]:
        results[f"fleet-host:{host['name']}"] = None if host["hostname"] in enrolled else "not enrolled"
    return results, ["fleet-host:"]


COLLECTORS = (
    check_system_units, check_user_units, check_http, check_peers, check_wsl_receipt, check_wsl_pending,
    check_wsl_controller, check_fleet_enrollment,
)


def collect(cfg):
    results, owned = {}, []
    for collector in COLLECTORS:
        got, prefixes = collector(cfg)
        results.update(got)
        owned += prefixes
    return results, owned


# ---- debounce ---------------------------------------------------------------


def duration(seconds):
    minutes = int(seconds // 60)
    if minutes < 1:
        return "under a minute"
    if minutes < 60:
        return f"{minutes} min"
    hours, rest = divmod(minutes, 60)
    if hours < 48:
        return f"{hours} h {rest} min" if rest else f"{hours} h"
    return f"{hours // 24} days"


def inner(detail):
    """The parenthesised class of 'unreachable (TimeoutError)', else the text."""
    if detail.endswith(")") and "(" in detail:
        return detail[detail.rindex("(") + 1 : -1]
    return detail


def describe(key, detail):
    """(subject, failing title, state line, journalctl line) of one check.

    The subject names the check in a recovery; the unit line and the
    journalctl hint exist for units only.
    """
    kind, _, rest = key.partition(":")
    if key.startswith("unit:system:"):
        unit = key[len("unit:system:") :]
        return (f"`{unit}`", f"`{unit}` failed", "System unit", f"journalctl -u '{unit}' -n 50")
    if key.startswith("unit:user:"):
        name, _, unit = key[len("unit:user:") :].partition(":")
        return (
            f"`{unit}`",
            f"`{unit}` failed",
            f"User unit ({name})",
            f"journalctl _UID=$(id -u {name}) _SYSTEMD_USER_UNIT='{unit}' -n 50",
        )
    if key.startswith("units:"):
        scope = rest.replace(":", " ")
        return (f"Failed-unit listing ({scope})", f"Cannot list failed units ({scope}): {inner(detail)}", None, None)
    if kind == "http":
        name = rest[:1].upper() + rest[1:]
        status, _, reason = detail.partition(": ")
        if reason:
            return (name, f"{name}: {reason}", None, None)
        return (name, f"{name} unreachable ({inner(status)})", None, None)
    if kind == "peer":
        title = f"{rest} unreachable ({inner(detail)})" if detail.startswith("unreachable") else f"{rest}: {detail}"
        return (rest, title, None, None)
    if key == WSL_RECEIPT_KEY:
        return (
            "WSL CI receipt block",
            f"WSL CI start or restore blocked: {detail}",
            None,
            "ci-burst status",  # At the local WSL console; the failure block explains recovery.
        )
    if key == WSL_PENDING_KEY:
        return ("WSL CI wake", f"PC CI work has waited 5 min with no PC runner online. {detail}", None, None)
    if key == WSL_CONTROLLER_KEY:
        return ("WSL CI controller", "WSL CI controller disarmed with the PC on", None, None)
    if key == FLEET_INVENTORY_KEY:
        return ("Fleet host listing", f"Cannot list Fleet hosts: {inner(detail)}", None, "fleetctl get hosts")
    if kind == "fleet-host":
        return (
            f"{rest} in Fleet",
            f"{rest} is not enrolled in Fleet; register its enrollment secret",
            None,
            "atyrode fleet register-secrets --repo PATH",
        )
    return (key, f"{key}: {detail}", None, None)


def block(host, key, detail, seconds, recovered=False, reminder=False, previous=None):
    subject, title, state, hint = describe(key, detail)
    if recovered:
        if key == WSL_RECEIPT_KEY:
            return f"\U0001f7e2 **{host}** \u00b7 WSL CI no longer reports a receipt-blocked start or restore"
        if key == WSL_CONTROLLER_KEY:
            return f"\U0001f7e2 **{host}** \u00b7 WSL CI controller is armed again"
        return f"\U0001f7e2 **{host}** \u00b7 {subject} recovered\nWas failing for {duration(seconds)}"
    lines = [f"\U0001f534 **{host}** \u00b7 {title}"]
    if state:
        lines.append(state)
    if key == WSL_CONTROLLER_KEY:
        lines.append(detail)  # How long it has been disarmed is the controller's count, not this alert's.
    elif reminder or state is None:
        lines.append(f"Failing for {duration(seconds)}")
    if previous is not None:
        lines.append(f"Previously: {describe(key, previous)[1]}")
    if hint:
        lines.append(f"Check: `{hint}`")
    if key == WSL_RECEIPT_KEY:
        lines.append("At the local WSL console, check the policy and receipt. If a new receipt is needed, run `sudo ci-burst attest`; keep intentional holds.")
    return "\n".join(lines)


def plain(text, limit):
    """Plain text for the ingest: no markup, angle brackets or control characters, cut to `limit`."""
    cleaned = re.sub(r"\s+", " ", re.sub(r"[`<>\x00-\x1f\x7f]", "", str(text))).strip()
    return cleaned if len(cleaned) <= limit else cleaned[: limit - 1].rstrip() + "\u2026"


def slug(text, limit=80):
    return re.sub(r"[^a-z0-9:._-]+", "-", str(text).lower()).strip("-")[:limit]


def instant(seconds):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(seconds))


# Checks that need the operator within the day but not at once: they arrive quietly (only critical rings).
QUIET_KEYS = (WSL_RECEIPT_KEY, WSL_PENDING_KEY, WSL_CONTROLLER_KEY, FLEET_INVENTORY_KEY)


def next_step(host, key, detail, hint):
    """What the operator does first, by check: the command is read-only, the text says where it runs."""
    if key == WSL_RECEIPT_KEY:
        return {
            "text": "At the local WSL console, check the policy and receipt; if a new receipt is needed, run sudo ci-burst attest, and keep intentional holds.",
            "command": "ci-burst status",
            "where": "at the PC's WSL console, not on " + plain(host, 40),
        }
    if key == WSL_PENDING_KEY:
        return {"text": plain(detail, 200)}
    if key == WSL_CONTROLLER_KEY:
        return {"text": "Check the WSL attestation first, then confirm dev-01 authorization and follow the controller enablement in docs/system-boundary.md. Keep intentional pauses; this alert never arms it."}
    if key.startswith("fleet-host:"):
        return {
            "text": "Register its enrollment secret, replacing PATH with a checkout of the fleet repository.",
            "command": "atyrode fleet register-secrets --repo PATH",
            "where": "from your own terminal",
        }
    if hint:
        return {"text": "Read why it failed.", "command": plain(hint, 200), "where": plain(f"on {host}", 60)}
    return None


def ingest_message(host, key, detail, since, now, phase, previous=None, text="", marker=None):
    """One check's change as a payload schema 2 message; `text` is its plain form (the schema 1 body).

    `marker` names the transition (the episode's start for its opening and its closing, the last delivered
    notification for a repeat), so a retry after a lost acknowledgement carries the same dedupe key.
    """
    subject, title, state, hint = describe(key, detail)
    resolved = phase == "resolved"
    severity = "info" if resolved else "warning" if key in QUIET_KEYS or key.startswith("fleet-host:") else "critical"
    headline = f"{subject} recovered" if resolved else title
    if resolved and key == WSL_RECEIPT_KEY:
        headline = "WSL CI no longer reports a receipt-blocked start or restore"
    if resolved and key == WSL_CONTROLLER_KEY:
        headline = "WSL CI controller is armed again"
    lines = [plain(line, 200) for line in text.split("\n")[1:4]] or [plain(headline, 200)]
    # The hash of the whole key keeps two checks that normalise or truncate alike (`foo@bar.service`, `foo-bar.service`)
    # in two episodes; the admin folds messages of one id and start into one card.
    digest = hashlib.sha256(key.encode()).hexdigest()[:10]
    prefix = f"ops:{slug(host, 20)}:"
    episode = {"id": f"{prefix}{slug(key, 80 - len(prefix) - 11)}-{digest}", "phase": phase, "since": instant(since)}
    if resolved:
        episode["until"] = instant(now)
    facts = []
    if not resolved and previous is not None:
        facts.append({"name": "Previously", "value": plain(describe(key, previous)[1], 120), "wide": True})
    if not resolved and detail:
        facts.append({"name": "Detail", "value": plain(detail, 120), "wide": True})
    alert = {
        "summary": plain(f"{subject} has recovered." if resolved else title, 200),
        "source": {"system": "dotfiles", **({"component": plain(state, 32)} if state else {}), "host": plain(host, 32)},
        "episode": episode,
        **({"facts": facts} if facts else {}),
    }
    if not resolved:
        step = next_step(host, key, detail, hint)
        if step:
            alert["next"] = step
    return {
        "kind": "notify.host-check",
        "dedupeKey": f"operator-alerts:{plain(host, 32)}:{digest}:{phase}:{int(since if marker is None else marker)}",
        "class": "immediate",
        "severity": severity,
        "title": plain(headline, 80),
        "lines": lines,
        "alert": alert,
    }


def standalone_message(host, title, line, severity, tag):
    """A one-off message (no episode): a cancelled receipt, the Monday count of PC waits."""
    return {
        "kind": "notify.host-check",
        "dedupeKey": f"operator-alerts:{plain(host, 32)}:{tag}",
        "class": "immediate",
        "severity": severity,
        "title": plain(title, 80),
        "lines": [plain(line, 200)],
        "alert": {"summary": plain(line, 200), "source": {"system": "dotfiles", "host": plain(host, 32)}},
    }


ATTEMPT_PREFIX = 4  # Messages of one check in one request.
MAX_QUEUE = 2 * ATTEMPT_PREFIX + 2  # The marked ones, the closures they owe, and the current episode's opening and reminder.
FINAL_PHASES = ("resolved", "cancelled")


def shed(queue):
    """Drop the oldest whole episode that never went into a request, else the oldest unmarked one-shot notice."""
    episodes = {}
    for index, item in enumerate(queue):
        episodes.setdefault(item["since"], []).append(index)
    for indexes in sorted(episodes.values()):
        items = [queue[i] for i in indexes]
        if (
            not any(item.get("attempted") for item in items)
            and any(item["phase"] == "opened" and not item.get("oneshot") for item in items)
            and any(item["phase"] in FINAL_PHASES for item in items)
        ):
            queue[:] = [item for i, item in enumerate(queue) if i not in indexes]
            return True
    for index, item in enumerate(queue):
        if item.get("oneshot") and not item.get("attempted"):
            del queue[index]
            return True
    return False


def enqueue(entry, phase, body, message, since, previous=None, before=None, oneshot=False):
    """Queue one transition, planned whole: what is sent is this message, unchanged, until the ingest accepts it."""
    queue = entry.setdefault("queue", [])
    item = {"phase": phase, "body": body, "message": message, "since": since, "previous": previous, "before": before}
    if oneshot:
        item["oneshot"] = True
    queue.append(item)
    while len(queue) > MAX_QUEUE and shed(queue):
        pass


def cancelled(host, since):
    """A refused or unverified WSL receipt: the plain block and the standalone message (it claims no clear receipt)."""
    text = "The WSL CI receipt-blocked start or restore was cancelled, not verified; a stop may still be in progress."
    message = standalone_message(host, "WSL CI receipt-blocked start or restore cancelled", text, "info", f"wsl-receipt-cancelled:{int(since)}")
    return f"**{host}** · {text}", message


def migrate(key, entry, now, cfg):
    """Entries from before transitions were queued: `alerting` was the delivered state, now the open `card`.

    What they still owe is rebuilt first, before any new observation is judged: a failure that counted as an alert
    and never went out (`alerting` false with the debounce count reached) is an opening, and an alert whose pass was
    seen and never went out (`alerting` true with no failures counted) is a closure. For the WSL receipt that state
    was also left by a cancellation, which cannot be told apart, so it is announced as the cancellation: no claim
    that a clear receipt was seen.
    """
    if "alerting" not in entry:
        return
    alerting, notified, shown = entry.pop("alerting"), entry.pop("notified", 0), entry.pop("shown", None)
    host = cfg["host"]
    since = entry.setdefault("since", notified if alerting else now)
    detail = entry.get("detail", "")
    fails = entry.get("fails", 0)
    if alerting and fails == 0:
        if key == WSL_RECEIPT_KEY:
            body, message = cancelled(host, since)
            enqueue(entry, "cancelled", body, message, since)
        elif key != WSL_PENDING_KEY:
            was = detail if shown is None else shown
            body = block(host, key, was, now - since, recovered=True)
            enqueue(entry, "resolved", body, ingest_message(host, key, was, since, now, "resolved", text=body), since)
        for field in ("detail", "since", "observed", "probed", "repeats"):
            entry.pop(field, None)
    elif alerting:
        entry["card"] = {"since": since, "shown": detail if shown is None else shown, "notified": notified}
        if shown is not None and detail != shown and entry.get("repeats", 0) >= cfg["failuresBeforeAlert"] and key not in NO_REPEAT_KEYS:
            # A change of detail that qualified and never went out is owed too, before a pass can discard it.
            body = block(host, key, detail, now - since, reminder=True, previous=shown)
            message = ingest_message(host, key, detail, since, now, "ongoing", shown, text=body, marker=now)
            enqueue(entry, "ongoing", body, message, since, shown, shown)
            entry["card"].update(shown=detail, notified=now)
    elif fails >= (1 if key in IMMEDIATE_KEYS else cfg["failuresBeforeAlert"]):
        body = block(host, key, detail, now - since)
        entry["card"] = {"since": since, "shown": detail, "notified": now}
        enqueue(entry, "opened", body, ingest_message(host, key, detail, since, now, "opened", text=body), since, oneshot=key == WSL_PENDING_KEY)


def advance(state, results, owned, now, cfg, recovered=unit_recovered):
    """Update the state in place; return [(block, entry, queued, message)]: the plain block and the ingest message.

    The changes are every check's queued messages, the checks taking turns; `run` removes each when it is accepted.

    A recorded key under an `owned` prefix that the run no longer reports has
    passed, except a unit with an open card: a reload, re-exec or reset-failed clears
    its failed state without running it, so it stays failing, with its last
    detail, until `recovered(key, observed, deadline)` finds a run after the
    failed list last showed it. All of a scan's probes share one `deadline`;
    the least recently probed units go first, and one that ran into the deadline
    (`recovered` answers None) after another probe ran earlier in the scan goes
    first of all next scan, so a few that
    always time out cannot starve the rest; the units left over stay open. An alerting
    user unit whose manager is not running is left as it was, unless its
    account is confirmed removed, which ends it. Any other recorded key the run
    did not report (its probe could not run) is left as it was. `since` is the
    first failure of the current run of failures; entries from before it was
    kept fall back to when they alerted (`alerting` and `notified` of those entries
    become the `card`). `observed` is when the failed list
    last showed the failure, in microseconds; an alert from before it was kept
    takes this scan's start, whether or not the unit is listed, so only a run
    after the upgrade can close it. `probed` is when its recovery was last
    looked for.
    The card's `shown` is the detail last planned for an open alert and `repeats` the
    consecutive runs with the current detail: an open alert whose detail
    differs from `shown` for `failuresBeforeAlert` runs is planned again. A reminder
    waiting behind the head of a queue is replaced by a newer one.
    """
    checks = state.setdefault("checks", {})
    for key in sorted(checks):
        migrate(key, checks[key], now, cfg)
    changes = []
    deadline = time.monotonic() + RECOVERY_SECONDS
    scan_start = int(now * 1_000_000)

    def is_open_unit(key):
        # A card planned and not yet delivered is as open as a delivered one: it needs the same proof of a start.
        return key.startswith("unit:") and key in checks and "card" in checks[key]

    def listed(key):
        return any(key.startswith(prefix) for prefix in owned)

    for key in checks:
        if is_open_unit(key):
            checks[key].setdefault("observed", scan_start)
    removed, proven = set(), {}
    waiting = [k for k in checks if k not in results and is_open_unit(k)]
    for key in waiting:
        if key.startswith("unit:user:") and account_removed(key):
            removed.add(key)
    probes = 0
    for key in sorted((k for k in waiting if k not in removed and listed(k)), key=lambda k: (checks[k].get("probed", 0), k)):
        if time.monotonic() >= deadline:
            break
        answer = recovered(key, checks[key]["observed"], deadline)
        proven[key] = bool(answer)
        # None: it ran into the shared deadline. If a probe ran before it in this scan, that one's time is part of why,
        # so it goes first next scan; the first probe of a scan overran on its own, and going first every scan it
        # would take the whole budget each time and starve the units behind it.
        checks[key]["probed"] = 0 if answer is None and probes else now
        probes += 1
    for key in sorted(set(checks) | set(results)):
        reported = key in results
        entry = checks.get(key)
        if reported:
            detail = results[key]
        elif key in removed:
            detail = None
        elif is_open_unit(key) and listed(key):
            detail = None if proven.get(key) else entry["detail"] if "detail" in entry else "failed"
        elif listed(key) and not is_open_unit(key):
            detail = None
        else:
            continue
        entry = checks.setdefault(key, {"fails": 0})
        card = entry.get("card")
        if detail is WSL_RECEIPT_CANCELLED or detail is None:
            # The run of failures ends, whatever became of the messages about it; what it owes is queued whole, with
            # the time observed and the identity of the card it closes, behind whatever is still undelivered.
            entry.pop("card", None)
            for field in ("fails", "repeats"):
                entry[field] = 0
            for field in ("detail", "since", "observed", "probed"):
                entry.pop(field, None)
            if card is None:
                continue
            if detail is WSL_RECEIPT_CANCELLED:
                body, message = cancelled(cfg["host"], card["since"])
                enqueue(entry, "cancelled", body, message, card["since"])
            elif key != WSL_PENDING_KEY:  # One message per outage: its end is not announced.
                body = block(cfg["host"], key, card["shown"], now - card["since"], recovered=True)
                enqueue(entry, "resolved", body, ingest_message(cfg["host"], key, card["shown"], card["since"], now, "resolved", text=body), card["since"])
            continue
        if entry["fails"] == 0:
            entry["since"] = now
            entry["repeats"] = 0
        entry["fails"] += 1
        if reported and key.startswith("unit:"):
            entry["observed"] = getattr(detail, "observed", scan_start)
        entry["repeats"] = entry.get("repeats", 0) + 1 if detail == entry.get("detail") else 1
        entry["detail"] = detail
        # The autoscaler has already waited five minutes before it reports a PC wait.
        threshold = 1 if key in IMMEDIATE_KEYS else cfg["failuresBeforeAlert"]
        if card is None:
            if entry["fails"] >= threshold:
                body = block(cfg["host"], key, detail, now - entry["since"])
                entry["card"] = {"since": entry["since"], "shown": detail, "notified": now}
                enqueue(entry, "opened", body, ingest_message(cfg["host"], key, detail, entry["since"], now, "opened", text=body), entry["since"], oneshot=key == WSL_PENDING_KEY)
            continue
        if key in NO_REPEAT_KEYS:
            continue
        changed = detail != card["shown"] and entry["repeats"] >= cfg["failuresBeforeAlert"]
        if not changed and now - card["notified"] < cfg["reminderSeconds"]:
            continue
        queue = entry.get("queue", [])
        # A newer reminder replaces one still waiting behind the head (the head may already be at the admin): a long
        # outage of the admin does not pile up one per change.
        # (one that was in a request may already show at the admin, so it stays and is followed)
        superseded = queue.pop() if len(queue) > 1 and queue[-1]["phase"] == "ongoing" and not queue[-1].get("attempted") else None
        # What the admin showed before the replaced reminders: the card as it stood when the first of them was planned.
        before = superseded["before"] if superseded else card["shown"]
        previous = before if detail != before else None
        elapsed = now - card["since"]
        body = block(cfg["host"], key, detail, elapsed, reminder=True, previous=previous)
        message = ingest_message(cfg["host"], key, detail, card["since"], now, "ongoing", previous, text=body, marker=now)
        enqueue(entry, "ongoing", body, message, card["since"], previous, before)
        card["shown"], card["notified"] = detail, now
    # Everything planned goes out, in order within a check, whether or not this scan saw it: the checks take turns,
    # starting after the one served last, so none holds the others back from a batch, which the ingest admits in order.
    cursor = state.get("cursor", "")
    queued = [key for key in sorted(checks) if checks[key].get("queue")]
    lanes = [(checks[key], checks[key]["queue"]) for key in [k for k in queued if k > cursor] + [k for k in queued if k <= cursor]]
    for depth in range(ATTEMPT_PREFIX):
        for entry, queue in lanes:
            if depth < len(queue):
                changes.append((queue[depth]["body"], entry, True, queue[depth]["message"]))
    return changes


# ---- delivery ---------------------------------------------------------------


class Ingest:
    """Posts messages to the admin's notify ingest (`socle.ingest/v1`, payload schema 2), signed with this machine's key."""

    def __init__(self, endpoint, key_id, key_pem, floor=0, persist=lambda stamp: None):
        from cryptography.hazmat.primitives.serialization import load_pem_private_key

        if not re.fullmatch(r"[a-z0-9-]{1,32}", key_id) or not endpoint.startswith("https://"):
            raise ValueError("unexpected endpoint or key id")
        self.endpoint, self.key_id = endpoint, key_id
        self.key = load_pem_private_key(key_pem, None)
        # The last timestamp used, kept across runs (`persist` stores it before the request goes out): a restart or a
        # clock set back must not repeat one, which the admin refuses as a replay.
        self.stamp, self.persist = floor, persist

    def post(self, schema, messages):
        body = json.dumps({"schema": schema, "messages": messages}, separators=(",", ":")).encode()
        # Strictly increasing: the admin refuses a repeated timestamp as a replay.
        self.stamp = max(int(time.time()), self.stamp + 1)
        self.persist(self.stamp)
        signature = self.key.sign(f"socle.ingest/v1\n{self.endpoint}\n{self.key_id}\n{self.stamp}\n".encode() + body)
        request = urllib.request.Request(
            self.endpoint,
            data=body,
            method="POST",
            headers={
                "content-type": "application/json",
                "content-length": str(len(body)),
                "x-socle-key": self.key_id,
                "x-socle-timestamp": str(self.stamp),
                "x-socle-signature": base64.b64encode(signature).decode(),
                "User-Agent": USER_AGENT,
            },
        )
        with urllib.request.urlopen(request, timeout=20):
            pass

    def send(self, text, messages):
        """Schema 2; an admin that answers 422 has not taken it yet: the same changes once as schema 1 (plain form)."""
        try:
            self.post(2, messages)
        except urllib.error.HTTPError as error:
            if error.code != 422:
                raise
            error.close()
            self.post(1, [schema1(message) for message in messages])


def schema1(message):
    """The plain form of a message for an admin that has not taken schema 2.

    There is no source header there, so the host leads the title, and the next step (the WSL wake instructions, the
    command to run) takes the last of the three lines.
    """
    alert = message.get("alert", {})
    plain_message = {k: v for k, v in message.items() if k != "alert"}
    host = alert.get("source", {}).get("host")
    if host:
        plain_message["title"] = plain(f"{host} \u00b7 {message['title']}", 80)
    step = alert.get("next")
    if step:
        action = f"{step['text']} Run: {step['command']}" if step.get("command") else step["text"]
        plain_message["lines"] = [*message.get("lines", [])[:2], plain(action, 200)]
    links = alert.get("links", [])
    if links:
        plain_message["link"] = {"label": links[0]["label"], "url": links[0]["url"]}
    return plain_message


def fit(changes):
    """The leading changes whose blocks fit one message, and its text.

    Those left out stay pending for a later scan; the message says how many.
    """
    taken, text = [], ""
    for index, (body, entry, alerting, message) in enumerate(changes):
        if len(taken) >= MAX_BATCH:
            break
        left = len(changes) - index - 1
        candidate = body if not text else text + "\n\n" + body
        reserve = len(f"\n\n\u2026and {left} more") if left else 0
        if len(candidate) + reserve > MESSAGE_LIMIT and taken:
            break
        text = candidate
        taken.append((body, entry, alerting, message))
    if len(text) > MESSAGE_LIMIT:
        text = text[: MESSAGE_LIMIT - 1] + "\u2026"
    more = len(changes) - len(taken)
    return taken, text + (f"\n\n\u2026and {more} more" if more else "")


# ---- one run ----------------------------------------------------------------


def run(cfg, state, sender, collector=collect, now=None, recovered=unit_recovered):
    """Advance `state` by one scan. `sender(text, messages)` raises when undelivered."""
    now = time.time() if now is None else now
    results, owned = collector(cfg)
    week = results.pop(WSL_PENDING_WEEK, None)
    frequent = week is not None and week > WSL_PENDING_PER_WEEK
    if frequent and WSL_PENDING_KEY in results:
        results[WSL_PENDING_KEY] = None
    changes = advance(state, results, owned, now, cfg, recovered)
    stamp = time.strftime("%G-W%V", time.gmtime(now))
    if frequent and time.gmtime(now).tm_wday == 0 and state.get("wslWeekly") != stamp:
        line = (
            f"\U0001f7e1 **{cfg['host']}** \u00b7 WSL CI wake: {week} outages in the last 7 days, more than two a day, "
            "so they come in this Monday line instead of one message each. Causes: "
            f"`journalctl --user -u {cfg['wslPending']['unit']} --grep '{cfg['wslPending']['line']}'`"
        )
        changes.append((line, {"weekly": stamp}, None, standalone_message(
            cfg["host"], "WSL CI wake: more than two outages a day",
            f"{week} outages in the last 7 days, so they come in this Monday line instead of one message each. "
            f"Causes: journalctl --user -u {cfg['wslPending']['unit']} --grep '{cfg['wslPending']['line']}'",
            "warning", f"wsl-pending-week:{stamp}")))
    status = 0
    if changes:
        sent = [t for t in state.get("sent", []) if now - t < 3600]
        state["sent"] = sent
        if len(sent) >= cfg["maxMessagesPerHour"]:
            print(f"rate limit: {len(changes)} change(s) deferred", file=sys.stderr)
        else:
            taken, text = fit(changes)
            # Marked before the request goes out (and stored with the timestamp floor, before it): from here on these
            # may be at the admin, which no scan may shed or replace.
            names = {id(entry): name for name, entry in state.get("checks", {}).items()}
            marked = []  # Only the marks this request adds are this request's to clear.
            for _, entry, queued, message in taken:
                if queued is None:
                    continue
                state["cursor"] = names[id(entry)]
                for item in entry["queue"]:
                    if item["message"] is message and not item.get("attempted"):
                        item["attempted"] = True
                        marked.append(item)
            try:
                sender(text, [message for _, _, _, message in taken][:MAX_BATCH])
            except (OSError, ValueError, KeyError, http.client.HTTPException) as error:
                # HTTPError is an OSError; the body can echo request data, so
                # only the class and status are logged.
                code = getattr(error, "code", "")
                print(f"send failed: {type(error).__name__} {code}", file=sys.stderr)
                if code in (401, 403, 409):
                    print("the admin refused the signature: this host's key is not registered, or its clock is off", file=sys.stderr)
                status = 1
                if isinstance(error, urllib.error.HTTPError) and 400 <= error.code < 500:
                    # Refused before anything was admitted: nothing of this request is at the admin. An earlier request
                    # that got no answer may be, and keeps its marks.
                    for item in marked:
                        item.pop("attempted", None)
            else:
                sent.append(now)
                for _, entry, queued, _ in taken:
                    if queued is None:
                        state["wslWeekly"] = entry["weekly"]
                        continue
                    # Accepted: the head of its queue, which is what was sent.
                    del entry["queue"][0]
                    if not entry["queue"]:
                        del entry["queue"]
    for key in [k for k, e in state.get("checks", {}).items() if "card" not in e and e["fails"] == 0 and not e.get("queue")]:
        del state["checks"][key]
    return status


def load_state(path):
    try:
        with open(path) as handle:
            return json.load(handle)
    except (OSError, ValueError):
        return {}


def save_state(path, state):
    temporary = path + ".tmp"
    with open(temporary, "w") as handle:
        json.dump(state, handle, indent=1, sort_keys=True)
    os.replace(temporary, path)


def main(argv):
    with open(argv[1]) as handle:
        cfg = json.load(handle)
    with open(os.path.join(os.environ["CREDENTIALS_DIRECTORY"], "private-key"), "rb") as handle:
        ingest = Ingest(cfg["endpoint"], cfg["keyId"], handle.read())
    path = os.path.join(os.environ["STATE_DIRECTORY"], "state.json")
    state = load_state(path)

    def persist(stamp):
        state["stamp"] = stamp
        save_state(path, state)

    ingest.stamp, ingest.persist = int(state.get("stamp", 0)), persist
    status = run(cfg, state, ingest.send)
    save_state(path, state)
    return status


if __name__ == "__main__":
    sys.exit(main(sys.argv))
