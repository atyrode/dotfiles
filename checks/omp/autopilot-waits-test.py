"""Exercise the autopilot check in a real OMP: who waits, what is said, and which agents may start agents."""

import json
from pathlib import Path
import sys
import tempfile
import time

from autopilot_fixture import PROVIDER, Session, package, put, require, wait_for


TOOLS = "bash,task,wait,write"
SETTINGS = {
    "tools": {"approvalMode": "yolo"},
    "task": {"crossInstance": False, "isolation": {"enabled": False}, "maxRecursionDepth": 2},
    "modelRoles": dict.fromkeys(("default", "task", "smol"), "autopilot-fixture/test"),
}
# Longer than a case takes; OMP ends it with the session.
LONG = ["bash", {"command": "sleep 90 &"}]
WAIT = ["wait", {}]
# OMP ends a wait without news after a few seconds, and an agent waits again.
WAITS = [LONG, *[WAIT] * 12]


def do(steps):
    return "DO " + json.dumps(steps)


def spawn(**agents):
    """A task call that starts agents by name, each with its steps or with (type, steps)."""
    items = []
    for name, steps in agents.items():
        kind, steps = steps if isinstance(steps, tuple) else ("task", steps)
        items.append({"name": name, "agent": kind, "task": do(steps), "solutionSpace": "None."})
    return ["task", {"context": "Fixture.", "tasks": items}]


def run(*steps):
    return "RUN " + json.dumps(steps)


def said(session):
    """The check's messages in the latest request of the main agent."""
    return [text for text in session.requests()[-1] if text.startswith("Waiting:")]


def waits(session):
    session.send("/waits")
    session.drain()
    return session.notes[-1]


