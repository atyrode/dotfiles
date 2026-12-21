import { appendFileSync, writeFileSync } from "node:fs";
import {
  AssistantMessageEventStream,
  type AssistantMessage,
  type Context,
  type Model,
  type TextContent,
  type ToolCall,
  type ToolResultMessage,
  type Usage,
} from "@oh-my-pi/pi-ai";
import type { ExtensionAPI } from "@oh-my-pi/pi-coding-agent";
import { AsyncJobManager, agentProgress } from "@oh-my-pi/pi-coding-agent/async";

const provider = "native-routing-fixture";
const zeroUsage: Usage = {
  input: 0,
  output: 0,
  cacheRead: 0,
  cacheWrite: 0,
  totalTokens: 0,
  cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
};
const gridAgents = ["task", "scout", "sonic", "reviewer", "security-reviewer"];
const retryAgents = ["task", "reviewer", "scout"];
const adaptiveAgents = ["reviewer"];
type Block = TextContent | ToolCall;

function requiredEnvironment(name: string): string {
  const value = process.env[name];
  if (!value) throw new Error(`${name} is required by the native routing fixture`);
  return value;
}

function emit(model: Model, blocks: Block[], fail = false): AssistantMessageEventStream {
  const stream = new AssistantMessageEventStream();
  queueMicrotask(() => {
    const reason = fail ? "error" : blocks.some(block => block.type === "toolCall") ? "toolUse" : "stop";
    const message: AssistantMessage = {
      role: "assistant",
      content: blocks,
      api: model.api,
      provider: model.provider,
      model: model.id,
      usage: zeroUsage,
      stopReason: reason,
      timestamp: Date.now(),
      ...(fail ? { errorStatus: 503, errorMessage: "503 native routing fixture temporarily unavailable" } : {}),
    };
    stream.push({ type: "start", partial: message });
    blocks.forEach((block, contentIndex) => {
      if (block.type === "text") {
        stream.push({ type: "text_start", contentIndex, partial: message });
        stream.push({ type: "text_delta", contentIndex, delta: block.text, partial: message });
        stream.push({ type: "text_end", contentIndex, content: block.text, partial: message });
      } else {
        stream.push({ type: "toolcall_start", contentIndex, partial: message });
        stream.push({ type: "toolcall_delta", contentIndex, delta: JSON.stringify(block.arguments), partial: message });
        stream.push({ type: "toolcall_end", contentIndex, toolCall: block, partial: message });
      }
    });
    if (fail) stream.push({ type: "error", reason: "error", error: message });
    else stream.push({ type: "done", reason, message });
  });
  return stream;
}

function invocation(context: Context): { scenario: string; agent: string } {
  const userText = context.messages
    .filter(message => message.role === "user")
    .map(message => typeof message.content === "string"
      ? message.content
      : message.content.filter(block => block.type === "text").map(block => block.text).join("\n"))
    .join("\n");
  const matches = [...userText.matchAll(/OMP_NATIVE_ROUTING:(grid|retry|adaptive):([a-z-]+)/g)];
  const match = matches.at(-1);
  if (!match) throw new Error("Unexpected model request without a native routing assignment");
  return { scenario: match[1], agent: match[2] };
}

function yielded(id: string, data: unknown, type?: string[]): ToolCall {
  return { type: "toolCall", id, name: "yield", arguments: { data, ...(type ? { type } : {}) } };
}

function childResponse(model: Model, context: Context, scenario: string, agent: string): AssistantMessageEventStream {
  const yieldResults = context.messages.filter(message =>
    message.role === "toolResult" && message.toolName === "yield" &&
    message.toolCallId.startsWith(`native-routing-${scenario}-${agent}-`));
  if (yieldResults.some(message => message.isError)) {
    throw new Error(`Native ${agent} rejected its fixture yield: ${JSON.stringify(yieldResults)}`);
  }
  if (yieldResults.length > 0) {
    // Native array-typed sections are nonterminal. A data-less string-typed
    // yield closes the flow while preserving the already validated sections.
    if (agent !== "reviewer" || yieldResults.length !== 3) {
      throw new Error(`Unexpected continuation after ${agent}'s terminal yield`);
    }
    return emit(model, [{
      type: "toolCall",
      id: `native-routing-${scenario}-${agent}-final`,
      name: "yield",
      arguments: { type: "result" },
    }]);
  }
  const id = `native-routing-${scenario}-${agent}-yield`;
  switch (agent) {
    case "reviewer":
      return emit(model, [
        yielded(`${id}-correctness`, "correct", ["overall_correctness"]),
        yielded(`${id}-explanation`, "The disposable routing fixture completed without repository changes.", ["explanation"]),
        yielded(`${id}-confidence`, 1, ["confidence"]),
      ]);
    case "security-reviewer":
      return emit(model, [yielded(id, {
        coverage_summary: "Only the disposable routing fixture was assigned; no vulnerability claim is made.",
        findings: [],
        reviewed_paths: [],
      })]);
    case "scout":
      return emit(model, [yielded(id, {
        summary: "Native routing fixture completed.",
        files: [],
        architecture: "The pinned OMP task tool selected the bundled scout.",
      })]);
    default:
      return emit(model, [{ type: "text", text: `native routing ${agent} completed` }]);
  }
}

