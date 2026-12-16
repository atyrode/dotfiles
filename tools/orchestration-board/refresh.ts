#!/usr/bin/env bun
/**
 * One refresh: collect, derive, then write state.json (the snapshot plus its board) and dashboard.html.
 *
 * Usage: bun refresh.ts [--out DIR]   (default DIR: $ORCH_DIR/proto)
 */
import { chmodSync, existsSync, mkdirSync, readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { DEFAULT_OUT, ORCH, collect } from "./collect.ts";
import { derive } from "./derive.ts";
import type { HeldSession, Snapshot } from "./collect.ts";
import type { Board } from "./derive.ts";

export type Presence = { mode: "available" | "away"; since: string | null };
export type State = Snapshot & { board: Board; presence: Presence };

const outArg = process.argv.indexOf("--out");
export const OUT_DIR = outArg > 0 ? process.argv[outArg + 1] : DEFAULT_OUT;
const HELD = join(ORCH, "held.json");
const LEGACY = join(ORCH, "muted.json");
const PRESENCE = join(ORCH, "presence.json");
export function readPresence(): Presence {
  try {
    const value = JSON.parse(readFileSync(PRESENCE, "utf8"));
    if ((value.mode === "available" || value.mode === "away") && typeof value.since === "string" && Number.isFinite(Date.parse(value.since))) return value;
  } catch { /* Missing or unreadable means available. */ }
  return { mode: "available", since: null };
}
export function writePresence(mode: Presence["mode"]): void {
  mkdirSync(ORCH, { recursive: true });
  const tmp = join(ORCH, `.presence-${crypto.randomUUID()}.tmp`);
  try {
    writeFileSync(tmp, JSON.stringify({ mode, since: new Date().toISOString() }) + "\n", { mode: 0o600 });
    renameSync(tmp, PRESENCE);
  } finally {
    if (existsSync(tmp)) unlinkSync(tmp);
  }
}
export function readHeld(): HeldSession[] {
  if (existsSync(LEGACY)) {
    const old = JSON.parse(readFileSync(LEGACY, "utf8")) as { sessionFile: string; label: string; mutedAt: string }[];
    const existing: HeldSession[] = existsSync(HELD) ? JSON.parse(readFileSync(HELD, "utf8")) : [];
    const keys = new Set(existing.map((h) => h.sessionFile));
    writeHeld([...existing, ...old.filter((h) => !keys.has(h.sessionFile)).map((h) => ({ sessionFile: h.sessionFile, label: h.label, heldAt: h.mutedAt }))]);
    unlinkSync(LEGACY);
  }
  return existsSync(HELD) ? JSON.parse(readFileSync(HELD, "utf8")) as HeldSession[] : [];
}
export function writeHeld(held: HeldSession[]): void {
  mkdirSync(ORCH, { recursive: true });
  writeFileSync(HELD, JSON.stringify(held, null, 2) + "\n", { mode: 0o600 });
  chmodSync(HELD, 0o600);
}
export function applyHeld(snapshot: Snapshot, now?: number): State {
  const updated = { ...snapshot, held: readHeld() };
  return { ...updated, presence: readPresence(), board: derive(updated, now) };
}
export function saveState(state: State): void {
  mkdirSync(OUT_DIR, { recursive: true });
  writeFileSync(join(OUT_DIR, "state.json"), JSON.stringify(state, null, 2) + "\n");
  writeFileSync(join(OUT_DIR, "dashboard.html"), page(state));
}


/** The dashboard as one self-contained page: the template with its style, its script and the state inlined. */
export function page(state: State): string {
  const read = (f: string) => readFileSync(join(import.meta.dir, f), "utf8");
  // `<` is escaped so a title can never close the script element.
  const json = JSON.stringify(state).replace(/</g, "\\u003c").replace(/\u2028|\u2029/g, " ");
  return read("dashboard.html")
    .replace("/*CSS*/", () => read("dashboard.css"))
    .replace("/*JS*/", () => read("dashboard.js").replace("/*STATE*/null", () => json));
}

export async function refresh(): Promise<State> {
  const snapshot = await collect();
  const state = applyHeld(snapshot);
  saveState(state);
  return state;
}

if (import.meta.main) {
  const s = await refresh();
  console.log(`${s.generatedAt}: ${s.items.length} items, ${s.board.counts.needsYou} need you, ${s.board.counts.stuck} stuck, ${s.board.counts.shipped} landed -> ${OUT_DIR}`);
}
