// Notices waiting agents and acts on the operator's autonomy dial. See ../README.md.
import type { ExtensionAPI, ExtensionContext } from "@oh-my-pi/pi-coding-agent";
import { trackAgents } from "./agents.ts";
import { decide, duration, LIMITS, type Limits, waitKey, waitsFor } from "./decide.ts";
import { trackDelivery } from "./delivery.ts";
import { type DialState, type Mode, modeOf, registerDial } from "./dial.ts";
import { footer, nativeRendering } from "./footer.ts";
import { counts, line, questions, statusText } from "./line.ts";
import { lowerCommands } from "./priority.ts";
import { readRoster } from "./roster.ts";
import { limitSpawns } from "./spawns.ts";

const POLL_MS = 3000;
// OMP keeps the timer of a replaced version running in an open session. The first
// version stops when no command is called "waits", and clears the "autopilot" status.
const LIST_COMMAND = "waiting";
const STATUS_KEY = "dial";

export function autopilot(pi: ExtensionAPI, limits: Record<Mode, Limits> = LIMITS): void {
  let main: ExtensionContext | undefined; // set in the main session only
  let dial: DialState = "unknown";
  let machine: DialState = "unknown";
  let status: string | undefined; // the line as text, where no button can be drawn
  let placed = false; // the line with the button is in this conversation's footer
  let off = false; // switched off in the settings while the session is open

  const roster = () => readRoster(pi.pi.AgentRegistry.global());

  function showStatus() {
    if (!main || off) return;
    const { agents, asks } = roster();
    const next = line(dial, machine, agents.map((agent) => agent.activity), asks);
    if (!nativeRendering()) {
      const text = statusText(next);
      if (text !== status) main.ui.setStatus(STATUS_KEY, status = text);
      return;
    }
    button.show(next);
    if (placed) return;
    button.place(main);
    main.ui.setStatus(STATUS_KEY, undefined);
    placed = true;
  }

  // Another conversation in the same process starts without the line. These come
  // before the dial's own handlers, which show it again.
  function forget() {
    placed = false;
    status = undefined;
  }
  pi.on("session_start", forget);
  pi.on("session_switch", forget);
  pi.on("session_branch", forget);

  limitSpawns(pi);
  const { agents } = trackAgents(pi, showStatus);
  const delivery = trackDelivery(pi);
  const { poll: pollDial, choose } = registerDial(pi, delivery, (ctx, state, everywhere) => {
    main = ctx;
    dial = state;
    machine = everywhere;
    showStatus();
  });
  const button = footer((id) => {
    const [scope, mode] = id.split(":");
    if (!main || !mode) return;
    interrupted = false; // A press is him, as a typed command is.
    choose(main, mode as Mode, scope === "all");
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

  let watching = false;
  pi.on("session_start", (_event, ctx) => {
    if (ctx.agent.kind !== "main") return;
    // A form that opens or closes shows at once.
    if (!watching) pi.pi.AgentRegistry.global().awaits.onChange(showStatus);
    watching = true;
    ctx.setInterval(() => {
      // Switched off in the settings: OMP takes the commands away, but not the timer.
      const wasOff = off;
      off = !pi.getCommands().some((command) => command.name === LIST_COMMAND);
      if (off !== wasOff) {
        forget();
        if (off) {
          ctx.ui.setStatus(STATUS_KEY, undefined);
          button.remove(ctx);
        }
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
      const { agents: all, asks } = roster();
      // What an agent waits on comes from its own report. One without a report is named with its last activity.
      const waiting = all.filter((agent) => agent.activity === "waiting").map(({ ref }) => {
        const report = agents.get(ref.id);
        const since = report?.state === "waiting" ? report.since : ref.lastActivity;
        const text = report?.state === "waiting"
          ? `${ref.id} (${report.type}), for ${duration(now - since)}, on ${waitsFor(report)}`
          : `${ref.id}, last active ${duration(now - since)} ago`;
        return { since, text };
      }).sort((a, b) => a.since - b.since);
      const unknown = all.filter((agent) => agent.activity === "unknown").map(({ ref }) => ref.id);
      const lines = [
        all.length === 0 ? "No agent runs" : counts(all.map((agent) => agent.activity)),
        ...(asks > 0 ? [questions(asks)] : []),
        ...waiting.map((agent) => agent.text),
        ...(unknown.length > 0 ? [`Not known, because they run elsewhere: ${unknown.join(", ")}`] : []),
      ];
      ctx.ui.notify(lines.join("\n"), "info");
    },
  });
}

export default (pi: ExtensionAPI): void => autopilot(pi);
