"""Operator alerts: one scan of this machine's health, one Discord DM at most.

Run by a systemd timer (modules/nixos/operator-alerts.nix); there is no
daemon. Each run collects check results, advances the debounce state kept in
the state directory, and sends the changes to the operator as a single direct
message from the operator's own bot: create the DM channel (Discord returns the existing one), post the message.

A check alerts after two consecutive failures and sends one "recovered" when
it passes again. A failed unit that merely disappears from the failed list
passes only when systemd's journal records a real start of it after the moment
the failed list last showed it failing (or the unit or its account no longer
exists): a reload, re-exec or reset-failed during an activation clears the
failed state without running the unit. An alert that stays open is repeated
daily, and sent again early when its failure detail changes and the new detail
holds for as many consecutive runs as a new alert needs. The credential is
a JSON file read from the systemd credential directory, never from argv.
State only moves to "alerting" or "recovered" once the DM was accepted, so a
Discord outage or the rate limit defers a message instead of losing it.

Usage: operator-alerts CONFIG.json
"""

import ctypes
import errno
import http.client
import json
import os
import pwd
import re
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request

API = "https://discord.com/api/v10"
USER_AGENT = "DiscordBot (https://github.com/atyrode/dotfiles, 1)"
MESSAGE_LIMIT = 1900  # Discord refuses content over 2000 characters.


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
        return {}, []  # Unreachable is not a recovery. No SSH or remote log goes to Discord.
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
    check_fleet_enrollment,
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
        return f"\U0001f7e2 **{host}** \u00b7 {subject} recovered\nWas failing for {duration(seconds)}"
    lines = [f"\U0001f534 **{host}** \u00b7 {title}"]
    if state:
        lines.append(state)
    if reminder or state is None:
        lines.append(f"Failing for {duration(seconds)}")
    if previous is not None:
        lines.append(f"Previously: {describe(key, previous)[1]}")
    if hint:
        lines.append(f"Check: `{hint}`")
    if key == WSL_RECEIPT_KEY:
        lines.append("At the local WSL console, check the policy and receipt. If a new receipt is needed, run `sudo ci-burst attest`; keep intentional holds.")
    return "\n".join(lines)


def advance(state, results, owned, now, cfg, recovered=unit_recovered):
    """Update counters in place; return [(block, entry, alerting)] for the DM.

    A recorded key under an `owned` prefix that the run no longer reports has
    passed, except an alerting unit: a reload, re-exec or reset-failed clears
    its failed state without running it, so it stays failing, with its last
    detail, until `recovered(key, observed, deadline)` finds a run after the
    failed list last showed it. All of a scan's probes share one `deadline`;
    the least recently probed units go first, and one that ran into the deadline
    (`recovered` answers None) because earlier probes had used the budget goes
    first of all next scan, so a few that
    always time out cannot starve the rest; the units left over stay open. An alerting
    user unit whose manager is not running is left as it was, unless its
    account is confirmed removed, which ends it. Any other recorded key the run
    did not report (its probe could not run) is left as it was. `since` is the
    first failure of the current run of failures; entries from before it was
    kept fall back to when they alerted. `observed` is when the failed list
    last showed the failure, in microseconds; an alert from before it was kept
    takes this scan's start, whether or not the unit is listed, so only a run
    after the upgrade can close it. `probed` is when its recovery was last
    looked for.
    `shown` is the detail last delivered for an open alert and `repeats` the
    consecutive runs with the current detail: an open alert whose detail
    differs from `shown` for `failuresBeforeAlert` runs is sent again.
    """
    checks = state.setdefault("checks", {})
    changes = []
    deadline = time.monotonic() + RECOVERY_SECONDS
    scan_start = int(now * 1_000_000)

    def is_open_unit(key):
        return key.startswith("unit:") and key in checks and checks[key]["alerting"]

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
    for key in sorted((k for k in waiting if k not in removed and listed(k)), key=lambda k: (checks[k].get("probed", 0), k)):
        if time.monotonic() >= deadline:
            break
        full_budget = deadline - time.monotonic() >= PROBE_SECONDS
        answer = recovered(key, checks[key]["observed"], deadline)
        proven[key] = bool(answer)
        # None: it ran into the shared deadline. If earlier probes had used the budget up, that is their doing and it
        # goes first next scan; one that started with a full probe's worth and still overran is slow itself, and would
        # take every scan's budget if it went first each time.
        checks[key]["probed"] = 0 if answer is None and not full_budget else now
    for key in sorted(set(checks) | set(results)):
        reported = key in results
        entry = checks.get(key)
        if reported:
            detail = results[key]
        elif key in removed:
            detail = None
        elif is_open_unit(key) and listed(key):
            detail = None if proven.get(key) else entry.get("detail", "failed")
        elif listed(key) and not is_open_unit(key):
            detail = None
        else:
            continue
        entry = checks.setdefault(key, {"fails": 0, "alerting": False, "notified": 0})
        if "since" not in entry:
            entry["since"] = entry["notified"] if entry["alerting"] else now
        if detail is WSL_RECEIPT_CANCELLED:
            if entry["alerting"]:
                message = (
                    f"**{cfg['host']}** · The WSL CI receipt-blocked start or restore "
                    "was cancelled, not verified; a stop may still be in progress."
                )
                changes.append((message, entry, False))
            entry["fails"] = 0
            continue
        if detail is None:
            if entry["alerting"] and key == WSL_PENDING_KEY:
                # One message per outage: its end is not announced.
                entry["alerting"] = False
            elif entry["alerting"]:
                shown = entry.get("detail", "")
                changes.append((block(cfg["host"], key, shown, now - entry["since"], recovered=True), entry, False))
            entry["fails"] = 0
            continue
        if entry["fails"] == 0:
            entry["since"] = now
            entry["repeats"] = 0
        entry["fails"] += 1
        if reported and key.startswith("unit:"):
            entry["observed"] = getattr(detail, "observed", scan_start)
        if entry["alerting"]:
            # Open alerts from before `shown` was kept delivered their stored detail.
            entry.setdefault("shown", entry.get("detail", detail))
        entry["repeats"] = entry.get("repeats", 0) + 1 if detail == entry.get("detail") else 1
        entry["detail"] = detail
        elapsed = now - entry["since"]
        # The autoscaler has already waited five minutes before it reports a PC wait.
        threshold = 1 if key == WSL_PENDING_KEY else cfg["failuresBeforeAlert"]
        if entry["fails"] >= threshold and not entry["alerting"]:
            changes.append((block(cfg["host"], key, detail, elapsed), entry, True))
        elif not entry["alerting"] or key in (WSL_RECEIPT_KEY, WSL_PENDING_KEY):
            continue
        elif detail != entry["shown"] and entry["repeats"] >= cfg["failuresBeforeAlert"]:
            changes.append((block(cfg["host"], key, detail, elapsed, reminder=True, previous=entry["shown"]), entry, True))
        elif now - entry["notified"] >= cfg["reminderSeconds"]:
            changes.append((block(cfg["host"], key, detail, elapsed, reminder=True), entry, True))
    return changes


