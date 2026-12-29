"""An offline OMP session with the autopilot package, shared by its checks."""

import importlib.util
import json
import os
from pathlib import Path
import signal
import sys
import time


sys.dont_write_bytecode = True
rpc_fixture, omp, package = map(Path, sys.argv[1:4])
spec = importlib.util.spec_from_file_location("context_check", rpc_fixture)
context = importlib.util.module_from_spec(spec)
spec.loader.exec_module(context)
require, put = context.require, context.put

# Records what each model request contains. While the "hold" file exists the
# answer waits, which keeps the session working. While "prepare" exists a prompt
# waits before it reaches the model. While "full" exists an answer reports a full
# context, which OMP compacts after the run; "hold-summary" makes that wait.
#
# While "hold-agents" exists, only the answers to subagents wait.
#
# The answer reports the check for lost requests as done, unless "unfinished" exists.
# "RUN [[tool, arguments], ...]" in a prompt makes the main agent call these
# tools one after another, "DO [...]" in an assignment does so for a subagent.
# "offered.jsonl" has the tools that each request of a subagent offers the model.
PROVIDER = '''
import { randomUUID } from "node:crypto";
import { appendFileSync, existsSync } from "node:fs";
import { join } from "node:path";
import { isMainThread } from "node:worker_threads";
import { AssistantMessageEventStream } from "@oh-my-pi/pi-ai";
export default (pi) => {
  globalThis.fetch = () => { throw new Error("Network is forbidden in the autopilot fixture"); };
  pi.on("before_agent_start", async () => {
    while (existsSync(join(process.env.HOME, "prepare"))) await new Promise((resolve) => setTimeout(resolve, 20));
  });
  pi.on("session_start", (_event, ctx) => {
    appendFileSync(join(process.env.HOME, "sessions.jsonl"), JSON.stringify({ id: ctx.agent.id, worker: !isMainThread }) + "\\n");
  });
  pi.registerProvider("autopilot-fixture", {
    baseUrl: "fixture://autopilot", apiKey: "public-fixture-key", api: "autopilot-fixture",
    models: [{ id: "test", name: "Autopilot fixture", reasoning: false, input: ["text", "image"],
      cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 }, contextWindow: 131072, maxTokens: 2048 }],
    streamSimple(model, context) {
      const texts = context.messages.filter(({ role }) => role !== "assistant").map(({ content }) =>
        typeof content === "string" ? content : content.map((block) => block.text ?? "").join("\\n"));
      const stream = new AssistantMessageEventStream();
      const summary = String(context.systemPrompt).includes("context summarization assistant")
        || /<conversation>|The messages above are a conversation to summarize/.test(texts.join("\\n"));
      const script = (kind) => {
        const pattern = new RegExp(`(?:^|\\n)${kind} (.*)$`, "m");
        const index = context.messages.findLastIndex(({ role, content }) => role === "user"
          && pattern.test(typeof content === "string" ? content : content.map((block) => block.text ?? "").join("\\n")));
        if (index === -1) return;
        const { content } = context.messages[index];
        const steps = JSON.parse(pattern.exec(typeof content === "string" ? content : content.map((block) => block.text ?? "").join("\\n"))[1]);
        return { step: steps[context.messages.slice(index).filter(({ role }) => role === "toolResult").length] };
      };
      const main = script("RUN");
      const agent = main ? undefined : script("DO");
      const [name, args] = (main ?? agent)?.step ?? [];
      const toolCall = name && { type: "toolCall", id: `fixture-${randomUUID()}`, name, arguments: args };
      const log = summary ? "summaries.jsonl" : agent ? "agents.jsonl" : "requests.jsonl";
      appendFileSync(join(process.env.HOME, log), JSON.stringify(texts) + "\\n");
      if (agent) appendFileSync(join(process.env.HOME, "offered.jsonl"), JSON.stringify({ text: texts.join("\\n"), tools: (context.tools ?? []).map((tool) => tool.name) }) + "\\n");
      const asked = [...texts.join("\\n").matchAll(/end with this line: (Checked \\d+ items?\\.)/g)].at(-1);
      const answer = asked && !existsSync(join(process.env.HOME, "unfinished")) ? `Fixture answer\\n${asked[1]}` : "Fixture answer";
      const input = !summary && existsSync(join(process.env.HOME, "full")) ? 128000 : 1;
      const finish = () => {
        if (existsSync(join(process.env.HOME, summary ? "hold-summary" : "hold"))
          || (agent && existsSync(join(process.env.HOME, "hold-agents")))) return setTimeout(finish, 20);
        const reason = toolCall ? "toolUse" : "stop";
        const message = {
          role: "assistant", content: [toolCall || { type: "text", text: answer }],
          api: model.api, provider: model.provider, model: model.id, stopReason: reason, timestamp: Date.now(),
          usage: { input, output: 1, cacheRead: 0, cacheWrite: 0, totalTokens: input + 1,
            cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } } };
        stream.push({ type: "start", partial: message });
        if (toolCall) {
          stream.push({ type: "toolcall_start", contentIndex: 0, partial: message });
          stream.push({ type: "toolcall_delta", contentIndex: 0, delta: JSON.stringify(args), partial: message });
          stream.push({ type: "toolcall_end", contentIndex: 0, toolCall, partial: message });
        }
        stream.push({ type: "done", reason, message });
      };
      queueMicrotask(finish);
      return stream;
    },
  });
};
'''


