"""The CI hosts' admission drain with the registrar on (modules/nixos/myparcelle-ci-drain-registrar.bash)
against a fake registrar command (./ci-host-drain-registrar-fake.py) and the fake systemctl of
./ci-host-drain-systemctl.py: the drain reads runners with `list` and removes them with `delete ID`,
and nothing else; an unreachable registrar makes `on` exit 75 before any change, a refusing one exit 2,
and one that goes away midway leaves the slot running and the flag set.

    python3 ci-host-drain-registrar-test.py SCRIPT ROOT
"""

import json
import os
import shutil
import subprocess
import sys

SCRIPT, ROOT = sys.argv[1], sys.argv[2]
SLOTS = range(1, 7)
FLAG = f"{ROOT}/var/lib/myparcelle-ci-drain/drain"
KEY = f"{ROOT}/key"
FAKE = f"{ROOT}/fake"
REGISTRAR = f"{ROOT}/registrar"
runners = {}
state = {}


def reset():
    for directory in ("var", "run", "fake", "registrar", "logs"):
        shutil.rmtree(f"{ROOT}/{directory}", ignore_errors=True)
    for directory in ("logs", "var/lib", "run", "fake", "registrar"):
        os.makedirs(f"{ROOT}/{directory}")
    with open(KEY, "w") as f:
        f.write("not a key, only placed\n")
    runners.clear()
    state.clear()
    for slot in SLOTS:
        unit(slot, "inactive", "dead")
    save()


def save():
    with open(f"{REGISTRAR}/state.json", "w") as f:
        json.dump({"runners": runners, **state}, f)


def unit(slot, active, sub, runner=None, **extra):
    name = f"myparcelle-ci-runner-{slot}.service"
    with open(f"{FAKE}/{name}.json", "w") as f:
        json.dump({"ActiveState": active, "SubState": sub, **extra}, f)
    directory = f"{ROOT}/run/myparcelle-ci-runner-{slot}"
    os.makedirs(directory, exist_ok=True)
    if runner is not None:
        with open(f"{directory}/runner-id", "w") as f:
            f.write(f"{runner}\n")


def registered(slot, runner, delete, busy=False, **extra):
    unit(slot, "active", "running", runner=runner, **extra)
    runners[str(runner)] = {"name": f"ci-03-{slot}-1797521133", "busy": busy, "delete": delete}
    with open(f"{ROOT}/logs/{slot}", "w") as f:
        f.write("[RUNNER 2026-12-09 22:35:19Z INFO Runner] Listening for Jobs\n")


def run(*args):
    save()
    done = subprocess.run(
        [SCRIPT, *args], capture_output=True, text=True,
        env={"PATH": os.environ["PATH"], "FAKE_SYSTEMCTL": FAKE, "FAKE_REGISTRAR": REGISTRAR},
    )
    with open(f"{REGISTRAR}/state.json") as f:
        answered = json.load(f)
    runners.clear()
    runners.update(answered["runners"])
    return done.returncode, done.stdout, done.stderr


def verbs():
    path = f"{REGISTRAR}/calls.jsonl"
    if not os.path.exists(path):
        return []
    with open(path) as f:
        return [json.loads(line)["argv"] for line in f]


def stopped():
    path = f"{FAKE}/calls.jsonl"
    if not os.path.exists(path):
        return []
    with open(path) as f:
        return [int(c["argv"][-1].split("-")[-1].split(".")[0]) for c in map(json.loads, f) if c["argv"][0] == "stop"]


reset()

# --- on: an idle slot's runner is read (list), deleted and, once accepted, its slot stopped; a busy one is
# never deleted; and the registrar's two verbs are all the drain says.
registered(1, 101, [204])
registered(2, 102, [422], busy=True)
registered(6, 106, [204])
code, out, err = run("on")
assert code == 0, (code, out, err)
assert os.path.exists(FLAG) and stopped() == [1, 6], stopped()
assert {v[0] for v in verbs()} == {"list", "delete"}, verbs()
assert [v for v in verbs() if v[0] == "delete"] == [["delete", "101"], ["delete", "106"]], verbs()
assert "slot 1: runner 101 removed from GitHub; slot stopped" in out and "slot 2: running a job" in out, out
assert "drained:" in out and err == "", (out, err)
assert "102" in runners and "101" not in runners and "106" not in runners, runners