with tempfile.TemporaryDirectory(prefix="autopilot-waits-") as temporary:
    home = Path(temporary).resolve() / "home"
    (home / "work").mkdir(parents=True)
    put(home / ".omp/agent/extensions/zz-fixture-provider.js", PROVIDER)
    switch = home / ".local/state/myparcelle/orchestration/presence.json"
    source = json.dumps(str(package.resolve() / "src/autopilot.ts"))

    def install(limits):
        """Loads the package with other limits, through its own exported function."""
        put(home / "short/index.ts", f"import {{ autopilot }} from {source};\nexport default (pi) => autopilot(pi, {limits});\n")
        put(home / ".omp/agent/config.yml", json.dumps({"extensions": [str(home / "short")]}))

    def dial(mode):
        put(switch, json.dumps({"mode": mode, "since": "2026-01-01T00:00:00.000Z"}))

    short = "{ interval: 5000, wait: 4000 }"
    install(f"{{ away: {short}, available: {short}, fast: {short} }}")

    # Available: a running turn hears about the wait once, an idle session is left alone.
    dial("available")
    with Session(home, tools=TOOLS, settings=SETTINGS) as session:
        session.send(run(spawn(Alpha=WAITS), ["bash", {"command": "sleep 16"}]))
        wait_for(lambda: len(session.requests()) == 3, "the step after the wait was named")
        require(len(said(session)) == 1 and "- Alpha (task), for " in said(session)[0] and "sleep-" in said(session)[0],
                f"wrong message: {said(session)}")
        session.quiet(12)
        require(session.statuses[-1] == "available · 0 working · 1 waiting", f"wrong status: {session.statuses[-3:]}")
        require(waits(session).startswith("Alpha (task), for "), f"wrong list: {session.notes}")

    # Away: an idle session is woken, once for this wait.
    dial("away")
    with Session(home, tools=TOOLS, settings=SETTINGS) as session:
        session.send(run(spawn(Alpha=WAITS)))
        wait_for(lambda: len(session.requests()) == 3, "the turn started by the check")
        require(len(said(session)) == 1 and "Alpha" in said(session)[0], f"wrong message: {session.requests()[-1]}")
        session.quiet(12)

        # Nothing after an interrupt, until the operator writes.
        session.send(run(spawn(Beta=WAITS), ["bash", {"command": "sleep 30"}]))
        wait_for(lambda: len(session.requests()) == 5, "the second run")
        session.rpc.request("abort", allow_inference=True)
        session.quiet(14)
        session.send("go on")
        wait_for(lambda: any("Beta" in text for text in said(session)), "the message after the operator wrote")

    # An agent that works longer than the limit does not wait: nothing is said.
    dial("available")
    with Session(home, tools=TOOLS, settings=SETTINGS) as session:
        session.send(run(spawn(Alpha=[["bash", {"command": "sleep 8"}]]), ["bash", {"command": "sleep 14"}]))
        wait_for(lambda: len(session.requests()) >= 3, "the step after the work")
        session.drain()
        require(said(session) == [] and "available · 1 working · 0 waiting" in session.statuses,
                f"spoke without a wait: {said(session)} {session.statuses}")

    # Commands run behind OMP, also what they started before they were lowered.
    with Session(home, tools=TOOLS, settings=SETTINGS) as session:
        inner = "import os, time; time.sleep(7); print('priority', os.getpriority(os.PRIO_PROCESS, 0))"
        session.send(run(["bash", {"command": f'{sys.executable} -c "import subprocess, sys; subprocess.run([sys.executable, \'-c\', sys.argv[1]])" "{inner}"'}]))
        wait_for(lambda: len(session.requests()) == 2, "the command")
        require("priority 10" in session.requests()[-1][-1], f"not lowered: {session.requests()[-1][-1]}")

    # Twelve agents: some run on a worker thread, all are seen. One asked another.
    with Session(home, tools=TOOLS, settings=SETTINGS) as session:
        agents = {f"W{index}": WAITS for index in range(11)}
        agents["Asker"] = [["write", {"path": "agent://W0", "content": "Which one?"}], *[WAIT] * 12]
        session.send(run(spawn(**agents), ["bash", {"command": "sleep 60"}]))
        wait_for(lambda: len(session.requests("sessions")) == 13, "twelve agents")
        require(any(entry["worker"] for entry in session.requests("sessions")), "no agent ran on a worker thread")
        time.sleep(8)
        listed = waits(session)
        missing = [name for name in agents if f"{name} (task)" not in listed]
        require(not missing, f"not seen: {missing} in {listed}")
        require("on an answer from W0" in listed, f"the question is not shown: {listed}")

    # Only a lead starts agents, four at once.
    with Session(home, tools=TOOLS, settings=SETTINGS) as session:
        put(home / ".omp/agent/config.yml", json.dumps({"extensions": [str(package.resolve())]}))
    with Session(home, tools=TOOLS, settings=SETTINGS) as session:
        helpers = {f"Help{index}": WAITS for index in range(6)}
        session.send(run(spawn(Boss=("lead", [spawn(**helpers), *[WAIT] * 12]), Plain=[spawn(Child=WAITS)]), WAIT))
        wait_for(lambda: len(session.requests("sessions")) >= 7, "the lead's helpers")
        time.sleep(6)
        started = sorted(entry["id"] for entry in session.requests("sessions"))
        require(started == ["Boss", *[f"Boss.Help{index}" for index in range(4)], "Main", "Plain"], f"wrong agents: {started}")
        results = "\n".join(text for request in session.requests("agents") for text in request)
        require("Only the main agent and a lead start agents" in results, "an ordinary agent was not told why")
        require("A lead has at most 4 helpers" in results, "the lead was not told its limit")
        session.drain()
        require(session.statuses[-1] == "available · 0 working · 5 waiting", f"helpers are not counted: {session.statuses[-3:]}")

    # A failure in the check is reported and leaves the session usable.
    install('new Proxy({}, { get() { throw new Error("broken limits"); } })')
    with Session(home) as session:
        time.sleep(4)
        session.ask("hello")
        require(any("broken limits" in json.dumps(failure) for failure in session.failures), "the failure was not reported")
        session.failures.clear()
        session.ask("still there?")
        session.failures.clear()

print("ok: autopilot check in a real OMP", flush=True)
