"""Exercise the autopilot dial in a real OMP: the file, the status line, and what the model is told."""

import itertools
import json
from pathlib import Path
import stat
import tempfile
import time

from autopilot_fixture import PROVIDER, Session, notices, package, put, require, starts, wait_for


AWAY, HERE, FAST = "Operator away.", "Operator available.", "Operator fast."
UNKNOWN = "Operator state unknown."


with tempfile.TemporaryDirectory(prefix="autopilot-dial-") as temporary:
    home = Path(temporary).resolve() / "home"
    (home / "work").mkdir(parents=True)
    extensions = home / ".omp/agent/extensions"
    # The way it is installed: the setting names the package directory.
    put(home / ".omp/agent/config.yml", json.dumps({"extensions": [str(package.resolve())]}))
    put(extensions / "zz-fixture-provider.js", PROVIDER)
    hold = home / "hold"
    switch = home / ".local/state/myparcelle/orchestration/presence.json"

    def saved():
        value = json.loads(switch.read_text())
        require(time.time() - time.mktime(time.strptime(value["since"][:19], "%Y-%m-%dT%H:%M:%S")) + time.timezone < 120,
                f"since is not the time of the flip: {value}")
        require(stat.S_IMODE(switch.stat().st_mode) == 0o600, "the switch file is not private")
        require([entry.name for entry in switch.parent.iterdir()] == ["presence.json"], "a temporary file was left behind")
        del value["since"]
        return value

    # Missing file, never set on this machine: available, nothing said to the agent, nothing written.
    with Session(home) as session:
        session.drain()
        require(session.statuses == ["available"], f"wrong status before the first prompt: {session.statuses}")
        starts(session.ask("hello"))
        require(not switch.exists(), "reading the state created the file")

        # The first flip for every chat creates the file. An idle agent is told without a turn.
        session.send("/away all")
        require(saved() == {"mode": "away"} and session.statuses[-1] == "away", f"not away: {session.statuses}")
        session.quiet(1)
        starts(session.ask("go on"), AWAY)

        # The same state for this chat only changes nothing and repeats nothing.
        before = switch.read_bytes()
        session.send("/away chat")
        require(session.notes[-1].startswith("Already away") and switch.read_bytes() == before,
                f"a repeated /away chat was not a no-op: {session.notes}")

        # Coming back wakes the agent, so that it presents what it prepared.
        # A phone keyboard capitalizes the command and adds a space.
        session.send("/Here All ")
        starts(session.settled(3), AWAY, HERE)
        require(saved() == {"mode": "available"} and session.statuses[-1] == "available", "not available")

        # A working agent hears it at its next step, without waiting for a prompt.
        hold.touch()
        session.send("long work")
        wait_for(lambda: len(session.requests()) == 4, "the long turn")
        session.send("/away")
        hold.unlink()
        starts(session.settled(5), AWAY, HERE, AWAY)

        # Two flips before that step: the agent must end up with the last one.
        hold.touch()
        session.send("more work")
        wait_for(lambda: len(session.requests()) == 6, "the second long turn")
        session.send("/here")
        session.send("/away")
        hold.unlink()
        session.until(lambda frame: frame.get("type") == "agent_end", "the end of the second long turn")
        require(notices(session.ask("still there?"))[-1].startswith(AWAY), "the last flip did not win")

        # Fast wakes the agent too. The release timer must still read "available".
        count = len(session.requests()) + 1
        session.send("/here")
        session.settled(count)
        session.send("/Quick")
        require(notices(session.settled(count + 1))[-1].startswith(FAST), "the agent was not told about the pace")
        require(saved() == {"mode": "available", "pace": "fast"} and session.statuses[-1] == "fast", "not fast everywhere")

        # Leaving fast for available clears the pace.
        session.send("/here")
        require(notices(session.settled(count + 2))[-1].startswith(HERE) and session.statuses[-1] == "available", "still fast")
        require(saved() == {"mode": "available"}, "the pace was not cleared")
        session.send("/away")
        require(saved() == {"mode": "away"}, "not away again")

    # A new session hears that he is away with its first prompt, once.
    with Session(home) as session:
        starts(session.ask("hello"), AWAY)
        starts(session.ask("again"), AWAY)

        # A flip made elsewhere shows by itself, starts no turn, and is known at the next one.
        put(switch, '{"mode":"available","since":"2026-01-01T00:00:00.000Z"}')
        session.quiet(4)
        require(session.statuses[-1] == "available", f"another session's flip is not shown: {session.statuses}")
        starts(session.ask("and now?"), AWAY, HERE)

        # The switch in Tern writes the pace the same way.
        put(switch, '{"mode":"available","pace":"fast","since":"2026-01-01T00:00:00.000Z"}')
        starts(session.ask("faster"), AWAY, HERE, FAST)

        # So does one made right before a prompt.
        put(switch, '{"mode":"away","since":"2026-01-01T00:00:00.000Z"}')
        starts(session.ask("quick"), AWAY, HERE, FAST, AWAY)

        # A new conversation in the same process hears it again.
        session.statuses.clear()
        session.rpc.request("new_session")
        starts(session.ask("fresh"), AWAY)
        require("away" in session.statuses, f"the new conversation shows no status: {session.statuses}")

        # A damaged file while away: act as if he is available.
        for damaged in ('{"mode":"awa', "null", "[]", '{"mode":"holiday"}'):
            put(switch, damaged)
            request = session.ask("damaged")
            starts(request, AWAY, UNKNOWN)
            require(session.statuses[-1] == "dial unknown", f"damage is not shown: {session.statuses}")

        # The commands repair it.
        session.send("/away")
        require(saved() == {"mode": "away"}, "/away did not repair the file")

    # A prompt cancelled while it is prepared must not lose the notice.
    prepare = home / "prepare"
    with Session(home) as session:
        prepare.touch()
        session.send("cancelled")
        time.sleep(0.5)
        session.rpc.request("abort", allow_inference=True)
        prepare.unlink()
        session.quiet(1)
        starts(session.ask("hello"), AWAY)

    # Coming back starts a turn also after an interrupt.
    with Session(home) as session:
        starts(session.ask("hello"), AWAY)
        hold.touch()
        session.send("long work")
        wait_for(lambda: len(session.requests()) == 2, "the long turn")
        session.rpc.request("abort", allow_inference=True)
        hold.unlink()
        session.quiet(1)
        session.send("/here")
        starts(session.settled(3), AWAY, HERE)
        session.send("/away")

    # After /clear the agent knows nothing of the state, also in the resumed session.
    with Session(home, persist=True) as session:
        starts(session.ask("hello"), AWAY)
        conversation = session.rpc.request("get_state")["sessionFile"]
        session.rpc.request("clear_context")
    with Session(home, persist=True) as session:
        session.rpc.request("switch_session", sessionPath=conversation)
        starts(session.ask("resumed"), AWAY)
        starts(session.ask("again"), AWAY)
        session.send("/here")
        starts(session.settled(3), AWAY, HERE)

        # A summary may repeat an older state: say the current one again, once.
        for _ in range(2):
            session.ask("filler " + "word " * 18000)
        session.rpc.request("compact", allow_inference=True)
        require(notices(session.ask("after the summary"))[-1].startswith(HERE), "nothing was said after compaction")
        told = len(notices(session.requests()[-1]))
        require(len(notices(session.ask("again"))) == told, "the state was repeated after compaction")
        session.send("/away")

    # A flip while OMP compacts after a finished run must not start a turn.
    full, hold_summary, summaries = home / "full", home / "hold-summary", home / "summaries.jsonl"
    with Session(home, persist=True) as session:
        for _ in range(2):
            starts(session.ask("filler " + "word " * 18000), AWAY)
        full.touch()
        hold_summary.touch()
        session.send("last one")
        wait_for(lambda: summaries.exists(), "the summary request")
        full.unlink()
        put(switch, '{"mode":"available","since":"2026-01-01T00:00:00.000Z"}')
        time.sleep(4)
        hold_summary.unlink()
        session.quiet(5)
        require(len(notices(session.ask("next"))) == 1 and notices(session.requests()[-1])[0].startswith(HERE),
                f"wrong notices after compaction: {notices(session.requests()[-1])}")
        session.send("/away")

    # A new session with a damaged file is not told anything: it acts as if he is available.
    put(switch, "")
    with Session(home) as session:
        starts(session.ask("hello"))

        # A switch that cannot be saved says so and does not mislead the agent.
        switch.unlink()
        switch.mkdir()
        session.send("/away all")
        require("could not be saved" in session.notes[-1], f"no error shown: {session.notes}")
        starts(session.ask("go on"))
        require([entry.name for entry in switch.parent.iterdir()] == ["presence.json"], "a temporary file was left behind")

    # A chat has its own state until the next change for every chat.
    switch.rmdir()
    minutes = itertools.count()

    def everywhere(content):
        """A change for every chat, written the way the Tern button writes it."""
        put(switch, json.dumps({**content, "since": f"2026-01-01T00:{next(minutes):02}:00.000Z"}))

    def open_chat(session, path, status):
        session.statuses.clear()
        session.rpc.request("switch_session", sessionPath=path)
        session.drain()
        require(session.statuses[-1:] == [status], f"wrong status: {session.statuses}, not {status}")

    everywhere({"mode": "available"})
    with Session(home, persist=True) as session:
        starts(session.ask("hello"))
        first = session.rpc.request("get_state")["sessionFile"]
        before, seen = switch.read_bytes(), len(session.notes)
        session.send("/Away Chat ")
        session.drain()
        require(switch.read_bytes() == before, "a choice for one chat changed the machine's state")
        require(session.statuses[-1] == "away · only this chat", f"the difference is not shown: {session.statuses}")
        # A change to away also starts the check for lost requests, which may add its own line.
        require("away: this chat only" in session.notes[seen:], f"the reach is not named: {session.notes}")
        starts(session.ask("go on"), AWAY)

        # A new chat starts with the machine's state.
        session.statuses.clear()
        session.rpc.request("new_session")
        starts(session.ask("another chat"))
        require(session.statuses[-1:] == ["available"], f"the new chat took another chat's state: {session.statuses}")
        second = session.rpc.request("get_state")["sessionFile"]

    # Resumed after a restart, a chat still has its own state.
    with Session(home, persist=True) as session:
        open_chat(session, first, "away · only this chat")
        starts(session.ask("resumed"), AWAY)

        # The Tern button changes it, also to the state the machine already had.
        everywhere({"mode": "available"})
        session.quiet(4)
        require(session.statuses[-1] == "available", f"the change for every chat did not reach it: {session.statuses}")
        starts(session.ask("and now?"), AWAY, HERE)

        # So does the command, typed in another chat.
        count = len(session.requests()) + 1
        session.send("/quick chat")
        session.settled(count)
        require(session.statuses[-1] == "fast · only this chat", f"not fast here: {session.statuses}")
        open_chat(session, second, "available")
        session.send("/away")
        session.drain()
        require(saved() == {"mode": "away"}, "/away did not write the machine's state")
        open_chat(session, first, "away")
        require(notices(session.ask("back"))[-1].startswith(AWAY), "the first chat was not told")

        # For every chat while the machine already has that state, and only another chat differs.
        count = len(session.requests()) + 1
        session.send("/here chat")
        session.settled(count)
        open_chat(session, second, "away")
        since = switch.read_bytes()
        session.send("/away")
        session.drain()
        require(switch.read_bytes() != since, "the change for every chat was not written")
        open_chat(session, first, "away")

        # A chat that chose for every chat follows the file, whoever wrote it last: two
        # chats that choose at the same moment must not disagree.
        open_chat(session, second, "away")
        since = json.loads(switch.read_text())["since"]
        put(switch, json.dumps({"mode": "available", "since": since}))
        session.quiet(4)
        require(session.statuses[-1] == "available", f"the chat kept a state of its own: {session.statuses}")

        def say(text):
            """Types a command, waits for the turn it may start, and returns the lines shown since.
            After a change to away the check for lost requests may add its own."""
            seen = len(session.notes)
            session.send(text)
            wait_for(lambda: not session.rpc.request("get_state", allow_inference=True)["isStreaming"], text)
            return session.notes[seen:]

        def chat_with_its_own():
            """The machine in one state, the first chat with another of its own, the second one open."""
            everywhere(start)
            open_chat(session, first, start_state)
            say(f"{own} chat")
            require(session.statuses[-1] == f"{own_state} · only this chat", f"no state of its own: {session.statuses}")
            open_chat(session, second, start_state)

        # Each word, alone and with `all`, ends where its choice in Tern's button does: the
        # machine has that state and no chat keeps its own. With `chat` it counts here only.
        words = (("/away", "away", {"mode": "away"}),
                 ("/here", "available", {"mode": "available"}),
                 ("/quick", "fast", {"mode": "available", "pace": "fast"}))
        for index, (word, state, content) in enumerate(words):
            own, own_state, _ = words[(index + 1) % 3]
            _, start_state, start = words[(index + 2) % 3]

            for way in ("button", word, f"{word} all"):
                chat_with_its_own()
                if way == "button":
                    everywhere(content)
                else:
                    shown = say(way)
                    require(saved() == content, f"{way} did not set the machine's state: {switch.read_text()}")
                    require(f"{state}: every chat on this machine" in shown, f"{way}: {shown}")
                    require(session.statuses[-1] == state, f"{way}: not {state} where typed: {session.statuses}")
                open_chat(session, first, state)

            chat_with_its_own()
            before = switch.read_bytes()
            shown = say(f"{word} chat")
            require(switch.read_bytes() == before, f"{word} chat changed the machine's state")
            require(f"{state}: this chat only" in shown, f"{word} chat: {shown}")
            require(session.statuses[-1] == f"{state} · only this chat", f"{word} chat: {session.statuses}")
            open_chat(session, first, f"{own_state} · only this chat")

        # An unknown word changes nothing, here or elsewhere, and says what is possible.
        for typed in ("/away everyone", "/here chat all", "/quick chats"):
            before = switch.read_bytes(), session.statuses[-1], len(session.requests())
            shown = say(typed)
            require((switch.read_bytes(), session.statuses[-1], len(session.requests())) == before,
                    f"{typed} changed something: {session.statuses}")
            require(any("`all`" in note and "`chat`" in note for note in shown), f"{typed}: {shown}")

print("ok: autopilot dial in a real OMP", flush=True)
