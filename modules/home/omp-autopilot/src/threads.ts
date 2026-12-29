// The check that no request of the operator was lost: when he goes away, after a
// compaction, and on /threads. An extension of its own, so that sessions that
// are open when it is installed can load it.
import { randomUUID } from "node:crypto";
import type { ExtensionAPI, ExtensionContext } from "@oh-my-pi/pi-coding-agent";
import { type Checked, collect, DONE_TYPE, LIST_TYPE, type List, list, older } from "./collect.ts";
import { trackDelivery } from "./delivery.ts";
import { type DialState, lastChoice, readDial } from "./dial.ts";

const AT_MOST_EVERY = 60 * 60_000;
const POLL_MS = 3000;
const ATTEMPTS = 2;
/** How far back the first check of a chat goes. */
const FIRST_CHECK = 2 * 24 * 60 * 60_000;

/**
 * Why a check is due. "typed": he asked for it here. "away": he went away with a
 * command typed here. "later": it joins the next turn. "rest": what did not fit.
 */
type Due = "typed" | "away" | "later" | "rest";

function instruction({ text, count, left, cut, omitted, more }: List): string {
  const leftOut = omitted === 0 ? "Older reports of agents may be" : `${more ? "At least " : ""}${omitted} older item${omitted === 1 ? " is" : "s are"}`;
  const missing = [
    ...(omitted > 0 || more ? [`${leftOut} left out, because this is the first check of a long chat. Tell him so; \`/threads all\` lists them.`] : []),
    ...(cut.length > 0 ? [`Not given whole: ${cut.join(", ")}. Read them where the item says.`] : []),
    ...(left > 0 ? [`${left} later item${left === 1 ? "" : "s"} did not fit and come${left === 1 ? "s" : ""} in the next list.`] : []),
  ];
  const items = count === 1 ? "1 item" : `${count} items`;
  return `Check that no request of the operator was lost. If he has just asked for something, do that first. Below: ${items}, oldest first: what he wrote or answered, what you then really wrote to him, and lines from agents that may leave a point for him.
${missing.length > 0 ? `${missing.join(" ")} Until then the check is not complete: do not say that it is.` : "The list is complete for this chat."}
For each request, remark or question of his, each promise you made him and each point left for him: where is it tracked, what is its state, who holds it? Compare with what you wrote below, not with what you remember: a question is answered only if the answer is there. Give a place to what has none. Answer what was not answered. A promise that you make in this answer counts too. Add subjects that you know only from messages between agents.
Then tell him only what was lost and what waits for him. If nothing was lost, say so in one line. When that is done, end with this line: Checked ${items}.
This list is private: a tracker gets the technical fact, never his words.

${text}`;
}

