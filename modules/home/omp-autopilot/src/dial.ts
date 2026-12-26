// How much autonomy the operator gives agents: /away, /here and /quick. OMP's
// own /fast is a model speed setting.
//
// The machine has one state, in a file. A chat can have its own: what was last
// chosen in it, kept in the conversation, so that a resumed chat still has it.
// The latest choice wins: a chat's own holds only while the file is the one it
// was made against.
import { chmodSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { randomUUID } from "node:crypto";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import type { ExtensionAPI, ExtensionContext } from "@oh-my-pi/pi-coding-agent";
import type { Delivery } from "./delivery.ts";

export type Mode = "away" | "available" | "fast";
export type DialState = Mode | "unknown";

/** The entry that keeps what was chosen in a chat. */
export const CHOICE_TYPE = "autopilot-dial";

export interface Choice {
  mode: Mode;
  /** The `since` of the machine's file when this was chosen; null without one. "all": chosen for every chat, so this one has no state of its own. */
  over: string | null;
}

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

/**
 * The state of the machine, which every chat has that chose nothing since it was set.
 * Without a file nobody set it on this machine yet, and he is available. A
 * damaged file is unknown, because it may have said something else.
 */
export function readMachine(): { state: DialState; since: string | null } {
  try {
    const { mode, pace, since } = JSON.parse(readFileSync(stateFile(), "utf8"));
    const state = mode === "available" && pace === "fast" ? "fast"
      : mode === "away" || mode === "available" ? mode : "unknown";
    return { state, since: typeof since === "string" ? since : null };
  } catch (error) {
    const unset = (error as NodeJS.ErrnoException).code === "ENOENT";
    return { state: unset ? "available" : "unknown", since: null };
  }
}

/** What was last chosen in this chat, with the id of the entry that says so. */
export function lastChoice(ctx: ExtensionContext): (Choice & { id: string }) | undefined {
  // Every entry, not only the branch: a rewound conversation does not change what he chose.
  const entry = ctx.sessionManager.getEntries()
    .findLast((entry) => entry.type === "custom" && entry.customType === CHOICE_TYPE);
  return entry?.type === "custom" ? { ...(entry.data as Choice), id: entry.id } : undefined;
}

/** The state of this chat, and the machine's. */
export function readDials(ctx: ExtensionContext): { state: DialState; machine: DialState } {
  const { state: machine, since } = readMachine();
  const choice = lastChoice(ctx);
  return { state: choice && choice.over === since ? choice.mode : machine, machine };
}

export const readDial = (ctx: ExtensionContext): DialState => readDials(ctx).state;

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

/**
 * Registers the commands and notices. `changed` runs whenever this session sees
 * a new state of its own or of the machine.
 */
export function registerDial(pi: ExtensionAPI, delivery: Delivery,
  changed: (ctx: ExtensionContext, state: DialState, machine: DialState) => void) {
  let shown: string | undefined;
  let heard: Mode | undefined; // the mode last sent to the agent; undefined is read back from the conversation
  let typed: { wake: boolean } | undefined; // a choice made here whose notice is still to be sent

  const notice = (state: DialState) => ({
    customType: NOTICE_TYPE,
    content: NOTICES[state],
    display: true,
    details: { behaviour: modeOf(state) },
  });

  function show(ctx: ExtensionContext): DialState {
    const { state, machine } = readDials(ctx);
    if (`${state} ${machine}` !== shown) {
      shown = `${state} ${machine}`;
      changed(ctx, state, machine);
    }
    return state;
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

  /** He chose `mode` here: for this chat, or for every chat of the machine. */
  function choose(ctx: ExtensionContext, mode: Mode, all: boolean) {
    const before = readDial(ctx);
    try {
      // Written even when the machine already has this state: it takes over every chat's own.
      // For every chat, this one follows the file too: another chat may write it at the same moment.
      if (all) writeDial(mode);
      if (all || before !== mode) pi.appendEntry(CHOICE_TYPE, { mode, over: all ? "all" : readMachine().since } satisfies Choice);
    } catch (error) {
      ctx.ui.notify(`Still ${readDial(ctx)}: the switch could not be saved (${(error as Error).message})`, "error");
      return;
    }
    show(ctx);
    const unchanged = before === mode && (heard ?? heardInBranch(ctx)) === mode;
    ctx.ui.notify(all ? `${mode}: every chat on this machine`
      : unchanged ? `Already ${mode} in this chat; no other chat was changed` : `${mode}: this chat only`, "info");
    if (unchanged) return;
    typed = { wake: mode !== "away" };
    deliver(ctx, mode);
  }

  const flip = (mode: Mode) => async (args: string, ctx: ExtensionContext) => {
    const scope = args.trim().toLowerCase();
    if (scope !== "" && scope !== "all" && scope !== "chat") {
      ctx.ui.notify("Use the command alone (or with `all`) for every chat on this machine, or with `chat` for this chat only", "error");
      return;
    }
    choose(ctx, mode, scope !== "chat");
  };

  pi.registerCommand("away", { description: "I am away: go on without me, ask only if stuck or urgent (every chat; add chat: this one only)", handler: flip("away") });
  pi.registerCommand("here", { description: "I am available: ask me what needs an answer (every chat; add chat: this one only)", handler: flip("available") });
  pi.registerCommand("quick", { description: "I am here for quick rounds: show me work early (every chat; add chat: this one only)", handler: flip("fast") });

  // Phone keyboards capitalize the first letter; command names are case-sensitive.
  pi.on("input", (event) => {
    if (/^\s*\/(?:(?:away|here|quick)(?:\s+(?:all|chat))?|waiting)\s*$/i.test(event.text)) return { text: event.text.trim().toLowerCase() };
  });

  function reset(_event: unknown, ctx: ExtensionContext) {
    if (ctx.agent.kind !== "main") return;
    heard = typed = shown = undefined;
    show(ctx);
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
    const state = show(ctx);
    if ((heard ?? heardInBranch(ctx)) === modeOf(state)) return;
    // A prompt cancelled while it is prepared drops this notice, so do not
    // record it as heard: the conversation shows whether it arrived.
    heard = typed = undefined;
    return { message: notice(state) };
  });

  /** A change made in another session or in Tern reaches this one here. Returns the current state. */
  function poll(ctx: ExtensionContext): DialState {
    const state = show(ctx);
    deliver(ctx, state);
    return state;
  }
  return { poll, choose };
}
