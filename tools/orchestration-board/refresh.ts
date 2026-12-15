#!/usr/bin/env bun
/**
 * One refresh: collect, derive, then write state.json (the snapshot plus its board) and dashboard.html.
 *
 * Usage: bun refresh.ts [--out DIR]   (default DIR: $ORCH_DIR/proto)
 */
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { DEFAULT_OUT, collect } from "./collect.ts";
import { derive } from "./derive.ts";
import type { Snapshot } from "./collect.ts";
import type { Board } from "./derive.ts";

export type State = Snapshot & { board: Board };

const outArg = process.argv.indexOf("--out");
export const OUT_DIR = outArg > 0 ? process.argv[outArg + 1] : DEFAULT_OUT;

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
  const state: State = { ...snapshot, board: derive(snapshot) };
  mkdirSync(OUT_DIR, { recursive: true });
  writeFileSync(join(OUT_DIR, "state.json"), JSON.stringify(state, null, 2) + "\n");
  writeFileSync(join(OUT_DIR, "dashboard.html"), page(state));
  return state;
}

if (import.meta.main) {
  const s = await refresh();
  console.log(`${s.generatedAt}: ${s.items.length} items, ${s.board.counts.needsYou} need you, ${s.board.counts.stuck} stuck, ${s.board.counts.shipped} landed -> ${OUT_DIR}`);
}
