// Lists what the operator wrote and was answered, for the check that no request
// was lost. Pure functions: session entries in, one text out.
import type { SessionEntry } from "@oh-my-pi/pi-coding-agent";

/** About 8,000 tokens. What does not fit is a list of its own later. */
const LIST_CHARACTERS = 32_000;
/** His words are given whole. Only a pasted file is longer than this. */
const HIS_CHARACTERS = 24_000;
const ANSWER_CHARACTERS = 3_000;
const REPORT_CHARACTERS = 1_500;

export interface Item {
  /** The session entry it comes from. */
  id: string;
  text: string;
  /** What the agent wrote to him after it and before he wrote again. Absent for agents' reports. */
  answer?: string;
  /** Whether part of it is missing here. */
  cut: boolean;
}

export interface List {
  text: string;
  count: number;
  /** The last entry included. The next list starts after it. */
  through: string;
  /** Items that did not fit. */
  left: number;
  /** Numbers of the items that are not given whole. */
  cut: number[];
}

type Content = string | readonly { type: string; text?: string }[];
interface FormDetails {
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
    "[form]",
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

/** All items after the entry `after`, oldest first. What /clear dropped stays dropped. */
export function collect(entries: readonly SessionEntry[], after?: string): Item[] {
  const start = Math.max(
    entries.findLastIndex((entry) => entry.type === "reset_boundary"),
    entries.findIndex((entry) => entry.id === after),
  ) + 1;
  const forms = new Map<string, unknown>();
  const items: Item[] = [];
  const his = (entry: SessionEntry, text: string) => {
    if (!text) return;
    const missing = text.length - HIS_CHARACTERS;
    const note = missing > 0 ? ` [cut: ${missing} more characters; read them in history://Main, ${entry.timestamp}]` : "";
    items.push({ id: entry.id, text: `He wrote: ${text.slice(0, HIS_CHARACTERS)}${note}`, answer: "", cut: missing > 0 });
  };
  const report = (entry: SessionEntry, text: string) => {
    const from = [...text.matchAll(/<task-result id="([^"]+)"|agent `([^`]+)`/g)].map((match) => match[1] ?? match[2]);
    const points = text.split("\n").map((line) => line.trim()).filter((line) => FOR_HIM.some((pattern) => pattern.test(line)));
    if (points.length === 0) return;
    const joined = points.map((line) => `- ${line}`).join("\n");
    const missing = joined.length - REPORT_CHARACTERS;
    const where = [...new Set(from)].map((id) => `agent://${id}`).join(", ") || `history://Main, ${entry.timestamp}`;
    const note = missing > 0 ? ` [cut: ${missing} more characters]` : "";
    items.push({
      id: entry.id, cut: missing > 0,
      text: `Agents reported, possibly for him (whole text: ${where}):\n${joined.slice(0, REPORT_CHARACTERS)}${note}`,
    });
  };

  for (const entry of entries.slice(start)) {
    if (entry.type === "custom_message") {
      if (entry.customType === "skill-prompt") {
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
      if (text && latest) latest.answer += `${latest.answer ? "\n" : ""}${text}`;
      for (const block of entry.message.content) {
        if (block.type === "toolCall" && block.name === "ask") forms.set(block.id, block.arguments.html);
      }
    } else if (entry.message.role === "user") {
      // Messages from other agents, results and notices are other entry types.
      if (entry.message.attribution === "user" && !entry.message.synthetic) his(entry, plain(entry.message.content as Content));
    } else if (entry.message.role === "toolResult" && entry.message.toolName === "ask") {
      his(entry, form(entry.message.details as FormDetails | undefined, forms.get(entry.message.toolCallId)));
    } else if (entry.message.role === "toolResult" && entry.message.toolName === "wait") {
      report(entry, plain(entry.message.content as Content));
    }
  }
  return items;
}

/** As many of the oldest items as fit, numbered. */
export function list(items: readonly Item[]): List | undefined {
  const lines: string[] = [];
  const cut: number[] = [];
  let size = 0;
  for (const [index, item] of items.entries()) {
    // The end of a long answer has the questions and promises.
    const missing = (item.answer?.length ?? 0) - ANSWER_CHARACTERS;
    let line = `${index + 1}. ${item.text}`;
    if (item.answer !== undefined) {
      const before = missing > 0 ? `[cut: ${missing} characters before this; read them in history://Main] ` : "";
      line += `\n   You then wrote to him: ${before}${item.answer.slice(-ANSWER_CHARACTERS) || "(nothing before he wrote again)"}`;
    }
    if (index > 0 && size + line.length > LIST_CHARACTERS) break;
    lines.push(line);
    size += line.length;
    if (item.cut || missing > 0) cut.push(index + 1);
  }
  if (lines.length === 0) return;
  return { text: lines.join("\n\n"), count: lines.length, through: items[lines.length - 1].id, left: items.length - lines.length, cut };
}
