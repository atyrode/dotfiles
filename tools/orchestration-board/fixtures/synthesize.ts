#!/usr/bin/env bun
/**
 * Map a real /state.json to a synthetic one: same keys, types and array lengths, no real text.
 *
 *   bun fixtures/synthesize.ts --in live.json [--out fixtures/synthetic-state.json]
 *
 * Kept as is: lane ids, names and labels, enum and status values, booleans, numbers (so PR and issue numbers keep their shape).
 * Moved: every timestamp, by a whole number of days onto SYNTHETIC_DAY, so order, spacing and time of day survive.
 * Rewritten: every other string, from the phrase bank, to a text of similar length. The same input always maps to the same output.
 */
import { createHash } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { ALLOWED_LONG, KEEP_VALUES, REPO_URL } from "./allowlist.ts";
import { DATE_ONLY, DAY_MS, ISO, SYNTHETIC_DAY, isoLike } from "./clock.ts";
import { candidate, nth, scope, seeded } from "./phrases.ts";
import type { Kind } from "./phrases.ts";

type Json = null | boolean | number | string | Json[] | { [key: string]: Json };
const isObject = (value: Json | undefined): value is { [key: string]: Json } => value !== null && typeof value === "object" && !Array.isArray(value);

/** Keys whose string values are vocabulary (lane ids, states, sources, lights), not text. */
const ENUM_KEYS = new Set([
  "kind", "repo", "laneSource", "state", "stateSource", "blockerKind", "ci", "mergeState", "source", "group", "labelSource", "light",
  "nowSource", "tone", "mode", "toLane", "manifestLane", "by", "section", "pinSource", "lane", "status", "why",
]);
/** Keys that are vocabulary only at these paths (elsewhere `id`, `name` and `label` are text or ids). */
const ENUM_PATHS = new Set([
  "lanes[].id", "lanes[].name", "lanes[].label", "board.lanes[].id", "board.lanes[].name", "delivery.lanes[].id",
  "board.shipped.kinds[].id", "board.shipped.kinds[].label", "board.releaseChecklist.label",
]);
const SHA256 = (s: string) => createHash("sha256").update(`synthetic:${s}`).digest("hex");
const lastKey = (path: string) => path.slice(path.lastIndexOf(".") + 1).replace(/\[\]$/, "");
const REFS = /(?:#|n°|pr-)\d+/g;
const REF_LEAD = /^(?:(?:#|n°|pr-)\d+[\s,:–-]*)+/;

export function synthesize(live: Json): Json {
  if (!isObject(live) || typeof live.generatedAt !== "string" || !ISO.test(live.generatedAt)) throw new Error("not a board state: no generatedAt");
  const liveDay = Math.floor(Date.parse(live.generatedAt) / DAY_MS) * DAY_MS;
  const shift = Date.parse(`${SYNTHETIC_DAY}T00:00:00Z`) - liveDay;
  const laneWords = new Set<string>();
  const lanes = live.lanes;
  if (Array.isArray(lanes)) for (const lane of lanes) if (isObject(lane)) for (const key of ["id", "name", "label"]) if (typeof lane[key] === "string") laneWords.add(lane[key]);

  const memo = new Map<string, string>();
  const used = new Map<Kind, Set<string>>();
  const tabs = new Map<string, string>();
  const sessions = new Map<string, string>();
  const sessionKeys = new Map<string, string>();
  const named = (map: Map<string, string>, value: string, make: (index: number) => string) => {
    let name = map.get(value);
    if (name === undefined) { name = make(map.size); map.set(value, name); }
    return name;
  };
  const tab = (value: string) => named(tabs, value, nth.tab);
  const session = (value: string) => (value === "self" ? value : named(sessions, value, nth.session));

  function text(kind: Kind, source: string): string {
    const key = `${kind}\0${source}`;
    const cached = memo.get(key);
    if (cached !== undefined) return cached;
    const rng = seeded(key);
    let prefix = "";
    let body = source;
    let type: "fix" | "feat" | "other" = "other";
    if (kind === "title") {
      const conventional = /^(fix|feat|docs|test|tests|refactor|perf|ci|chore|build|style|revert|deps)(\([^)]*\))?(!)?: /.exec(source);
      if (conventional) {
        type = conventional[1] === "fix" ? "fix" : conventional[1] === "feat" ? "feat" : "other";
        prefix = `${conventional[1]}${conventional[2] ? `(${scope(rng)})` : ""}${conventional[3] ?? ""}: `;
        body = source.slice(conventional[0].length);
      }
    }
    const refs = body.match(REFS) ?? [];
    const lead = REF_LEAD.exec(body)?.[0].trim() ?? "";
    const core = body.replace(REFS, "").replace(/[\s,;:()–—-]+/g, " ").trim();
    let result: string;
    if (refs.length && core.length < 3) {
      result = body;
    } else {
      const pool = used.get(kind) ?? new Set<string>();
      used.set(kind, pool);
      const unique = kind === "title" || kind === "short" || kind === "event" || kind === "step" || kind === "now";
      let best = "";
      let distance = Infinity;
      for (let i = 0; i < 40; i++) {
        let phrase = candidate(kind, rng, core.length, type);
        if (prefix) phrase = phrase.charAt(0).toLowerCase() + phrase.slice(1);
        if (unique && pool.has(phrase)) continue;
        const d = Math.abs(phrase.length - core.length);
        if (d < distance) { distance = d; best = phrase; if (d === 0) break; }
      }
      if (!best) best = `${candidate(kind, rng, core.length, type)} (${pool.size + 1})`;
      pool.add(best);
      const rest = refs.filter((ref) => !lead.includes(ref));
      result = `${lead ? `${lead} ` : ""}${best}${rest.length ? ` (${rest.join(", ")})` : ""}`;
      result = prefix + result;
    }
    memo.set(key, result);
    return result;
  }

  const fakeId = (source: string, length: number) => SHA256(source).slice(0, length);
  const number = (source: string) => parseInt(fakeId(source, 8), 16);

  function url(source: string): string {
    const item = /\/(pull|issues)\/(\d+)/.exec(source);
    if (item) return `${REPO_URL}/${item[1]}/${item[2]}`;
    const release = /\/releases\/tag\/release-(\d{4}-\d{2}-\d{2})/.exec(source);
    if (release) return `${REPO_URL}/releases/tag/release-${new Date(Date.parse(release[1]!) + shift).toISOString().slice(0, 10)}`;
    return `${REPO_URL}/issues/${1000 + (number(source) % 8999)}`;
  }

  function kindOf(path: string, parent: { [key: string]: Json }): Kind {
    const key = lastKey(path);
    switch (key) {
      case "title":
        if (path.startsWith("lanes[].session") || path === "liveAsks[].title") return "tabTitle";
        return parent.kind === "event" ? "event" : "title";
      case "text":
        if (path.startsWith("board.labels")) return "short";
        return path.startsWith("promises") ? "promise" : "step";
      case "short": case "label": return "short";
      case "now": return "now";
      case "owns": return "charter";
      case "goal": return path.startsWith("boardReport") ? "goal" : "charter";
      case "doesNotOwn": case "notTheirs": return "notOwned";
      case "handoffs": return "handoff";
      case "question": return "question";
      case "next": return "next";
      case "waitingOn": return "waiting";
      case "for": return "topic";
      case "event": return "event";
      case "what": return "step";
      case "until": case "eta": return "eta";
      case "reason": return "reason";
      default: return "text";
    }
  }

  function string(source: string, path: string, parent: { [key: string]: Json }): string {
    if (source === "") return source;
    if (ISO.test(source)) return isoLike(Date.parse(source) + shift, source);
    if (DATE_ONLY.test(source)) return new Date(Date.parse(source) + shift).toISOString().slice(0, 10);
    // Readable ids: a random-looking key would trip the repository's secret scan.
    if (/^[0-9a-f]{64}$/.test(source)) return named(sessionKeys, source, (index) => `session-${String(index + 1).padStart(3, "0")}`);
    if (/^[0-9a-f]{40}$/.test(source)) return fakeId(source, 40);
    if (/^agent:\/\/\d+$/.test(source)) return `agent://${100_000 + (number(source) % 900_000)}`;
    if (/^https?:\/\//.test(source)) return url(source);
    if (path === "liveAsks[].id") return `ask-${fakeId(source, 16)}`;
    const key = lastKey(path);
    if (key === "tab") return tab(source);
    if (key === "session" && path !== "lanes[].session") return session(source);
    if (ENUM_KEYS.has(key) || ENUM_PATHS.has(path) || laneWords.has(source)) return source;
    if (KEEP_VALUES.some((pattern) => pattern.test(source)) || path.startsWith("notes.")) return source;
    if (ALLOWED_LONG.some((pattern) => pattern.test(source))) return source;
    if (source.includes(" › ")) return source.split(" › ").map((part, index) => (index === 0 ? session(part) : tab(part))).join(" › ");
    return text(kindOf(path, parent), source);
  }

  function walk(value: Json, path: string, parent: { [key: string]: Json }): Json {
    if (typeof value === "string") return string(value, path, parent);
    if (Array.isArray(value)) return value.map((entry) => walk(entry, `${path}[]`, parent));
    if (isObject(value)) {
      return Object.fromEntries(Object.entries(value).map(([key, entry]) => [key, walk(entry, `${path ? `${path}.` : ""}${/^\d+$/.test(key) ? "N" : key}`, value)]));
    }
    return value;
  }

  return walk(live, "", {});
}

if (import.meta.main) {
  const arg = (name: string, fallback?: string) => {
    const i = process.argv.indexOf(`--${name}`);
    const value = i > 0 ? process.argv[i + 1] : fallback;
    if (!value) throw new Error(`--${name} is required`);
    return value;
  };
  const out = arg("out", join(import.meta.dir, "synthetic-state.json"));
  const live: Json = JSON.parse(readFileSync(arg("in"), "utf8"));
  writeFileSync(out, JSON.stringify(synthesize(live), null, 2) + "\n");
  console.log(`wrote ${out}`);
}
