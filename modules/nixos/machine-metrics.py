"""One minute of this machine, signed and posted to the admin's machines page (admin.tyrode.dev/machines).

Reads /proc, statvfs, systemd's runner units, nvidia-smi when present and, on dev-01, the CI-status relay's own snapshot
file; never a command line, an environment or a file's content beyond those. CPU shares and rates are deltas against the
previous run's counters, kept in the state directory, so they cover the whole minute rather than an instant.

Usage: machine-metrics CONFIG.json            collect, sign and post one sample
       machine-metrics CONFIG.json --dry-run  collect and print the sample, post nothing
"""

import base64
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import time
import urllib.request

PROC = Path("/proc")
TICKS = os.sysconf("SC_CLK_TCK")
PAGE = os.sysconf("SC_PAGE_SIZE")
TOP = 5
MAX_DISKS = 8
# Real filesystems only: no overlay, tmpfs, proc, cgroup, 9p (WSL's Windows drives) or network mounts.
DISK_TYPES = {"ext4", "ext3", "xfs", "btrfs", "zfs", "f2fs", "bcachefs"}
# Traffic of the machine's own links: bridges, veths, WireGuard and the like would count the same bytes twice.
SKIP_LINKS = re.compile(r"^(lo|veth|docker|br-|virbr|cni|flannel|wg|tun|tap|tailscale|vnet|kube|fleet|mpreview-)")
UNIT_STATES = {"active", "activating", "deactivating", "reloading", "inactive", "failed"}
SLOT = re.compile(r"[-@]([0-9]{1,2})\.service$")
RELAY_MAX_BYTES = 8 * 2**20
KEY_ID = re.compile(r"^[a-z0-9-]{1,32}$")


def label(text):
    """Printable ASCII without markup, at most 96 characters: what the admin accepts as a name."""
    clean = re.sub(r"[^\x20-\x7e]|[<>]", "?", text).strip()[:96]
    return clean or "?"


def read_cpu():
    fields = [int(value) for value in Path("/proc/stat").read_text().split("\n", 1)[0].split()[1:9]]
    return sum(fields), fields[3] + fields[4]


def read_memory():
    values = {}
    for line in Path("/proc/meminfo").read_text().splitlines():
        name, _, rest = line.partition(":")
        values[name] = int(rest.split()[0]) * 1024
    return {
        "totalBytes": values["MemTotal"],
        "availableBytes": min(values["MemAvailable"], values["MemTotal"]),
        "swapTotalBytes": values["SwapTotal"],
        "swapFreeBytes": min(values["SwapFree"], values["SwapTotal"]),
    }


def read_disks():
    disks, devices = [], set()
    for line in Path("/proc/self/mountinfo").read_text().splitlines():
        before, _, after = line.partition(" - ")
        mount, fstype = before.split()[4].replace("\\040", " "), after.split()[0]
        if fstype not in DISK_TYPES:
            continue
        try:
            device = os.stat(mount).st_dev
            stats = os.statvfs(mount)
        except OSError:
            continue
        if device in devices or stats.f_blocks == 0:
            continue
        devices.add(device)
        total = stats.f_blocks * stats.f_frsize
        disks.append({
            "mount": label(mount),
            "totalBytes": total,
            "usedBytes": min(total, (stats.f_blocks - stats.f_bfree) * stats.f_frsize),
            "availableBytes": stats.f_bavail * stats.f_frsize,
        })
    return sorted(disks, key=lambda disk: (disk["mount"] != "/", disk["mount"]))[:MAX_DISKS]


def read_network():
    rx = tx = 0
    for line in Path("/proc/net/dev").read_text().splitlines()[2:]:
        name, _, rest = line.partition(":")
        if SKIP_LINKS.match(name.strip()):
            continue
        fields = rest.split()
        rx, tx = rx + int(fields[0]), tx + int(fields[8])
    return rx, tx


def parse_stat(raw):
    """[start time, cpu ticks, rss bytes, name] from a /proc/<pid>/stat line. A process name is bytes, not necessarily
    UTF-8, and may hold parentheses: it runs from the first `(` to the last `)`."""
    text = raw.decode("utf-8", "replace")
    name, rest = text[text.index("(") + 1:text.rindex(")")], text[text.rindex(")") + 2:].split()
    # Fields after the name, from 3 (state): utime is 14, stime 15, starttime 22, rss 24.
    return [rest[19], int(rest[11]) + int(rest[12]), int(rest[21]) * PAGE, label(name)]


