// The check that no request of the operator was lost: when he goes away, after a
// compaction, and on /threads. An extension of its own, so that sessions that
// are open when it is installed can load it.
import type { ExtensionAPI, ExtensionContext } from "@oh-my-pi/pi-coding-agent";
import { collect, type List, list } from "./collect.ts";
import { trackDelivery } from "./delivery.ts";
import { type DialState, readDial } from "./dial.ts";

const LIST_TYPE = "autopilot-threads";
/** Written once the agent has handled a list: `through` is the last entry of it. */
const DONE_TYPE = "autopilot-threads-done";
const AT_MOST_EVERY = 60 * 60_000;
const POLL_MS = 3000;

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
  return `Check that no request of the operator was lost. If he has just asked for something, do that first. Below are ${count} items, oldest first: what he wrote or answered, what you then really wrote to him, and lines from agents that may leave a point for him.
${missing.length > 0 ? `${missing.join(" ")} Until then the check is not complete: do not say that it is.` : "The list is complete for this chat."}
For each request, remark or question of his, each promise you made him and each point left for him: where is it tracked, what is its state, who holds it? Compare with what you wrote below, not with what you remember: a question is answered only if the answer is there. Give a place to what has none. Answer what was not answered. Add subjects that you know only from messages between agents.
Then tell him only what was lost and what waits for him. If nothing was lost, say so in one line.
This list is private: a tracker gets the technical fact, never his words.

${text}`;
}

export function threads(pi: ExtensionAPI, checkedEvery = AT_MOST_EVERY): void {
  const delivery = trackDelivery(pi);
  let dial: DialState | undefined; // as last seen
  let typedAway = false;
  let due: Due | undefined;
  let everything = false; // /threads all: from the start of the conversation
  let sent: (List & { due: Due }) | undefined; // a list the agent has not handled yet
  let lastCheck = 0;

  /** The next list, or undefined when there is nothing new. */
  function next(ctx: ExtensionContext): List | undefined {
    const entries = ctx.sessionManager.getBranch();
    const done = entries.findLast((entry) => entry.type === "custom" && entry.customType === DONE_TYPE);
    const through = done?.type === "custom" ? (done.data as { through: string }).through : undefined;
    return list(collect(entries, everything ? undefined : through));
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
    everything = false;
    lastCheck = Date.now();
    ctx.ui.notify(`Checking that nothing was lost: ${found.count} items${found.left > 0 ? `, ${found.left} more after these` : ""}`, "info");
  }

  function poll(ctx: ExtensionContext) {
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

  // A list is handled once the agent has written to him after it and does
  // nothing more than wait. What did not fit follows at once if he asked for it.
  pi.on("turn_end", ({ message }, ctx) => {
    if (!sent || ctx.agent.kind !== "main" || message.role !== "assistant" || !["stop", "toolUse"].includes(message.stopReason)) return;
    const wrote = message.content.some((block) => block.type === "text" && block.text.trim() !== "");
    const works = message.content.some((block) => block.type === "toolCall" && block.name !== "wait");
    if (!wrote || works || !arrived(ctx)) return;
    pi.appendEntry(DONE_TYPE, { through: sent.through });
    if (sent.left > 0) due = sent.due === "later" ? "rest" : sent.due;
    sent = undefined;
  });
  // After an interrupt, an error or a compaction in between it comes again, with the next turn.
  pi.on("agent_end", (event, ctx) => {
    if (!sent || ctx.agent.kind !== "main") return;
    const last = event.messages.findLast((message) => message.role === "assistant");
    if (last?.role !== "assistant" || !["aborted", "error"].includes(last.stopReason)) return;
    sent = undefined;
    due = "rest";
  });
  pi.on("session_compact", () => {
    due = sent ? "rest" : due ?? "later";
    sent = undefined;
  });
  function reset() {
    due = sent = undefined;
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