export default function nativeRoutingProvider(pi: ExtensionAPI): void {
  const observation = requiredEnvironment("OMP_NATIVE_ROUTING_OBSERVATION");
  // This fixture never serves HTTP. Fail closed if any background subsystem
  // attempts fetch instead of using the deterministic provider callback.
  globalThis.fetch = (() => { throw new Error("Network access is forbidden in the native routing fixture"); }) as typeof fetch;
  pi.registerProvider(provider, {
    baseUrl: "fixture://native-routing",
    apiKey: "public-zero-cost-fixture-key",
    api: "native-routing-script",
    models: ["main", "default", "task", "smol", "slow", "lead", "default-fallback", "task-fallback", "slow-fallback"]
      .map(id => ({
        id,
        name: `Native routing fixture ${id}`,
        reasoning: true,
        thinking: { mode: "effort" as const, efforts: ["minimal", "low", "medium", "high", "xhigh", "max"] as const },
        input: ["text" as const],
        cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
        contextWindow: 32768,
        maxTokens: 2048,
      })),
    streamSimple(model, context, options) {
      const tools = context.tools?.map(tool => tool.name).sort() ?? [];
      // The advisor is the only request that carries the advise tool. It
      // reviews the parent's transcript, so it answers in plain text and
      // never takes part in the task flow.
      const advisor = tools.includes("advise");
      const { scenario, agent } = advisor ? { scenario: "adaptive", agent: "advisor" } : invocation(context);
      const kind = advisor ? "advisor" : tools.length === 0 ? "auxiliary" : agent === "parent" ? "parent" : "child";
      if (kind === "child" && ["reviewer", "scout", "security-reviewer"].includes(agent) && !tools.includes("yield")) {
        throw new Error(`Unexpected ${agent} child request without its native yield tool`);
      }
      if (kind === "child" && ["task", "sonic"].includes(agent) && tools.includes("yield")) {
        throw new Error(`Unexpected ${agent} child request with a schema-only yield tool`);
      }
      appendFileSync(observation, JSON.stringify({
        scenario,
        agent,
        kind,
        provider: model.provider,
        model: model.id,
        thinking: options?.reasoning ?? null,
        disableReasoning: options?.disableReasoning === true,
        tools,
      }) + "\n");
      // Task labels use the tiny role and have no tool slate. They are real
      // utility inference, not a child turn, and require a plain-text answer.
      if (kind === "auxiliary") return emit(model, [{ type: "text", text: "Observe native routing fixture" }]);
      if (kind === "advisor") return emit(model, [{ type: "text", text: "No advice." }]);
      if (agent !== "parent") {
        if (scenario === "retry" && model.id === "lead") return emit(model, [], true);
        return childResponse(model, context, scenario, agent);
      }
      const agents = scenario === "grid" ? gridAgents : scenario === "retry" ? retryAgents : adaptiveAgents;
      const launched = context.messages.filter((message): message is ToolResultMessage =>
        message.role === "toolResult" && message.toolName === "task" &&
        message.toolCallId.startsWith(`native-routing-${scenario}-`));
      if (launched.length > agents.length) throw new Error("Native task returned too many fixture results");
      // Since 19.4.10, a nonblocking bundled agent's task receipt names a
      // native job; its settled progress and structured output stay on that job.
      const results = launched.map((message, index) => {
        if (message.isError) throw new Error(`Native task refused fixture spawn ${message.toolCallId}`);
        const id = `NativeRoute${index + 1}`;
        const job = AsyncJobManager.instance()?.getJob(id);
        if (!job) throw new Error(`Native task did not register job ${id}`);
        if (job.status === "running") return;
        const progress = agentProgress(job.latestDetails, id);
        return {
          agent: progress?.agent,
          agentSource: progress?.agentSource,
          status: progress?.status,
          resolvedModelIsFallback: progress?.resolvedModelIsFallback,
          extractedToolData: progress?.extractedToolData,
          job: { status: job.status, structured: job.structured },
        };
      });
      if (results.some(result => !result)) {
        return emit(model, [{
          type: "toolCall",
          id: `native-routing-wait-${context.messages.length}`,
          name: "wait",
          arguments: {},
        }]);
      }
      if (results.length === agents.length) {
        writeFileSync(`${observation}.${scenario}-results.json`, JSON.stringify(results));
        return emit(model, [{ type: "text", text: `native routing ${scenario} finished` }]);
      }
      const child = agents[results.length];
      return emit(model, [{
        type: "toolCall",
        id: `native-routing-${scenario}-${child}`,
        name: "task",
        arguments: {
          name: `NativeRoute${results.length + 1}`,
          agent: child,
          task: `OMP_NATIVE_ROUTING:${scenario}:${child}\nComplete this disposable routing observation without reading or changing repository files.`,
          schemaMode: "strict",
        },
      }]);
    },
  });
}