def read_processes():
    """{pid: [start time, cpu ticks, rss bytes, name]} of every process readable now."""
    processes = {}
    for entry in PROC.iterdir():
        if not entry.name.isdigit():
            continue
        try:
            processes[entry.name] = parse_stat((entry / "stat").read_bytes())
        except (OSError, ValueError, IndexError):
            continue
    return processes


def group_processes(now, before, interval):
    """The top groups by CPU and by memory, grouped by short name. A process's CPU is its ticks since the previous run
    (a process that started since counts from its start); without a previous run the CPU share is unknown."""
    groups = {}
    for pid, (start, ticks, rss, name) in now.items():
        group = groups.setdefault(name, {"name": name, "count": 0, "cpuPct": None if interval is None else 0.0, "rssBytes": 0})
        group["count"] += 1
        group["rssBytes"] += rss
        if interval is not None:
            previous = before.get(pid)
            spent = ticks - previous[1] if previous and previous[0] == start else ticks
            group["cpuPct"] += max(0, spent) / TICKS / interval * 100
    for group in groups.values():
        if group["cpuPct"] is not None:
            group["cpuPct"] = round(min(group["cpuPct"], 100 * 1024), 1)
    values = list(groups.values())
    by_cpu = sorted(values, key=lambda group: group["cpuPct"] or 0, reverse=True)[:TOP] if interval is not None else []
    by_memory = sorted(values, key=lambda group: group["rssBytes"], reverse=True)[:TOP]
    return {"cpu": by_cpu, "memory": by_memory}