export function threads(pi: ExtensionAPI, checkedEvery = AT_MOST_EVERY): void {
  const delivery = trackDelivery(pi);
  let dial: DialState | undefined; // as last seen
  let chosen: string | undefined; // the chat's latest choice, as last seen
  let due: Due | undefined;
  let since: string | undefined; // /threads all or since: the list that is due begins there, not at the last check
  let sent: (List & { id: string; due: Due; since: string | undefined }) | undefined; // a list the agent has not handled yet
  let attempts = 0; // runs that ended without handling it
  let paused = false; // the run that got the list waits for agents, and may still finish it
  let lastCheck = 0;

  /** The next list, or undefined when there is nothing new. */
  function next(ctx: ExtensionContext): List | undefined {
    const entries = ctx.sessionManager.getBranch();
    const done = entries.findLast((entry) => entry.type === "custom" && entry.customType === DONE_TYPE);
    const seen = entries.at(-1)?.id ?? "";
    if (since !== undefined) return list(collect(entries, undefined, since), seen);
    if (done?.type === "custom") return list(collect(entries, done.data as Checked), seen);
    const newest = new Date(Date.now() - FIRST_CHECK).toISOString();
    return list(collect(entries, undefined, newest), seen, newest, older(entries, newest));
  }

  /** Takes the list that is due now. Within the hour a check waits, unless he asked for it. */
  function take(ctx: ExtensionContext) {
    if (!due || sent) return;
    if (due !== "typed" && due !== "rest" && Date.now() - lastCheck < checkedEvery) return;
    const found = next(ctx);
    if (!found) {
      if (due === "typed") {
        const checked = ctx.sessionManager.getBranch().some((entry) => entry.type === "custom" && entry.customType === DONE_TYPE);
        ctx.ui.notify(checked ? "Nothing new since the last check" : "Nothing from the last two days. /threads all goes back to the start", "info");
      }
      due = undefined;
      since = undefined;
      return;
    }
    const id = randomUUID();
    return { found, id, message: { customType: LIST_TYPE, content: instruction(found), display: false, details: { id } } };
  }

  /** Whether the list the agent has not handled yet is in the conversation. */
  function arrived(ctx: ExtensionContext): boolean {
    return ctx.sessionManager.getBranch().some((entry) => entry.type === "custom_message"
      && entry.customType === LIST_TYPE && (entry.details as { id: string }).id === sent?.id);
  }

  function started(ctx: ExtensionContext, { found, id }: { found: List; id: string }) {
    sent = { ...found, id, due: due ?? "later", since };
    paused = false;
    due = undefined;
    since = undefined;
    lastCheck = Date.now();
    ctx.ui.notify(`Checking that nothing was lost: ${found.count === 1 ? "1 item" : `${found.count} items`}${found.left > 0 ? `, ${found.left} more after these` : ""}`, "info");
  }

  /** The list was not handled: it comes again with the next turn. */
  function again() {
    since ??= sent?.since;
    due ??= "rest";
    sent = undefined;
  }

  /** A run ended without handling the list. It comes once more, then he hears of it. */
  function unfinished(ctx: ExtensionContext) {
    attempts += 1;
    if (attempts < ATTEMPTS) return again();
    sent = undefined;
    attempts = 0;
    ctx.ui.notify("The check for lost requests was not finished. /threads starts it again", "warning");
  }

  function poll(ctx: ExtensionContext) {
    if (dial !== "away" && due === "away") due = "later"; // He is back: no turn on its own.
    if (sent && !delivery.working() && ctx.isIdle()) {
      // In plan mode it is in the conversation and waits for the next prompt. Otherwise it got lost on the way.
      if (arrived(ctx)) return;
      again();
    }
    if (!due || sent || (!delivery.working() && due !== "typed" && due !== "away")) return; // The next prompt brings it.
    const taken = take(ctx);
    if (taken && delivery.send(ctx, taken.message, due === "typed" ? "operator" : "check")) started(ctx, taken);
  }

  pi.on("before_agent_start", (_event, ctx) => {
    if (ctx.agent.kind !== "main") return;
    if (sent && paused) unfinished(ctx); // He writes again, and the list is still open.
    const taken = take(ctx);
    if (!taken) return;
    started(ctx, taken);
    return { message: taken.message };
  });

  // A list is handled once the agent says so, with the number of its items: other
  // text may only answer his new message. What did not fit then follows, at once if he asked for it.
  pi.on("turn_end", ({ message }, ctx) => {
    if (!sent || ctx.agent.kind !== "main" || message.role !== "assistant") return;
    const done = new RegExp(`\\bChecked ${sent.count} items?\\b`);
    if (!message.content.some((block) => block.type === "text" && done.test(block.text)) || !arrived(ctx)) return;
    pi.appendEntry(DONE_TYPE, { through: sent.through, seen: sent.seen } satisfies Checked);
    if (sent.left > 0) due ??= sent.due === "typed" || (sent.due === "away" && dial === "away") ? sent.due : "rest";
    sent = undefined;
    attempts = 0;
  });
  pi.on("turn_start", () => { paused = false; });
  // After an interrupt or an error, or when the agent did not finish it, it comes again with the next turn.
  pi.on("agent_end", (event, ctx) => {
    // A run that pauses for its agents goes on when they report, and may finish the list then.
    if (!sent || ctx.agent.kind !== "main") return;
    if (event.willContinue) {
      paused = event.awaitingAsyncWork === true && arrived(ctx);
      return;
    }
    const last = event.messages.findLast((message) => message.role === "assistant");
    const stopped = last?.role === "assistant" && (last.stopReason === "aborted" || last.stopReason === "error");
    if (!stopped && !arrived(ctx)) return; // Still queued: the next run has it.
    if (stopped) again();
    else unfinished(ctx);
  });
  pi.on("session_compact", () => {
    if (sent) again();
    else due ??= "later";
  });
  function reset() {
    due = sent = undefined;
    attempts = 0;
    since = undefined;
  }
  // Another conversation: what was chosen in it is not news.
  function moved(_event: unknown, ctx: ExtensionContext) {
    reset();
    if (ctx.agent.kind !== "main") return;
    dial = readDial(ctx);
    chosen = lastChoice(ctx)?.id;
  }
  pi.on("session_switch", moved);
  pi.on("session_branch", moved);
  pi.on("session_tree", reset);
  pi.on("session_clear", reset);

  pi.registerCommand("threads", {
    description: "Check that none of my requests was lost (all: from the start; since 2026-12-23T06:14Z: from then)",
    handler: async (args, ctx) => {
      const [, word, time] = /^(all|since)?\s*(.*)$/i.exec(args.trim()) ?? [];
      const from = Date.parse(time.toUpperCase());
      if (word?.toLowerCase() === "since" ? Number.isNaN(from) : time !== "") {
        ctx.ui.notify("Use /threads, /threads all, or /threads since with a time such as 2026-12-23T06:14Z", "error");
        return;
      }
      if (sent && !delivery.working() && ctx.isIdle()) {
        sent = undefined; // The agent stopped without handling it. He asks again.
        attempts = 0;
      } else if (sent) {
        ctx.ui.notify("A check is running. The next one follows it", "info");
      }
      since = word === undefined ? undefined : word.toLowerCase() === "all" ? "" : new Date(from).toISOString();
      due = "typed";
      poll(ctx);
    },
  });

  pi.on("input", (event) => {
    const text = event.text.trim().toLowerCase();
    if (/^\/threads(?:\s|$)/.test(text)) return { text }; // Phone keyboards capitalize the first letter.
  });

  pi.on("session_start", (_event, ctx) => {
    if (ctx.agent.kind !== "main") return;
    dial = readDial(ctx);
    chosen = lastChoice(ctx)?.id;
    ctx.setInterval(() => {
      // Switched off in the settings: OMP takes the command away, but not the timer.
      if (!pi.getCommands().some((command) => command.name === "threads")) return;
      const before = dial;
      const choice = lastChoice(ctx);
      dial = readDial(ctx);
      // Chosen in this chat, by command or button: the check starts at once. Else it joins the next turn.
      if (dial === "away" && before !== "away" && due !== "typed") {
        due = choice?.id !== chosen && choice?.mode === "away" ? "away" : due ?? "later";
      }
      chosen = choice?.id;
      poll(ctx);
    }, POLL_MS);
  });
}

export default (pi: ExtensionAPI): void => threads(pi);
