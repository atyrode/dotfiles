/**
 * What the dashboard shows, concluded from a snapshot for one reader: what needs him, whether the
 * release is fine, what is stuck, what shipped, and one compact card per lane.
 *
 * Nothing here reads a file or the network. A `…Source` field says where a line came from:
 * "parsed" (a lane wrote it in its manifest) or "inferred" (worked out here).
 */
import { REPO, SUIVI_URL } from "./collect.ts";
import type { Decision, Item, Snapshot } from "./collect.ts";

export type Light = "green" | "amber" | "red";
export type Source = "parsed" | "inferred";
export type ReleaseState = "frozen" | "qualifying" | "waiting on go" | "shipped";
export const RELEASE_STEPS: ReleaseState[] = ["frozen", "qualifying", "waiting on go", "shipped"];

export interface Ref { text: string; url: string }
export interface Ask {
  id: string; lane: string; laneLabel?: string; sessionFile?: string; label: string; labelSource: Source; question: string; deploy?: boolean; more?: number; openUrl?: string | null; changelog?: string | null;
  /** yours: he was asked. agents: not put to him yet, or he replied and the lane owes the follow-up. later: not due, or delegated. */
  group: "yours" | "agents" | "later";
  status: Decision["status"]; since: string | null; ageHours: number | null;
  /** Open items this answer frees: its subjects and everything queued behind them. */
  unblocks: number; refs: Ref[];
  /** Where he answers what was put to him: the Suivi ticket for a flag, the lane's Tern tab otherwise. */
  answer: { where: "suivi" | "tern" | "github"; url: string | null; paneId?: number } | null;
}
/** One thing a lane waits on: another lane (`lane`), or a cause such as its own queue. */
export interface Waiting { on: string; label: string; lane: boolean; count: number }
export interface LaneCard {
  id: string; name: string; tab: string | null; paneId: number | null; live: boolean | null;
  now: string; nowSource: Source; light: Light; why: string;
  pills: { review: number; blocked: number; landed: number };
  needsYou: number; notAsked: number; waitingOn: Waiting[];
  state: "working" | "waiting on you" | "idle" | "no session"; quietMs: number | null;
  goal: string; notTheirs: string; workingOn: Item[]; queued: string[]; landedToday: Item[];
}
/** `short` is the chip wording on a lane card; `on` is the lane waited on, when there is one. */
export interface Cause { id: string; label: string; short: string; on: string | null; items: number[] }
export interface Board {
  counts: { needsYou: number; notAsked: number; stuck: number; shipped: number; held: number };
  release: {
    state: ReleaseState; stateSource: Source; light: Light;
    pin: string | null; pinNote: string | null; pinSource: Source; eta: string | null;
    /** `label` is the short form for the tile; `detail` is the lane's own wording, when it declared one. */
    blocker: { label: string; detail: string | null; lane: string | null; number: number | null; url: string | null; source: Source } | null;
    held: number; lastShipped: { name: string; at: string; ageHours: number; url: string } | null;
  };
  asks: Ask[]; lanes: LaneCard[]; stuck: Cause[];
  shipped: { total: number; kinds: { id: string; label: string; count: number }[]; highlights: number[] };
  /** Lane-to-lane waits: `count` items of `from` wait on `to`. */
  edges: { from: string; to: string; count: number }[];
  /** Plain short phrase per item number. */
  labels: Record<number, { text: string; source: Source }>;
  housekeeping: number;
}

