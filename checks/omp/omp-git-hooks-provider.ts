import { readFileSync, writeFileSync } from "node:fs";
import { AssistantMessageEventStream, type AssistantMessage, type ToolCall } from "@oh-my-pi/pi-ai";
import type { ExtensionAPI } from "@oh-my-pi/pi-coding-agent";

export default function gitHooksProvider(pi: ExtensionAPI): void {
  const fixture = process.env.OMP_GIT_HOOKS_FIXTURE;
  if (!fixture) throw new Error("Missing Git-hook fixture directory");
  const commands: string[] = JSON.parse(readFileSync(`${fixture}/commands.json`, "utf8"));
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
      if (!context.tools?.some(tool => tool.name === "bash")) throw new Error("Missing native bash tool");
      const results = context.messages.filter(message => message.role === "toolResult" &&
        message.toolName === "bash" && message.toolCallId.startsWith("git-hooks-"));
      const command = commands[results.length];
      const toolCall: ToolCall | undefined = command === undefined ? undefined : {
        type: "toolCall",
        id: `git-hooks-${results.length}`,
        name: "bash",
        arguments: { command },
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
