import { afterEach, beforeEach, expect, test } from "bun:test";
import { existsSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { ExtensionAPI } from "@oh-my-pi/pi-coding-agent";
import account from "../src/account.ts";

const saved = { TERN_PANE: process.env.TERN_PANE, XDG_STATE_HOME: process.env.XDG_STATE_HOME };
let home: string;
let file: string;

beforeEach(() => {
  home = mkdtempSync(join(tmpdir(), "account-"));
  file = join(home, "omp-quota", "panes", "4.json");
  process.env.TERN_PANE = "4";
  process.env.XDG_STATE_HOME = home;
});

afterEach(() => {
  rmSync(home, { recursive: true, force: true });
  for (const [name, value] of Object.entries(saved)) {
    if (value === undefined) delete process.env[name];
    else process.env[name] = value;
  }
});

const chat = { agent: { kind: "main" }, mode: "tui" };
const helper = { agent: { kind: "sub" }, mode: "tui" };
const printed = { agent: { kind: "main" }, mode: "print" }; // `omp -p` from an agent's shell

// A chat in which he has asked something; `fresh` for one where nothing ran yet.
function session(fresh = false) {
  const handlers = new Map<string, ((event: object, ctx: object) => void)[]>();
  account({ on: (name: string, handler: (event: object, ctx: object) => void) => handlers.set(name, [...(handlers.get(name) ?? []), handler]) } as unknown as ExtensionAPI);
  const emit = (name: string, event: object = {}, ctx: object = chat) => {
    for (const handler of handlers.get(name) ?? []) handler(event, ctx);
  };
  const answer = (credentialId: number | undefined, ctx: object = chat, stopReason = "stop") =>
    emit("message_end", { message: { role: "assistant", provider: "anthropic", model: "m", content: [], stopReason, credentialId } }, ctx);
  if (!fresh) emit("before_agent_start");
  return { emit, answer };
}

const noted = () => JSON.parse(readFileSync(file, "utf8"));

test("notes the account of an answer of the chat, privately, and nothing else", () => {
  const { answer } = session();
  answer(7);
  expect(readFileSync(file, "utf8")).toBe(`{"provider":"anthropic","credentialId":7,"pid":${process.pid}}\n`);
  expect(statSync(file).mode & 0o777).toBe(0o600);
  expect(statSync(join(file, "..")).mode & 0o777).toBe(0o700);
  expect(readdirSync(join(file, ".."))).toEqual(["4.json"]);
  answer(9);
  expect(noted().credentialId).toBe(9);
});

test("helpers, print runs, side requests and failed answers change nothing", () => {
  const { emit, answer } = session();
  answer(7);
  for (const ctx of [helper, printed]) {
    answer(8, ctx);
    for (const name of ["session_start", "session_switch", "session_shutdown"]) emit(name, {}, ctx);
  }
  // A title or the advisor raises this with the chat's own context.
  emit("after_provider_response", { status: 200, headers: {}, credentialId: 8 });
  emit("message_end", { message: { role: "user", content: [] } });
  answer(8, chat, "error");
  answer(undefined, chat, "aborted");
  expect(noted().credentialId).toBe(7);
});

// A collab guest gets the host's answers without a turn of its own.
test("writes nothing for an answer that this chat did not ask for", () => {
  const { emit, answer } = session(true);
  for (const ctx of [helper, printed]) emit("before_agent_start", {}, ctx);
  answer(7);
  expect(existsSync(file)).toBe(false);
  emit("before_agent_start");
  answer(7);
  emit("session_switch"); // joining a collab session switches to its replica
  answer(8);
  expect(existsSync(file)).toBe(false);
});

test("does not write the same account again", () => {
  const { answer } = session();
  answer(7);
  const first = statSync(file).ino;
  answer(7);
  expect(statSync(file).ino).toBe(first);
});

test("has no file before the first answer of a conversation, after it, or for an unstored key", () => {
  const { emit, answer } = session();
  for (const name of ["session_start", "session_switch", "session_branch", "session_shutdown"]) {
    answer(7);
    expect(existsSync(file)).toBe(true); // also the same account again after a removal
    emit(name);
    expect(existsSync(file)).toBe(false);
    emit("before_agent_start");
  }
  answer(7);
  answer(undefined);
  expect(existsSync(file)).toBe(false);
});

test("writes nothing without a pane number", () => {
  for (const pane of [undefined, "", "../4", "4a"]) {
    if (pane === undefined) delete process.env.TERN_PANE;
    else process.env.TERN_PANE = pane;
    const { emit, answer } = session();
    emit("session_start");
    answer(7);
  }
  expect(readdirSync(home)).toEqual([]);
});

test("a write that fails stays silent", () => {
  const blocked = join(home, "blocked");
  writeFileSync(blocked, "");
  process.env.XDG_STATE_HOME = blocked;
  const { emit, answer } = session();
  expect(() => {
    answer(7);
    emit("session_shutdown");
  }).not.toThrow();
});
