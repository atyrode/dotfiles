"""Publish one aggregate from the running ovnfs daemon, never a checkout list."""

from datetime import datetime, timedelta, timezone
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile


def unique_fields(pairs):
    fields = dict(pairs)
    if len(fields) != len(pairs):
        raise ValueError
    return fields


def timestamp(value):
    # Go time.Time uses RFC3339 with up to nine fractional digits.
    if not isinstance(value, str) or not re.fullmatch(
        r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}"
        r"(?:\.[0-9]{1,9})?(?:Z|[+-][0-9]{2}:[0-9]{2})", value
    ):
        raise ValueError
    return datetime.fromisoformat(value)


def idle_count(raw, now):
    # The pinned client's LsReply always includes both arrays, even when
    # empty. A partial reply must not clear an existing episode.
    listing = json.loads(raw, object_pairs_hook=unique_fields)
    if not isinstance(listing, dict) or listing.keys() != {"checkouts", "snapshots"}:
        raise ValueError
    if not all(isinstance(rows, list) for rows in listing.values()):
        raise ValueError

    ids, names = set(), set()
    cutoff = now - timedelta(hours=24)
    for row in listing["checkouts"]:
        if not isinstance(row, dict) or not all(
            isinstance(row.get(key), str) and row[key].strip() for key in ("id", "name", "path", "base")
        ):
            raise ValueError
        if (
            row["id"] in ids or row["name"] in names
            or not isinstance(row.get("source"), str)  # may be empty for an attachment
            or not isinstance(row.get("git"), bool) or not isinstance(row.get("dirty"), bool)
            or not timestamp(row.get("created")) <= timestamp(row.get("touched")) <= cutoff
        ):
            raise ValueError
        ids.add(row["id"])
        names.add(row["name"])

    # Snapshots, including those whose original checkout is gone, never count.
    for row in listing["snapshots"]:
        if not isinstance(row, dict) or not all(
            isinstance(row.get(key), str) and row[key].strip() for key in ("id", "checkout")
        ):
            raise ValueError
        timestamp(row.get("created"))
        if not isinstance(row.get("orphan", False), bool):
            raise ValueError
        if not row.get("orphan") and row["checkout"] not in names:
            raise ValueError
    return len(ids)


def next_episode(receipt, now, idle):
    try:
        info = receipt.lstat()
    except FileNotFoundError:
        return now if idle else None
    if (
        not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid()
        or info.st_mode & 0o077 or info.st_nlink != 1
    ):
        raise ValueError
    if not idle:
        return None
    if info.st_size > 1024:
        raise ValueError
    data = json.loads(receipt.read_bytes(), object_pairs_hook=unique_fields)
    if not isinstance(data, dict) or data.keys() != {"observedAt", "idleCount", "episode"}:
        raise ValueError
    observed, count, episode = data["observedAt"], data["idleCount"], data["episode"]
    if type(observed) is not int or not 0 < observed <= now or type(count) is not int or count < 0:
        raise ValueError
    if count == 0 and episode is None:
        return now
    if count > 0 and type(episode) is int and 0 < episode <= observed:
        return episode
    raise ValueError


def publish(state, now, count):
    directory = state / "atyrode" / "ovnfs"
    for path in (directory.parent, directory):
        path.mkdir(mode=0o700, parents=True, exist_ok=True)
        info = path.lstat()
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o022:
            raise ValueError
    if stat.S_IMODE(info.st_mode) != 0o700:
        directory.chmod(0o700)
    receipt = directory / "idle.json"
    # Freshness limits display, not continuity. Even after an outage, only a
    # successful empty observation ends an episode.
    episode = next_episode(receipt, now, count > 0)
    data = {"observedAt": now, "idleCount": count, "episode": episode}
    temporary = tempfile.NamedTemporaryFile(mode="w", dir=directory, delete=False)
    try:
        with temporary:
            json.dump(data, temporary)
        os.replace(temporary.name, receipt)
    finally:
        Path(temporary.name).unlink(missing_ok=True)


def main():
    os.umask(0o077)
    home = Path(os.environ["HOME"])
    state = Path(os.environ.get("XDG_STATE_HOME", ""))
    if not state.is_absolute():
        state = home / ".local/state"
    # No inherited private-daemon overrides. --no-diff would *compute* diffs;
    # the idle selector alone uses the daemon's last-write metadata.
    result = subprocess.run(
        [sys.argv[1], "--json", "ls", "--idle", "24h"],
        env={"HOME": str(home), "XDG_STATE_HOME": str(state), "OVNFS_NO_AUTOSTART": "1"},
        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=15,
    )
    if result.returncode == 0:
        now = datetime.now(timezone.utc)
        publish(state, int(now.timestamp()), idle_count(result.stdout, now))


if __name__ == "__main__":
    try:
        main()
    except (subprocess.TimeoutExpired, ValueError, RecursionError):
        # Unavailable or unreadable is unknown, not zero. Never log the reply.
        pass
    except OSError:
        sys.exit("Could not record ovnfs checkout activity")