class Session:
    def __init__(self, home, persist=False, tools=",", settings=None):
        self.home = home
        self.tools = tools
        self.log = home / "requests.jsonl"
        for log in home.glob("*.jsonl"):
            log.unlink()
        self.statuses = []
        self.notes = []
        self.failures = []
        self.form = {}  # his answer to every form; None leaves it open until answer()
        self.open_form = None
        self.shown = []  # the plugin's messages, as the chat shows them
        self.rpc = context.Rpc(omp, home, home / "work", extensions=True, persist=persist, model="autopilot-fixture/test",
                               tools=tools, settings=settings, mode="rpc-ui" if "ask" in tools else "rpc")
        receive = self.rpc.receive
        self.rpc.receive = lambda deadline: self.observe(receive(deadline))

    def __enter__(self):
        self.rpc.__enter__()
        return self

    def __exit__(self, kind, *failure):
        if self.tools != ",":
            # OMP gives agents that still run 30 seconds to end. Do not wait for them.
            os.killpg(self.rpc.process.pid, signal.SIGKILL)
            self.rpc.process.wait(timeout=10)
            self.rpc.process.returncode = 0
        self.rpc.__exit__(kind, *failure)
        require(kind is not None or not self.failures, f"extension failed: {self.failures}")

    def observe(self, frame):
        """Records what the plugin shows, also while OMP starts."""
        if frame.get("type") == "extension_ui_request":
            if frame.get("method") == "setStatus" and frame.get("statusKey") == "dial":
                self.statuses.append(frame.get("statusText"))
            elif frame.get("method") == "notify":
                self.notes.append(frame.get("message"))
        message = frame.get("message") or {}
        if frame.get("type") == "message_start" and message.get("customType") == "autopilot":
            self.shown.append(message.get("content"))
        if frame.get("method") == "form":
            self.open_form = frame["id"]
            if self.form is not None:
                self.answer(self.form)
        if frame.get("type") == "extension_error":
            self.failures.append(frame)
        return frame

    def answer(self, data):
        response = {"type": "extension_ui_response", "id": self.open_form, "data": data}
        self.rpc.process.stdin.write((json.dumps(response) + "\n").encode())
        self.rpc.process.stdin.flush()

    def until(self, done, what):
        deadline = time.monotonic() + context.TIMEOUT
        while not done(self.rpc.receive(deadline)):
            require(time.monotonic() < deadline, f"timed out waiting for {what}")

    def send(self, text, **fields):
        """Submits text as the operator does and returns once it is accepted."""
        self.rpc.counter += 1
        request = f"away-{self.rpc.counter}"
        self.rpc.process.stdin.write((json.dumps({"id": request, "type": "prompt", "message": text, **fields}) + "\n").encode())
        self.rpc.process.stdin.flush()

        def accepted(frame):
            if frame.get("id") != request:
                return False
            require(frame.get("success") is True, f"{text} was refused: {frame}")
            return True

        self.until(accepted, text)

    def requests(self, log="requests"):
        path = self.home / f"{log}.jsonl"
        # Only whole lines: OMP may be writing the last one.
        return [json.loads(line) for line in path.read_text().split("\n")[:-1]] if path.exists() else []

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
        self.drain()
        require(len(self.requests()) == before, "an idle session started a turn")

    def drain(self):
        """Reads the frames sent so far."""
        self.rpc.request("get_state", allow_inference=True)


def wait_for(done, what):
    """Waits for something the fixture writes; a held request sends no frames."""
    deadline = time.monotonic() + context.TIMEOUT
    while not done():
        require(time.monotonic() < deadline, f"timed out waiting for {what}")
        time.sleep(0.02)


def notices(request):
    return [text for text in request if text.startswith("Operator ")]


def starts(request, *expected):
    found = notices(request)
    require(len(found) == len(expected) and all(map(str.startswith, found, expected)),
            f"expected notices {expected}, got {found}")
