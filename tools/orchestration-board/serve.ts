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
import { TERN } from "./collect.ts";
import { page, refresh } from "./refresh.ts";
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
    current = s;
    lastRun = Date.now();
    console.log(`${s.generatedAt} refreshed: ${s.items.length} items`);
    return s;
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
    if (req.method === "POST" && url.pathname === "/focus") {
      // Only a pane the state itself lists is accepted: the body never reaches a shell.
      const pane = (await req.text()).trim();
      if (!current.lanes.some((l) => String(l.session?.paneId) === pane)) return new Response("unknown pane", { status: 400 });
      const code = await Bun.spawn([TERN, "focus", pane], { stdout: "ignore", stderr: "ignore" }).exited;
      return new Response(null, { status: code === 0 ? 204 : 502 });
    }
    if (url.pathname === "/state.json") return json(current);
    if (url.pathname === "/") return new Response(page(current), { headers: { "content-type": "text/html; charset=utf-8", "cache-control": "no-store" } });
    return new Response("not found", { status: 404 });
  },
});
console.log(`dashboard on http://${host}:${port}/ (refreshes every ${interval / 1000}s)`);
