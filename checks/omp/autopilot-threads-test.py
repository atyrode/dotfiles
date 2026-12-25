"""Exercise the check that no request was lost in a real OMP: when it comes, what it lists, and when it comes again."""

import itertools
import json
from pathlib import Path
import tempfile
import time
import uuid

from autopilot_fixture import PROVIDER, Session, package, put, require, wait_for


def checks(session, request=-1):
    """The lists in a request of the main agent, the latest unless another is named."""
    return [text for text in (session.requests() or [[]])[request] if text.startswith("Check that no request")]


def has(text, *parts, without=()):
    missing = [part for part in parts if part not in text]
    extra = [part for part in without if part in text]
    require(not missing and not extra, f"missing {missing}, unexpected {extra} in: {text[:3000]}")


def hears(session, command, note):
    """Sends a command and waits for its line to him, however slow the machine is. Other lines may follow it."""
    seen = len(session.notes)
    session.send(command)

    def told():
        time.sleep(0.5)  # OMP runs a command only between requests.
        session.drain()
        return any(note in text for text in session.notes[seen:])
    try:
        wait_for(told, note)
    except AssertionError as error:
        raise AssertionError(f"{error}; shown: {session.notes[seen:]}") from None


def nothing_new(session):
    """The last list was handled: another check has nothing to list."""
    hears(session, "/threads", "Nothing new since the last check")


