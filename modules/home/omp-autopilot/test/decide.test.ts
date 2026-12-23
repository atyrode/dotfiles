import { expect, test } from "bun:test";
import type { Report } from "../src/agents.ts";
import { DAILY_MESSAGES, decide, duration, LIMITS, type Situation } from "../src/decide.ts";

const MINUTE = 60_000;
const NOW = 1_000 * MINUTE;

const job = (id: string, agent?: string) => ({ id, label: `run ${id}`, agent });
const waiting = (id: string, minutes: number, on: Partial<Report> = { jobs: [job("sleep-1")] }): Report => ({
  id, type: id === "Main" ? "main" : "task", state: "waiting", since: NOW - minutes * MINUTE, jobs: [], ...on,
});
const working = (id: string): Report => ({ id, type: "task", state: "working", since: 0, jobs: [] });

const situation = (agents: Report[], change: Partial<Situation> = {}): Situation => ({
  now: NOW, mode: "available", limits: LIMITS.available, working: true, interrupted: false,
  agents, named: new Set(), lastMessage: undefined, messagesToday: 0, ...change,
});
const away = { mode: "away", limits: LIMITS.away, working: false } as const;

test("names an agent past the limit once, with how long and on what", () => {
  const agents = [waiting("A", 23), waiting("B", 9), working("C")];
  const message = decide(situation(agents));
  expect(message?.text).toContain("- A (task), for 23 min, on sleep-1 (run sleep-1)");
  expect(message?.text).not.toMatch(/- [BC] /);
  expect(decide(situation(agents, { named: new Set(message?.named) }))).toBeUndefined();
});

test("an agent with no job and no open question waits for nothing, the main agent does not", () => {
  const agents = [waiting("A", 20, {}), waiting("B", 20, { asked: "A" }), waiting("C", 20, { service: "server" }), waiting("Main", 20, {})];
  const text = decide(situation(agents))?.text;
  expect(text).toContain("- A (task), for 20 min: waits for nothing: wake it");
  expect(text).toContain("- B (task), for 20 min, on an answer from A");
  expect(text).toContain("- C (task), for 20 min, on its service server");
  expect(text).not.toContain("you, for");
});

test("an agent that resumes the same wait is not named again, a new wait is", () => {
  const named = new Set(decide(situation([waiting("A", 20)]))?.named);
  expect(decide(situation([waiting("A", 12)], { named }))).toBeUndefined();
  expect(decide(situation([waiting("A", 12, { jobs: [job("sleep-2")] })], { named }))?.text).toContain("sleep-2");
});

test("is silent when nobody waits too long", () => {
  expect(decide(situation([]))).toBeUndefined();
  expect(decide(situation([working("A"), waiting("B", 9)]))).toBeUndefined();
});

test("only Away speaks to an idle session", () => {
  const agents = [waiting("A", 20)];
  expect(decide(situation(agents, away))).toBeDefined();
  expect(decide(situation(agents, { working: false }))).toBeUndefined();
  expect(decide(situation(agents, { mode: "fast", limits: LIMITS.fast, working: false }))).toBeUndefined();
});

test("Fast names a wait earlier", () => {
  expect(decide(situation([waiting("A", 6)]))).toBeUndefined();
  expect(decide(situation([waiting("A", 6)], { mode: "fast", limits: LIMITS.fast }))).toBeDefined();
});

test("keeps to one message per interval and to the daily limit, and is silent after an interrupt", () => {
  const agents = [waiting("A", 20)];
  expect(decide(situation(agents, { lastMessage: NOW - 14 * MINUTE }))).toBeUndefined();
  expect(decide(situation(agents, { lastMessage: NOW - 15 * MINUTE }))).toBeDefined();
  expect(decide(situation(agents, { messagesToday: DAILY_MESSAGES }))).toBeUndefined();
  expect(decide(situation(agents, { interrupted: true }))).toBeUndefined();
});

test("the main agent waits only while something of its own runs", () => {
  expect(decide(situation([waiting("Main", 20, { jobs: [job("A", "A")] })], away))?.text).toContain("- you, for 20 min, on A");
  expect(decide(situation([waiting("Main", 20, {})], away))).toBeUndefined();
  expect(decide(situation([waiting("A", 20, { asked: "Main" })], away))?.text).toContain("on an answer from Main");
});

test("a long list stays short, and the rest is named next time", () => {
  const agents = Array.from({ length: 25 }, (_, index) => waiting(`A${index}`, 60 + index));
  const first = decide(situation(agents));
  expect(first?.text.split("\n")).toHaveLength(13);
  expect(first?.text).toContain("- and 15 more");
  expect(decide(situation(agents, { named: new Set(first?.named) }))?.text).toContain("- and 5 more");
  expect(duration(84 * MINUTE)).toBe("1 h 24 min");
});
