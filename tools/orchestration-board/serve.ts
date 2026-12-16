#!/usr/bin/env bun
/**
 * The live dashboard.
 *   GET  /             the Flow board; it reads /state.json (state.flow) and takes its style and script from /flow and /design
 *   GET  /classic      the previous dashboard, rendered from the latest state
 *   GET  /state.json   the latest state (snapshot plus board)
 *   POST /refresh      collect again and answer the new state
 *   POST /focus        body: a Tern pane id of a lane session; brings that tab forward
 * The state also refreshes itself every --interval seconds (default 300).
 *
 * Usage: bun serve.ts [--port 8787] [--host 127.0.0.1] [--interval 300] [--out DIR]
 */
import { pendingAsks, releasePathFor, releaseStatus, TERN } from "./collect.ts";
import { applyHeld, page, readHeld, readPresence, refresh, saveState, writeHeld, writePresence } from "./refresh.ts";
import { usage } from "./usage.ts";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import type { State } from "./refresh.ts";

const arg = (name: string, fallback: string) => {
  const i = process.argv.indexOf(`--${name}`);
  return i > 0 ? process.argv[i + 1] : fallback;
};
const port = +arg("port", "8787");
const host = arg("host", "127.0.0.1");
const interval = +arg("interval", "300") * 1000;
const MIN_GAP_MS = 20_000; // a burst of Refresh clicks reuses one collection

let current: State | null = null;
let inflight: Promise<State> | null = null;
let lastRun = 0;
let asksInflight: Promise<void> | null = null;
let asksLanes: State["lanes"] | null = null;
let lastAsks = 0;
let releaseInflight: Promise<void> | null = null;
let lastRelease = 0;

function refreshAsks(): Promise<void> {
  if (asksInflight) return asksInflight;
  if (!current || (current.lanes === asksLanes && Date.now() - lastAsks < 1000)) return Promise.resolve();
  asksInflight = (async () => {
    while (current) {
      const lanes = current.lanes;
      const sessions = await pendingAsks(lanes);
      if (current && current.lanes === lanes) {
        current = applyHeld({ ...current, ...sessions }, Date.now());
        asksLanes = lanes;
        lastAsks = Date.now();
        return;
      }
    }
  })().finally(() => { asksInflight = null; });
  return asksInflight;
}

function refreshRelease(): Promise<void> {
  if (releaseInflight) return releaseInflight;
  if (!current || Date.now() - lastRelease < MIN_GAP_MS) return Promise.resolve();
  lastRelease = Date.now();
  const base = current;
  releaseInflight = Promise.all([
    releaseStatus(),
    // Bounded by releasePathFor's own timeout; it never throws.
    releasePathFor(base.boardReport.release, base.release.lastShipped),
  ]).then(([status, path]) => {
    if (!current) return;
    // A failed check keeps the last verified path rather than blanking the release.
    const releasePath = path.releasePath ?? current.releasePath;
    current = applyHeld({ ...current, ...status, releasePath, releasePathError: path.releasePath ? null : path.releasePathError }, Date.now());
  }).finally(() => { releaseInflight = null; });
  return releaseInflight;
}

async function refreshOnce(): Promise<State> {
  if (inflight) return inflight;
  if (current && Date.now() - lastRun < MIN_GAP_MS) return current;
  inflight = refresh().then((s) => {
    current = s;
    lastRun = Date.now();
    console.log(`${s.generatedAt} refreshed: ${s.items.length} items`);
    return current;
  }).finally(() => { inflight = null; });
  return inflight;
}

const CSS = "text/css; charset=utf-8";
const JS = "text/javascript; charset=utf-8";
/** The only files served besides the pages: the Flow board's own assets and its design tokens. */
const STATIC: Record<string, [string, string]> = {
  "/flow/style.css": ["flow/style.css", CSS],
  "/flow/app.js": ["flow/app.js", JS],
  "/design/tokens.css": ["design/tokens.css", CSS],
  "/design/components.css": ["design/components.css", CSS],
  "/fixture.json": ["flow/fixture.json", "application/json"], // only read for ?fixture=1; the page uses /state.json when it has a flow
};
/** The Flow page, with its relative asset links pointed at the routes above. */
function flowPage(): string {
  return readFileSync(join(import.meta.dir, "flow/index.html"), "utf8")
    .replace('href="../design/tokens.css"', 'href="/design/tokens.css"')
    .replace('href="../design/components.css"', 'href="/design/components.css"')
    .replace('href="./style.css"', 'href="/flow/style.css"')
    .replace('src="./app.js"', 'src="/flow/app.js"');
}

await refreshOnce();
setInterval(() => refreshOnce().catch(() => console.error("dashboard refresh failed")), interval);

