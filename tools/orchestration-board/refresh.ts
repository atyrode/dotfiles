#!/usr/bin/env bun
/**
 * One refresh: collect, derive, then write state.json (the snapshot plus its board) and dashboard.html.
 *
 * Usage: bun refresh.ts [--out DIR]   (default DIR: $ORCH_DIR/proto)
 */
import { chmodSync, existsSync, mkdirSync, readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { DEFAULT_OUT, ORCH, collect } from "./collect.ts";
import { sessionKey } from "./worker-roster.ts";
import { derive } from "./derive.ts";
import { buildFlowView } from "./flow.ts";
import type { HeldSession, Snapshot } from "./collect.ts";
import type { Board } from "./derive.ts";
import type { FlowView } from "./flow.ts";

export type Presence = { mode: "available" | "away"; since: string | null };
export type Delivery = { since: string; lanes: { id: string; status: "pending" | "sent" | "acknowledged" | "paused" | "unreachable" | "held" }[] };
export type State = Snapshot & { board: Board; flow: FlowView; presence: Presence; delivery: Delivery | null };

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
export function writePresence(mode: Presence["mode"], previous: Presence): void {
  mkdirSync(ORCH, { recursive: true });
  const tmp = join(ORCH, `.presence-${crypto.randomUUID()}.tmp`);
  try {
    const since = new Date(Math.max(Date.now(), previous.since ? Date.parse(previous.since) + 1 : 0)).toISOString();
    writeFileSync(tmp, JSON.stringify({ mode, since }) + "\n", { mode: 0o600 });
    renameSync(tmp, PRESENCE);
  } finally {
    if (existsSync(tmp)) unlinkSync(tmp);
  }
}
function readDelivery(presence: Presence, liveAsks: Snapshot["liveAsks"]): Delivery | null {
  if (!presence.since) return null;
  try {
    const value: unknown = JSON.parse(readFileSync(join(ORCH, "presence-delivery.json"), "utf8"));
    if (!value || typeof value !== "object" || !("since" in value) || value.since !== presence.since ||
      !("lanes" in value) || !Array.isArray(value.lanes)) return null;
    const lanes: Delivery["lanes"] = [];
    for (const lane of value.lanes as unknown[]) {
      if (!lane || typeof lane !== "object" || !("id" in lane) || typeof lane.id !== "string" || !("status" in lane) ||
        (lane.status !== "pending" && lane.status !== "sent" && lane.status !== "acknowledged" &&
         lane.status !== "paused" && lane.status !== "unreachable" && lane.status !== "held")) return null;
      const status = lane.status === "sent" && liveAsks.some((ask) => ask.lane === lane.id) ? "paused" : lane.status;
      lanes.push({ id: lane.id, status });
    }
    return { since: presence.since, lanes };
  } catch { return null; }
}
export function readHeld(): HeldSession[] {
  // Keep existing manual holds, including those saved before session keys replaced local paths.
  type Legacy = { sessionFile: string; label: string; heldAt: string } | { sessionFile: string; label: string; mutedAt: string };
  const held = new Map<string, HeldSession>();
  for (const file of [LEGACY, HELD]) {
    if (!existsSync(file)) continue;
    for (const entry of JSON.parse(readFileSync(file, "utf8")) as (HeldSession | Legacy)[]) {
      const key = "sessionKey" in entry ? entry.sessionKey : sessionKey(entry.sessionFile);
      held.set(key, { sessionKey: key, label: entry.label, heldAt: "heldAt" in entry ? entry.heldAt : entry.mutedAt });
    }
  }
  return [...held.values()];
}
export function writeHeld(held: HeldSession[]): void {
  mkdirSync(ORCH, { recursive: true });
  writeFileSync(HELD, JSON.stringify(held, null, 2) + "\n", { mode: 0o600 });
  chmodSync(HELD, 0o600);
  if (existsSync(LEGACY)) unlinkSync(LEGACY);
}
export function applyHeld(snapshot: Snapshot, now?: number): State {
  const updated = { ...snapshot, held: readHeld() };
  const presence = readPresence();
  const board = derive(updated, now);
  const flow = buildFlowView({ ...updated, board }, now ?? Date.parse(updated.generatedAt));
  return { ...updated, presence, delivery: readDelivery(presence, updated.liveAsks), board, flow };
}
export function saveState(state: State): void {
  mkdirSync(OUT_DIR, { recursive: true });
  for (const [name, content] of [["state.json", JSON.stringify(state, null, 2) + "\n"], ["dashboard.html", page(state)]]) {
    const file = join(OUT_DIR, name);
    writeFileSync(file, content, { mode: 0o600 });
    chmodSync(file, 0o600);
  }
}


/** The dashboard as one self-contained page: the template with its style, its script and the state inlined. `dir` holds the sources. */
export function page(state: State, dir = import.meta.dir): string {
  const read = (f: string) => readFileSync(join(dir, f), "utf8");
  // `<` is escaped so a title can never close the script element.
  const json = JSON.stringify(state).replace(/</g, "\\u003c").replace(/\u2028|\u2029/g, " ");
  return read("dashboard.html")
    .replace("/*CSS*/", () => ["dashboard.css", "usage.css", "presence-ui.css", "finder.css"].map(read).join("\n"))
    .replace("/*JS*/", () => ["usage.js", "presence-ui.js", "return-view.js", "motion.js", "finder.js", "dashboard.js"].map(read).join("\n").replace("/*STATE*/null", () => json));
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
