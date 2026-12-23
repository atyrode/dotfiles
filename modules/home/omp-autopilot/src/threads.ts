// The check that no request of the operator was lost: when he goes away, after a
// compaction, and on /threads. An extension of its own, so that sessions that
// are open when it is installed can load it.
import type { ExtensionAPI, ExtensionContext } from "@oh-my-pi/pi-coding-agent";
import { type Checked, collect, DONE_TYPE, LIST_TYPE, type List, list } from "./collect.ts";
import { trackDelivery } from "./delivery.ts";
import { type DialState, readDial } from "./dial.ts";

const AT_MOST_EVERY = 60 * 60_000;
const POLL_MS = 3000;
const ATTEMPTS = 2;

/**
 * Why a check is due. "typed": he asked for it here. "away": he went away with a
 * command typed here. "later": it joins the next turn. "rest": what did not fit.
 */
type Due = "typed" | "away" | "later" | "rest";

function instruction({ text, count, left, cut }: List): string {
  const missing = [
    ...(cut.length > 0 ? [`Not given whole: ${cut.join(", ")}. Read them where the item says.`] : []),
    ...(left > 0 ? [`${left} later item${left === 1 ? "" : "s"} did not fit and come${left === 1 ? "s" : ""} in the next list.`] : []),
  ];
  const items = count === 1 ? "1 item" : `${count} items`;
  return `Check that no request of the operator was lost. If he has just asked for something, do that first. Below: ${items}, oldest first: what he wrote or answered, what you then really wrote to him, and lines from agents that may leave a point for him.
${missing.length > 0 ? `${missing.join(" ")} Until then the check is not complete: do not say that it is.` : "The list is complete for this chat."}
For each request, remark or question of his, each promise you made him and each point left for him: where is it tracked, what is its state, who holds it? Compare with what you wrote below, not with what you remember: a question is answered only if the answer is there. Give a place to what has none. Answer what was not answered. Add subjects that you know only from messages between agents.
Then tell him only what was lost and what waits for him. If nothing was lost, say so in one line. When that is done, end with this line: Checked ${items}.
This list is private: a tracker gets the technical fact, never his words.

${text}`;
}

