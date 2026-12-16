#!/usr/bin/env bun
/**
 * Serve a dashboard page against the synthetic state: no collector, no GitHub, no Tern, no live usage.
 *
 *   bun fixtures/serve.ts --dir <static dir> [--port 8790] [--host 127.0.0.1] [--state fixtures/synthetic-state.json] [--fixed-clock]
 *
 * Endpoints (the page code is written against these; they are the ones the live serve.ts answers):
 *   GET  /               the page: `<dir>/dashboard.html` assembled by refresh.ts `page()` with the state inlined
 *   GET  /<file>         any other file under --dir, as is
 *   GET  /state.json     the state            POST /refresh   the state (nothing is collected)
 *   GET  /usage          synthetic capacity   POST /presence  body available|away, header X-Presence-Since -> the state
 *   POST /hold, /unhold  body: a session key -> the state     POST /focus  body: a pane id -> 204, nothing is focused
 * Presence and holds change in memory only and reset when the server stops.
 *
 * By default timestamps are moved onto the real clock (see rebase in clock.ts), so "x minutes ago", "merged today" and the
 * usage freshness read as for a live board. --fixed-clock serves the synthetic day as it is (pages will show it as old).
 * Run it from the checkout that holds --dir: the page is assembled with that checkout's refresh.ts.
 */
import { existsSync, readFileSync } from "node:fs";
import { join, resolve, sep } from "node:path";
import { buildFlowView } from "../flow.ts";
import { page } from "../refresh.ts";
import type { State } from "../refresh.ts";
import { rebase } from "./clock.ts";

const arg = (name: string, fallback?: string) => {
  const i = process.argv.indexOf(`--${name}`);
  const value = i > 0 ? process.argv[i + 1] : fallback;
  if (value === undefined) throw new Error(`--${name} is required`);
  return value;
};
const dir = resolve(arg("dir"));
const port = +arg("port", "8790");
const host = arg("host", "127.0.0.1");
const fixedClock = process.argv.includes("--fixed-clock");
const source: State = JSON.parse(readFileSync(arg("state", join(import.meta.dir, "synthetic-state.json")), "utf8"));
if (!existsSync(dir)) throw new Error(`--dir ${dir} does not exist`);

const start = fixedClock ? Date.parse(source.generatedAt) : Date.now();
const initial = fixedClock ? source : rebase(source, start);
let presence = initial.presence;
let delivery = initial.delivery;
let held = initial.held;

/** The state as of now, with the presence and holds changed since the server started. */
function view(): State {
  const now = fixedClock ? Date.parse(source.generatedAt) : Date.now();
  const base = fixedClock ? structuredClone(source) : rebase(source, now);
  base.presence = presence;
  base.delivery = delivery;
  base.held = held;
  base.board.counts.held = held.length;
  base.flow = buildFlowView(base, now);
  return base;
}

/** Capacity figures are constants; only their timestamps follow the clock. */
function usage() {
  const asOf = fixedClock ? Date.parse(source.generatedAt) - 60_000 : Date.now();
  const at = (hours: number) => new Date(asOf + hours * 3_600_000).toISOString();
  const window = (label: string, remaining: number, resetHours: number, status = "ok") => ({ label, remaining, reset: at(resetHours), status });
  return {
    asOf: new Date(asOf).toISOString(),
    providers: [
      {
        name: "Anthropic",
        accounts: [{ label: "Account 1", asOf: new Date(asOf).toISOString(), windows: [window("Shared · 5 h", 0.62, 2.4), window("Shared · 7 days", 0.41, 71), window("Model-specific · 7 days", 0.78, 71)] }],
        unavailable: false,
      },
      {
        name: "OpenAI",
        accounts: [{ label: "Account 1", asOf: new Date(asOf).toISOString(), windows: [window("Shared · 5 h", 0.88, 4.1), window("Shared · 7 days", 0.67, 120, "limited")] }],
        unavailable: false,
      },
      { name: "Google", accounts: [{ label: "Account 1", asOf: null, windows: [window("Gemini · 24 h", 0.93, 9, "unknown")] }], unavailable: false },
    ],
  };
}

const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json", "cache-control": "no-store" } });

async function serveStatic(pathname: string): Promise<Response> {
  const file = resolve(dir, `.${decodeURIComponent(pathname)}`);
  if (file !== dir && !file.startsWith(dir + sep)) return new Response("not found", { status: 404 });
  const target = Bun.file(file);
  return (await target.exists()) && !(file === dir) ? new Response(target, { headers: { "cache-control": "no-store" } }) : new Response("not found", { status: 404 });
}

Bun.serve({
  port,
  hostname: host,
  async fetch(req) {
    const url = new URL(req.url);
    const { pathname } = url;
    if (req.method === "GET") {
      if (pathname === "/state.json") return json(view());
      if (pathname === "/usage") return json(usage());
      if ((pathname === "/" || pathname === "/dashboard.html") && existsSync(join(dir, "dashboard.html"))) {
        return new Response(page(view(), dir), { headers: { "content-type": "text/html; charset=utf-8", "cache-control": "no-store" } });
      }
      return serveStatic(pathname === "/" ? "/index.html" : pathname);
    }
    if (req.method !== "POST") return new Response("not found", { status: 404 });
    const body = (await req.text()).trim();
    const state = view();
    switch (pathname) {
      case "/refresh": return json(state);
      case "/presence": {
        if (body !== "available" && body !== "away") return new Response("invalid presence", { status: 400 });
        const since = req.headers.get("x-presence-since");
        if (since === null) return new Response("presence version required", { status: 400 });
        if (since !== (presence.since ?? "")) return new Response("stale presence", { status: 409 });
        if (presence.mode !== body) {
          presence = { mode: body, since: new Date(Math.max(Date.now(), presence.since ? Date.parse(presence.since) + 1 : 0)).toISOString() };
          delivery = null;
        }
        return json(view());
      }
      case "/hold": case "/unhold": {
        const session = state.liveAsks.find((a) => a.sessionKey === body) ?? state.otherSessions.find((s) => s.sessionKey === body);
        const lane = state.lanes.find((l) => l.session?.sessionKey === body);
        const label = session ? `${session.session} › ${session.tab}` : lane?.session?.tab;
        const holding = pathname === "/hold";
        if (holding ? !label : !held.some((h) => h.sessionKey === body)) return new Response("unknown session", { status: 400 });
        held = held.filter((h) => h.sessionKey !== body);
        if (holding && label) held.push({ sessionKey: body, label, heldAt: new Date().toISOString() });
        return json(view());
      }
      case "/focus": {
        const known = state.lanes.some((l) => String(l.session?.paneId) === body) || state.liveAsks.some((a) => String(a.paneId) === body) ||
          state.otherSessions.some((s) => String(s.paneId) === body);
        return /^\d+$/.test(body) && known ? new Response(null, { status: 204 }) : new Response("unknown pane", { status: 400 });
      }
      default: return new Response("not found", { status: 404 });
    }
  },
});
console.log(`fixture dashboard on http://${host}:${port}/ serving ${dir} (${fixedClock ? "fixed clock" : "clock rebased to now"})`);
