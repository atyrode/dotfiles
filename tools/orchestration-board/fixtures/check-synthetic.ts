#!/usr/bin/env bun
/**
 * Prove a synthetic state is clean. Fails (exit 1) when it
 *   - differs from the live state in keys, value types or array lengths;
 *   - repeats a live string longer than 20 characters (bar the allowlist), or six consecutive words of live text;
 *   - contains a term of the private list, an email address, or a link outside the allowlist.
 *
 *   bun fixtures/check-synthetic.ts [--live live.json] [--synthetic fixtures/synthetic-state.json] [--redact redact.txt]
 *
 * Without --live the structure and repetition checks are skipped (and said so); the rest still runs.
 * Only counts and paths are printed: never a live string and never a private term.
 */
import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { ORCH } from "../collect.ts";
import { ALLOWED_LONG, ALLOWED_URLS } from "./allowlist.ts";

type Json = null | boolean | number | string | Json[] | { [key: string]: Json };
const arg = (name: string, fallback: string | null) => {
  const i = process.argv.indexOf(`--${name}`);
  return i > 0 ? process.argv[i + 1]! : fallback;
};
const livePath = arg("live", null);
const syntheticPath = arg("synthetic", join(import.meta.dir, "synthetic-state.json"))!;
const redactPath = arg("redact", join(ORCH, "redact.txt"))!;

const raw = readFileSync(syntheticPath, "utf8");
const synthetic: Json = JSON.parse(raw);
const failures: string[] = [];
const fail = (message: string) => failures.push(message);

/** Every string with its path; numeric object keys read as `N`. Object keys are strings too. */
function strings(value: Json, path = "", out: { path: string; text: string }[] = []): { path: string; text: string }[] {
  if (typeof value === "string") out.push({ path, text: value });
  else if (Array.isArray(value)) value.forEach((entry) => strings(entry, `${path}[]`, out));
  else if (value && typeof value === "object") {
    for (const [key, entry] of Object.entries(value)) {
      const name = /^\d+$/.test(key) ? "N" : key;
      if (!/^\d+$/.test(key)) out.push({ path: `${path}.<key>`, text: key });
      strings(entry, `${path ? `${path}.` : ""}${name}`, out);
    }
  }
  return out;
}
const URL_RE = /\b[a-z][a-z0-9+.-]*:\/\/[^\s"'<>)\]]+/gi;
/** A string that is only issue, pull request and ticket numbers carries no text. */
const onlyRefs = (text: string) => text.replace(/(?:#|n°|pr-)\d+/g, "").replace(/[\s,;:()–—-]+/g, "").length < 3;
const words = (text: string) => text.replace(URL_RE, " ").replace(/(?:#|n°|pr-)\d+/g, " ").toLowerCase().split(/[^\p{L}\p{N}]+/u).filter(Boolean);
const SHINGLE = 6;
function shingles(text: string): string[] {
  const list = words(text);
  const out: string[] = [];
  for (let i = 0; i + SHINGLE <= list.length; i++) out.push(list.slice(i, i + SHINGLE).join(" "));
  return out;
}
function describe(value: Json): string {
  if (Array.isArray(value)) return "array";
  return value === null ? "null" : typeof value;
}
function sameShape(live: Json, fake: Json, path: string) {
  if (describe(live) !== describe(fake)) {
    // Numbers keep their value, so only a different kind of value is a failure; integers and floats are both "number".
    fail(`shape: ${path || "<root>"} is ${describe(live)} live but ${describe(fake)} synthetic`);
    return;
  }
  if (Array.isArray(live) && Array.isArray(fake)) {
    if (live.length !== fake.length) fail(`shape: ${path}[] has ${live.length} entries live but ${fake.length} synthetic`);
    live.forEach((entry, i) => fake[i] !== undefined && sameShape(entry, fake[i]!, `${path}[]`));
  } else if (live && fake && typeof live === "object" && typeof fake === "object" && !Array.isArray(live) && !Array.isArray(fake)) {
    const a = Object.keys(live), b = Object.keys(fake);
    if (a.join("\0") !== b.join("\0")) fail(`shape: ${path || "<root>"} keys differ`);
    for (const key of a) if (key in fake) sameShape(live[key]!, fake[key]!, `${path ? `${path}.` : ""}${key}`);
  }
}

const fakeStrings = strings(synthetic);
const fakeText = fakeStrings.map((s) => s.text).join("\n");

let liveCount = 0;
if (livePath) {
  const live: Json = JSON.parse(readFileSync(livePath, "utf8"));
  sameShape(live, synthetic, "");
  const liveStrings = strings(live).filter((s) => !s.path.startsWith(".notes") && !s.path.startsWith("notes"));
  liveCount = liveStrings.length;
  const fakeShingles = new Map<string, string>();
  for (const s of fakeStrings) if (!ALLOWED_LONG.some((p) => p.test(s.text))) for (const g of shingles(s.text)) fakeShingles.set(g, s.path);
  let repeated = 0;
  for (const s of liveStrings) {
    if (onlyRefs(s.text)) continue;
    if (s.text.length > 20 && !ALLOWED_LONG.some((p) => p.test(s.text)) && fakeText.includes(s.text)) {
      fail(`repeats a live string of ${s.text.length} characters (live ${s.path})`);
    }
    for (const g of shingles(s.text)) {
      const at = fakeShingles.get(g);
      if (at && !ALLOWED_LONG.some((p) => p.test(s.text))) { repeated++; fail(`repeats ${SHINGLE} consecutive live words (live ${s.path}, synthetic ${at})`); break; }
    }
  }
}

let terms = 0;
if (existsSync(redactPath)) {
  const lowered = raw.toLowerCase();
  const list = readFileSync(redactPath, "utf8").split("\n").map((l) => l.trim().toLowerCase()).filter(Boolean);
  terms = list.length;
  list.forEach((term, i) => { if (lowered.includes(term)) fail(`contains private term #${i + 1} of the list`); });
} else {
  console.log("redact list not found: private-term check SKIPPED");
}

for (const email of raw.match(/[\w.+-]+@[\w-]+(?:\.[\w-]+)+/g) ?? []) fail(`contains an email-like value (${email.length} characters)`);
let links = 0;
for (const s of fakeStrings) {
  for (const link of s.text.match(URL_RE) ?? []) {
    links++;
    if (!ALLOWED_URLS.some((p) => p.test(link)) && !/^agent:\/\/\d+$/.test(link)) fail(`link outside the allowlist at ${s.path}`);
  }
  if (/\bwww\./i.test(s.text)) fail(`bare web address at ${s.path}`);
}

if (!livePath) console.log("no --live given: structure and repetition checks SKIPPED");
if (failures.length) {
  console.log(`FAIL: ${failures.length} problem(s)`);
  for (const f of failures.slice(0, 40)) console.log(`  ${f}`);
  process.exit(1);
}
console.log(`OK: ${fakeStrings.length} synthetic strings; ${livePath ? `${liveCount} live strings compared (same shape, no live string over 20 characters or ${SHINGLE}-word run repeated)` : "live comparison skipped"}; ${terms} private terms absent; ${links} links, all allowlisted; no emails`);
