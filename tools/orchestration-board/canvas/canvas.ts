#!/usr/bin/env bun
/**
 * The lane map as a Tern whiteboard, drawn with the `tern canvas …` script commands
 * from the state.json that refresh.ts and serve.ts write.
 *
 *   bun canvas.ts                      headless: spawn `tern serve`, draw, shoot, quit
 *   bun canvas.ts --control EP         draw in a window/serve that listens on EP
 *   bun canvas.ts --control EP --tab   same, in a new tab "map" of the session named after the repository (a window started with `tern --control EP`)
 *   options: --state FILE  (default: $ORCH_DIR/proto/state.json)
 *            --out DIR     (default: $ORCH_DIR/proto/shots)   screenshot + scenario dump
 *            --keep        headless: leave the `tern serve` running (prints its endpoint)
 *
 * One card per lane (counts, tab, top blocker), arrows for cross-lane
 * dependencies, a red band for holds, an Operator card for what waits on him.
 * Page units are view px at 100%; the canvas is zoomed to fill a 2000x1350 window.
 *
 * Why a socket client and not `tern ctl` per command: `ctl --file` stops at the
 * first failing command, and a process per command is slow under software GL.
 */
import { spawn, type Socket, type Subprocess } from "bun";
import { copyFileSync, existsSync, mkdirSync, readdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { DEFAULT_OUT, TERN as TERN_DEFAULT } from "../collect.ts";
import type { Dependency as Dep, Item } from "../collect.ts";
import type { State } from "../refresh.ts";

const TERN = process.env.TERN_BIN ?? TERN_DEFAULT;

// ───────────────────────────── args ─────────────────────────────
const argv = process.argv.slice(2);
const opt = (name: string): string | undefined => {
  const i = argv.indexOf(`--${name}`);
  return i >= 0 ? argv[i + 1] : undefined;
};
const flag = (name: string) => argv.includes(`--${name}`);
const STATE = opt("state") ?? join(DEFAULT_OUT, "state.json");
const OUT = opt("out") ?? join(DEFAULT_OUT, "shots");
const CONTROL = opt("control");

// ───────────────────────────── state ─────────────────────────────
const state = (await Bun.file(STATE).json()) as State; // written by refresh.ts
const PROJECT = state.repo.split("/")[1];

// ───────────────────────────── text helpers ─────────────────────────────
/** ASCII-safe single-line text for the `canvas text` command's quoted argument. */
function clean(s: string): string {
  return s
    .normalize("NFC")
    .replace(/[«»“”"]/g, "'")
    .replace(/[–—]/g, "-")
    .replace(/→/g, "->")
    .replace(/…/g, "...")
    .replace(/\s+/g, " ")
    .replace(/[^\x20-\x7e\u00a0-\u00ff]/g, "?")
    .replace(/\\/g, "/")
    .trim();
}
const cut = (s: string, n: number) => (s.length > n ? s.slice(0, n - 1).trimEnd() + "..." : s);
function wrap(s: string, width: number, maxLines: number): string[] {
  const lines: string[] = [];
  let cur = "";
  for (const w of clean(s).split(" ")) {
    if ((cur + " " + w).trim().length > width) {
      lines.push(cur);
      cur = w;
    } else cur = (cur + " " + w).trim();
  }
  if (cur) lines.push(cur);
  if (lines.length > maxLines) {
    lines.length = maxLines;
    lines[maxLines - 1] = cut(lines[maxLines - 1] + " ...", width);
  }
  return lines;
}

// ───────────────────────────── derived data ─────────────────────────────
const laneById = new Map(state.lanes.map((l) => [l.id, l]));
const items = state.items.filter((i) => i.state !== "merged");
const byLane = (id: string) => items.filter((i) => i.lane === id);
const STATES = ["draft", "ready", "approved", "changes", "blocked"];

function topBlocker(laneId: string): string {
  const blocked = byLane(laneId).filter((i) => i.blocker);
  if (!blocked.length) return "none";
  const groups = new Map<string, Item[]>();
  for (const i of blocked) {
    const k = clean(i.blocker!).toLowerCase().slice(0, 40);
    groups.set(k, [...(groups.get(k) ?? []), i]);
  }
  const best = [...groups.values()].sort(
    (a, b) => b.length - a.length || (a[0].ageHours ?? 0) - (b[0].ageHours ?? 0),
  )[0];
  const text = clean(best[0].blocker!);
  if (best.length === 1) return `#${best[0].number}: ${text}`;
  return `${text} (${best.length}: ${best.slice(0, 3).map((i) => "#" + i.number).join(", ")}${best.length > 3 ? ", ..." : ""})`;
}

// grid: 3 columns x 3 rows of lane cards (arrows join neighbours, diagonals included), Operator card right
const W = 2000, H = 1350;
const CARD_W = 400, CARD_H = 210, GAP_X = 80, GAP_Y = 70;
const X0 = 40, Y0 = 190;
const GRID = [
  ["suivi", "release", "rely"],
  ["ticket", "cicd", "design"],
  ["tabs", "roof", "hist"],
];
const cell = new Map<string, { col: number; row: number }>();
const pos = new Map<string, { x: number; y: number }>();
GRID.forEach((row, r) =>
  row.forEach((id, c) => {
    if (!laneById.has(id)) return;
    cell.set(id, { col: c, row: r });
    pos.set(id, { x: X0 + c * (CARD_W + GAP_X), y: Y0 + r * (CARD_H + GAP_Y) });
  }),
);
const OP = { x: X0 + 3 * CARD_W + 2 * GAP_X + 40, y: Y0, w: 0, h: 3 * CARD_H + 2 * GAP_Y };
OP.w = W - 40 - OP.x;

const LANE_COLOR: Record<string, string> = {
  release: "Orange", cicd: "Violet", design: "Pink", suivi: "Emerald", ticket: "Blue",
  tabs: "Cyan", roof: "Yellow", rely: "Indigo", hist: "Slate",
};

// Cross-lane dependency edges between two lanes (landing-freeze edges are the red band, not arrows).
// A pair is one edge, drawn with an arrowhead at each end that has deps.
interface Edge { a: string; b: string; ab: Dep[]; ba: Dep[] }
const edges = new Map<string, Edge>();
for (const d of state.dependencies) {
  const from = d.from.split(":")[0];
  const to = d.toLane ?? d.to.split(":")[0];
  if (from === to || /landing freeze/i.test(d.to) || !pos.has(from) || !pos.has(to)) continue;
  const [a, b] = from < to ? [from, to] : [to, from];
  const e = edges.get(`${a}|${b}`) ?? { a, b, ab: [], ba: [] };
  (from === a ? e.ab : e.ba).push(d);
  edges.set(`${a}|${b}`, e);
}

// ───────────────────────────── control socket ─────────────────────────────
interface Reply {
  ok: boolean;
  error?: string;
  png?: string;
  size?: number[];
  role?: string;
  name?: string;
  bounds?: number[];
  children?: Reply[];
  canvas_blocks?: { shapes?: number }[];
}

class Ctl {
  private sock!: Socket<undefined>;
  private buf = "";
  private waiters: ((line: string) => void)[] = [];
  private lines: string[] = [];
  log: string[] = [];
  failures = 0;
  async open(ep: string) {
    const handlers = {
      data: (_s: unknown, d: Uint8Array) => {
        this.buf += new TextDecoder().decode(d);
        let i: number;
        while ((i = this.buf.indexOf("\n")) >= 0) {
          const line = this.buf.slice(0, i);
          this.buf = this.buf.slice(i + 1);
          const w = this.waiters.shift();
          if (w) w(line);
          else this.lines.push(line);
        }
      },
      error: (_s: unknown, e: Error) => console.error("socket:", e.message),
    };
    this.sock = /^\d+$/.test(ep)
      ? await Bun.connect({ hostname: "127.0.0.1", port: Number(ep), socket: handlers })
      : await Bun.connect({ unix: ep, socket: handlers });
  }
  /** Sends one script/control command; resolves with the parsed JSON reply. */
  async send(cmd: string, { tolerate = false } = {}): Promise<Reply> {
    this.sock.write(cmd + "\n");
    const queued = this.lines.shift();
    let line = queued;
    if (line === undefined) {
      const { promise, resolve } = Promise.withResolvers<string>();
      this.waiters.push(resolve);
      line = await promise;
    }
    this.log.push(cmd);
    if (process.env.DEBUG) console.error(`> ${cmd.slice(0, 90)}`);
    let reply: Reply;
    try {
      reply = JSON.parse(line) as Reply;
    } catch {
      reply = { ok: false, error: `unparsable reply: ${line.slice(0, 120)}` };
    }
    if (!reply.ok && !tolerate) {
      this.failures++;
      console.error(`FAIL ${cmd.slice(0, 100)} -> ${reply.error}`);
    }
    return reply;
  }
  quit() {
    this.sock.write("quit\n");
  }
  close() {
    this.sock.end();
  }
}

// ───────────────────────────── drawing helpers ─────────────────────────────
const c = new Ctl();

async function nodeCenter(role: string, name: string): Promise<[number, number] | null> {
  const r = await c.send("a11y", { tolerate: true });
  const walk = (n: Reply): [number, number] | null => {
    if (n.role === role && n.name === name && n.bounds) return [n.bounds[0] + n.bounds[2] / 2, n.bounds[1] + n.bounds[3] / 2];
    for (const k of n.children ?? []) {
      const f = walk(k);
      if (f) return f;
    }
    return null;
  };
  return walk(r);
}
const sel = (label: string) => `"[aria-label=\\"${label}\\"]"`;
const clickLabel = (label: string) => c.send(`click ${sel(label)}`);

// In a full-width canvas the style panel has no toggle: it shows while a drawing tool is
// active (or a shape is selected), so a style change picks the rectangle tool first.
async function clickTab(name: "Stroke" | "Fill") {
  const p = await nodeCenter("RadioButton", name);
  if (p) await c.send(`click ${Math.round(p[0])} ${Math.round(p[1])}`);
  else {
    c.failures++;
    console.error(`FAIL no ${name} tab`);
  }
}
interface Style { stroke?: string; fill?: string; solid?: boolean; opacity?: number; font?: number; width?: number }
/** Sets the defaults for the shapes drawn next (nothing selected while it runs). */
async function style(s: Style) {
  await c.send("canvas key deselect");
  await c.send("canvas tool rect");
  await c.send("wait 250"); // the panel animates in; its nodes appear a frame later
  if (s.stroke) {
    await clickTab("Stroke");
    await clickLabel(s.stroke);
  }
  if (s.fill) {
    await clickTab("Fill");
    await clickLabel(s.fill);
  }
  if (s.solid !== undefined) await clickLabel(s.solid ? "Solid fill" : "No fill");
  if (s.opacity) await clickLabel(`Opacity ${s.opacity}%`);
  if (s.font) await clickLabel(`Font size ${s.font}`);
  if (s.width) await clickLabel(`Width ${s.width}`);
  await c.send("canvas tool select");
}
async function text(x: number, y: number, lines: string[]) {
  const body = lines.map(clean).join("\\n");
  const r = await c.send(`canvas text ${Math.round(x)} ${Math.round(y)} "${body}"`);
  if (r.ok) await c.send("canvas key escape");
}
async function box(x: number, y: number, w: number, h: number) {
  await c.send(`canvas rect ${x} ${y} ${w} ${h}`);
  await c.send("canvas key send_to_back");
}
async function arrow(x1: number, y1: number, x2: number, y2: number) {
  await c.send("canvas tool arrow");
  await c.send(`canvas draw ${Math.round(x1)},${Math.round(y1)} ${Math.round(x2)},${Math.round(y2)}`);
}

// ───────────────────────────── content ─────────────────────────────
function laneCard(id: string): { head: string; body: string[] } {
  const l = laneById.get(id)!;
  const mine = byLane(id);
  const prs = mine.filter((i) => i.kind === "pr");
  const issues = mine.filter((i) => i.kind === "issue");
  const count = (s: string) => prs.filter((i) => i.state === s).length;
  const states = STATES.filter(count).map((s) => `${s} ${count(s)}`).join(" · ") || "no open PR";
  const held = mine.filter((i) => i.heldBy?.length).length;
  const ask = state.operatorDecisions.filter((d) => d.lane === id).length;
  const stale = state.stale.filter((s) => s.lane === id).length;
  const holds = state.holds.filter((h) => h.by === id).length;
  const body: string[] = [`tab "${l.tab}"${l.agent ? " · " + l.agent : ""}`];
  if (id === "hist") {
    body.push(...wrap(l.owns, 44, 2));
    body.push(`all lanes: ${items.length} open · ${state.items.filter((i) => i.heldBy?.length).length} held`);
    body.push(`${state.operatorDecisions.length} waiting on operator · ${state.stale.length} stale · ${state.holds.length} holds`);
    return { head: l.name, body };
  }
  body.push(`PRs ${prs.length} · issues ${issues.length}`);
  body.push(...wrap(states, 44, 2));
  body.push(`held ${held} · stale ${stale} · asks ${ask}${holds ? " · holds set " + holds : ""}`);
  const [b1, b2] = wrap("Top blocker: " + topBlocker(id), 44, 2);
  body.push(b1);
  if (b2) body.push(b2);
  return { head: l.name, body };
}

const operatorLines = (() => {
  const groups: [string, string[]][] = [
    ["asked or flagged", ["asked", "flagged"]],
    ["not asked yet", ["not-asked"]],
    ["other (replied, unspecified, delegated, not due)", ["replied", "unspecified", "delegated", "not-due"]],
  ];
  const out: string[] = [];
  for (const [title, statuses] of groups) {
    const g = state.operatorDecisions.filter((d) => statuses.includes(d.status ?? "unspecified"));
    if (!g.length) continue;
    out.push(`-- ${title} (${g.length})`);
    for (const d of g) out.push(`${d.lane}: ${cut(clean(d.question), 57 - d.lane.length)}`);
  }
  return out;
})();

interface Segment { x1: number; y1: number; x2: number; y2: number; dc: number; dr: number }
/** Arrow path between two lane cards (neighbours in the grid, diagonals included), or null. */
function segment(a: string, b: string): Segment | null {
  const ca = cell.get(a)!, cb = cell.get(b)!, pa = pos.get(a)!, pb = pos.get(b)!;
  const dc = cb.col - ca.col, dr = cb.row - ca.row;
  if (Math.abs(dc) > 1 || Math.abs(dr) > 1) return null;
  const sx = pa.x + (dc > 0 ? CARD_W : dc < 0 ? 0 : CARD_W / 2);
  const sy = pa.y + (dr > 0 ? CARD_H : dr < 0 ? 0 : CARD_H / 2);
  const ex = pb.x + (dc > 0 ? 0 : dc < 0 ? CARD_W : CARD_W / 2);
  const ey = pb.y + (dr > 0 ? 0 : dr < 0 ? CARD_H : CARD_H / 2);
  return { x1: sx + dc * 5, y1: sy + dr * 5, x2: ex - dc * 5, y2: ey - dr * 5, dc, dr };
}

// ───────────────────────────── run ─────────────────────────────
interface Headless { ep: string; proc: Subprocess }
function startHeadless(): Promise<Headless> {
  const ep = `/tmp/orchmap-${process.pid}.sock`;
  const shotDir = `/tmp/orchmap-${process.pid}-out`;
  const loaders = readdirSync("/nix/store").filter((n) => /-vulkan-loader-[\d.]+$/.test(n)).sort();
  const loader = loaders.length ? `/nix/store/${loaders[loaders.length - 1]}/lib` : "";
  const env = {
    ...process.env,
    VK_ICD_FILENAMES: "/run/opengl-driver/share/vulkan/icd.d/lvp_icd.x86_64.json",
    LD_LIBRARY_PATH: [loader, "/run/opengl-driver/lib", process.env.LD_LIBRARY_PATH ?? ""].filter(Boolean).join(":"),
    WGPU_BACKEND: "vulkan",
  };
  // Only this handle is ever killed: never a process-name pattern on a shared machine.
  const proc = spawn([TERN, "serve", "--control", ep, "--out", shotDir], { env, stdout: "ignore", stderr: "ignore" });
  return (async () => {
    for (let i = 0; i < 120 && !existsSync(ep); i++) await Bun.sleep(250);
    if (!existsSync(ep)) {
      proc.kill();
      throw new Error("tern serve did not open its control socket (no GPU/llvmpipe?)");
    }
    return { ep, proc };
  })();
}

const headless = CONTROL === undefined;
let ep = CONTROL ?? "";
let serve: Subprocess | undefined;
if (headless) ({ ep, proc: serve } = await startHeadless());
await c.open(ep);
mkdirSync(OUT, { recursive: true });

if (headless) await c.send(`size ${W} ${H} 1.5`);
await c.send("ready");
if (flag("tab") && !headless) {
  await c.send(`session switch ${PROJECT}`);
  await c.send("tab new");
  await c.send("ready");
}
await c.send('rename "map"');
await c.send("canvas new");
await c.send("zoom"); // the canvas fills the window instead of sharing it with the shell
await c.send("canvas look clean");

const nPr = items.filter((i) => i.kind === "pr").length;
// Phase 1: black body text (font 14)
await style({ stroke: "Ink", font: 14, solid: false, opacity: 100, width: 2 });
await text(X0, 58, [`generated ${state.generatedAt.slice(0, 16).replace("T", " ")}Z · ${items.length} open items (${nPr} PRs, ${items.length - nPr} issues) · source: state.json`]);
for (const [id, p] of pos) await text(p.x + 16, p.y + 50, laneCard(id).body);
await text(OP.x + 16, OP.y + 48, operatorLines);
// edge labels and the legend
const legend: string[] = ["Arrows: head = the lane being waited on (landing-freeze edges are the red band). Colour = lane; held = PRs under a hold; asks = decisions waiting on the operator."];
const refs = (deps: Dep[]) => [...new Set(deps.map((d) => d.from.split(":")[1]))].slice(0, 4).join(" ");
const tag = (deps: Dep[]) => (deps.every((d) => d.source === "parsed") ? "parsed" : "parsed+inferred");
for (const e of edges.values()) {
  const s = segment(e.a, e.b);
  for (const [from, to, deps] of [[e.a, e.b, e.ab], [e.b, e.a, e.ba]] as [string, string, Dep[]][]) {
    if (deps.length) legend.push(`${from} -> ${to}: ${refs(deps)}${deps.length > 4 ? " ..." : ""} - ${cut(clean(deps[0].reason), 90)} [${tag(deps)}]${s ? "" : " (not adjacent: no arrow)"}`);
  }
  if (!s) continue;
  const mx = (s.x1 + s.x2) / 2, my = (s.y1 + s.y2) / 2;
  const label = [e.ab.length, e.ba.length].filter(Boolean).map((n) => `${n}x`).join("/");
  if (s.dr === 0) await text(mx - 18, my - 38, [label]);
  else if (s.dc === 0) await text(mx + 14, my - 10, [label]);
  else if (s.dc * s.dr < 0) await text(mx - 50, my - 24, [label]);
  else await text(mx + 12, my - 24, [label]);
}
await text(X0, Y0 + 3 * CARD_H + 2 * GAP_Y + 30, legend.slice(0, 8));

// Phase 2: headers (font 24)
await style({ font: 24 });
await text(X0, 12, [`${PROJECT} lanes`]);
for (const [id, p] of pos) await text(p.x + 16, p.y + 12, [laneById.get(id)!.name]);
await text(OP.x + 16, OP.y + 10, [`OPERATOR - ${state.operatorDecisions.length} waiting`]);

// Phase 3: the red hold band (white text on a solid red box)
await style({ stroke: "Paper", font: 14 });
const bandLines = [
  ...state.holds.slice(0, 1).map((h) => `HOLD  ${h.by.toUpperCase()}: ${h.what} - until ${h.until ?? "?"}`),
  `Also: ${state.holds.slice(1).map((h) => `${h.what} (until ${h.until ?? "?"})`).join("  |  ")}`,
];
await text(56, 108, bandLines.map((l) => cut(l, 220)));

// Phase 4: boxes behind the text. Red band, Operator card, then one tinted box per lane.
await style({ stroke: "Red", fill: "Red", solid: true, opacity: 100, width: 2 });
await box(X0, 98, W - 80, 62);
await style({ stroke: "Yellow", fill: "Yellow", opacity: 25 });
await box(OP.x, OP.y, OP.w, OP.h);
for (const [id, p] of pos) {
  const col = LANE_COLOR[id] ?? "Slate";
  await style({ stroke: col, fill: col, opacity: 25 });
  await box(p.x, p.y, CARD_W, CARD_H);
}

// Phase 5: arrows between the cards (two offset arrows when both lanes wait on each other)
await style({ stroke: "Ink", solid: false, opacity: 100, width: 4 });
for (const e of edges.values()) {
  const s = segment(e.a, e.b);
  if (!s) continue;
  const len = Math.hypot(s.dc, s.dr);
  const off = e.ab.length && e.ba.length ? 7 : 0;
  const ox = (-s.dr / len) * off, oy = (s.dc / len) * off;
  if (e.ab.length) await arrow(s.x1 + ox, s.y1 + oy, s.x2 + ox, s.y2 + oy);
  if (e.ba.length) await arrow(s.x2 - ox, s.y2 - oy, s.x1 - ox, s.y1 - oy);
}
await c.send("canvas tool select");
await c.send("canvas key deselect");
await c.send("canvas wait");

const st = await c.send("state", { tolerate: true });
const shapes = st.canvas_blocks?.[0]?.shapes;
const shot = await c.send("shot map");
console.log(`shapes on the canvas: ${shapes}; failed commands: ${c.failures}`);
if (shot.ok && shot.png) {
  copyFileSync(shot.png, join(OUT, "map.png"));
  console.log(`screenshot: ${join(OUT, "map.png")} (${shot.size?.join("x")})`);
}
writeFileSync(join(OUT, "map.commands.txt"), c.log.join("\n") + "\n");
if (serve && !flag("keep")) {
  c.quit(); // fire and forget: `quit` never answers
  await Promise.race([serve.exited, Bun.sleep(3000)]);
  serve.kill();
} else if (serve) console.log(`kept running: tern ctl --control ${ep}`);
c.close();
process.exit(c.failures ? 2 : 0);
