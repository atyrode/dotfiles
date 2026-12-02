"""Operator alerts: one scan of this machine's health, one Discord DM at most.

Run by a systemd timer (modules/nixos/operator-alerts.nix); there is no
daemon. Each run collects check results, advances the debounce state kept in
the state directory, and sends the changes to the operator as a single direct
message from the operator's own bot: create the DM channel, post the message.

A check alerts after two consecutive failures and sends one "recovered" when
it passes again. An alert that stays open is repeated daily. The credential is
a JSON file read from the systemd credential directory, never from argv.
State only moves to "alerting" or "recovered" once the DM was accepted, so a
Discord outage or the rate limit defers a message instead of losing it.

Usage: operator-alerts CONFIG.json
"""

import json
import os
import pwd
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


def systemctl_failed(extra, ignore):
    """Failed units of one manager, as {unit: detail}."""
    out = subprocess.run(
        ["systemctl", *extra, "list-units", "--failed", "--plain", "--no-legend", "--no-pager", "--full"],
        capture_output=True,
        text=True,
        timeout=30,
        check=True,
    ).stdout
    units = {}
    for line in out.splitlines():
        fields = line.split(None, 4)
        if fields and fields[0] not in ignore:
            units[fields[0]] = " ".join(fields[1:4])
    return units


def check_system_units(cfg):
    key = "units:system"
    try:
        failed = systemctl_failed([], cfg["ignoreUnits"])
    except (OSError, subprocess.SubprocessError) as error:
        return {key: f"cannot list failed system units ({type(error).__name__})"}, []
    results = {key: None}
    results.update({f"unit:system:{unit}": f"failed ({detail})" for unit, detail in failed.items()})
    return results, ["unit:system:"]


def user_managers():
    """(name, uid) of every user with a running systemd user manager."""
    managers = []
    try:
        entries = sorted(os.listdir("/run/user"))
    except OSError:
        return managers
    for entry in entries:
        if entry.isdigit() and os.path.exists(f"/run/user/{entry}/systemd/private"):
            try:
                managers.append(pwd.getpwuid(int(entry)).pw_name)
            except KeyError:
                pass
    return managers


def check_user_units(cfg):
    results, owned = {}, []
    for name in user_managers():
        probe = f"units:user:{name}"
        try:
            failed = systemctl_failed(["--user", f"--machine={name}@.host"], cfg["ignoreUnits"])
        except (OSError, subprocess.SubprocessError) as error:
            results[probe] = f"cannot list failed user units of {name} ({type(error).__name__})"
            continue
        results[probe] = None
        for unit, detail in failed.items():
            results[f"unit:user:{name}:{unit}"] = f"failed ({detail})"
        owned.append(f"unit:user:{name}:")
    return results, owned


def check_http(cfg):
    results = {}
    for site in cfg["urls"]:
        key = f"http:{site['name']}"
        request = urllib.request.Request(site["url"], headers={"User-Agent": USER_AGENT})
        try:
            with urllib.request.urlopen(request, timeout=20) as response:
                results[key] = None if 200 <= response.status < 400 else f"HTTP {response.status}"
        except urllib.error.HTTPError as error:
            results[key] = f"HTTP {error.code}"
        except (OSError, ValueError) as error:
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


COLLECTORS = (check_system_units, check_user_units, check_http, check_peers)


def collect(cfg):
    results, owned = {}, []
    for collector in COLLECTORS:
        got, prefixes = collector(cfg)
        results.update(got)
        owned += prefixes
    return results, owned


# ---- debounce ---------------------------------------------------------------


def advance(state, results, owned, now, cfg):
    """Update counters in place; return (messages, commit) for the DM.

    A recorded key under an `owned` prefix that the run no longer reports has
    passed. Any other recorded key the run did not report (its probe could not
    run) is left as it was.
    """
    checks = state.setdefault("checks", {})
    messages, commits = [], []
    for key in sorted(set(checks) | set(results)):
        if key in results:
            detail = results[key]
        elif any(key.startswith(prefix) for prefix in owned):
            detail = None
        else:
            continue
        entry = checks.setdefault(key, {"fails": 0, "alerting": False, "notified": 0})
        if detail is None:
            entry["fails"] = 0
            if entry["alerting"]:
                messages.append(f"recovered: {key}")
                commits.append((entry, False))
            continue
        entry["fails"] += 1
        entry["detail"] = detail
        if entry["fails"] >= cfg["failuresBeforeAlert"] and not entry["alerting"]:
            messages.append(f"FAILING: {key}: {detail}")
            commits.append((entry, True))
        elif entry["alerting"] and now - entry["notified"] >= cfg["reminderSeconds"]:
            messages.append(f"still failing: {key}: {detail}")
            commits.append((entry, True))
    return messages, commits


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

    def send(self, channel, text):
        """Post `text`; `channel` is the cached DM channel id or None.

        Returns the channel id. The DM channel is created on first use and
        recreated when Discord no longer accepts the cached one.
        """
        for attempt in (0, 1):
            if channel is None:
                channel = self.call("/users/@me/channels", {"recipient_id": self.user})["id"]
            try:
                self.call(f"/channels/{channel}/messages", {"content": text})
                return channel
            except urllib.error.HTTPError as error:
                if error.code not in (403, 404) or attempt:
                    raise
                channel = None
        raise AssertionError("unreachable")


def compose(host, messages):
    text = f"[{host}]\n" + "\n".join(messages)
    return text if len(text) <= MESSAGE_LIMIT else text[:MESSAGE_LIMIT] + "\n[truncated]"


# ---- one run ----------------------------------------------------------------


def run(cfg, state, sender, collector=collect, now=None):
    """Advance `state` by one scan. `sender(channel, text) -> channel` or raises."""
    now = time.time() if now is None else now
    results, owned = collector(cfg)
    messages, commits = advance(state, results, owned, now, cfg)
    status = 0
    if messages:
        sent = [t for t in state.get("sent", []) if now - t < 3600]
        state["sent"] = sent
        if len(sent) >= cfg["maxMessagesPerHour"]:
            print(f"rate limit: {len(messages)} change(s) deferred", file=sys.stderr)
        else:
            try:
                state["channel"] = sender(state.get("channel"), compose(cfg["host"], messages))
            except (OSError, ValueError, KeyError) as error:
                # HTTPError is an OSError; the body can echo request data, so
                # only the class and status are logged.
                print(f"send failed: {type(error).__name__} {getattr(error, 'code', '')}", file=sys.stderr)
                status = 1
            else:
                sent.append(now)
                for entry, alerting in commits:
                    entry["alerting"] = alerting
                    entry["notified"] = now
                    if not alerting:
                        entry.pop("detail", None)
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
