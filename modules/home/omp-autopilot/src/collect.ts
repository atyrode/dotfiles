// Lists what the operator wrote and was answered, for the check that no request
// was lost. Pure functions: session entries in, one text out.
import type { SessionEntry } from "@oh-my-pi/pi-coding-agent";

/** About 8,000 tokens. What does not fit is a list of its own later. */
const LIST_CHARACTERS = 32_000;
/** His words are given whole. Only a pasted file is longer than this. */
const HIS_CHARACTERS = 24_000;
const ANSWER_CHARACTERS = 3_000;
const REPORT_CHARACTERS = 1_500;
const LINES_BELOW_HEADING = 4;

/** The message that carries a list to the agent, and the entry written once it has handled it. */
export const LIST_TYPE = "autopilot-threads";
export const DONE_TYPE = "autopilot-threads-done";

export interface Item {
  /** The session entry it comes from, and when that was written. */
  id: string;
  time: string;
  text: string;
  /** What the agent wrote to him after it and before he wrote again. Absent for agents' reports. */
  answer?: string;
  /** Whether part of it is missing here. */
  cut: boolean;
  /** Where to read it whole. */
  where: string;
  /** Set for his latest item: the agent may still be writing its answer. */
  latest?: boolean;
}

/** Where the last check ended. */
export interface Checked {
  /** The last entry that was listed. */
  through: string;
  /** The last entry of the conversation when the list was made: what the agent wrote later was not in it. */
  seen: string;
}

export interface List extends Checked {
  text: string;
  count: number;
  /** Later items that did not fit. They come in the next list. */
  left: number;
  /** Older items that no list brings by itself. */
  omitted: number;
  /** Whether there may be more of those than `omitted` says, because they were not read. */
  more: boolean;
  /** Numbers of the items that are not given whole. */
  cut: number[];
}

type Content = string | readonly { type: string; text?: string }[];
interface FormDetails {
  timedOut?: boolean;
  answers?: { question: string; answer: string }[];
  notes?: { question: string; option: string; text: string }[];
}

function plain(content: Content): string {
  if (typeof content === "string") return content.trim();
  const images = content.filter((block) => block.type === "image").length;
  const text = content.flatMap((block) => (block.type === "text" && block.text ? [block.text] : [])).join("\n").trim();
  return images === 0 ? text : `${text}\n[${images} image${images === 1 ? "" : "s"}]`.trim();
}

function form(details: FormDetails | undefined, html: () => unknown): string {
  if (!details?.answers?.length) {
    const asked = String(html() ?? "").replace(/<[^>]*>/g, " ").replace(/\s+/g, " ").trim();
    return `[form without an answer] ${asked}`;
  }
  return [
    details.timedOut ? "[form sent by its time limit, not by him]" : "[form]",
    ...details.answers.map(({ question, answer }) => `${question}: ${answer || "(empty)"}`),
    ...(details.notes ?? []).map(({ question, option, text }) => `Note on "${option}" (${question}): ${text}`),
  ].join("\n");
}