# ---- delivery ---------------------------------------------------------------


class Discord:
    def __init__(self, credentials):
        self.token = credentials["bot_token"]
        self.user = credentials["user_id"]

    def call(self, path, body):
        request = urllib.request.Request(
            API + path,
            data=json.dumps(body).encode(),
            headers={
                "Authorization": f"Bot {self.token}",
                "Content-Type": "application/json",
                "User-Agent": USER_AGENT,
            },
            method="POST",
        )
        with urllib.request.urlopen(request, timeout=20) as response:
            return json.load(response)

    def send(self, text):
        """Open the DM channel (Discord returns the existing one) and post."""
        channel = self.call("/users/@me/channels", {"recipient_id": self.user})["id"]
        self.call(f"/channels/{channel}/messages", {"content": text, "allowed_mentions": {"parse": []}})


def fit(changes):
    """The leading changes whose blocks fit one message, and its text.

    Those left out stay pending for a later scan; the message says how many.
    """
    taken, text = [], ""
    for index, (body, entry, alerting) in enumerate(changes):
        left = len(changes) - index - 1
        candidate = body if not text else text + "\n\n" + body
        reserve = len(f"\n\n\u2026and {left} more") if left else 0
        if len(candidate) + reserve > MESSAGE_LIMIT and taken:
            break
        text = candidate
        taken.append((body, entry, alerting))
    if len(text) > MESSAGE_LIMIT:
        text = text[: MESSAGE_LIMIT - 1] + "\u2026"
    more = len(changes) - len(taken)
    return taken, text + (f"\n\n\u2026and {more} more" if more else "")


# ---- one run ----------------------------------------------------------------


def run(cfg, state, sender, collector=collect, now=None, recovered=unit_recovered):
    """Advance `state` by one scan. `sender(text)` raises when undelivered."""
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
        changes.append((line, {"weekly": stamp}, None))
    status = 0
    if changes:
        sent = [t for t in state.get("sent", []) if now - t < 3600]
        state["sent"] = sent
        if len(sent) >= cfg["maxMessagesPerHour"]:
            print(f"rate limit: {len(changes)} change(s) deferred", file=sys.stderr)
        else:
            taken, text = fit(changes)
            try:
                sender(text)
            except (OSError, ValueError, KeyError, http.client.HTTPException) as error:
                # HTTPError is an OSError; the body can echo request data, so
                # only the class and status are logged.
                code = getattr(error, "code", "")
                print(f"send failed: {type(error).__name__} {code}", file=sys.stderr)
                if code == 403:
                    print(
                        "Discord refused the DM (50007): the user has not installed the app or "
                        "messaged it, shares no server with it, or blocks its DMs",
                        file=sys.stderr,
                    )
                status = 1
            else:
                sent.append(now)
                for _, entry, alerting in taken:
                    if alerting is None:
                        state["wslWeekly"] = entry["weekly"]
                        continue
                    entry["alerting"] = alerting
                    entry["notified"] = now
                    if alerting:
                        entry["shown"] = entry["detail"]
                    else:
                        for field in ("detail", "since", "observed", "probed", "shown", "repeats"):
                            entry.pop(field, None)
    for key in [k for k, e in state.get("checks", {}).items() if not e["alerting"] and e["fails"] == 0]:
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
    with open(os.path.join(os.environ["CREDENTIALS_DIRECTORY"], "discord.json")) as handle:
        discord = Discord(json.load(handle))
    path = os.path.join(os.environ["STATE_DIRECTORY"], "state.json")
    state = load_state(path)
    status = run(cfg, state, discord.send)
    save_state(path, state)
    return status


if __name__ == "__main__":
    sys.exit(main(sys.argv))
