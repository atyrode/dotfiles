import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { AssistantMessageEventStream, type AssistantMessage, type ToolCall } from "@oh-my-pi/pi-ai";
import type { ExtensionAPI } from "@oh-my-pi/pi-coding-agent";

interface Entry {
  call: { name: string; arguments: Record<string, unknown> };
}

// The subagent finds this in its assignment and runs the second list.
const SUBAGENT = "GIT-HOOKS-SUBAGENT";

export default function gitHooksProvider(pi: ExtensionAPI): void {
  const fixture = process.env.OMP_GIT_HOOKS_FIXTURE;
  if (!fixture) throw new Error("Missing Git-hook fixture directory");
  const commands: { main: Entry[]; sub: Entry[] } = JSON.parse(readFileSync(`${fixture}/commands.json`, "utf8"));
  globalThis.fetch = (() => { throw new Error("Network is forbidden in the Git-hook fixture"); }) as typeof fetch;
  pi.registerProvider("git-hooks-fixture", {
    baseUrl: "fixture://git-hooks",
    apiKey: "public-fixture-key",
    api: "git-hooks-script",
    models: [{
      id: "test",
      name: "Git-hook fixture",
      reasoning: false,
      input: ["text"],
      cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
      contextWindow: 32768,
      maxTokens: 2048,
    }],
    streamSimple(model, context) {
      const who = JSON.stringify(context.messages.find(message => message.role === "user")?.content).includes(SUBAGENT)
        ? "sub"
        : "main";
      const results = context.messages.filter(message => message.role === "toolResult" &&
        message.toolCallId.startsWith("git-hooks-"));
      const entry = commands[who][results.length];
      let toolCall: ToolCall | undefined;
      if (entry) {
        for (const tool of ["bash", "eval"]) {
          if (!context.tools?.some(t => t.name === tool)) throw new Error(`The ${who} agent has no ${tool} tool`);
        }
        toolCall = { type: "toolCall", id: `git-hooks-${results.length}`, ...entry.call };
      } else {
        writeFileSync(`${fixture}/results-${who}.json`, JSON.stringify(results));
        const spawned = context.messages.some(message => message.role === "toolResult" && message.toolCallId === "spawn");
        if (who === "main" && commands.sub.length > 0 && !spawned) {
          toolCall = {
            type: "toolCall",
            id: "spawn",
            name: "task",
            arguments: { context: "fixture", tasks: [{ name: "Probe", task: SUBAGENT }] },
          };
        } else if (who === "main" && commands.sub.length > 0 && !existsSync(`${fixture}/results-sub.json`)) {
          toolCall = { type: "toolCall", id: `wait-${context.messages.length}`, name: "wait", arguments: {} };
        }
      }
      const stream = new AssistantMessageEventStream();
      queueMicrotask(() => {
        const reason = toolCall ? "toolUse" : "stop";
        const message: AssistantMessage = {
          role: "assistant",
          content: toolCall ? [toolCall] : [{ type: "text", text: "Git-hook fixture complete" }],
          api: model.api,
          provider: model.provider,
          model: model.id,
          usage: {
            input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0,
            cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
          },
          stopReason: reason,
          timestamp: Date.now(),
        };
        stream.push({ type: "start", partial: message });
        if (toolCall) {
          stream.push({ type: "toolcall_start", contentIndex: 0, partial: message });
          stream.push({ type: "toolcall_delta", contentIndex: 0, delta: JSON.stringify(toolCall.arguments), partial: message });
          stream.push({ type: "toolcall_end", contentIndex: 0, toolCall, partial: message });
        }
        stream.push({ type: "done", reason, message });
      });
      return stream;
    },
  });
}