/** Lines that may leave a point for him: "needs his yes", "for the operator to settle", "should he see it?". */
const FOR_HIM = [
  /\b(?:for|needs?|requires?|awaits?|pending|wait(?:s|ing)? (?:for|on)|up to|ask(?:s|ed)?|only) (?:the )?(?:operator(?:'s)?|him|his)\b/i,
  /\b(?:operator|he)\b.{0,40}\b(?:to (?:decide|settle|choose|approve|confirm|answer|ratify)|decides?|must|has to|needs to|should)\b/i,
  /\bhis (?:yes|approval|decision|answer|choice|call|word|confirmation|go)\b/i,
  /\b(?:operator|him|his|he)\b.*\?\s*$/i,
];

/** The lines that may be for him. A heading brings the lines below it. Job lists of `wait` repeat what is known. */
function pointsForHim(text: string): string[] {
  const lines = text.split("\n").map((line) => line.trim()).filter((line) => line !== "" && !/^- `[^`]+` \[\w+\]/.test(line));
  const points = new Set<string>();
  for (const [index, line] of lines.entries()) {
    if (!FOR_HIM.some((pattern) => pattern.test(line))) continue;
    const heading = /^#|:$|^\*\*[^*]+\*\*:?$/.test(line);
    for (const point of lines.slice(index, index + (heading ? 1 + LINES_BELOW_HEADING : 1))) points.add(point);
  }
  return [...points];
}

/** A message of the user's side, which history:// counts as a turn. */
const isTurn = (entry: SessionEntry) => entry.type === "message" && entry.message.role === "user";

/** He typed it: messages from other agents, results and notices are other entry types. */
const isHis = (entry: SessionEntry) => entry.type === "message" && entry.message.role === "user"
  && entry.message.attribution === "user" && !entry.message.synthetic;

/** The form of the `ask` call that a result answers. Looks back only as far as that call. */
function formAsked(entries: readonly SessionEntry[], start: number, result: number, call: string): unknown {
  for (let index = result - 1; index >= start; index -= 1) {
    const entry = entries[index];
    if (entry.type !== "message" || entry.message.role !== "assistant") continue;
    const block = entry.message.content.findLast((block) => block.type === "toolCall" && block.name === "ask" && block.id === call);
    if (block?.type === "toolCall") return block.arguments.html;
  }
}

/**
 * All items after the last check, oldest first. His last item before it comes
 * again when the agent wrote more after that check. What /clear dropped stays
 * dropped. With `since`, only items from that time on.
 *
 * OMP keeps old bodies on disk and loads one when it is read, on the thread that
 * draws the chat. So up to the last check, and before `since`, only types, roles
 * and times are looked at, apart from what his last item needs.
 */
export function collect(entries: readonly SessionEntry[], checked?: Checked, since?: string): Item[] {
  const start = entries.findLastIndex((entry) => entry.type === "reset_boundary") + 1;
  const through = Math.max(entries.findIndex((entry) => entry.id === checked?.through), start - 1);
  const seen = Math.max(entries.findIndex((entry) => entry.id === checked?.seen), start - 1);
  if (through === entries.length - 1) return [];
  let items: Item[] = [];
  let turn = 0;
  let checking = false; // from a list to its end, where the agent reports the check itself
  const pass = (entry: SessionEntry) => {
    if (isTurn(entry)) {
      turn += 1;
      checking = false;
    } else if (entry.type === "reset_boundary" || (entry.type === "custom" && entry.customType === DONE_TYPE)) checking = false;
    else if (entry.type === "custom_message" && entry.customType === LIST_TYPE) checking = true;
  };
  const his = (entry: SessionEntry, text: string) => {
    if (!text) return;
    const missing = text.length - HIS_CHARACTERS;
    const where = `history://Main?turns=${turn}`;
    const note = missing > 0 ? ` [cut: ${missing} more characters; read them in ${where}]` : "";
    items.push({ id: entry.id, time: entry.timestamp, text: `He wrote: ${text.slice(0, HIS_CHARACTERS)}${note}`, answer: "", cut: missing > 0, where });
  };
  /** Adds what he wrote or answered in this entry, if anything. */
  const hear = (index: number) => {
    const entry = entries[index];
    if (entry.type === "custom_message") {
      if (entry.customType !== "skill-prompt") return;
      const { name, args } = (entry.details ?? {}) as { name?: string; args?: string };
      if (args) his(entry, `/skill:${name} ${args}`);
    } else if (entry.type !== "message") {
      return;
    } else if (entry.message.role === "user") {
      if (isHis(entry)) his(entry, plain(entry.message.content as Content));
    } else if (entry.message.role === "toolResult" && entry.message.toolName === "ask") {
      const { details, toolCallId } = entry.message;
      his(entry, form(details as FormDetails | undefined, () => formAsked(entries, start, index, toolCallId)));
    }
  };
  const report = (entry: SessionEntry, text: string) => {
    const from = [...text.matchAll(/<task-result id="([^"]+)"|agent `([^`]+)`/g)].map((match) => match[1] ?? match[2]);
    const points = pointsForHim(text);
    if (points.length === 0) return;
    const joined = points.map((line) => `- ${line}`).join("\n");
    const missing = joined.length - REPORT_CHARACTERS;
    const where = [...new Set(from)].map((id) => `agent://${id}`).join(", ") || `history://Main?turns=${turn}`;
    const note = missing > 0 ? ` [cut: ${missing} more characters]` : "";
    items.push({
      id: entry.id, time: entry.timestamp, cut: missing > 0, where,
      text: `Agents reported, possibly for him (whole text: ${where}):\n${joined.slice(0, REPORT_CHARACTERS)}${note}`,
    });
  };

  for (let index = 0; index <= through; index += 1) pass(entries[index]);
  // Everything up to here was listed. His last item stays, for what the agent writes to him from here on.
  const turns = turn;
  for (let index = through; index >= start && items.length === 0; index -= 1) {
    hear(index);
    if (isTurn(entries[index])) turn -= 1;
  }
  turn = turns;
  if (items.length > 0) items = [{ ...items[0], id: entries[through].id, text: `(again, for what you wrote since) ${items[0].text}` }];

  for (let index = through + 1; index < entries.length; index += 1) {
    const entry = entries[index];
    pass(entry);
    if (since !== undefined && entry.timestamp < since) continue;
    if (entry.type === "custom_message" && (entry.customType === "async-result" || entry.customType === "irc:incoming")) {
      report(entry, plain(entry.content as Content));
    } else if (entry.type === "message" && entry.message.role === "assistant") {
      const latest = items.findLast((item) => item.answer !== undefined);
      if (!latest) continue;
      const repeated = latest === items[0] && latest.id === checked?.through;
      if (repeated && index <= seen) continue; // It was in the last list.
      const text = entry.message.content.flatMap((block) => (block.type === "text" ? [block.text] : [])).join("\n").trim();
      if (text && !(repeated && checking && /\bChecked \d+ items?\b/.test(text))) latest.answer += `${latest.answer ? "\n" : ""}${text}`;
    } else if (entry.type === "message" && entry.message.role === "toolResult" && entry.message.toolName === "wait") {
      report(entry, plain(entry.message.content as Content));
    } else hear(index);
  }
  if (items[0]?.id === checked?.through && !items[0]?.answer) items = items.slice(1);
  const latest = items.findLast((item) => item.answer !== undefined);
  if (latest) latest.latest = true;
  return items;
}

/** What a first check leaves out because it is older than it goes back. */
export interface Older {
  /** His items, and the reports that are known to leave a point for him. */
  count: number;
  /** Whether results of `wait` were not read, which may leave more. */
  more: boolean;
}

/** Counts what `collect` with `since` passes over, without loading a body. */
export function older(entries: readonly SessionEntry[], since: string): Older {
  let count = 0;
  let more = false;
  for (let index = entries.findLastIndex((entry) => entry.type === "reset_boundary") + 1; index < entries.length; index += 1) {
    const entry = entries[index];
    if (entry.timestamp >= since) continue;
    if (entry.type === "custom_message") {
      // OMP keeps these in memory.
      if (entry.customType === "skill-prompt") {
        if ((entry.details as { args?: string } | undefined)?.args) count += 1;
      } else if (entry.customType === "async-result" || entry.customType === "irc:incoming") {
        if (pointsForHim(plain(entry.content as Content)).length > 0) count += 1;
      }
    } else if (entry.type === "message") {
      if (isHis(entry) || (entry.message.role === "toolResult" && entry.message.toolName === "ask")) count += 1;
      else if (entry.message.role === "toolResult" && entry.message.toolName === "wait") more = true;
    }
  }
  return { count, more };
}

/** One item as the list shows it, and whether part of it is missing. */
function show(item: Item): { text: string; cut: boolean } {
  if (item.answer === undefined) return { text: item.text, cut: item.cut };
  // The end of a long answer has the questions and promises.
  const missing = item.answer.length - ANSWER_CHARACTERS;
  const before = missing > 0 ? `[cut: ${missing} characters before this; read them in ${item.where}] ` : "";
  const nothing = item.latest ? "(nothing yet)" : "(nothing before he wrote again)";
  return {
    text: `${item.text}\n   You then wrote to him: ${before}${item.answer.slice(-ANSWER_CHARACTERS) || nothing}`,
    cut: item.cut || missing > 0,
  };
}

/**
 * The next list, numbered: as many of the oldest items as fit. The first check
 * of a chat is a single list, of the newest items since `newestSince`, so that
 * a long chat is not flooded. `unread` is what `items` does not hold for that.
 */
export function list(items: readonly Item[], seen: string, newestSince?: string, unread?: Older): List | undefined {
  const shown = items.map(show);
  let first = 0;
  if (newestSince !== undefined) {
    first = items.length;
    for (let size = 0; first > 0 && items[first - 1].time >= newestSince; first -= 1) {
      size += shown[first - 1].text.length;
      if (size > LIST_CHARACTERS && first < items.length) break;
    }
  }
  let end = first;
  for (let size = 0; end < items.length; end += 1) {
    size += shown[end].text.length;
    if (size > LIST_CHARACTERS && end > first) break;
  }
  if (end === first) return;
  const fits = shown.slice(first, end);
  return {
    text: fits.map(({ text }, index) => `${index + 1}. ${text}`).join("\n\n"),
    count: fits.length, through: items[end - 1].id, seen, left: items.length - end,
    omitted: first + (unread?.count ?? 0), more: unread?.more ?? false,
    cut: fits.flatMap(({ cut }, index) => (cut ? [index + 1] : [])),
  };
}
