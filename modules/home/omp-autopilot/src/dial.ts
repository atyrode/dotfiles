// How much autonomy the operator gives agents on this machine: /away, /here and
// /quick. OMP's own /fast is a model speed setting.
import { chmodSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { randomUUID } from "node:crypto";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import type { ExtensionAPI, ExtensionContext } from "@oh-my-pi/pi-coding-agent";
import type { Delivery } from "./delivery.ts";

export type Mode = "away" | "available" | "fast";
export type DialState = Mode | "unknown";

const NOTICE_TYPE = "away-switch";
const NOTICES: Record<DialState, string> = {
  away: "Operator away. Go as far as possible without him and pile up prepared choices. Use the question tool only when nothing is left that can move without him, or when something is urgent.",
  available: "Operator available. Walk through any choices prepared while he was away, most valuable first. Ask as soon as something needs him, one form at a time, and continue unblocked work meanwhile.",
  fast: "Operator fast. He is here for quick rounds: show work as soon as it can be judged, keep forms short with the next one ready, and put first what gains from his eye.",
  unknown: "Operator state unknown. Act as if he is available.",
};

// myParcelle's release timer reads the same file (scripts/release-proposal.ts)
// and knows only the modes "away" and "available": fast is available with a pace.
const CONTENTS: Record<Mode, object> = {
  away: { mode: "away" },
  available: { mode: "available" },
  fast: { mode: "available", pace: "fast" },
};

const stateFile = () => join(process.env.XDG_STATE_HOME || join(homedir(), ".local", "state"),
  "myparcelle", "orchestration", "presence.json");

export function readDial(): DialState {
  try {
    const { mode, pace } = JSON.parse(readFileSync(stateFile(), "utf8"));
    if (mode === "available" && pace === "fast") return "fast";
    return mode === "away" || mode === "available" ? mode : "unknown";
  } catch {
    return "unknown";
  }
}

// Readers see the old file or the new one, never a partial write.
function writeDial(mode: Mode): void {
  const file = stateFile();
  const temporary = join(dirname(file), `.presence-${randomUUID()}.tmp`);
  mkdirSync(dirname(file), { recursive: true, mode: 0o700 });
  try {
    writeFileSync(temporary, `${JSON.stringify({ ...CONTENTS[mode], since: new Date().toISOString() })}\n`, { flag: "wx", mode: 0o600 });
    chmodSync(temporary, 0o600);
    renameSync(temporary, file);
  } finally {
    rmSync(temporary, { force: true });
  }
}

/** What a state asks of agents: an unknown one asks the same as available. */
export const modeOf = (state: DialState): Mode => (state === "unknown" ? "available" : state);

/** The mode the conversation last heard; one that never heard any acts as if he is available. */
function heardInBranch(ctx: ExtensionContext): Mode | undefined {
  let heard: Mode | undefined = "available";
  let noticed = false;
  for (const entry of ctx.sessionManager.getBranch()) {
    if (entry.type === "custom_message" && entry.customType === NOTICE_TYPE) {
      heard = (entry.details as { behaviour?: Mode } | undefined)?.behaviour;
      noticed = true;
    } else if (entry.type === "compaction" && noticed) {
      // The summary may repeat an older state, so the next check says the current one again.
      heard = undefined;
    } else if (entry.type === "reset_boundary") {
      // After /clear the agent no longer has the notices above.
      heard = "available";
      noticed = false;
    }
  }
  return heard;
}

const answered = (ctx: ExtensionContext) => ctx.sessionManager.getBranch()
  .some((entry) => entry.type === "message" && entry.message.role === "assistant");

/** Registers the commands and notices. `changed` runs whenever this session sees a new state. */
export function registerDial(pi: ExtensionAPI, delivery: Delivery, changed: (ctx: ExtensionContext, state: DialState) => void) {
  let shown: DialState | undefined;
  let heard: Mode | undefined; // the mode last sent to the agent; undefined is read back from the conversation
  let typed: { wake: boolean } | undefined; // a command typed here whose notice is still to be sent

  const notice = (state: DialState) => ({
    customType: NOTICE_TYPE,
    content: NOTICES[state],
    display: true,
    details: { behaviour: modeOf(state) },
  });

  function show(ctx: ExtensionContext, state: DialState) {
    if (state === shown) return;
    shown = state;
    changed(ctx, state);
  }

  /** Tells the agent the state if it has not heard it. When it cannot be told now, the next poll tries again. */
  function deliver(ctx: ExtensionContext, state: DialState) {
    if (!typed) {
      heard ??= heardInBranch(ctx);
      if (heard === modeOf(state)) return;
      if (!delivery.working() && !answered(ctx)) return; // The first prompt brings it.
    }
    // He is there: present what is ready. An empty conversation has nothing.
    const wake = typed?.wake === true && state !== "away" && answered(ctx);
    if (!delivery.send(ctx, notice(state), wake ? "operator" : undefined)) return;
    heard = modeOf(state);
    typed = undefined;
  }

  const flip = (mode: Mode) => async (_args: string, ctx: ExtensionContext) => {
    const changes = readDial() !== mode;
    if (changes) {
      try {
        writeDial(mode);
      } catch (error) {
        ctx.ui.notify(`Still ${readDial()}: the switch could not be saved (${(error as Error).message})`, "error");
        return;
      }
    }
    show(ctx, mode);
    if (!changes && (heard ?? heardInBranch(ctx)) === mode) {
      ctx.ui.notify(`Already ${mode}`, "info");
      return;
    }
    typed = { wake: mode !== "away" };
    deliver(ctx, mode);
  };

  pi.registerCommand("away", { description: "I am away: go on without me, ask only if stuck or urgent", handler: flip("away") });
  pi.registerCommand("here", { description: "I am available: ask me what needs an answer", handler: flip("available") });
  pi.registerCommand("quick", { description: "I am here for quick rounds: show me work early", handler: flip("fast") });

  // Phone keyboards capitalize the first letter; command names are case-sensitive.
  pi.on("input", (event) => {
    if (/^\s*\/(?:away|here|quick|waiting)\s*$/i.test(event.text)) return { text: event.text.trim().toLowerCase() };
  });

  function reset(_event: unknown, ctx: ExtensionContext) {
    if (ctx.agent.kind !== "main") return;
    heard = typed = shown = undefined;
    show(ctx, readDial());
  }
  pi.on("session_start", reset);
  pi.on("session_switch", reset);
  pi.on("session_branch", reset);
  pi.on("session_tree", reset);
  pi.on("session_clear", () => { heard = undefined; });
  pi.on("session_compact", () => { heard = undefined; });
  // An interrupted run can drop a queued notice: trust the conversation again.
  pi.on("agent_end", () => { heard = undefined; });

  pi.on("before_agent_start", (_event, ctx) => {
    if (ctx.agent.kind !== "main") return;
    const state = readDial();
    show(ctx, state);
    if ((heard ?? heardInBranch(ctx)) === modeOf(state)) return;
    // A prompt cancelled while it is prepared drops this notice, so do not
    // record it as heard: the conversation shows whether it arrived.
    heard = typed = undefined;
    return { message: notice(state) };
  });

  /** A change made in another session or in Tern reaches this one here. Returns the current state. */
  return function poll(ctx: ExtensionContext): DialState {
    const state = readDial();
    show(ctx, state);
    deliver(ctx, state);
    return state;
  };
}
