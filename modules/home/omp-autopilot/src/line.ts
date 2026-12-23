// What the line in the footer says, and what its button offers. Pure functions.
import type { DialState, Mode } from "./dial.ts";
import type { Activity } from "./roster.ts";

const NAMES: Record<DialState, string> = { away: "Away", available: "Available", fast: "Fast", unknown: "Unknown" };
const MODES: Mode[] = ["away", "available", "fast"];
// What a menu item says after the name, where the name does not.
const MEANINGS: Partial<Record<Mode, string>> = { fast: "quick rounds together" };

export interface Line {
  /** This chat's state, and whether only this chat has it. */
  state: DialState;
  only: boolean;
  /** The machine's state. */
  machine: DialState;
  /** "8 working · 17 waiting", empty without agents. */
  agents: string;
  /** "1 question for you", empty without an open form. */
  asks: string;
}

/** `onward`: say that the working ones go on, although something is open for him. */
export function counts(activities: Activity[], onward = false): string {
  if (activities.length === 0) return "";
  const of = (activity: Activity) => activities.filter((one) => one === activity).length;
  const working = of("working");
  const unknown = of("unknown");
  return `${working} ${onward && working > 0 ? "still " : ""}working · ${of("waiting")} waiting${unknown > 0 ? ` · ${unknown} unknown` : ""}`;
}

export const questions = (asks: number) => (asks === 0 ? "" : `${asks === 1 ? "1 question" : `${asks} questions`} for you`);

export function line(state: DialState, machine: DialState, activities: Activity[], asks: number): Line {
  // Away, an open form waits for him, and the agents do not.
  const agents = counts(activities, state === "away" && asks > 0);
  return { state, only: state !== machine, machine, agents, asks: questions(asks) };
}

export const buttonText = ({ state, only }: Line) => `${NAMES[state]}${only ? " · only this chat" : ""}`;

/** The line as plain text, where no button can be drawn. */
export function statusText(shown: Line): string {
  const state = shown.state === "unknown" ? "dial unknown" : shown.state;
  return [shown.only ? `${state} · only this chat` : state, shown.agents, shown.asks].filter(Boolean).join(" · ");
}

/** The button's menu: this chat, or every chat of the machine. An item's id is `scope:mode`. */
export function menuItems({ state, machine }: Line, host: string) {
  const rows = (scope: "chat" | "all", chosen: DialState) => MODES.map((mode) =>
    ({ id: `${scope}:${mode}`, label: [NAMES[mode], MEANINGS[mode]].filter(Boolean).join(" · "), radio: scope, checked: mode === chosen }));
  return [{ header: "This chat" }, ...rows("chat", state), "-" as const, { header: `All chats on ${host}` }, ...rows("all", machine)];
}
