// How much autonomy the operator gives agents: /away, /here and /quick in OMP
// (docs/agent-tools.md#away-switch). OMP's own /fast is a model speed setting.
import { chmodSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { randomUUID } from "node:crypto";
import { homedir } from "node:os";
import { dirname, join } from "node:path";

const NOTICE_TYPE = "away-switch";
const POLL_MS = 3000;
const notices = {
  away: "Operator away. Go as far as possible without him and pile up prepared choices. Use the question tool only when nothing is left that can move without him, or when something is urgent.",
  available: "Operator available. Walk through any choices prepared while he was away, most valuable first. Ask as soon as something needs him, one form at a time, and continue unblocked work meanwhile.",
  fast: "Operator fast. He is here for quick rounds: show work as soon as it can be judged, keep forms short with the next one ready, and put first what gains from his eye.",
  unknown: "Operator state unknown. Act as if he is available.",
};

// myParcelle's release timer reads the same file (scripts/release-proposal.ts)
// and knows only the modes "away" and "available": fast is available with a pace.
const contents = {
  away: { mode: "away" },
  available: { mode: "available" },
  fast: { mode: "available", pace: "fast" },
};
const stateFile = () => join(process.env.XDG_STATE_HOME || join(homedir(), ".local", "state"),
  "myparcelle", "orchestration", "presence.json");

function readState() {
  try {
    const { mode, pace } = JSON.parse(readFileSync(stateFile(), "utf8"));
    if (mode === "available" && pace === "fast") return "fast";
    return mode === "away" || mode === "available" ? mode : "unknown";
  } catch {
    return "unknown";
  }
}

// Readers see the old file or the new one, never a partial write.
function writeState(state) {
  const file = stateFile();
  const temporary = join(dirname(file), `.presence-${randomUUID()}.tmp`);
  mkdirSync(dirname(file), { recursive: true, mode: 0o700 });
  try {
    writeFileSync(temporary, `${JSON.stringify({ ...contents[state], since: new Date().toISOString() })}\n`, { flag: "wx", mode: 0o600 });
    chmodSync(temporary, 0o600);
    renameSync(temporary, file);
  } finally {
    rmSync(temporary, { force: true });
  }
}

/** What a state asks of the agent: an unknown one asks the same as available. */
const behaviour = (state) => (state === "unknown" ? "available" : state);

/** The behaviour the conversation last heard; one that never heard any acts as if he is available. */
function heardInBranch(ctx) {
  let heard = "available";
  let noticed = false;
  for (const entry of ctx.sessionManager.getBranch()) {
    if (entry.type === "custom_message" && entry.customType === NOTICE_TYPE) {
      heard = entry.details?.behaviour;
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

const answered = (ctx) => ctx.sessionManager.getBranch()
  .some((entry) => entry.type === "message" && entry.message?.role === "assistant");

export default function awaySwitch(pi) {
  let shown; // the state in the status line
  let heard; // the behaviour last sent to the agent; undefined is read back from the conversation
  let typed; // a command typed here whose notice is still to be sent: { wake }
  let working = false; // whether a step is running that will read the queue

  const notice = (state) => ({
    customType: NOTICE_TYPE,
    content: notices[state],
    display: true,
    details: { behaviour: behaviour(state) },
  });

  function show(ctx, state) {
    shown = state;
    ctx.ui.setStatus(NOTICE_TYPE, `operator ${state}`);
  }

  /** Tells the agent the state if it has not heard it. When it cannot be told now, the next poll tries again. */
  function deliver(ctx, state) {
    if (!typed) {
      heard ??= heardInBranch(ctx);
      if (heard === behaviour(state)) return;
    }
    let options = {};
    if (working) {
      // Read at the next step, without cutting a tool call short.
      options = { deliverAs: "aside" };
    } else if (!ctx.isIdle()) {
      // Compaction after a finished run: a queued notice would start a turn.
      return;
    } else if (!typed && !answered(ctx)) {
      return; // The first prompt brings it.
    } else if (typed?.wake && state !== "away" && answered(ctx)) {
      // He is there: present what is ready. In an idle session this starts a turn.
      options = { deliverAs: "aside" };
    }
    heard = behaviour(state);
    typed = undefined;
    pi.sendMessage(notice(state), options);
  }

  function flip(state) {
    return async (_args, ctx) => {
      const changed = readState() !== state;
      if (changed) {
        try {
          writeState(state);
        } catch (error) {
          ctx.ui.notify(`Still ${readState()}: the switch could not be saved (${error.message})`, "error");
          return;
        }
      }
      show(ctx, state);
      if (!changed && (heard ?? heardInBranch(ctx)) === state) {
        ctx.ui.notify(`Already ${state}`, "info");
        return;
      }
      typed = { wake: state !== "away" };
      deliver(ctx, state);
    };
  }

  pi.registerCommand("away", { description: "I am away: go on without me, ask only if stuck or urgent", handler: flip("away") });
  pi.registerCommand("here", { description: "I am available: ask me what needs an answer", handler: flip("available") });
  pi.registerCommand("quick", { description: "I am here for quick rounds: show me work early", handler: flip("fast") });

  // Phone keyboards capitalize the first letter; command names are case-sensitive.
  pi.on("input", (event) => {
    if (/^\s*\/(?:away|here|quick)\s*$/i.test(event.text)) return { text: event.text.trim().toLowerCase() };
  });

  function reset(_event, ctx) {
    if (ctx.agent.kind !== "main") return;
    heard = typed = undefined;
    show(ctx, readState());
  }

  pi.on("session_start", (event, ctx) => {
    if (ctx.agent.kind !== "main") return;
    reset(event, ctx);
    // A flip made elsewhere reaches this session without starting a turn.
    ctx.setInterval(() => {
      const state = readState();
      if (state !== shown) show(ctx, state);
      deliver(ctx, state);
    }, POLL_MS);
  });
  for (const event of ["session_switch", "session_branch", "session_tree"]) pi.on(event, reset);
  for (const event of ["session_clear", "session_compact"]) pi.on(event, () => { heard = undefined; });
  pi.on("turn_start", () => { working = true; });
  pi.on("turn_end", () => { working = false; });
  // An interrupted run can drop a queued notice: trust the conversation again.
  pi.on("agent_end", () => {
    working = false;
    heard = undefined;
  });

  pi.on("before_agent_start", (_event, ctx) => {
    if (ctx.agent.kind !== "main") return;
    const state = readState();
    show(ctx, state);
    if ((heard ?? heardInBranch(ctx)) === behaviour(state)) return;
    // A prompt cancelled while it is prepared drops this notice, so do not
    // record it as heard: the conversation shows whether it arrived.
    heard = typed = undefined;
    return { message: notice(state) };
  });
}
