"""Exercise away-switch.js in a real OMP: the file, the status line, and what the model is told."""

import importlib.util
import json
from pathlib import Path
import stat
import sys
import tempfile
import time


sys.dont_write_bytecode = True
rpc_fixture, omp, extension = map(Path, sys.argv[1:])
spec = importlib.util.spec_from_file_location("context_check", rpc_fixture)
context = importlib.util.module_from_spec(spec)
spec.loader.exec_module(context)
require, put = context.require, context.put

AWAY, HERE, FAST = "Operator away.", "Operator available.", "Operator fast."
UNKNOWN = "Operator state unknown."

# Records what each model request contains. While the "hold" file exists the
# answer waits, which keeps the session working.
PROVIDER = '''
import { appendFileSync, existsSync } from "node:fs";
import { join } from "node:path";
import { AssistantMessageEventStream } from "@oh-my-pi/pi-ai";
export default (pi) => {
  globalThis.fetch = () => { throw new Error("Network is forbidden in the away-switch fixture"); };
  pi.registerProvider("away-fixture", {
    baseUrl: "fixture://away", apiKey: "public-fixture-key", api: "away-fixture",
    models: [{ id: "test", name: "Away fixture", reasoning: false, input: ["text"],
      cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 }, contextWindow: 131072, maxTokens: 2048 }],
    streamSimple(model, context) {
      const texts = context.messages.filter(({ role }) => role !== "assistant").map(({ content }) =>
        typeof content === "string" ? content : content.map((block) => block.text ?? "").join("\\n"));
      appendFileSync(join(process.env.HOME, "requests.jsonl"), JSON.stringify(texts) + "\\n");
      const stream = new AssistantMessageEventStream();
      const finish = () => {
        if (existsSync(join(process.env.HOME, "hold"))) return setTimeout(finish, 20);
        stream.push({ type: "done", reason: "stop", message: {
          role: "assistant", content: [{ type: "text", text: "Fixture answer" }],
          api: model.api, provider: model.provider, model: model.id, stopReason: "stop", timestamp: Date.now(),
          usage: { input: 1, output: 1, cacheRead: 0, cacheWrite: 0, totalTokens: 2,
            cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } } } });
      };
      queueMicrotask(finish);
      return stream;
    },
  });
};
'''


class Session:
    def __init__(self, home):
        self.home = home
        self.log = home / "requests.jsonl"
        self.log.unlink(missing_ok=True)
        self.statuses = []
        self.notes = []
        self.rpc = context.Rpc(omp, home, home / "work", extensions=True, model="away-fixture/test")

    def __enter__(self):
        self.rpc.__enter__()
        return self

    def __exit__(self, *failure):
        self.rpc.__exit__(*failure)

    def frame(self, deadline):
        frame = self.rpc.receive(deadline)
        if frame.get("type") == "extension_ui_request":
            if frame.get("method") == "setStatus" and frame.get("statusKey") == "away-switch":
                self.statuses.append(frame.get("statusText"))
            elif frame.get("method") == "notify":
                self.notes.append(frame.get("message"))
        require(frame.get("type") != "extension_error", f"extension failed: {frame}")
        return frame

    def until(self, done, what):
        deadline = time.monotonic() + context.TIMEOUT
        while not done(self.frame(deadline)):
            require(time.monotonic() < deadline, f"timed out waiting for {what}")

    def send(self, text):
        """Submits text as the operator does and returns once it is accepted."""
        self.rpc.counter += 1
        request = f"away-{self.rpc.counter}"
        self.rpc.process.stdin.write((json.dumps({"id": request, "type": "prompt", "message": text}) + "\n").encode())
        self.rpc.process.stdin.flush()

        def accepted(frame):
            if frame.get("id") != request:
                return False
            require(frame.get("success") is True, f"{text} was refused: {frame}")
            return True

        self.until(accepted, text)

    def requests(self):
        return [json.loads(line) for line in self.log.read_text().splitlines()] if self.log.exists() else []

    def settled(self, count):
        """Waits for the run that makes model request number `count` to end, and returns that request."""
        self.until(lambda frame: frame.get("type") == "agent_end" and len(self.requests()) >= count, f"request {count}")
        require(len(self.requests()) == count, f"expected {count} model requests, got {len(self.requests())}")
        return self.requests()[-1]

    def ask(self, text):
        count = len(self.requests()) + 1
        self.send(text)
        return self.settled(count)

    def quiet(self, seconds):
        """Lets the session run on its own and requires that it asks the model nothing."""
        before = len(self.requests())
        time.sleep(seconds)
        self.rpc.counter += 1
        request = f"away-{self.rpc.counter}"
        self.rpc.process.stdin.write((json.dumps({"id": request, "type": "get_state"}) + "\n").encode())
        self.rpc.process.stdin.flush()
        self.until(lambda frame: frame.get("id") == request, "get_state")
        require(len(self.requests()) == before, "an idle session started a turn")


def notices(request):
    return [text for text in request if text.startswith("Operator ")]


