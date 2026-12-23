// Who works and who waits, reported by each session's own copy of the plugin.
// OMP sends a session events about its direct subagents only, and subagents can
// run on worker threads, which share no variables. BroadcastChannel is the
// platform's channel between threads of one process.
import type { ExtensionAPI, ExtensionContext } from "@oh-my-pi/pi-coding-agent";

const CHANNEL = "omp-autopilot";
// A job can start just after the `wait` for it, or end without ending the wait.
const LOOK_AGAIN_MS = 10_000;

export interface Report {
  id: string;
  /** The agent type, or "main". */
  type: string;
  state: "working" | "waiting" | "ended";
  /** When this state began, in milliseconds. */
  since: number;
  /** While waiting: the background jobs it owns. */
  jobs: { id: string; label: string; agent?: string }[];
  /** While waiting without a job: the agent it asked last. */
  asked?: string;
  /** While waiting without either: the service it started last, which may still report. */
  service?: string;
}

/** Follows this session and calls `report` when it starts to work, to wait, or ends. */
function followSession(pi: ExtensionAPI, report: (own: Report) => void): void {
  let own: Report | undefined;
  let asked: string | undefined;
  let service: string | undefined;
  let blocked = false; // in a `wait`, or paused for background work: not while it thinks about a result

  function set(ctx: ExtensionContext, state: Report["state"]) {
    if (own?.state === state && state !== "waiting") return;
    const running = state === "waiting" ? ctx.getAsyncJobSnapshot()?.running ?? [] : [];
    const jobs = running.map((job) => ({ id: job.id, label: job.label, agent: job.agentId }));
    const question = state === "waiting" && running.length === 0 ? asked : undefined;
    if (own?.state === state && own.asked === question && own.jobs.map((job) => job.id).join() === jobs.map((job) => job.id).join()) return;
    own = {
      id: ctx.agent.id,
      type: ctx.agent.kind === "main" ? "main" : ctx.agent.name,
      state,
      // An agent calls `wait` again and again for one result: that is one wait.
      since: own?.state === state ? own.since : Date.now(),
      jobs,
      asked: question,
      service: state === "waiting" && running.length === 0 && !question ? service : undefined,
    };
    report(own);
  }

  pi.on("session_start", (_event, ctx) => {
    ctx.setInterval(() => {
      if (blocked && own?.state === "waiting") set(ctx, "waiting");
    }, LOOK_AGAIN_MS);
  });
  // The agent it asked has answered: the next wait is not for that answer.
  pi.on("message_end", ({ message }) => {
    if (message.role === "custom" && message.customType === "irc:incoming"
      && (message.details as { from?: string } | undefined)?.from === asked) asked = undefined;
  });
  pi.on("agent_start", (_event, ctx) => {
    asked = undefined;
    blocked = false;
    set(ctx, "working");
  });
  pi.on("tool_execution_start", (event, ctx) => {
    if (event.toolName === "write") {
      const peer = /^agent:\/\/([^/?]+)$/.exec((event.args as { path?: string } | undefined)?.path ?? "")?.[1];
      if (peer && peer !== "all") asked = peer;
    }
    if (event.toolName === "bash") service = (event.args as { name?: string } | undefined)?.name || service;
    blocked = event.toolName === "wait";
    set(ctx, event.toolName === "wait" ? "waiting" : "working");
  });
  pi.on("tool_execution_end", (event) => {
    if (event.toolName === "wait") blocked = false;
    // A shell redirect to agent://… asks too. OMP adds this line to the command's result.
    if (event.toolName !== "bash") return;
    const text = JSON.stringify((event.result as { content?: unknown } | undefined)?.content ?? "");
    const peer = [...text.matchAll(/\[agent:\/\/([^\s/?\]:]+): Delivered to /g)].at(-1)?.[1];
    if (peer && peer !== "all") asked = peer;
  });
  pi.on("agent_end", (event, ctx) => {
    blocked = event.awaitingAsyncWork === true;
    set(ctx, blocked ? "waiting" : "ended");
  });
  pi.on("session_shutdown", (_event, ctx) => set(ctx, "ended"));
}

/**
 * In the main session returns the live view of the agents that report, itself
 * included, and the ids of those that ended: OMP lists one a moment longer. In a
 * subagent it only reports.
 */
export function trackAgents(pi: ExtensionAPI, changed: () => void): { agents: ReadonlyMap<string, Report>; ended: ReadonlySet<string> } {
  const agents = new Map<string, Report>();
  const ended = new Set<string>();
  let channel: BroadcastChannel | undefined;

  function keep(report: Report) {
    if (report.state === "ended") {
      agents.delete(report.id);
      ended.add(report.id);
    } else {
      agents.set(report.id, report);
      ended.delete(report.id);
    }
    changed();
  }

  pi.on("session_start", (_event, ctx) => {
    channel?.close();
    channel = new BroadcastChannel(CHANNEL);
    // Never keep a finished process or worker alive.
    (channel as { unref?: () => void }).unref?.();
    if (ctx.agent.kind === "main") channel.onmessage = (event: MessageEvent) => keep(event.data as Report);
  });
  followSession(pi, (own) => {
    if (own.type === "main") keep(own);
    else channel?.postMessage(own);
  });
  pi.on("session_switch", () => {
    agents.clear();
    ended.clear();
  });
  pi.on("session_shutdown", () => {
    channel?.close();
    channel = undefined;
  });

  // An agent that was killed, or whose worker died, reports nothing more.
  pi.events.on("task:subagent:lifecycle", (data) => {
    const { id, status } = data as { id: string; status: string };
    if (status === "started") {
      ended.delete(id);
      return;
    }
    ended.add(id);
    for (const known of agents.keys()) if (known === id || known.startsWith(`${id}.`)) agents.delete(known);
    changed();
  });
  return { agents, ended };
}
