// Notices waiting agents and acts on the operator's autonomy dial. See ../README.md.
import type { ExtensionAPI, ExtensionContext } from "@oh-my-pi/pi-coding-agent";
import { type Report, trackAgents } from "./agents.ts";
import { decide, duration, LIMITS, type Limits, waitKey, waitsFor } from "./decide.ts";
import { trackDelivery } from "./delivery.ts";
import { type DialState, type Mode, modeOf, registerDial } from "./dial.ts";
import { lowerCommands } from "./priority.ts";
import { limitSpawns } from "./spawns.ts";

const POLL_MS = 3000;
// OMP keeps the timer of a replaced version running in an open session. The first
// version stops when no command is called "waits", and clears the "autopilot" status.
const LIST_COMMAND = "waiting";
const STATUS_KEY = "dial";

const agentCount = (count: number) => (count === 1 ? "1 agent" : `${count} agents`);

export function autopilot(pi: ExtensionAPI, limits: Record<Mode, Limits> = LIMITS): void {
  let main: ExtensionContext | undefined; // set in the main session only
  let dial: DialState = "unknown";
  let status: string | undefined;
  let off = false; // switched off in the settings while the session is open

  /**
   * The agents of this chat. Those that report here are not all: one started
   * before the plugin does not. OMP's own list has those, but not a lead's helpers.
   */
  function liveAgents(ctx: ExtensionContext): { reporting: Report[]; silent: string[] } {
    const reporting = [...agents.values()].filter((agent) => agent.type !== "main");
    const silent = new Set<string>();
    for (const { type, agentId } of ctx.getAsyncJobSnapshot()?.running ?? []) {
      if (type === "task" && agentId && !agents.has(agentId) && !ended.has(agentId)) silent.add(agentId);
    }
    return { reporting, silent: [...silent] };
  }

  function showStatus() {
    if (!main || off) return;
    const { reporting, silent } = liveAgents(main);
    const count = reporting.length + silent.length;
    const next = (dial === "unknown" ? "dial unknown" : dial) + (count === 0 ? "" : ` · ${agentCount(count)}`);
    if (next !== status) main.ui.setStatus(STATUS_KEY, status = next);
  }

  limitSpawns(pi);
  const { agents, ended } = trackAgents(pi, showStatus);
  const delivery = trackDelivery(pi);
  const pollDial = registerDial(pi, delivery, (ctx, state) => {
    main = ctx;
    dial = state;
    status = undefined; // Another conversation in the same process starts without one.
    showStatus();
  });

  let interrupted = false;
  let lastMessage: number | undefined;
  let day = "";
  let messagesToday = 0;
  let named = new Set<string>();

  function check(ctx: ExtensionContext, state: DialState) {
    const now = Date.now();
    const today = new Date(now).toISOString().slice(0, 10);
    if (today !== day) {
      day = today;
      messagesToday = 0;
    }
    const mode = modeOf(state);
    const message = decide({
      now, mode, limits: limits[mode], working: delivery.working(), interrupted,
      agents: agents.values(), named, lastMessage, messagesToday,
    });
    if (!message) return;
    if (!delivery.send(ctx, { customType: "autopilot", content: message.text, display: true }, mode === "away" ? "check" : undefined)) return;
    lastMessage = now;
    messagesToday += 1;
    // Forget waits that are over, so that the set stays as small as the agents.
    const current = new Set([...agents.values()].map(waitKey));
    named = new Set([...named, ...message.named].filter((key) => current.has(key) || message.named.includes(key)));
  }

  pi.on("session_start", (_event, ctx) => {
    if (ctx.agent.kind !== "main") return;
    ctx.setInterval(() => {
      // Switched off in the settings: OMP takes the commands away, but not the timer.
      const wasOff = off;
      off = !pi.getCommands().some((command) => command.name === LIST_COMMAND);
      if (off !== wasOff) {
        status = undefined;
        if (off) ctx.ui.setStatus(STATUS_KEY, undefined);
      }
      if (off) return;
      // One pass covers the commands of all agents: worker threads share the process.
      lowerCommands();
      const state = pollDial(ctx);
      showStatus();
      check(ctx, state);
    }, POLL_MS);
  });

  // An interrupt means stop: say nothing more until he writes.
  pi.on("agent_end", (event) => {
    const last = event.messages.findLast((message) => message.role === "assistant");
    if (last?.role === "assistant" && last.stopReason === "aborted") interrupted = true;
  });
  pi.on("input", (event) => {
    if (event.text.trim() !== `/${LIST_COMMAND}`) interrupted = false; // A look is not an instruction.
  });

  pi.registerCommand(LIST_COMMAND, {
    description: "List the agents that wait, for how long and on what",
    handler: async (_args, ctx) => {
      const now = Date.now();
      const { reporting, silent } = liveAgents(ctx);
      const waiting = reporting.filter((agent) => agent.state === "waiting").sort((a, b) => a.since - b.since);
      const lines = [
        `${agentCount(reporting.length + silent.length)}: ${reporting.length - waiting.length} working, ${waiting.length} waiting`
          + (silent.length > 0 ? `, ${silent.length} not reporting` : ""),
        ...waiting.map((agent) => `${agent.id} (${agent.type}), for ${duration(now - agent.since)}, on ${waitsFor(agent)}`),
      ];
      if (silent.length > 0) lines.push(`Not reporting, because they started before this version of the plugin: ${silent.join(", ")}`);
      ctx.ui.notify(reporting.length + silent.length === 0 ? "No agent runs" : lines.join("\n"), "info");
    },
  });
}

export default (pi: ExtensionAPI): void => autopilot(pi);