with tempfile.TemporaryDirectory(prefix="autopilot-threads-") as temporary:
    home = Path(temporary).resolve() / "home"
    (home / "work").mkdir(parents=True)
    put(home / ".omp/agent/extensions/zz-fixture-provider.js", PROVIDER)
    switch = home / ".local/state/myparcelle/orchestration/presence.json"
    flips = itertools.count()
    source = json.dumps(str(package.resolve() / "src"))
    hold = home / "hold"

    def dial(mode):
        """A change for every chat: a new time, as the commands and the Tern button write it."""
        put(switch, json.dumps({"mode": mode, "since": f"2026-01-01T00:00:{next(flips):02}.000Z"}))

    def install(every):
        """The package with another shortest time between two checks."""
        put(home / "package/index.ts", f"import {{ autopilot }} from {source[:-1]}/autopilot.ts\";\nimport {{ threads }} from {source[:-1]}/threads.ts\";\n"
            f"import stillAway from {source[:-1]}/still-away.ts\";\nexport default (pi) => {{ autopilot(pi); threads(pi, {every}); stillAway(pi); }};\n")
        put(home / ".omp/agent/config.yml", json.dumps({"extensions": [str(home / "package")]}))

    # As installed: the package itself, on demand.
    dial("available")
    put(home / ".omp/agent/config.yml", json.dumps({"extensions": [str(package.resolve())]}))
    with Session(home) as session:
        session.ask("Why is the roof red?")
        session.ask("Make it blue.")
        session.send("/Threads")
        session.settled(3)
        has(checks(session)[0], "Below: 2 items", "1. He wrote: Why is the roof red?\n   You then wrote to him: Fixture answer",
            "2. He wrote: Make it blue.", "The list is complete for this chat.")
        # Nothing new: no turn, only a line for him.
        nothing_new(session)
        session.quiet(1)
        # Only what is new, and everything on request.
        session.ask("And the door?")
        session.send("/threads")
        session.settled(5)
        has(checks(session)[-1], "Below: 1 item,", "And the door?", without=["roof"])
        session.send("/threads all")
        session.settled(6)
        has(checks(session)[-1], "Below: 3 items", "roof", "blue", "door")

        # /away here starts the check, but not within the hour.
        session.ask("One more thing.")
        session.send("/away")
        session.quiet(5)
        # It waited, and he can still ask for it.
        session.send("/threads")
        session.settled(8)
        has(checks(session)[-1], "Below: 1 item,", "One more thing.")

    # Away within the hour, and back before it ends: no turn on its own.
    install(12000)
    dial("available")
    with Session(home) as session:
        session.ask("Paint the gate.")
        session.send("/threads")
        session.settled(2)
        session.ask("And the wall.")
        session.send("/away")
        time.sleep(4)
        session.send("/here")
        session.settled(4)
        session.quiet(14)
        session.ask("Go on.")
        has(checks(session)[-1], "And the wall.")

    install(0)
    # Going away starts it in the session where he typed it. Elsewhere it joins the next prompt.
    dial("available")
    with Session(home) as session:
        session.ask("Fix the map.")
        session.send("/away")
        session.settled(2)
        has(checks(session)[0], "Fix the map.")
        session.send("/here")
        session.settled(3)
        session.ask("And the legend.")
        time.sleep(4)  # The plugin looks every three seconds.
        dial("away")
        session.quiet(7)
        session.ask("Go on.")
        # The agent also wrote to him when he came back, so his request before that comes again.
        has(checks(session)[-1], "1. (again, for what you wrote since) He wrote: Fix the map.", "2. He wrote: And the legend.")

    # Cancelled before the agent handled it: it comes again, with what he wrote meanwhile.
    dial("available")
    with Session(home) as session:
        session.ask("Count the trees.")
        hold.touch()
        session.send("/threads")
        wait_for(lambda: len(session.requests()) == 2, "the check")
        session.rpc.request("abort", allow_inference=True)
        hold.unlink()
        session.quiet(5)
        session.ask("Are you there?")
        has(checks(session)[-1], "Count the trees.")
        # The prompt it came with is in the next one.
        session.send("/threads")
        session.settled(4)
        has(checks(session)[-1], "Are you there?", without=["Count the trees."])

    # An agent that does not report it as done gets it once more, then the operator hears of it.
    unfinished = home / "unfinished"
    with Session(home) as session:
        session.ask("Move the bench.")
        unfinished.touch()
        session.send("/threads all")
        session.settled(2)
        session.ask("Hello?")
        require(len(checks(session)) == 2, "the check did not come again")
        has(checks(session)[-1], "Move the bench.")
        session.quiet(4)
        require("was not finished" in session.notes[-1], f"he was not told: {session.notes}")
        unfinished.unlink()
        session.send("/threads")
        session.settled(4)
        has(checks(session)[-1], "Move the bench.", "Hello?")

    # The same while an agent runs: the main agent only pauses, and he can ask again.
    settings = {"tools": {"approvalMode": "yolo"}, "task": {"crossInstance": False, "isolation": {"enabled": False}},
                "modelRoles": dict.fromkeys(("default", "task", "smol"), "autopilot-fixture/test")}
    with Session(home, tools="bash,task,wait", settings=settings) as session:
        steps = json.dumps([["bash", {"command": f"while [ ! -e {home / 'release'} ]; do sleep 0.2; done"}]])
        session.send("RUN " + json.dumps([["task", {"context": "Fixture.", "tasks": [{"name": "Long", "task": f"DO {steps}", "solutionSpace": "None."}]}]]))
        wait_for(lambda: len(session.requests()) == 2, "the agent")
        time.sleep(1)
        unfinished.touch()
        session.send("/threads")
        wait_for(lambda: len(checks(session)) == 1, "the check")
        time.sleep(1)
        unfinished.unlink()
        session.send("/threads")
        wait_for(lambda: len(checks(session)) == 2, "the second check")
        time.sleep(1)
        nothing_new(session)

    # If he writes instead, the list comes once more, and then he hears that it was not finished.
    with Session(home, tools="bash,task,wait", settings=settings) as session:
        session.send("RUN " + json.dumps([["task", {"context": "Fixture.", "tasks": [{"name": "Long", "task": f"DO {steps}", "solutionSpace": "None."}]}]]))
        wait_for(lambda: len(session.requests()) == 2, "the agent")
        time.sleep(1)
        unfinished.touch()
        session.send("/threads")
        for text, lists in (("", 1), ("One.", 2), ("Two.", 2)):
            count = len(session.requests())
            if text:
                session.send(text)
                wait_for(lambda: len(session.requests()) > count, text)
            wait_for(lambda: len(checks(session)) >= lists, f"list {lists}")
            time.sleep(1)
            session.drain()
            require(len(checks(session)) == lists, f"{len(checks(session))} lists after {text!r}")
        require("was not finished" in session.notes[-1], f"he was not told: {session.notes}")
        unfinished.unlink()

    # When the agent reports, the main agent goes on and finishes the list it had: it does not come twice.
    (home / "release").unlink(missing_ok=True)
    with Session(home, tools="bash,task,wait", settings=settings) as session:
        session.send("RUN " + json.dumps([["task", {"context": "Fixture.", "tasks": [{"name": "Long", "task": f"DO {steps}", "solutionSpace": "None."}]}]]))
        wait_for(lambda: len(session.requests()) == 2, "the agent")
        time.sleep(1)
        unfinished.touch()
        session.send("/threads")
        wait_for(lambda: len(checks(session)) == 1, "the check")
        time.sleep(4)
        unfinished.unlink()
        turns = len(session.requests())
        put(home / "release", "")
        wait_for(lambda: len(session.requests()) > turns, "the turn after the agent's report")
        time.sleep(4)
        session.drain()
        require(len(checks(session)) == 1, "the list came twice")
        # It is handled: only what the agent wrote before it paused is left.
        session.send("/threads")
        wait_for(lambda: len(checks(session)) == 2, "the next check")
        has(checks(session)[-1], "Below: 1 item,", "1. (again, for what you wrote since)")

    # /threads all survives an interrupt.
    with Session(home) as session:
        session.ask("Water the lawn.")
        session.send("/threads")
        session.settled(2)
        hold.touch()
        session.send("/threads all")
        wait_for(lambda: len(session.requests()) == 3, "the whole check")
        session.rpc.request("abort", allow_inference=True)
        hold.unlink()
        session.quiet(4)
        session.ask("Go on.")
        has(checks(session)[-1], "Water the lawn.")

    # An answer still being written when the list is made is in the next list.
    with Session(home) as session:
        session.ask("First.")
        hold.touch()
        session.send("Is it safe?")
        wait_for(lambda: len(session.requests()) == 2, "the long turn")
        session.send("/threads")
        time.sleep(4)
        hold.unlink()
        session.settled(3)
        has(checks(session)[-1], "He wrote: Is it safe?\n   You then wrote to him: (nothing yet)")
        session.send("/threads")
        session.settled(4)
        has(checks(session)[-1], "Below: 1 item,", "(again, for what you wrote since) He wrote: Is it safe?\n   You then wrote to him: Fixture answer")

    # Writing while away: a message, a picture and a form answer leave the dial, and the agent is told so each time.
    dial("away")
    kept = switch.read_bytes()

    def still(session):
        return sum(text.count("He is still away") for text in session.requests()[-1])

    with Session(home, tools="bash,task,wait,ask", settings=settings) as session:
        session.ask("How is it going?")
        require(still(session) == 1, "the agent was not told")
        pixel = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
        count = len(session.requests()) + 1
        session.send("Look.", images=[{"type": "image", "data": pixel, "mimeType": "image/png"}])
        session.settled(count)
        require(still(session) == 2, "not told with a picture")
        # A path at the start is not a command.
        session.ask("/home/alex/plan.png is the picture, take it.")
        require(still(session) == 3, "not told with a path")
        # A command does not reach the agent, and what agents report is not his.
        session.send("/waiting")
        session.send("RUN " + json.dumps([["task", {"context": "Fixture.", "tasks": [{"name": "Short", "task": "DO []", "solutionSpace": "None."}]}]]))
        wait_for(lambda: any("Short" in text and "completed" in text for text in session.requests()[-1]), "the agent's report")
        session.drain()
        require(still(session) == 4, f"told {still(session)} times, for four messages")
        session.form = {"colour": "blue"}
        form = "<form><p>Which colour?</p><input type='radio' name='colour' value='red'>Red<input type='radio' name='colour' value='blue'>Blue</form>"
        count = len(session.requests()) + 2
        session.send("RUN " + json.dumps([["ask", {"html": form}]]))
        session.settled(count)
        require(any("blue" in text for text in session.requests()[-1]), "the form was not answered")
        require(still(session) == 6, f"told {still(session)} times, for five messages and an answer")
        require(switch.read_bytes() == kept and all(status.startswith("away") for status in session.statuses), f"no longer away: {session.statuses}")
        # The form is in the check for lost requests.
        session.send("/threads")
        wait_for(lambda: checks(session) and "Which colour?" in checks(session)[-1], "the form in the check")
        has(checks(session)[-1], "He wrote: [form]", "blue", "He wrote: Look.\n[1 image]", without=["He is still away"])

        session.send("/here")
        wait_for(lambda: any("Operator available." in text for text in session.requests()[-1]), "the return")
        session.drain()
        before = still(session)
        session.ask("And now?")
        require(still(session) == before, "told that he is away although he is back")

    # Written while the check waits for the agent's next step: in the next list.
    with Session(home) as session:
        session.ask("First.")
        hold.touch()
        session.send("Second.")
        wait_for(lambda: len(session.requests()) == 2, "the long turn")
        session.send("/threads")
        session.rpc.request("steer", message="Third.", allow_inference=True)
        hold.unlink()
        wait_for(lambda: len(checks(session)) == 1, "the check in the running turn")
        time.sleep(2)
        session.drain()
        steps = len(session.requests())
        listed = checks(session)[0]
        if "Third." not in listed:
            session.send("/threads")
            session.settled(steps + 1)
            listed += checks(session)[-1]
        require(listed.count("He wrote: Third.") == 1, f"lost or doubled: {listed}")

    # A compaction hides nothing, and brings the check with the next prompt.
    dial("available")
    with Session(home, persist=True) as session:
        session.ask("Hello.")
        session.send("/threads")
        session.settled(2)
        session.ask("Remember the fence.")
        for _ in range(2):
            session.ask("filler " + "word " * 18000)
        session.rpc.request("compact", allow_inference=True)
        session.quiet(5)
        session.ask("Next subject.")
        has(checks(session)[-1], "Remember the fence.", "comes in the next list", "do not say that it is")
        # What did not fit joins the next prompt.
        session.ask("Another one.")
        has(checks(session)[-1], "filler word", without=["Remember the fence."])

        # A long chat that was never checked gets one list, of the newest, and hears what is left out.
        session.rpc.request("new_session")
        session.ask("The oldest.")
        for _ in range(2):
            session.ask("filler " + "word " * 18000)
        session.send("/threads")
        wait_for(lambda: checks(session), "the first check")
        has(checks(session)[-1], "Below: 1 item,", "2 older items are left out", "do not say that it is", without=["The oldest."])
        nothing_new(session)
        # What did not fit follows at the next look, in a list of its own. So read the request that
        # brought this one, not the latest.
        count = len(session.requests())
        session.send("/threads since 2026-01-01T00:00Z")
        wait_for(lambda: len(session.requests()) > count, "the check from a time on")
        has(checks(session, count)[-1], "The oldest.", "comes in the next list")
        wait_for(lambda: len(session.requests()) > count + 1, "the rest of that check")
        nothing_new(session)
        hears(session, "/threads since yesterday", "such as 2026-12-23T06:14Z")

        # Everything is older than the first check goes back: it says so, and does not claim a check.
        old = home / "old.jsonl"
        stamp = "2026-01-01T00:00:00.000Z"
        entries = [{"type": "session", "version": 3, "id": str(uuid.uuid4()), "timestamp": stamp, "cwd": str(home / "work")},
                   {"type": "message", "id": "1234abcd", "parentId": None, "timestamp": stamp,
                    "message": {"role": "user", "attribution": "user", "content": [{"type": "text", "text": "An old request."}], "timestamp": 1767225600000}}]
        put(old, "".join(json.dumps(entry) + "\n" for entry in entries))
        session.rpc.request("switch_session", sessionPath=str(old))
        hears(session, "/threads", "/threads all goes back to the start")

        # What /clear dropped stays dropped.
        session.rpc.request("clear_context")
        session.ask("A new start.")
        session.send("/threads all")
        wait_for(lambda: checks(session) and "A new start." in checks(session)[-1], "the check after /clear")
        has(checks(session)[-1], "Below: 1 item,", without=["fence", "filler"])

print("ok: the check that no request was lost, in a real OMP", flush=True)