def starts(request, *expected):
    found = notices(request)
    require(len(found) == len(expected) and all(map(str.startswith, found, expected)),
            f"expected notices {expected}, got {found}")


with tempfile.TemporaryDirectory(prefix="away-switch-") as temporary:
    home = Path(temporary).resolve() / "home"
    (home / "work").mkdir(parents=True)
    extensions = home / ".omp/agent/extensions"
    put(extensions / "away-switch.js", extension.read_text())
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

    # Missing file: unknown in the status line, nothing said to the agent, nothing written.
    with Session(home) as session:
        starts(session.ask("hello"))
        require(session.statuses[-1] == "operator unknown", f"wrong status: {session.statuses}")
        require(not switch.exists(), "reading the state created the file")

        # The first flip creates the file. An idle agent is told without a turn.
        session.send("/away")
        require(saved() == {"mode": "away"} and session.statuses[-1] == "operator away", f"not away: {session.statuses}")
        session.quiet(1)
        starts(session.ask("go on"), AWAY)

        # The same command again changes nothing and repeats nothing.
        before = switch.read_bytes()
        session.send("/away")
        require(session.notes[-1:] == ["Already away"] and switch.read_bytes() == before, "a repeated /away was not a no-op")

        # Coming back wakes the agent, so that it presents what it prepared.
        # A phone keyboard capitalizes the command and adds a space.
        session.send("/Here ")
        starts(session.settled(3), AWAY, HERE)
        require(saved() == {"mode": "available"} and session.statuses[-1] == "operator available", "not available")

        # A working agent hears it at its next step, without waiting for a prompt.
        hold.touch()
        session.send("long work")
        session.until(lambda _: len(session.requests()) == 4, "the long turn")
        session.send("/away")
        hold.unlink()
        starts(session.settled(5), AWAY, HERE, AWAY)

        # Two flips before that step: the agent must end up with the last one.
        hold.touch()
        session.send("more work")
        session.until(lambda _: len(session.requests()) == 6, "the second long turn")
        session.send("/here")
        session.send("/away")
        hold.unlink()
        session.until(lambda frame: frame.get("type") == "agent_end", "the end of the second long turn")
        require(notices(session.ask("still there?"))[-1].startswith(AWAY), "the last flip did not win")

        # Fast wakes the agent too. The release timer must still read "available".
        session.send("/here")
        session.settled(len(session.requests()) + 1)
        count = len(session.requests())
        session.send("/Quick")
        require(notices(session.settled(count + 1))[-1].startswith(FAST), "the agent was not told about the pace")
        require(saved() == {"mode": "available", "pace": "fast"} and session.statuses[-1] == "operator fast", "not fast")

        # Leaving fast for available clears the pace.
        session.send("/here")
        require(notices(session.settled(count + 2))[-1].startswith(HERE) and saved() == {"mode": "available"}, "still fast")
        session.send("/away")
        require(saved() == {"mode": "away"}, "not away again")

    # A new session hears that he is away with its first prompt, once.
    with Session(home) as session:
        starts(session.ask("hello"), AWAY)
        starts(session.ask("again"), AWAY)

        # A flip made elsewhere shows by itself, starts no turn, and is known at the next one.
        put(switch, '{"mode":"available","since":"2026-01-01T00:00:00.000Z"}')
        session.quiet(4)
        require(session.statuses[-1] == "operator available", f"another session's flip is not shown: {session.statuses}")
        starts(session.ask("and now?"), AWAY, HERE)

        # The switch in Tern writes the pace the same way.
        put(switch, '{"mode":"available","pace":"fast","since":"2026-01-01T00:00:00.000Z"}')
        starts(session.ask("faster"), AWAY, HERE, FAST)

        # So does one made right before a prompt.
        put(switch, '{"mode":"away","since":"2026-01-01T00:00:00.000Z"}')
        starts(session.ask("quick"), AWAY, HERE, FAST, AWAY)

        # A new conversation in the same process hears it again.
        session.rpc.request("new_session")
        starts(session.ask("fresh"), AWAY)

        # A damaged file while away: act as if he is available.
        for damaged in ('{"mode":"awa', "null", "[]", '{"mode":"holiday"}'):
            put(switch, damaged)
            request = session.ask("damaged")
            starts(request, AWAY, UNKNOWN)
            require(session.statuses[-1] == "operator unknown", f"damage is not shown: {session.statuses}")

        # The commands repair it.
        session.send("/away")
        require(saved() == {"mode": "away"}, "/away did not repair the file")

    # A new session with a damaged file is not told anything: it acts as if he is available.
    put(switch, "")
    with Session(home) as session:
        starts(session.ask("hello"))

        # A switch that cannot be saved says so and does not mislead the agent.
        switch.unlink()
        switch.mkdir()
        session.send("/away")
        require("could not be saved" in session.notes[-1], f"no error shown: {session.notes}")
        starts(session.ask("go on"))
        require([entry.name for entry in switch.parent.iterdir()] == ["presence.json"], "a temporary file was left behind")

print("ok: away switch in a real OMP", flush=True)
