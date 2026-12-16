#!/usr/bin/env bun
/**
 * The live dashboard.
 *   GET  /             the dashboard, rendered from the latest state
 *   GET  /state.json   the latest state (snapshot plus board)
 *   POST /refresh      collect again and answer the new state
 *   POST /focus        body: a Tern pane id of a lane session; brings that tab forward
 * The state also refreshes itself every --interval seconds (default 300).
 *
 * Usage: bun serve.ts [--port 8787] [--host 127.0.0.1] [--interval 300] [--out DIR]
 */
import { pendingAsks, releaseStatus, TERN } from "./collect.ts";
import { applyHeld, page, readHeld, refresh, saveState, writeHeld, writePresence } from "./refresh.ts";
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

async function refreshOnce(): Promise<State> {
  if (inflight) return inflight;
  if (current && Date.now() - lastRun < MIN_GAP_MS) return current;
  inflight = refresh().then((s) => {
    current = applyHeld(s);
    saveState(current);
    lastRun = Date.now();
    console.log(`${s.generatedAt} refreshed: ${s.items.length} items`);
    return current;
  }).finally(() => { inflight = null; });
  return inflight;
}

await refreshOnce();
setInterval(() => refreshOnce().catch((e) => console.error("refresh failed:", e)), interval);

Bun.serve({
  port,
  hostname: host,
  async fetch(req) {
    const url = new URL(req.url);
    const json = (s: State) => new Response(JSON.stringify(s), { headers: { "content-type": "application/json", "cache-control": "no-store" } });
    if (req.method === "POST" && url.pathname === "/refresh") {
      try { return json(await refreshOnce()); } catch (e) { return new Response(String(e), { status: 502 }); }
    }
    if (!current) return new Response("starting", { status: 503 });
    if (req.method === "POST" && url.pathname === "/presence") {
      if (req.headers.get("origin") !== url.origin || req.headers.get("sec-fetch-site") !== "same-origin")
        return new Response("same-origin page required", { status: 403 });
      const mode = await req.text();
      if (mode !== "available" && mode !== "away") return new Response("invalid presence", { status: 400 });
      writePresence(mode);
      current = applyHeld(current, Date.now());
      saveState(current);
      return json(current);
    }
    if (req.method === "POST" && (url.pathname === "/hold" || url.pathname === "/unhold")) {
      if (req.headers.get("origin") !== url.origin || req.headers.get("sec-fetch-site") !== "same-origin")
        return new Response("same-origin page required", { status: 403 });
      const key = await req.text();
      const held = readHeld();
      const ask = current.liveAsks.find((a) => a.sessionFile === key);
      if (url.pathname === "/hold" && !ask || url.pathname === "/unhold" && !held.some((h) => h.sessionFile === key))
        return new Response("unknown session", { status: 400 });
      const next = held.filter((h) => h.sessionFile !== key);
      if (url.pathname === "/hold" && ask) next.push({ sessionFile: key, label: `${ask.session} › ${ask.tab}`, heldAt: new Date().toISOString() });
      writeHeld(next);
      current = applyHeld(current);
      saveState(current);
      return json(current);
    }
    if (req.method === "POST" && url.pathname === "/focus") {
      // Only a pane the state itself lists is accepted: the body never reaches a shell.
      const pane = (await req.text()).trim();
      if (!current.lanes.some((l) => String(l.session?.paneId) === pane) && !current.liveAsks.some((a) => String(a.paneId) === pane)) return new Response("unknown pane", { status: 400 });
      const code = await Bun.spawn([TERN, "focus", pane], { stdout: "ignore", stderr: "ignore" }).exited;
      return new Response(null, { status: code === 0 ? 204 : 502 });
    }
    if (url.pathname === "/state.json") {
      const [liveAsks, release] = await Promise.all([pendingAsks(current.lanes), releaseStatus()]);
      current = applyHeld({ ...current, liveAsks, ...release }, Date.now());
      saveState(current);
      return json(current);
    }
    if (url.pathname === "/") return new Response(page(current), { headers: { "content-type": "text/html; charset=utf-8", "cache-control": "no-store" } });
    return new Response("not found", { status: 404 });
  },
});
console.log(`dashboard on http://${host}:${port}/ (refreshes every ${interval / 1000}s)`);
