"""Observe the GitHub queue proxy and operate the restricted WSL toggle."""

import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

import yaml

REPO = "repos/tyrode-dev/myParcelle/actions"
MAX_GAP = 300
IDLE_SECONDS = 20 * 60
COOLDOWN_SECONDS = 15 * 60
STATUS = re.compile(r"WSL burst (on|off): (\d+) active slots; operator hold=(yes|no)")
WORKFLOW_EVENTS = {"pull_request", "merge_group"}
ACTIVE_RUNS = {"queued", "in_progress"}
ORIGINS = {
    "git@github.com:tyrode-dev/myParcelle.git",
    "https://github.com/tyrode-dev/myParcelle.git",
    "https://github.com/tyrode-dev/myParcelle",
}


def decide(previous, now, *, pool_on=False, held=False, slots=0, saturated=False,
           queued=False, idle=False, observed=True):
    """Return the next observation state and an optional fixed toggle command."""
    last_flip = previous.get("last_flip")
    if not 0 < now - previous.get("last", -MAX_GAP) <= MAX_GAP:
        previous = {}
    state = {"last": now, "pressure": 0, "idle_since": None, "last_flip": last_flip}
    if not observed:
        return state, None
    cooled = last_flip is None or now - last_flip >= COOLDOWN_SECONDS
    if not held and not pool_on and slots == 0 and saturated and queued:
        state["pressure"] = min(3, previous.get("pressure", 0) + 1)
        if cooled and state["pressure"] == 3:
            return state, "on"
    if pool_on and idle:
        since = previous.get("idle_since")
        state["idle_since"] = now if since is None else since
        if cooled and now - state["idle_since"] >= IDLE_SECONDS:
            return state, "off"
    return state, None


def occupancy(document, slots):
    runners = document["runners"]
    if document["total_count"] != len(runners):
        raise ValueError("runner inventory exceeds one page")
    dedicated = {}
    pc = {}
    for runner in runners:
        if runner["status"] != "online" or not any(
            label["name"] == "ci-shared" for label in runner["labels"]
        ):
            continue
        name = runner["name"]
        match = re.fullmatch(r"ci-01-([1-4])-\d+", name)
        group = dedicated
        if not match:
            match = re.fullmatch(r"wsl-merge-([1-4])-[\da-f-]+", name)
            group = pc
        if match:
            number = int(match[1])
            busy = runner["busy"]
            if number in group or type(busy) is not bool:
                raise ValueError("ambiguous runner occupancy")
            group[number] = busy
    return len(dedicated) == 4 and all(dedicated.values()), (
        slots > 0 and len(pc) == slots and not any(pc.values())
    )


def capture(*args, deadline=25):
    result = subprocess.run(args, check=True, capture_output=True, text=True, timeout=deadline)
    return result.stdout.strip()


def eligible_events(document):
    def shared(job):
        route = job.get("runs-on", "")
        if isinstance(route, str):
            labels = {route} | set(re.findall(r'"([a-z0-9-]+)"', route))
        elif isinstance(route, list):
            labels = set(route)
        else:
            return False
        permissions = job.get("permissions", document.get("permissions", {}))
        writes = permissions == "write-all" or (
            isinstance(permissions, dict) and "write" in permissions.values()
        )
        declarations = re.sub(r"\bsecrets\.GITHUB_TOKEN\b", "", json.dumps(job))
        return (
            "ci-shared" in labels and "ci-01-host" not in labels and not writes
            and "environment" not in job
            and not re.search(r'\bsecrets(?:\.|\s*\[)|"secrets"\s*:', declarations)
        )

    jobs = list(document["jobs"].values())
    shared_jobs = [job for job in jobs if shared(job)]
    if not shared_jobs:
        return set()
    offered = document["on"]
    events = {offered} if isinstance(offered, str) else set(offered)
    eligible = events & WORKFLOW_EVENTS
    if len(shared_jobs) == len(jobs) and "workflow_dispatch" in events:
        eligible.add("workflow_dispatch")
    return eligible


