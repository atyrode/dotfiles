import { readFileSync, writeFileSync } from "node:fs";
import { AssistantMessageEventStream, type AssistantMessage, type ToolCall } from "@oh-my-pi/pi-ai";
import type { ExtensionAPI } from "@oh-my-pi/pi-coding-agent";

// A plain string is a bash tool command; an object is one eval cell.
type Command = string | { language: "py" | "js"; code: string };

export default function gitHooksProvider(pi: ExtensionAPI): void {
  const fixture = process.env.OMP_GIT_HOOKS_FIXTURE;
  if (!fixture) throw new Error("Missing Git-hook fixture directory");
  const commands: Command[] = JSON.parse(readFileSync(`${fixture}/commands.json`, "utf8"));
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
      for (const tool of ["bash", "eval"]) {
        if (!context.tools?.some(t => t.name === tool)) throw new Error(`Missing native ${tool} tool`);
      }
      const results = context.messages.filter(message => message.role === "toolResult" &&
        message.toolCallId.startsWith("git-hooks-"));
      const command = commands[results.length];
      const toolCall: ToolCall | undefined = command === undefined ? undefined : {
        type: "toolCall",
        id: `git-hooks-${results.length}`,
        name: typeof command === "string" ? "bash" : "eval",
        arguments: typeof command === "string" ? { command } : command,
      };
      if (!toolCall) writeFileSync(`${fixture}/results.json`, JSON.stringify(results));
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
