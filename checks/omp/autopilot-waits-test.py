"""Exercise the autopilot check in a real OMP: who waits, what is said, and which agents may start agents."""

import itertools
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
    return [text for text in (session.requests() or [[]])[-1] if text.startswith("Waiting:")]


def until_released(home):
    """A command that runs until the case releases it, however slow the machine is."""
    return ["bash", {"command": f"while [ ! -e {home / 'release'} ]; do sleep 0.2; done"}]


def listed(session):
    """What /waiting shows now."""
    session.send("/waiting")
    session.drain()
    return session.notes[-1]


def lists(session, *parts):
    """Waits until /waiting shows all of these."""
    try:
        wait_for(lambda: all(part in listed(session) for part in parts), parts)
    except AssertionError as error:
        raise AssertionError(f"{error}; shown: {session.notes[-1:]}") from None


with tempfile.TemporaryDirectory(prefix="autopilot-waits-") as temporary:
    home = Path(temporary).resolve() / "home"
    (home / "work").mkdir(parents=True)
    put(home / ".omp/agent/extensions/zz-fixture-provider.js", PROVIDER)
    switch = home / ".local/state/myparcelle/orchestration/presence.json"
    flips = itertools.count()
    source = json.dumps(str(package.resolve() / "src/autopilot.ts"))

    def install(limits):
        """Loads the package with other limits, through its own exported function."""
        put(home / "short/index.ts", f"import {{ autopilot }} from {source};\nexport default (pi) => autopilot(pi, {limits});\n")
        put(home / ".omp/agent/config.yml", json.dumps({"extensions": [str(home / "short")]}))

    def dial(mode):
        """A change for every chat: a new time, as the commands and the Tern button write it."""
        put(switch, json.dumps({"mode": mode, "since": f"2026-01-01T00:00:{next(flips):02}.000Z"}))

    short = "{ interval: 5000, wait: 4000 }"
    install(f"{{ away: {short}, available: {short}, fast: {short} }}")

    # Available: a running turn hears about the wait once, an idle session is left alone.
    dial("available")
    with Session(home, tools=TOOLS, settings=SETTINGS) as session:
        session.send(run(spawn(Alpha=WAITS), until_released(home)))
        lists(session, "0 working · 1 waiting", "Alpha (task), for ", "sleep-")
        require(session.statuses[-1] == "available · 0 working · 1 waiting", f"wrong status: {session.statuses[-3:]}")
        time.sleep(9)  # The limit, and a round of the check.
        put(home / "release", "")
        wait_for(lambda: len(session.requests()) >= 3, "the step after the wait was named")
        require(len(said(session)) == 1 and "- Alpha (task), for " in said(session)[0] and "sleep-" in said(session)[0],
                f"wrong message: {said(session)}")
        time.sleep(3)
        session.quiet(12)
        require(len(said(session)) == 1, f"the wait was named again: {said(session)}")
    (home / "release").unlink()

    # Away: an idle session is woken, once for each wait.
    dial("away")
    with Session(home, tools=TOOLS, settings=SETTINGS) as session:
        session.send(run(spawn(Alpha=WAITS)))
        wait_for(lambda: any("- Alpha (task), for " in text for text in said(session)), "the turn started by the check")
        # The main agent waits too, for Alpha. That may take a message of its own.
        time.sleep(12)
        session.quiet(8)
        told = "\n".join(said(session))
        require(told.count("- Alpha (task)") == 1 and told.count("- you, for ") == 1, f"not named once each: {told}")

        # Nothing after an interrupt, until the operator writes.
        steps = len(session.requests()) + 2
        session.send(run(spawn(Beta=WAITS), until_released(home)))
        wait_for(lambda: len(session.requests()) == steps, "the second run")
        session.rpc.request("abort", allow_inference=True)
        lists(session, "Alpha (task)", "Beta (task)")
        before = len(session.shown)
        require(before > 0, "the first message was not shown in the chat")
        session.quiet(12)
        require(len(session.shown) == before, f"spoke after an interrupt: {session.shown}")
        session.send("go on")
        wait_for(lambda: any("- Beta (task)" in text for text in said(session)), "the message after the operator wrote")

    # Switched off in the settings, it is silent in open sessions too.
    install(f"{{ away: {{ interval: 5000, wait: 12000 }} }}")
    with Session(home, tools=TOOLS, settings=SETTINGS) as session:
        session.send(run(spawn(Alpha=WAITS)))
        lists(session, "Alpha (task)")
        put(home / ".omp/agent/config.yml", "{}")
        time.sleep(20)
        session.drain()
        require(session.shown == [], f"spoke after it was switched off: {session.shown}")
        require(session.statuses[-1] is None, f"the status stayed: {session.statuses[-3:]}")
        dial("available")
        install(f"{{ away: {short}, available: {short}, fast: {short} }}")
        time.sleep(8)
        session.drain()
        require(session.statuses[-1] == "available · 0 working · 1 waiting", f"the status did not return: {session.statuses[-3:]}")
    dial("away")

    # In plan mode the check starts no turn, but coming back does.
    with Session(home, tools=TOOLS, settings=SETTINGS) as session:
        session.send(run(spawn(Alpha=WAITS)))
        lists(session, "Alpha (task)")
        session.send("/plan on")
        session.drain()
        require(session.rpc.request("get_state", allow_inference=True)["planModeEnabled"], "not in plan mode")
        session.quiet(12)
        steps = len(session.requests())
        session.send("/here")
        wait_for(lambda: len(session.requests()) > steps, "the turn after coming back")

    # Agents that started before the plugin are told apart like the others: OMP knows them all.
    dial("available")
    put(home / ".omp/agent/config.yml", "{}")
    with Session(home, tools=TOOLS, settings=SETTINGS) as session:
        session.send(run(spawn(Early=WAITS, Older=WAITS)))
        wait_for(lambda: len(session.requests("sessions")) == 3, "two agents without the plugin")
        time.sleep(2)
        install(f"{{ away: {short}, available: {short}, fast: {short} }}")
        time.sleep(8)
        session.drain()
        require(session.statuses[-1:] == ["available · 0 working · 2 waiting"], f"earlier agents are not told apart: {session.statuses}")
        lists(session, "0 working · 2 waiting", "Early, last active ", "Older, last active ")
        session.send(run(spawn(Late=WAITS, Busy=[["bash", {"command": "sleep 60"}]])))
        lists(session, "1 working · 3 waiting", "Late (task), for ")
        running = session.rpc.request("get_subagents", allow_inference=True)["subagents"]
        require(len(running) == 4 and session.statuses[-1] == "available · 1 working · 3 waiting",
                f"not OMP's agents: {session.statuses[-1]}, {running}")

    # An open form is his to answer. Away, the line says that the others go on.
    dial("away")
    with Session(home, tools="bash,task,wait,ask", settings=SETTINGS) as session:
        session.form = None
        question = {"questions": [{"id": "roof", "question": "Which one?", "options": [{"label": "A"}, {"label": "B"}]}]}
        session.send(run(spawn(Alpha=[until_released(home)]), ["ask", question]))
        session.until(lambda frame: frame.get("method") == "form", "the form")

        def shows(status):
            try:
                wait_for(lambda: session.drain() or session.statuses[-1] == status, status)
            except AssertionError as error:
                raise AssertionError(f"{error}; shown: {session.statuses[-4:]}") from None
        shows("away · 1 still working · 0 waiting · 1 question for you")
        session.answer({})
        shows("away · 1 working · 0 waiting")
        put(home / "release", "")
    (home / "release").unlink()

    # An agent that works longer than the limit does not wait: nothing is said.
    dial("available")
    with Session(home, tools=TOOLS, settings=SETTINGS) as session:
        session.send(run(spawn(Alpha=[["bash", {"command": "sleep 8"}]]), ["bash", {"command": "sleep 14"}]))
        lists(session, "1 working · 0 waiting")
        wait_for(lambda: len(session.requests()) >= 3, "the step after the work")
        require(said(session) == [], f"spoke without a wait: {said(session)}")

    # On Linux commands run behind OMP: every thread, and what a thread starts later.
    if sys.platform == "linux":
        put(home / "threads.py", """
import os, subprocess, sys, threading, time
def work():
    time.sleep(10)
    print("thread", os.getpriority(os.PRIO_PROCESS, 0), flush=True)
    subprocess.run([sys.executable, "-c", "import os; print('child', os.getpriority(os.PRIO_PROCESS, 0))"])
threading.Thread(target=work).start()
""")
        with Session(home, tools=TOOLS, settings=SETTINGS) as session:
            session.send(run(["bash", {"command": f"{sys.executable} {home / 'threads.py'}"}]))
            wait_for(lambda: len(session.requests()) == 2, "the command")
            result = session.requests()[-1][-1]
            require("thread 10" in result and "child 10" in result, f"not lowered: {result}")

    # Twelve agents: some run on a worker thread, all are seen. One asked another.
    with Session(home, tools=TOOLS, settings=SETTINGS) as session:
        agents = {f"W{index}": WAITS for index in range(11)}
        agents["Asker"] = [["write", {"path": "agent://W0", "content": "Which one?"}], *[WAIT] * 12]
        session.send(run(spawn(**agents), until_released(home)))
        wait_for(lambda: len(session.requests("sessions")) == 13, "twelve agents")
        require(any(entry["worker"] for entry in session.requests("sessions")), "no agent ran on a worker thread")
        lists(session, "0 working · 12 waiting", *(f"{name} (task)" for name in agents))
        require("Asker (task)" in session.notes[-1] and "on an answer from W0" in session.notes[-1],
                f"the question is not shown: {session.notes[-1]}")

    # A wait that nothing ends: no job and no open question. An answered question is no longer open.
    with Session(home, tools=TOOLS, settings=SETTINGS) as session:
        asker = [["write", {"path": "agent://Answerer", "content": "Which one?"}], *[WAIT] * 12]
        answerer = [WAIT, ["write", {"path": "agent://Asker", "content": "The first."}], *WAITS]
        session.send(run(spawn(Idle=[WAIT] * 12, Asker=asker, Answerer=answerer), until_released(home)))

        def for_nothing(name):
            return any(line.startswith(f"{name} (task), for ") and line.endswith(": waits for nothing: wake it")
                       for line in listed(session).splitlines())
        wait_for(lambda: for_nothing("Idle"), "the agent that waits for nothing")
        wait_for(lambda: for_nothing("Asker"), "the agent whose question was answered")
        require(not for_nothing("Answerer"), f"an agent with a job does not wait for nothing: {session.notes[-1]}")
        put(home / "release", "")
    (home / "release").unlink()

    # Waits that something ends: a question asked through the shell, a service of its own, and
    # a job that just ended, on which the agent is still thinking.
    with Session(home, tools=TOOLS, settings=SETTINGS) as session:
        shell = [["bash", {"command": "echo 'Which one?' > agent://Answerer"}], *[WAIT] * 12]
        service = [["bash", {"command": "sleep 40", "name": "fixture-service"}], *[WAIT] * 12]
        thinker = [["bash", {"command": f"while [ ! -e {home / 'done'} ]; do sleep 0.2; done &"}], WAIT]
        session.send(run(spawn(Answerer=[until_released(home)], Shell=shell, Served=service, Thinker=thinker),
                         until_released(home)))
        lists(session, "Shell (task), for ", "on an answer from Answerer", "on its service fixture-service", "Thinker (task)")
        put(home / "hold-agents", "")
        put(home / "done", "")
        time.sleep(13)  # Longer than between two looks for jobs.
        text = listed(session)
        require(not any("waits for nothing" in line for line in text.splitlines()), f"they all wait for something: {text}")
        put(home / "release", "")
        (home / "hold-agents").unlink()
    (home / "release").unlink()
    (home / "done").unlink()

    # Only a lead starts agents, four at once. Others are not offered the task
    # tool, and are refused when they start one from eval.
    with Session(home, tools=TOOLS, settings=SETTINGS) as session:
        put(home / ".omp/agent/config.yml", json.dumps({"extensions": [str(package.resolve())]}))
    with Session(home, tools=f"{TOOLS},eval", settings=SETTINGS) as session:
        helpers = {f"Help{index}": WAITS for index in range(6)}
        child = ["eval", {"language": "js", "code": "try { await agent('Child') } catch (error) { print(String(error)) }"}]
        session.send(run(spawn(Boss=("lead", [spawn(**helpers), *[WAIT] * 12]), Plain=[["bash", {"command": "echo plain"}], child]), WAIT))
        # The lead and four helpers, also at the second level.
        lists(session, "0 working · 5 waiting")
        time.sleep(4)  # The refused agent hears of it and ends.
        session.drain()
        require(session.statuses[-1] == "available · 0 working · 5 waiting", f"helpers are not counted: {session.statuses[-3:]}")
        started = sorted(entry["id"] for entry in session.requests("sessions"))
        require(started == ["Boss", *[f"Boss.Help{index}" for index in range(4)], "Main", "Plain"], f"wrong agents: {started}")
        results = "\n".join(text for request in session.requests("agents") for text in request)
        require("Only the main agent and a lead start agents" in results, "an ordinary agent was not told why")
        require("A lead has at most 4 helpers" in results, "the lead was not told its limit")
        offered = {}
        for request in session.requests("offered"):
            name = "Boss" if "Help0" in request["text"] else "Plain" if "echo plain" in request["text"] else "Help"
            offered.setdefault(name, set()).add("task" in request["tools"])
        require(offered == {"Boss": {True}, "Plain": {False}, "Help": {False}}, f"wrong agents are offered the task tool: {offered}")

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