def workflow_catalog(checkout):
    def git(*args):
        return capture("git", "-C", str(checkout), *args)

    if git("config", "--get", "remote.origin.url") not in ORIGINS:
        raise ValueError("canonical myParcelle checkout has an unexpected origin")
    revision = git("rev-parse", "--verify", "refs/remotes/origin/main^{commit}")
    paths = git("ls-tree", "-r", "--name-only", revision, "--", ".github/workflows")
    catalog = {}
    for path in paths.splitlines():
        if not re.fullmatch(r"\.github/workflows/[a-zA-Z0-9_.-]+\.ya?ml", path):
            continue
        document = yaml.load(git("show", "--no-textconv", f"{revision}:{path}"), Loader=yaml.BaseLoader)
        events = eligible_events(document)
        if events:
            catalog[path] = events
    if not catalog:
        raise ValueError("trusted origin/main has no eligible workflow routes")
    return catalog


def has_backlog(document, catalog):
    return any(
        run["status"] in ACTIVE_RUNS
        and run["event"] in catalog.get(run["path"].partition("@")[0], ())
        for run in document["workflow_runs"]
    )


def api(path):
    return json.loads(capture("gh", "api", f"{REPO}/{path}"))


def ssh(verb, *, deadline=25):
    if verb not in {"on", "off", "status"}:
        raise ValueError("unexpected WSL toggle verb")
    identity = Path.home() / ".ssh/atyrode-wsl-ci-toggle"
    return capture(
        "ssh", "-F", "/dev/null", "-6", "-T", "-i", str(identity),
        "-o", "IdentitiesOnly=yes", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
        "-o", "GlobalKnownHostsFile=/dev/null", "-o", f"UserKnownHostsFile={identity}.known_hosts",
        "-o", "KexAlgorithms=curve25519-sha256", "-o", "ConnectTimeout=8",
        "wsl-ci-toggle@wsl.fleet", verb, deadline=deadline,
    )


def save(path, boot, state):
    temporary = path.with_suffix(".tmp")
    temporary.write_text(json.dumps({**state, "boot": boot}))
    temporary.replace(path)


def main():
    path = Path(os.environ["STATE_DIRECTORY"]) / "decision.json"
    boot = Path("/proc/sys/kernel/random/boot_id").read_text().strip()
    try:
        previous = json.loads(path.read_text())
        if previous.get("boot") != boot:
            previous = {}
    except (OSError, ValueError):
        previous = {}
    try:
        status = ssh("status")
        match = STATUS.fullmatch(status)
        if not match:
            raise ValueError(f"WSL status is unavailable: {status!r}")
        pool_on, slots, held = match[1] == "on", int(match[2]), match[3] == "yes"
        if not 0 <= slots <= 3:
            raise ValueError("WSL pool exceeds the three-slot authorization")
        saturated, idle = occupancy(api("runners?per_page=100"), slots)
        queued = False
        catalog = workflow_catalog(Path.home() / "myParcelle")
        if saturated and not pool_on and slots == 0 and not held:
            queued = has_backlog(api("runs?per_page=100"), catalog)
        now = time.monotonic()
        state, action = decide(previous, now, pool_on=pool_on, held=held, slots=slots,
                               saturated=saturated, queued=queued, idle=idle)
        idle_for = 0 if state["idle_since"] is None else int(now - state["idle_since"])
        print(f"{status}; saturated={saturated}; queued-proxy={queued}; "
              f"pressure-samples={state['pressure']}; idle-seconds={idle_for}; decision={action or 'wait'}", flush=True)
        if action:
            # A disconnected command may still finish on WSL. Commit the
            # cooldown before issuing it so an ambiguous result cannot flap.
            previous = {**state, "last_flip": now}
            save(path, boot, previous)
            print(ssh(action, deadline=900), flush=True)
            state = decide(previous, time.monotonic(), observed=False)[0]
        save(path, boot, state)
    except (AttributeError, KeyError, OSError, TypeError, ValueError, subprocess.SubprocessError, yaml.YAMLError) as error:
        print(f"decision=wait; observation or toggle failed: {error}", file=sys.stderr)
        save(path, boot, decide(previous, time.monotonic(), observed=False)[0])
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
