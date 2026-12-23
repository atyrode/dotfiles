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

function form(details: FormDetails | undefined, html: unknown): string {
  if (!details?.answers?.length) {
    const asked = String(html ?? "").replace(/<[^>]*>/g, " ").replace(/\s+/g, " ").trim();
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

/**
 * All items after the last check, oldest first. His last item before it comes
 * again when the agent wrote more after that check. What /clear dropped stays
 * dropped.
 */
export function collect(entries: readonly SessionEntry[], checked?: Checked): Item[] {
  const start = entries.findLastIndex((entry) => entry.type === "reset_boundary") + 1;
  const through = Math.max(entries.findIndex((entry) => entry.id === checked?.through), start - 1);
  const seen = Math.max(entries.findIndex((entry) => entry.id === checked?.seen), start - 1);
  if (through === entries.length - 1) return [];
  const forms = new Map<string, unknown>();
  let items: Item[] = [];
  let checking = false; // from a list to its end, where the agent reports the check itself
  let turn = entries.slice(0, start).filter((entry) => entry.type === "message" && entry.message.role === "user").length;
  const his = (entry: SessionEntry, text: string) => {
    if (!text) return;
    const missing = text.length - HIS_CHARACTERS;
    const where = `history://Main?turns=${turn}`;
    const note = missing > 0 ? ` [cut: ${missing} more characters; read them in ${where}]` : "";
    items.push({ id: entry.id, time: entry.timestamp, text: `He wrote: ${text.slice(0, HIS_CHARACTERS)}${note}`, answer: "", cut: missing > 0, where });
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

  for (let index = start; index < entries.length; index += 1) {
    const entry = entries[index];
    if (index === through + 1) {
      // Everything so far was listed. His last item stays, for what the agent writes to him from here on.
      const latest = items.findLast((item) => item.answer !== undefined);
      items = latest ? [{ ...latest, id: entries[through].id, text: `(again, for what you wrote since) ${latest.text}`, answer: "" }] : [];
    }
    if (entry.type === "custom") {
      if (entry.customType === DONE_TYPE) checking = false;
    } else if (entry.type === "custom_message") {
      if (entry.customType === LIST_TYPE) checking = true;
      else if (entry.customType === "skill-prompt") {
        const { name, args } = (entry.details ?? {}) as { name?: string; args?: string };
        if (args) his(entry, `/skill:${name} ${args}`);
      } else if (entry.customType === "async-result" || entry.customType === "irc:incoming") {
        report(entry, plain(entry.content as Content));
      }
    } else if (entry.type !== "message") {
      continue;
    } else if (entry.message.role === "assistant") {
      const text = entry.message.content.flatMap((block) => (block.type === "text" ? [block.text] : [])).join("\n").trim();
      const latest = items.findLast((item) => item.answer !== undefined);
      const repeated = latest !== undefined && latest === items[0] && latest.id === checked?.through;
      const report = checking && /\bChecked \d+ items?\b/.test(text);
      if (text && latest && !(repeated && (index <= seen || report))) latest.answer += `${latest.answer ? "\n" : ""}${text}`;
      for (const block of entry.message.content) {
        if (block.type === "toolCall" && block.name === "ask") forms.set(block.id, block.arguments.html);
      }
    } else if (entry.message.role === "user") {
      // Messages from other agents, results and notices are other entry types.
      turn += 1;
      checking = false;
      if (entry.message.attribution === "user" && !entry.message.synthetic) his(entry, plain(entry.message.content as Content));
    } else if (entry.message.role === "toolResult" && entry.message.toolName === "ask") {
      his(entry, form(entry.message.details as FormDetails | undefined, forms.get(entry.message.toolCallId)));
    } else if (entry.message.role === "toolResult" && entry.message.toolName === "wait") {
      report(entry, plain(entry.message.content as Content));
    }
  }
  if (items[0]?.id === checked?.through && !items[0]?.answer) items = items.slice(1);
  const latest = items.findLast((item) => item.answer !== undefined);
  if (latest) latest.latest = true;
  return items;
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
 * a long chat is not flooded.
 */
export function list(items: readonly Item[], seen: string, newestSince?: string): List | undefined {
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
    count: fits.length, through: items[end - 1].id, seen, left: items.length - end, omitted: first,
    cut: fits.flatMap(({ cut }, index) => (cut ? [index + 1] : [])),
  };
}