/** First `n` words, sentence-cased; an ellipsis marks a cut. */
function words(s: string, n: number): string {
  const w = s.trim().split(/\s+/);
  const out = w.length > n ? w.slice(0, n).join(" ").replace(/[,;:.(–—-]+$/, "") + "…" : w.join(" ");
  return out.charAt(0).toUpperCase() + out.slice(1);
}

/** A PR or issue title as a plain phrase: no `type(scope):` prefix, first clause only, six words. */
export function plainTitle(title: string): string {
  return words(title.replace(/^[a-z-]+(?:\([^)]*\))?!?:\s*/i, "").split(/\s+[—–]\s+|[;,(]|:\s|\.\s/)[0], 6);
}

/** A manifest question as one short line: no leading references, asides, paths or status tail. */
export function askLabel(question: string): string {
  const t = question
    .replace(/https?:\/\/\S+/g, " ")
    .replace(/\([^)]*\)/g, " ")
    .replace(/(?:~|\/|local:\/\/)[\w.-]*\/[\w./-]*/g, " ")
    .replace(/^(?:(?:[\w-]*#\d+|n°\s*\d+)(?:\s+item\s+\d+)?\s*(?:\/|,|and\b)?\s*)+[:\s]*/i, "")
    .split(/(?<=[?!])\s|\.\s|\.$/)[0]
    .replace(/\s*[:;,]?\s*\b(?:not (?:yet )?asked|asked|flagged|undecided|not due)\b.*$/i, "")
    .replace(/\s+([:,;?])/g, "$1")
    .replace(/[:;,\s]+$/, "");
  return words(t || question, 9);
}

const KINDS: [RegExp, string, string][] = [
  [/^feat/i, "feat", "Features"], [/^fix/i, "fix", "Fixes"], [/^perf/i, "perf", "Speed"], [/^refactor/i, "refactor", "Cleanup"],
  [/^test/i, "test", "Tests"], [/^docs/i, "docs", "Docs"], [/^(ci|build|chore)/i, "ci", "CI and tooling"],
];


export function derive(s: Snapshot, now = +new Date(s.generatedAt)): Board {
  const hours = (iso: string) => Math.max(0, Math.round(((now - +new Date(iso)) / 36e5) * 10) / 10);
  const byNumber = new Map(s.items.map((i) => [i.number, i]));
  const open = (n: number) => { const i = byNumber.get(n); return i && i.state !== "merged" ? i : undefined; };
  const laneName = (id: string) => s.lanes.find((l) => l.id === id)?.name ?? id.toUpperCase();

  // A `short:` names its item. One phrase on several items is a status ("approved, waits for pin"), not a name: the title is used.
  const uses = new Map<string, number>();
  for (const i of s.items) if (i.short) uses.set(i.short, (uses.get(i.short) ?? 0) + 1);
  const labels: Board["labels"] = {};
  for (const i of s.items) labels[i.number] = i.short && uses.get(i.short) === 1 ? { text: words(i.short, 8), source: "parsed" } : { text: plainTitle(i.title), source: "inferred" };

  // Who waits on whom, item to item (open items only).
  const waitsOn = new Map<number, number[]>();
  const waitedBy = new Map<number, number[]>();
  for (const d of s.dependencies) {
    if (d.toNumber == null || !open(d.toNumber) || !open(d.fromNumber)) continue;
    (waitsOn.get(d.fromNumber) ?? waitsOn.set(d.fromNumber, []).get(d.fromNumber)!).push(d.toNumber);
    (waitedBy.get(d.toNumber) ?? waitedBy.set(d.toNumber, []).get(d.toNumber)!).push(d.fromNumber);
  }
  /** Everything reachable from `start` along `edges`, `start` included. */
  const reach = (start: number[], edges: Map<number, number[]>) => {
    const seen = new Set<number>(start);
    for (const q = [...start]; q.length; ) for (const n of edges.get(q.pop()!) ?? []) if (!seen.has(n)) { seen.add(n); q.push(n); }
    return seen;
  };

  // ---- needs you
  const allLive = s.liveAsks ?? [];
  const heldFiles = new Set((s.held ?? []).map((h) => h.sessionFile));
  const live = allLive.filter((a) => !heldFiles.has(a.sessionFile));
  const liveTickets = new Set(allLive.flatMap((a) => a.tickets));
  const reaskedTickets = new Set(s.operatorDecisions.filter((d) => d.status === "asked").flatMap((d) => d.tickets));
  const asks: Ask[] = live.map((a) => ({
    id: `live:${a.paneId}:${a.id}`, lane: a.lane ?? "", sessionFile: a.sessionFile, laneLabel: a.lane ? undefined : `${a.session} › ${a.tab}`,
    label: a.question, labelSource: "parsed", question: a.question, group: "yours", status: "asked",
    since: a.since, ageHours: hours(a.since), unblocks: 0, refs: [], more: a.more, openUrl: a.url,
    answer: { where: "tern", url: null, paneId: a.paneId },
  }));
  for (const d of s.pendingDeploys ?? []) asks.push({
    id: `deploy:${d.id}`, lane: "release", label: `Approve release ${d.sha.slice(0, 8)}`, labelSource: "inferred",
    question: `Approve release ${d.sha.slice(0, 8)}`, deploy: true, group: "yours", status: "asked",
    since: d.since, ageHours: hours(d.since), unblocks: 0, refs: [],
    answer: { where: "github", url: d.url }, changelog: d.changelog,
  });
  for (const d of s.operatorDecisions) {
    if (d.status === "flagged" && d.tickets.some((n) => liveTickets.has(n) || reaskedTickets.has(n))) continue;
    asks.push({
      id: d.id, lane: d.lane, label: d.short ?? askLabel(d.question), labelSource: d.short ? "parsed" : "inferred", question: d.question,
      group: d.status === "flagged" ? "yours" : d.status === "not-due" || d.status === "delegated" ? "later" : "agents",
      status: d.status === "asked" ? "not-asked" : d.status, since: d.since, ageHours: d.since ? hours(d.since) : null,
      unblocks: reach(d.subjects.filter(open), waitedBy).size,
      refs: [
        ...d.subjects.map((n) => ({ text: `#${n}`, url: byNumber.get(n)?.url ?? `https://github.com/${REPO}/issues/${n}` })),
        ...d.tickets.map((n) => ({ text: `n° ${n}`, url: d.link ?? SUIVI_URL })),
      ],
      answer: d.status === "flagged" ? { where: "suivi", url: d.link ?? SUIVI_URL } : null,
    });
  }
  const rank = { yours: 0, agents: 1, later: 2 };
  asks.sort((a, b) => rank[a.group] - rank[b.group] || (a.group === "yours" ? Number(!!b.deploy) - Number(!!a.deploy) || Number(!!a.laneLabel) - Number(!!b.laneLabel) || (b.ageHours ?? -1) - (a.ageHours ?? -1) : b.unblocks - a.unblocks || (b.ageHours ?? -1) - (a.ageHours ?? -1)));

  // ---- stuck: one cause per open PR that cannot move on its own
  const causes = new Map<string, Cause>();
  const causeOf = new Map<number, Cause>();
  const put = (it: Item, id: string, label: string, short: string, on: string | null) => {
    const c = causes.get(id) ?? causes.set(id, { id, label, short, on, items: [] }).get(id)!;
    c.items.push(it.number);
    causeOf.set(it.number, c);
  };
  for (const it of s.items) {
    if (it.kind !== "pr" || it.state === "merged") continue;
    const other = s.dependencies.find((d) => d.fromNumber === it.number && d.toLane && d.toLane !== it.lane && d.to !== "release:landing freeze");
    if (it.state === "blocked") {
      if (other) put(it, `lane:${other.toLane}`, `Waiting on ${laneName(other.toLane!)}`, laneName(other.toLane!), other.toLane);
      else if (it.blockerKind === "item") put(it, "queue", "Queued behind own PRs", "own queue", null);
      else if (it.mergeState === "DIRTY") put(it, "conflict", "Merge conflict", "conflict", null);
      else put(it, "other", "Other blockers", "other", null);
    } else if (it.heldBy.length || it.blockerKind === "freeze") put(it, "freeze", "Held by the landing freeze", "freeze", "release");
    else if (it.blockerKind === "ci-capacity") put(it, "ci", "Waiting for a CI slot", "CI slot", null);
  }
  const stuck = [...causes.values()].sort((a, b) => b.items.length - a.items.length);

  // ---- release
  const r = s.release;
  // "Waiting-on-go", "frozen (pin red)" and the like still count; anything else falls back to what we can conclude.
  const saidState = r.declared.state?.toLowerCase().replace(/[^a-z]+/g, " ").trim().replace(/^waiting for go/, "waiting on go");
  const declared = saidState ? RELEASE_STEPS.find((x) => saidState.startsWith(x)) : undefined;
  const shippedAge = r.lastShipped ? hours(r.lastShipped.at) : null;
  const state: ReleaseState = declared ?? (r.freeze ? "frozen" : shippedAge != null && shippedAge < 24 ? "shipped" : "qualifying");
  const failed = r.failedPins.at(-1) ?? null;
  // What the next pin waits for: the allowed PRs still open, followed down to the PR they all queue behind.
  const waiting = r.exempt.filter(open);
  const tally = new Map<number, number>();
  for (const n of waiting) for (const root of reach([n], waitsOn)) if (!waitsOn.get(root)?.length) tally.set(root, (tally.get(root) ?? 0) + 1);
  const root = [...tally].sort((a, b) => b[1] - a[1])[0]?.[0];
  const rootItem = root == null ? undefined : byNumber.get(root);
  // Declared values win, when they say something: "none yet" for a pin or "not given" for an ETA fall back to what we conclude.
  const nothing = /^(?:(?:none|nothing|not given|unknown|n\/a|tbd)\b|[-—?]\s*$)/i;
  const said = (v: string | null) => (v && !nothing.test(v) ? v : null);
  const pin = /^[0-9a-f]{7,40}\b/i.exec(r.declared.pin ?? "")?.[0] ?? null;
  const saidBlocker = said(r.declared.blocker);
  const named = saidBlocker ? open(+(/#(\d{2,5})\b/.exec(saidBlocker)?.[1] ?? NaN)) : undefined;
  const release: Board["release"] = {
    state, stateSource: declared ? "parsed" : "inferred",
    light: state === "shipped" ? "green" : state === "frozen" && failed ? "red" : "amber",
    pin: pin ?? failed?.pin ?? null, pinNote: pin ? null : failed ? `failed: ${failed.why}` : null,
    pinSource: pin ? "parsed" : "inferred", eta: said(r.declared.eta),
    blocker: r.declared.blocker
      ? saidBlocker ? { label: words(saidBlocker.split(/;|\s[—–]\s|\.\s/)[0], 8), detail: saidBlocker, lane: named?.lane ?? null, number: named?.number ?? null, url: named?.url ?? null, source: "parsed" } : null
      : rootItem ? { label: labels[rootItem.number].text, detail: null, lane: rootItem.lane, number: rootItem.number, url: rootItem.url, source: "inferred" } : null,
    held: causes.get("freeze")?.items.length ?? 0,
    lastShipped: r.lastShipped && shippedAge != null ? { ...r.lastShipped, ageHours: shippedAge } : null,
  };

  // ---- lanes
  const lanes: LaneCard[] = s.lanes.filter((l) => l.id !== "unlabelled").map((l) => {
    const prs = s.items.filter((i) => i.lane === l.id && i.kind === "pr");
    const mine = asks.filter((a) => a.lane === l.id);
    const needsYou = mine.filter((a) => a.group === "yours").length;
    const review = prs.filter((i) => i.state === "ready" || i.state === "changes" || i.state === "approved").length;
    const tally = new Map<string, Waiting>();
    for (const i of prs) {
      const c = causeOf.get(i.number);
      if (!c) continue;
      const on = c.on ?? c.id;
      const w = tally.get(on) ?? tally.set(on, { on, label: c.on ? laneName(c.on) : c.short, lane: !!c.on, count: 0 }).get(on)!;
      w.count++;
    }
    const waitingOn = [...tally.values()].sort((a, b) => b.count - a.count);
    const session = l.session;
    const state: LaneCard["state"] = !session?.paneId || !session.live ? "no session"
      : allLive.some((a) => a.paneId === session.paneId) ? "waiting on you"
      : session.working || (session.quietMs != null && session.quietMs < 600_000) ? "working" : "idle";
    const today = new Intl.DateTimeFormat("en-CA", { timeZone: "Europe/Paris" }).format(now);
    const mineItems = s.items.filter((i) => i.lane === l.id);
    const workingOn = mineItems.filter((i) => i.state !== "merged").sort((a, b) => b.updatedAt.localeCompare(a.updatedAt));
    const landedToday = mineItems.filter((i) => i.state === "merged" && new Intl.DateTimeFormat("en-CA", { timeZone: "Europe/Paris" }).format(new Date(i.updatedAt)) === today).sort((a, b) => b.updatedAt.localeCompare(a.updatedAt));
    const queued = s.operatorDecisions.filter((d) => d.lane === l.id && d.section === "needs-operator").map((d) => d.short ?? d.question.slice(0, 80));
    const title = l.session?.title?.replace(/^\s*[\w-]+:\s*/, "").replace(/\s*·\s*#\d+.*$/, "").trim();
    const silent = l.manifestAgeHours != null && l.manifestAgeHours >= s.thresholds.staleManifestHours;
    const [light, why]: [Light, string] =
      l.session && !l.session.live ? ["red", "Session not running"]
      : l.id === "release" && release.light === "red" ? ["red", "Release pin failed"]
      : silent ? ["red", `Silent for ${Math.round(l.manifestAgeHours!)} h`]
      : needsYou ? ["amber", "Waiting on you"]
      : waitingOn.length ? ["amber", waitingOn[0].lane ? `Waiting on ${waitingOn[0].label}` : causes.get(waitingOn[0].on)!.label]
      : review ? ["amber", "Waiting on review"]
      : ["green", "Flowing"];
    return {
      id: l.id, name: l.name, tab: l.tab, paneId: l.session?.paneId ?? null, live: l.session?.live ?? null,
      state, quietMs: session?.quietMs ?? null, goal: l.owns.length > 100 ? l.owns.split(/[;:]|\s[—–]\s/)[0] : l.owns,
      notTheirs: l.doesNotOwn, workingOn, queued, landedToday,
      now: l.now ?? title ?? l.owns.split(/[:,;(]/)[0], nowSource: l.now ? "parsed" : "inferred", light, why,
      pills: { review, blocked: prs.filter((i) => i.state === "blocked").length, landed: prs.filter((i) => i.state === "merged").length },
      needsYou, notAsked: mine.filter((a) => a.group === "agents").length, waitingOn,
    };
  });

  const edgeTally = new Map<string, Board["edges"][number]>();
  for (const [n, c] of causeOf) {
    const from = byNumber.get(n)!.lane;
    if (!c.on || c.on === from || from === "unlabelled") continue;
    const k = `${from}>${c.on}`;
    (edgeTally.get(k) ?? edgeTally.set(k, { from, to: c.on, count: 0 }).get(k)!).count++;
  }

  // ---- shipped
  const merged = s.items.filter((i) => i.state === "merged").sort((a, b) => a.ageHours - b.ageHours);
  const kindOf = (t: string) => KINDS.find(([re]) => re.test(t)) ?? [null, "other", "Other"] as const;
  const kinds = new Map<string, { id: string; label: string; count: number }>();
  for (const i of merged) { const [, id, label] = kindOf(i.title); (kinds.get(id) ?? kinds.set(id, { id, label, count: 0 }).get(id)!).count++; }

  return {
    counts: { needsYou: asks.filter((a) => a.group === "yours").length, notAsked: asks.filter((a) => a.group === "agents").length, stuck: causeOf.size, shipped: merged.length, held: heldFiles.size },
    release, asks, lanes, stuck,
    shipped: { total: merged.length, kinds: [...kinds.values()].sort((a, b) => b.count - a.count), highlights: merged.filter((i) => /^feat/i.test(i.title)).map((i) => i.number) },
    edges: [...edgeTally.values()], labels,
    housekeeping: s.stale.length,
  };
}