export function threads(pi: ExtensionAPI, checkedEvery = AT_MOST_EVERY): void {
  const delivery = trackDelivery(pi);
  let dial: DialState | undefined; // as last seen
  let typedAway = false;
  let due: Due | undefined;
  let everything = false; // /threads all: from the start of the conversation, until its first list is handled
  let sent: (List & { due: Due }) | undefined; // a list the agent has not handled yet
  let attempts = 0; // runs that ended without handling it
  let lastCheck = 0;

  /** The next list, or undefined when there is nothing new. */
  function next(ctx: ExtensionContext): List | undefined {
    const entries = ctx.sessionManager.getBranch();
    const done = entries.findLast((entry) => entry.type === "custom" && entry.customType === DONE_TYPE);
    const checked = done?.type === "custom" && !everything ? (done.data as Checked) : undefined;
    return list(collect(entries, checked), entries.at(-1)?.id ?? "");
  }

  /** Takes the list that is due now. Within the hour a check waits, unless he asked for it. */
  function take(ctx: ExtensionContext) {
    if (!due || sent) return;
    if (due !== "typed" && due !== "rest" && Date.now() - lastCheck < checkedEvery) return;
    const found = next(ctx);
    if (!found) {
      if (due === "typed") ctx.ui.notify("Nothing new since the last check", "info");
      due = undefined;
      everything = false;
      return;
    }
    return { found, message: { customType: LIST_TYPE, content: instruction(found), display: false, details: { through: found.through } } };
  }

  /** Whether the list the agent has not handled yet is in the conversation. */
  function arrived(ctx: ExtensionContext): boolean {
    return ctx.sessionManager.getBranch().some((entry) => entry.type === "custom_message"
      && entry.customType === LIST_TYPE && (entry.details as { through: string }).through === sent?.through);
  }

  function started(ctx: ExtensionContext, found: List) {
    sent = { ...found, due: due ?? "later" };
    due = undefined;
    lastCheck = Date.now();
    ctx.ui.notify(`Checking that nothing was lost: ${found.count === 1 ? "1 item" : `${found.count} items`}${found.left > 0 ? `, ${found.left} more after these` : ""}`, "info");
  }

  function poll(ctx: ExtensionContext) {
    if (dial !== "away" && due === "away") due = "later"; // He is back: no turn on its own.
    if (sent && !delivery.working() && ctx.isIdle()) {
      // In plan mode it is in the conversation and waits for the next prompt. Otherwise it got lost on the way.
      if (arrived(ctx)) return;
      sent = undefined;
      due = "rest";
    }
    if (!due || sent || (!delivery.working() && due !== "typed" && due !== "away")) return; // The next prompt brings it.
    const taken = take(ctx);
    if (taken && delivery.send(ctx, taken.message, due === "typed" ? "operator" : "check")) started(ctx, taken.found);
  }

  pi.on("before_agent_start", (_event, ctx) => {
    if (ctx.agent.kind !== "main") return;
    const taken = take(ctx);
    if (!taken) return;
    started(ctx, taken.found);
    return { message: taken.message };
  });

  // A list is handled once the agent says so, with the number of its items: other
  // text may only answer his new message. What did not fit then follows, at once if he asked for it.
  pi.on("turn_end", ({ message }, ctx) => {
    if (!sent || ctx.agent.kind !== "main" || message.role !== "assistant") return;
    const done = new RegExp(`\\bChecked ${sent.count} items?\\b`);
    if (!message.content.some((block) => block.type === "text" && done.test(block.text)) || !arrived(ctx)) return;
    pi.appendEntry(DONE_TYPE, { through: sent.through, seen: sent.seen } satisfies Checked);
    if (sent.left > 0) due = sent.due === "typed" || (sent.due === "away" && dial === "away") ? sent.due : "rest";
    sent = undefined;
    everything = false;
    attempts = 0;
  });
  // After an interrupt or an error, or when the agent did not finish it, it comes again with the next turn.
  pi.on("agent_end", (event, ctx) => {
    if (!sent || ctx.agent.kind !== "main" || event.willContinue) return;
    const last = event.messages.findLast((message) => message.role === "assistant");
    const stopped = last?.role === "assistant" && (last.stopReason === "aborted" || last.stopReason === "error");
    if (!stopped && !arrived(ctx)) return; // Still queued: the next run has it.
    sent = undefined;
    if (!stopped) attempts += 1;
    if (attempts < ATTEMPTS) {
      due = "rest";
      return;
    }
    attempts = 0;
    everything = false;
    ctx.ui.notify("The check for lost requests was not finished. /threads starts it again", "warning");
  });
  pi.on("session_compact", () => {
    due = sent ? "rest" : due ?? "later";
    sent = undefined;
  });
  function reset() {
    due = sent = undefined;
    attempts = 0;
    everything = false;
  }
  pi.on("session_switch", reset);
  pi.on("session_branch", reset);
  pi.on("session_tree", reset);
  pi.on("session_clear", reset);

  pi.registerCommand("threads", {
    description: "Check that none of my requests was lost (\"all\": since the start)",
    handler: async (args, ctx) => {
      everything = args.trim().toLowerCase() === "all";
      due = "typed";
      poll(ctx);
    },
  });

  pi.on("input", (event) => {
    const text = event.text.trim().toLowerCase();
    if (text === "/away") typedAway = true;
    if (/^\/threads(?:\s+all)?$/.test(text)) return { text }; // Phone keyboards capitalize the first letter.
  });

  pi.on("session_start", (_event, ctx) => {
    if (ctx.agent.kind !== "main") return;
    dial = readDial();
    ctx.setInterval(() => {
      // Switched off in the settings: OMP takes the command away, but not the timer.
      if (!pi.getCommands().some((command) => command.name === "threads")) return;
      const before = dial;
      dial = readDial();
      if (dial === "away" && before !== "away" && due !== "typed") due = typedAway ? "away" : due ?? "later";
      if (dial === "away") typedAway = false;
      poll(ctx);
    }, POLL_MS);
  });
}

export default (pi: ExtensionAPI): void => threads(pi);
