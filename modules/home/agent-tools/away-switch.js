// The operator's away switch for OMP: /away and /here (docs/agent-tools.md#away-switch).
import { chmodSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { randomUUID } from "node:crypto";
import { homedir } from "node:os";
import { dirname, join } from "node:path";

const NOTICE_TYPE = "away-switch";
const POLL_MS = 3000;
const notices = {
  away: "Operator away. Do everything that needs no answer and pile up prepared choices. Use the question tool only when nothing is left that can move without him, or when something is urgent.",
  available: "Operator available. Ask as soon as something needs him, one form at a time, starting with the choices prepared while he was away, most valuable first.",
  unknown: "Operator state unknown. Act as if he is available.",
};

// myParcelle's release timer reads the same file (scripts/release-proposal.ts).
const stateFile = () => join(process.env.XDG_STATE_HOME || join(homedir(), ".local", "state"),
  "myparcelle", "orchestration", "presence.json");

function readState() {
  try {
    const mode = JSON.parse(readFileSync(stateFile(), "utf8"))?.mode;
    return mode === "away" || mode === "available" ? mode : "unknown";
  } catch {
    return "unknown";
  }
}

// Readers see the old file or the new one, never a partial write.
function writeState(mode) {
  const file = stateFile();
  const temporary = join(dirname(file), `.presence-${randomUUID()}.tmp`);
  mkdirSync(dirname(file), { recursive: true, mode: 0o700 });
  try {
    writeFileSync(temporary, `${JSON.stringify({ mode, since: new Date().toISOString() })}\n`, { flag: "wx", mode: 0o600 });
    chmodSync(temporary, 0o600);
    renameSync(temporary, file);
  } finally {
    rmSync(temporary, { force: true });
  }
}

/** What a state asks of the agent: an unknown one asks the same as available. */
const behaviour = (state) => (state === "away" ? "away" : "available");

/** The behaviour the conversation last heard; one that never heard any acts as if he is available. */
function heardInBranch(ctx) {
  let heard = "available";
  for (const entry of ctx.sessionManager.getBranch()) {
    if (entry.type === "custom_message" && entry.customType === NOTICE_TYPE) heard = entry.details?.behaviour;
    // The summary may repeat an older state, so the next check says the current one again.
    else if (entry.type === "compaction" && heard !== "available") heard = undefined;
  }
  return heard;
}

export default function awaySwitch(pi) {
  let seen; // the state this session last acted on; undefined forces a check
  let heard; // the behaviour last sent to the agent; undefined is read back from the conversation

  const heardBehaviour = (ctx) => (heard ??= heardInBranch(ctx));
  const notice = (state) => ({
    customType: NOTICE_TYPE,
    content: notices[state],
    display: true,
    details: { behaviour: behaviour(state) },
  });

  function show(ctx, state) {
    seen = state;
    ctx.ui.setStatus(NOTICE_TYPE, `operator ${state}`);
  }

  function tell(ctx, state, { wake = false } = {}) {
    heard = behaviour(state);
    // "aside" reaches a working agent at its next step without cutting a tool
    // call short, and would start a turn in an idle one.
    pi.sendMessage(notice(state), ctx.isIdle() && !wake ? {} : { deliverAs: "aside" });
  }

  function flip(mode) {
    return async (_args, ctx) => {
      const changed = readState() !== mode;
      if (changed) {
        try {
          writeState(mode);
        } catch (error) {
          ctx.ui.notify(`Still ${readState()}: the switch could not be saved (${error.message})`, "error");
          return;
        }
      }
      show(ctx, mode);
      if (!changed && heardBehaviour(ctx) === mode) {
        ctx.ui.notify(`Already ${mode}`, "info");
        return;
      }
      // Coming back presents the prepared choices; an empty conversation has none.
      const wake = mode === "available"
        && ctx.sessionManager.getBranch().some((entry) => entry.type === "message" && entry.message?.role === "assistant");
      tell(ctx, mode, { wake });
    };
  }

  pi.registerCommand("away", { description: "I am away: work on, ask only if stuck or urgent", handler: flip("away") });
  pi.registerCommand("here", { description: "I am back: ask me what needs an answer", handler: flip("available") });

  // Phone keyboards capitalize the first letter; command names are case-sensitive.
  pi.on("input", (event) => {
    if (/^\s*\/(?:away|here)\s*$/i.test(event.text)) return { text: event.text.trim().toLowerCase() };
  });

  function reset(_event, ctx) {
    if (ctx.agent.kind !== "main") return;
    heard = undefined;
    show(ctx, readState());
  }

  pi.on("session_start", (event, ctx) => {
    if (ctx.agent.kind !== "main") return;
    reset(event, ctx);
    // A flip made in another session reaches this one without starting a turn.
    ctx.setInterval(() => {
      const state = readState();
      if (state === seen) return;
      show(ctx, state);
      if (heardBehaviour(ctx) !== behaviour(state)) tell(ctx, state);
    }, POLL_MS);
  });
  for (const event of ["session_switch", "session_branch", "session_tree"]) pi.on(event, reset);
  pi.on("session_clear", () => { heard = "available"; });
  pi.on("session_compact", () => { heard = seen = undefined; });
  // An interrupted run can drop a queued notice: trust the conversation again.
  pi.on("agent_end", () => { heard = undefined; });

  pi.on("before_agent_start", (_event, ctx) => {
    if (ctx.agent.kind !== "main") return;
    const state = readState();
    show(ctx, state);
    if (heardBehaviour(ctx) === behaviour(state)) return;
    heard = behaviour(state);
    return { message: notice(state) };
  });
}