def read_gpus(command):
    if command is None:
        return []
    try:
        output = subprocess.run(
            [command, "--query-gpu=name,utilization.gpu,memory.used,memory.total", "--format=csv,noheader,nounits"],
            capture_output=True, text=True, timeout=10, check=True,
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return []
    gpus = []
    for line in output.strip().splitlines()[:8]:
        try:
            name, util, used, total = (part.strip() for part in line.split(","))
            gpus.append({
                "name": label(name), "utilPct": min(100, max(0, float(util))),
                "memoryUsedBytes": int(float(used) * 2**20), "memoryTotalBytes": int(float(total) * 2**20),
            })
        except ValueError:
            continue
    return gpus


def read_runners(patterns):
    if not patterns:
        return []
    output = subprocess.run(
        ["systemctl", "list-units", "--all", "--plain", "--no-legend", "--no-pager", "--full", "--type=service", *patterns],
        capture_output=True, text=True, timeout=20, check=True,
    ).stdout
    runners = []
    for line in output.splitlines():
        fields = line.split()
        slot = SLOT.search(fields[0]) if len(fields) >= 3 else None
        if slot and fields[2] in UNIT_STATES:
            runners.append({"unit": label(fields[0].removesuffix(".service")), "slot": int(slot[1]), "state": fields[2]})
    return sorted(runners, key=lambda runner: (runner["slot"], runner["unit"]))[:32]


def read_relay(path):
    """Counts from dev-01's CI-status relay snapshot (myParcelle scripts/ci/status-model.ts); None when absent or not
    readable as one. Read with the snapshot owner's own rights (the unit's user), never through a link, from a regular
    file of at most RELAY_MAX_BYTES; only counts and a UTC instant leave it."""
    if path is None:
        return None
    try:
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(descriptor, "rb") as file:
            stats = os.fstat(file.fileno())
            if not stat.S_ISREG(stats.st_mode) or stats.st_size > RELAY_MAX_BYTES:
                raise ValueError("not a regular file within the size bound")
            snapshot = json.loads(file.read(RELAY_MAX_BYTES + 1))
        generated = datetime.fromisoformat(str(snapshot["generatedAt"]).replace("Z", "+00:00"))
        if generated.tzinfo is None:
            raise ValueError("generatedAt has no offset")
        generated_at = generated.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        pulls, runs = snapshot["pullRequests"], snapshot["runs"]
        live = [pull for pull in pulls if not pull.get("isDraft")]
        return {
            "generatedAt": generated_at,
            "open": len(pulls),
            "draft": len(pulls) - len(live),
            "ready": sum(pull.get("verdict") == "passing" for pull in live),
            "failing": sum(pull.get("verdict") == "failing" for pull in live),
            "pending": sum(pull.get("verdict") == "pending" for pull in live),
            "mergeQueue": sum(pull.get("queue") is not None for pull in pulls),
            "runsQueued": sum(run.get("status") in ("queued", "pending", "waiting", "requested") for run in runs),
            "runsInProgress": sum(run.get("status") == "in_progress" for run in runs),
        }
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as error:
        print(f"relay snapshot not read: {type(error).__name__}", file=sys.stderr)
        return None


def collect(config, state):
    """The sample, and the counters the next run measures from."""
    boot = Path("/proc/sys/kernel/random/boot_id").read_text().strip()
    uptime = float(Path("/proc/uptime").read_text().split()[0])
    cpu, network, processes = read_cpu(), read_network(), read_processes()
    previous = state.get("counters") if state.get("boot") == boot else None
    interval = uptime - previous["uptime"] if previous else None
    # A previous run more than ten minutes ago (the machine slept, the timer stopped) measures nothing useful.
    if interval is not None and not 0 < interval <= 600:
        interval, previous = None, None
    cpu_pct = net = None
    if previous:
        total, idle = cpu[0] - previous["cpu"][0], cpu[1] - previous["cpu"][1]
        cpu_pct = round(min(100, max(0, 100 * (1 - idle / total))), 1) if total > 0 else None
        rx, tx = network[0] - previous["network"][0], network[1] - previous["network"][1]
        net = {"rxBytesPerS": round(rx / interval, 1), "txBytesPerS": round(tx / interval, 1)} if rx >= 0 and tx >= 0 else None
    sample = {
        "schema": 1,
        "host": config["host"],
        "collectedAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "intervalS": None if interval is None else round(interval, 1),
        "cpu": {"pct": cpu_pct, "cores": os.cpu_count() or 1},
        "load": [round(value, 2) for value in os.getloadavg()],
        "memory": read_memory(),
        "disks": read_disks(),
        "network": net,
        "gpus": read_gpus(config.get("nvidiaSmi")),
        "processes": group_processes(processes, (previous or {}).get("processes", {}), interval),
        "runners": read_runners(config.get("runnerUnits", [])),
        "relay": read_relay(config.get("relayStatus")),
    }
    counters = {"uptime": uptime, "cpu": list(cpu), "network": list(network),
                "processes": {pid: values[:2] for pid, values in processes.items()}}
    return sample, {"boot": boot, "counters": counters}


def post(config, payload, last_stamp):
    """POST the sample signed (socle.ingest/v1); the timestamp used. Raises on any failure."""
    from cryptography.hazmat.primitives.serialization import load_pem_private_key
    url, key_id = config["endpoint"], config["keyId"]
    if not KEY_ID.fullmatch(key_id) or not url.startswith("https://"):
        raise ValueError("unexpected endpoint or key id")
    key = load_pem_private_key(Path(config["signingKeyFile"]).read_bytes(), None)
    body = json.dumps(payload, separators=(",", ":")).encode()
    # Strictly increasing per key: the admin refuses a repeated timestamp as a replay.
    stamp = max(int(time.time()), last_stamp + 1)
    signature = key.sign(f"socle.ingest/v1\n{url}\n{key_id}\n{stamp}\n".encode() + body)
    request = urllib.request.Request(url, data=body, method="POST", headers={
        "content-type": "application/json", "content-length": str(len(body)), "x-socle-key": key_id,
        "x-socle-timestamp": str(stamp), "x-socle-signature": base64.b64encode(signature).decode(),
    })
    with urllib.request.urlopen(request, timeout=20):
        pass
    return stamp


def main(argv):
    config = json.loads(Path(argv[1]).read_text())
    dry_run = argv[2:] == ["--dry-run"]
    state_path = Path(os.environ.get("STATE_DIRECTORY", "/var/lib/machine-metrics")) / "state.json"
    try:
        state = json.loads(state_path.read_text())
    except (OSError, ValueError):
        state = {}
    sample, kept = collect(config, state)
    if dry_run:
        print(json.dumps(sample, indent=2))
        return 0
    stamp = state.get("stamp", 0)
    try:
        stamp = post(config, sample, stamp)
    except Exception as error:  # noqa: BLE001 - a lost minute is visible on the page; the next run sends again
        # The type and an HTTP status only: never the server's text, nor anything of the key.
        print(f"sample not sent: {type(error).__name__} {getattr(error, 'code', '')}".rstrip(), file=sys.stderr)
    temporary = state_path.with_suffix(".tmp")
    temporary.write_text(json.dumps({**kept, "stamp": stamp}))
    temporary.replace(state_path)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
