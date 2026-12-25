"""An ovnfs client for the checks: checkouts are directories of real Git
repositories, listed in one JSON file. Every state change of a checkout the
daemon would report through `touched` is the test's to make."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time

home = Path(os.environ["FAKE_OVNFS"])
state = home / "state.json"


def load():
    if state.exists():
        return json.loads(state.read_text())
    return {"checkouts": [], "snapshots": [], "next": 1}


def save(data):
    state.write_text(json.dumps(data))


def stamp():
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def git(path, *args):
    subprocess.run(["git", "-C", str(path), *args], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def option(args, name):
    return args[args.index(name) + 1]


def find(data, name):
    return next((row for row in data["checkouts"] if row["name"] == name), None)


def add(data, name, source, path):
    data["checkouts"].append(
        {"name": name, "id": f"ID-{name}-{data['next']}", "path": str(path), "source": source,
         "git": True, "created": stamp(), "touched": stamp()}
    )
    data["next"] += 1


verb, args = sys.argv[1], sys.argv[2:]
with open(home / "calls.log", "a") as log:
    log.write(" ".join(sys.argv[1:]) + "\n")
if verb == "status":
    sys.exit(0)
if verb == "new":
    # Slow enough that concurrent callers overlap, as a capture does.
    time.sleep(1)

lock = home / "lock"
while True:
    try:
        lock.mkdir()
        break
    except FileExistsError:
        time.sleep(0.01)
try:
    data = load()
    if verb == "ls":
        print(json.dumps({"checkouts": data["checkouts"], "snapshots": data["snapshots"]}))
    elif verb in ("new", "fork"):
        name = option(args, "--name")
        if find(data, name):
            sys.exit(f"exists: checkout {name} already exists")
        path = home / "co" / name
        if verb == "new":
            source = args[-1]
            subprocess.run(["git", "clone", "-q", source, str(path)], check=True)
            git(path, "remote", "set-url", "origin",
                subprocess.check_output(["git", "-C", source, "remote", "get-url", "origin"], text=True).strip())
            git(path, "fetch", "-q", source, "+refs/remotes/origin/*:refs/remotes/origin/*")
            git(path, "checkout", "-q", "--detach", option(args, "--rev"))
        else:
            parent = find(data, args[0])
            if not parent:
                sys.exit(f"not_found: no checkout {args[0]}")
            source = parent["source"]
            shutil.copytree(parent["path"], path, symlinks=True)
            data["snapshots"].append(
                {"id": f"s{data['next']}", "checkout": parent["name"], "created": stamp(),
                 "dependent_checkouts": [name]}
            )
        add(data, name, source, path)
        if verb == "new" and name.startswith("tpl-"):
            # A slow capture: the daemon records `created` first and `touched`
            # when the checkout is finished.
            data["checkouts"][-1]["touched"] = os.environ.get("FAKE_OVNFS_FINISHED") or data["checkouts"][-1]["touched"]
            # A template that is never clean, as some repositories leave a fresh checkout.
            if os.environ.get("FAKE_OVNFS_UNCLEAN"):
                (path / "stray").write_text("x")
        save(data)
        print(path)
    elif verb == "rm":
        name = args[-1]
        row = find(data, name)
        if not row:
            sys.exit(f"not_found: no checkout {name}")
        data["checkouts"].remove(row)
        for snapshot in data["snapshots"]:
            if name in snapshot.get("dependent_checkouts", []):
                snapshot["dependent_checkouts"].remove(name)
            if snapshot["checkout"] == name:
                snapshot["orphan"] = True
        shutil.rmtree(row["path"])
        save(data)
    elif verb == "drop":
        data["snapshots"] = [row for row in data["snapshots"] if row["id"] != args[0]]
        for snapshot in data["snapshots"]:
            if args[0] in snapshot.get("dependent_snapshots", []):
                snapshot["dependent_snapshots"].remove(args[0])
        save(data)
    else:
        sys.exit(f"unexpected ovnfs subcommand: {verb}")
finally:
    lock.rmdir()