Bun.serve({
  port,
  hostname: host,
  async fetch(req) {
    const url = new URL(req.url);
    const json = (s: State) => new Response(JSON.stringify(s), { headers: { "content-type": "application/json", "cache-control": "no-store" } });
    const sameOrigin = req.headers.get("origin") === url.origin && req.headers.get("sec-fetch-site") === "same-origin";
    if (!["localhost", "127.0.0.1", "[::1]"].includes(url.hostname) ||
      (req.headers.has("origin") && req.headers.get("origin") !== url.origin) ||
      req.headers.get("sec-fetch-site") === "cross-site")
      return new Response("local same-origin access required", { status: 403 });
    if (req.method === "POST" && !sameOrigin)
      return new Response("same-origin page required", { status: 403 });
    if (req.method === "GET" && url.pathname === "/usage") {
      if (req.headers.get("sec-fetch-site") !== "same-origin")
        return new Response("same-origin page required", { status: 403 });
      try {
        return new Response(JSON.stringify(await usage()), { headers: { "content-type": "application/json", "cache-control": "no-store" } });
      } catch {
        return new Response("usage unavailable", { status: 502, headers: { "cache-control": "no-store" } });
      }
    }
    if (req.method === "POST" && url.pathname === "/refresh") {
      try {
        await refreshOnce();
        await refreshAsks();
        return json(current!);
      } catch { return new Response("refresh unavailable", { status: 502 }); }
    }
    if (!current) return new Response("starting", { status: 503 });
    if (req.method === "POST" && url.pathname === "/presence") {
      const mode = await req.text();
      if (mode !== "available" && mode !== "away") return new Response("invalid presence", { status: 400 });
      const presence = readPresence();
      const since = req.headers.get("x-presence-since");
      if (since === null) return new Response("presence version required", { status: 400 });
      if (since !== (presence.since ?? "")) return new Response("stale presence", { status: 409 });
      if (presence.mode !== mode) writePresence(mode, presence);
      current = applyHeld(current, Date.now());
      return json(current);
    }
    if (req.method === "POST" && (url.pathname === "/hold" || url.pathname === "/unhold")) {
      const key = await req.text();
      const held = readHeld();
      const session = current.liveAsks.find((a) => a.sessionKey === key) ?? current.otherSessions.find((s) => s.sessionKey === key);
      const lane = current.lanes.find((l) => l.session?.sessionKey === key);
      const label = session ? `${session.session} › ${session.tab}` : lane?.session?.tab;
      const holding = url.pathname === "/hold";
      if (holding ? !label : !held.some((h) => h.sessionKey === key))
        return new Response("unknown session", { status: 400 });
      const next = held.filter((h) => h.sessionKey !== key);
      if (holding && label) next.push({ sessionKey: key, label, heldAt: new Date().toISOString() });
      writeHeld(next);
      current = applyHeld(current, Date.now());
      saveState(current);
      return json(current);
    }
    if (req.method === "POST" && url.pathname === "/focus") {
      // Only a pane the state itself lists is accepted: the body never reaches a shell.
      const pane = (await req.text()).trim();
      const otherPane = current.otherSessions.some((session) => String(session.paneId) === pane);
      if (!/^\d+$/.test(pane) || (!current.lanes.some((l) => String(l.session?.paneId) === pane) &&
        !current.liveAsks.some((a) => String(a.paneId) === pane) && !otherPane)) return new Response("unknown pane", { status: 400 });
      const code = await Bun.spawn([TERN, "focus", pane], { stdout: "ignore", stderr: "ignore" }).exited;
      return new Response(null, { status: code === 0 ? 204 : 502 });
    }
    if (req.method === "GET" && url.pathname === "/state.json") {
      void refreshRelease().catch(() => { /* Keep serving the last release status. */ });
      try { await refreshAsks(); } catch { return new Response("session status unavailable", { status: 502 }); }
      if (!current) return new Response("starting", { status: 503 });
      current = applyHeld(current, Date.now());
      return json(current);
    }
    if (req.method === "GET" && url.pathname === "/") {
      return new Response(flowPage(), { headers: { "content-type": "text/html; charset=utf-8", "cache-control": "no-store" } });
    }
    if (req.method === "GET" && url.pathname in STATIC) {
      const [file, type] = STATIC[url.pathname]!;
      return new Response(Bun.file(join(import.meta.dir, file)), { headers: { "content-type": type, "cache-control": "no-store" } });
    }
    if (req.method === "GET" && url.pathname === "/classic") {
      try { await refreshAsks(); } catch { return new Response("session status unavailable", { status: 502 }); }
      return new Response(page(applyHeld(current, Date.now())), { headers: { "content-type": "text/html; charset=utf-8", "cache-control": "no-store" } });
    }
    return new Response("not found", { status: 404 });
  },
});
console.log(`dashboard on http://${host}:${port}/ (refreshes every ${interval / 1000}s)`);