# --- on: what the registrar does not confirm is never guessed: left running, reported, nonzero.
reset()
registered(1, 101, [500])
registered(2, 102, [404])  # not "already gone": it also means a runner that is not the caller's
registered(3, 103, [422])
runners["103"]["busy_after"] = True  # a job arrived meanwhile
code, out, err = run("on")
assert code == 1 and stopped() == [], (code, out, err)
assert "slot 1: GitHub answered HTTP 500 removing runner 101" in err, err
assert "slot 2: GitHub answered HTTP 404 removing runner 102" in err, err
assert "slot 3: running a job (GitHub refused to remove runner 103, HTTP 422)" in out, out
assert "not drained: 2 slot(s)" in err and os.path.exists(FLAG), err

# A runner the registrar does not list is not read as idle.
reset()
registered(1, 101, [204])
del runners["101"]
code, out, err = run("on")
assert code == 1 and stopped() == [] and "slot 1: GitHub answered HTTP 404 reading runner 101" in err, (code, out, err)
assert [v[0] for v in verbs()].count("delete") == 0, verbs()

# --- on: an unreachable registrar is "registrar unreachable", exit 75, and nothing is changed: no flag, no
# slot stopped, no deletion, and it is the first thing asked.
reset()
registered(1, 101, [204])
state["down"] = True
code, out, err = run("on")
assert code == 75 and "registrar unreachable" in err, (code, out, err)
assert not os.path.exists(FLAG) and stopped() == [] and verbs() == [["list"]], (stopped(), verbs())
assert "101" in runners

# A registrar that refuses is not unreachable: refused before any change, exit 2.
reset()
registered(1, 101, [204])
state["refuse"] = True
code, out, err = run("on")
assert code == 2 and "registrar refused" in err, (code, out, err)
assert not os.path.exists(FLAG) and stopped() == [] and verbs() == [["list"]], verbs()

# No key placed: refused before any call.
reset()
registered(1, 101, [204])
os.unlink(KEY)
code, out, err = run("on")
assert code == 2 and f"{KEY} is not readable" in err and verbs() == [] and not os.path.exists(FLAG), (code, out, err)

# One that goes away after the first answer: nothing is guessed, the slot stays, the flag stays.
reset()
registered(1, 101, [204])
state["down_after"] = 2  # the preflight and the read of the runner; then nothing
code, out, err = run("on")
assert code == 1 and stopped() == [] and os.path.exists(FLAG), (code, out, err)
assert "slot 1: GitHub answered HTTP 000 removing runner 101" in err and "not drained" in err, err

# --- status reads `list`; an unreachable registrar degrades a slot's line, never the command.
reset()
registered(2, 102, [204], busy=True)
registered(3, 103, [204], busy=False)
code, out, err = run("status")
assert code == 0 and "slot 2: running-job" in out and "slot 3: idle-registered" in out, (code, out, err)
state["down"] = True
code, out, err = run("status")
assert code == 0 and "slot 2: other (GitHub answered HTTP 000 for runner 102)" in out, (code, out, err)

# --- off and wait ask the registrar nothing.
reset()
os.makedirs(os.path.dirname(FLAG), exist_ok=True)
open(FLAG, "w").close()
before = len(verbs())
assert run("wait", "--timeout", "1")[0] == 0
assert run("off")[0] == 0 and len(verbs()) == before, verbs()

# The help lists the exit status the registrar adds.
code, out, err = run("--help")
assert code == 0 and "75 `on` found the registrar unreachable" in out, (code, out, err)

print("ci-host-drain-registrar: ok")
