// The regular check as a pure function: what is known goes in, one message or nothing comes out.
import type { Report } from "./agents.ts";
import type { Mode } from "./dial.ts";

export interface Limits {
  /** Shortest time between two messages, in milliseconds. */
  interval: number;
  /** How long an agent may wait before it is named. */
  wait: number;
}

const MINUTE = 60_000;
export const LIMITS: Record<Mode, Limits> = {
  away: { interval: 15 * MINUTE, wait: 10 * MINUTE },
  available: { interval: 15 * MINUTE, wait: 10 * MINUTE },
  fast: { interval: 5 * MINUTE, wait: 5 * MINUTE },
};
export const DAILY_MESSAGES = 30;
const NAMED_AT_MOST = 10;

/** Tried with real models: as open questions this led to another `wait`, not to work. */
const ASK = "Do not wait again yet: results arrive on their own. Answer any agent that waits for you first. Look at the list of open work (tracker, roadmap or todo) and start the next piece that does not need these results, yourself or with an agent. "
  + "Split or prepare a piece that needs them only in part, and stop what is no longer needed. Wait again only when every open piece needs a result, and then say in one line which.";

export interface Situation {
  now: number;
  mode: Mode;
  limits: Limits;
  /** Whether the main agent is in a turn that will read the message. */
  working: boolean;
  /** Set from an interrupt until the operator writes. */
  interrupted: boolean;
  agents: Iterable<Report>;
  /** Waits already named, as returned in `named`. */
  named: ReadonlySet<string>;
  lastMessage: number | undefined;
  messagesToday: number;
}

export interface Message {
  text: string;
  named: string[];
}

/** One wait: the same agent waiting for the same things, however often it resumes. */
export const waitKey = ({ id, jobs, asked }: Report) => `${id}:${jobs.map((job) => job.id).sort().join()}:${asked ?? ""}`;

export function duration(milliseconds: number): string {
  const minutes = Math.floor(milliseconds / MINUTE);
  return minutes < 60 ? `${minutes} min` : `${Math.floor(minutes / 60)} h ${minutes % 60} min`;
}

export function waitsFor({ jobs, asked, service }: Report): string {
  if (asked) return `an answer from ${asked}`;
  if (service) return `its service ${service}`;
  if (jobs.length === 0) return "a message";
  const names = jobs.slice(0, 3).map((job) => job.agent ?? `${job.id} (${job.label.slice(0, 40)})`);
  return names.join(", ") + (jobs.length > 3 ? ` and ${jobs.length - 3} more` : "");
}

/** One waiting agent, as the check and `/waiting` name it. */
export function waitLine(agent: Report, who: string, now: number): string {
  // No job of its own and no question open: nothing will end this wait, as after a `wait` begun beside its command.
  const nothing = agent.type !== "main" && !agent.asked && !agent.service && agent.jobs.length === 0;
  return `${who}, for ${duration(now - agent.since)}${nothing ? ": waits for nothing: wake it" : `, on ${waitsFor(agent)}`}`;
}

export function decide(situation: Situation): Message | undefined {
  const { now, mode, limits, working, interrupted, named, lastMessage, messagesToday } = situation;
  if (interrupted || messagesToday >= DAILY_MESSAGES) return;
  // Only Away may start a turn in an idle session.
  if (!working && mode !== "away") return;
  if (lastMessage !== undefined && now - lastMessage < limits.interval) return;

  const waiting = [...situation.agents].filter((agent) => agent.state === "waiting")
    .sort((a, b) => a.since - b.since);
  const lines: string[] = [];
  const names: string[] = [];
  let more = 0;
  for (const agent of waiting) {
    const key = waitKey(agent);
    if (now - agent.since < limits.wait || named.has(key)) continue;
    // A main agent with nothing running has finished, it does not wait.
    if (agent.type === "main" && agent.jobs.length === 0) continue;
    if (lines.length === NAMED_AT_MOST) {
      more += 1; // Not named, so the next message has them.
      continue;
    }
    const who = agent.type === "main" ? "you" : `${agent.id} (${agent.type})`;
    lines.push(waitLine(agent, who, now));
    names.push(key);
  }
  if (lines.length === 0) return;

  return {
    text: [
      "Waiting:",
      ...lines.map((line) => `- ${line}`),
      ...(more > 0 ? [`- and ${more} more`] : []),
      ASK,
    ].join("\n"),
    named: names,
  };
}
