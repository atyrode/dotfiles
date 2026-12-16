/**
 * Unified, deduplicated, newest-first daily event stream for Europe/Paris.
 *
 * Pure module: no I/O, no clock reads, no DOM.
 */
import { parisDayBounds } from "./collect.ts";
import type {
  BoardReport,
  Decision,
  HeldSession,
  Hold,
  Item,
  Lane,
  PendingDeploy,
  Release,
  ReleaseRun,
} from "./collect.ts";

export type EventKind = "merge" | "decision" | "window" | "incident" | "release" | "other";
export type EventSource =
  | "items"
  | "board-timeline"
  | "board"
  | "decisions"
  | "holds"
  | "held"
  | "release"
  | "deploys";

export interface BoardEvent {
  id: string;
  kind: EventKind;
  at: string;
  lane: string | null;
  title: string;
  link: string | null;
  source: EventSource;
  sources: EventSource[];
  number: number | null;
}

export interface EventGroup {
  id: string;
  kind: EventKind;
  lane: string | null;
  at: string;
  from: string;
  title: string;
  events: BoardEvent[];
}

export type StreamEntry =
  | { type: "event"; event: BoardEvent }
  | { type: "group"; group: EventGroup };

export interface EventStream {
  dayKey: string;
  startMs: number;
  endMs: number;
  entries: StreamEntry[];
  events: BoardEvent[];
  missing: EventSource[];
  undated: number;
}

export interface EventStreamOptions {
  burstWindowMs?: number;
  burstMin?: number;
}

export interface EventStateInput {
  items?: Item[];
  lanes?: Lane[];
  operatorDecisions?: Decision[];
  holds?: Hold[];
  held?: HeldSession[];
  release?: Release;
  releaseRun?: ReleaseRun | null;
  pendingDeploys?: PendingDeploy[];
  boardReport?: Partial<BoardReport>;
  board?: {
    timeline?: {
      entries: {
        kind: "pr-merged" | "event";
        at: string | null;
        title: string;
        lane: string | null;
        number: number | null;
        url: string | null;
      }[];
    };
  };
}

const DEFAULT_BURST_WINDOW_MS = 10 * 60_000;
const DEFAULT_BURST_MIN = 3;

const DEFAULT_LANES = ["hist", "release", "cicd", "design", "triage", "fixes", "tabs", "roof", "rely"] as const;

const SOURCE_PRIORITY: Record<EventSource, number> = {
  items: 0,
  board: 1,
  "board-timeline": 2,
  decisions: 3,
  holds: 4,
  held: 5,
  release: 6,
  deploys: 7,
};

const GROUP_NOUNS: Record<EventKind, string> = {
  merge: "merges",
  decision: "decisions",
  window: "window changes",
  incident: "incidents",
  release: "release events",
  other: "events",
};

const TIMELINE_CLASSIFIERS: [EventKind, RegExp][] = [
  ["incident", /\b(fail(ed|ure|s)?|broke(n)?|incident|outage|revert(ed)?|rollback|regress(ion)?|red ci|hotfix)\b/i],
  ["merge", /\b(merged|landed)\b/i],
  ["window", /\b(freeze|unfreeze|frozen|hold|held|window|lifted)\b/i],
  ["decision", /\b(decid(ed|es|ion)|approved|answered|replied|operator)\b/i],
  ["release", /\b(release|deploy(ed|ing|ment)?|shipped|pin|staging)\b/i],
];

const ISO_DATE_TIME_RE =
  /^(\d{4})-(\d{2})-(\d{2})[T ](\d{2}):(\d{2})(?::(\d{2})(?:\.\d+)?)?(?:Z|[+-]\d{2}:?\d{2})?$/i;
const HTTPS_URL_RE = /https:\/\/[^\s)>\]]+/i;
const PR_REF_RE = /#(\d+)\b|n°\s*(\d+)\b/i;

function normalizeLane(lane: string | null | undefined): string | null {
  const trimmed = lane?.trim();
  return trimmed ? trimmed.toLowerCase() : null;
}

/** Parse an ISO timestamp / ISO date-time string into epoch milliseconds, rejecting free-text dates like "1 Jan". */
function parseIsoMs(raw: string | null | undefined): number | null {
  if (!raw) return null;
  const trimmed = raw.trim();
  const m = ISO_DATE_TIME_RE.exec(trimmed);
  if (!m) return null;
  const year = Number(m[1]);
  const month = Number(m[2]);
  const day = Number(m[3]);
  const hour = Number(m[4]);
  const minute = Number(m[5]);
  const second = m[6] !== undefined ? Number(m[6]) : 0;
  if (month < 1 || month > 12 || hour > 23 || minute > 59 || second > 59) return null;
  const check = new Date(Date.UTC(year, month - 1, day));
  if (check.getUTCFullYear() !== year || check.getUTCMonth() !== month - 1 || check.getUTCDate() !== day) {
    return null;
  }
  const normalized = trimmed.includes(" ") ? trimmed.replace(" ", "T") : trimmed;
  const ms = Date.parse(normalized);
  return Number.isFinite(ms) ? ms : null;
}

function inDay(ms: number | null, startMs: number, endMs: number): ms is number {
  return ms !== null && ms >= startMs && ms < endMs;
}

function singleLineCap(text: string, maxLen = 120): string {
  const line = text.replace(/\s+/g, " ").trim();
  if (line.length <= maxLen) return line;
  return line.slice(0, maxLen - 1).trimEnd() + "…";
}

function extractHttpsUrl(text: string): string | null {
  const match = HTTPS_URL_RE.exec(text);
  return match ? match[0].replace(/[.,;:!?]+$/, "") : null;
}

function extractPrNumber(text: string): number | null {
  const match = PR_REF_RE.exec(text);
  if (!match) return null;
  const n = Number(match[1] ?? match[2]);
  return Number.isFinite(n) ? n : null;
}

function classifyTimelineKind(text: string): EventKind {
  for (const [kind, re] of TIMELINE_CLASSIFIERS) {
    if (re.test(text)) return kind;
  }
  return "other";
}

function buildLaneMatcher(lanes: Lane[] | undefined): (text: string) => string | null {
  const map = new Map<string, string>();
  for (const name of DEFAULT_LANES) map.set(name, name);
  for (const lane of lanes ?? []) {
    const id = normalizeLane(lane.id);
    if (!id) continue;
    map.set(id, id);
    const name = normalizeLane(lane.name);
    if (name) map.set(name, id);
  }
  const keys = [...map.keys()].sort((a, b) => b.length - a.length);
  const pattern = keys.map((k) => k.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")).join("|");
  const re = new RegExp(`^\\s*(${pattern})\\s*(?::|[–—]|\\s+-|-(?=\\s))`, "i");
  return (text: string) => {
    const match = re.exec(text);
    return match ? map.get(match[1].toLowerCase()) ?? null : null;
  };
}

function detectMissing(state: EventStateInput): EventSource[] {
  const missing: EventSource[] = [];
  if (state.items === undefined) missing.push("items");
  if (state.boardReport === undefined || !state.boardReport.timeline?.reported) missing.push("board-timeline");
  if (state.board?.timeline === undefined) missing.push("board");
  if (state.operatorDecisions === undefined) missing.push("decisions");
  if (state.holds === undefined) missing.push("holds");
  if (state.held === undefined) missing.push("held");
  if (state.release === undefined && state.releaseRun === undefined) missing.push("release");
  if (state.pendingDeploys === undefined) missing.push("deploys");
  return missing;
}

interface TimedEvent {
  event: BoardEvent;
  ms: number;
}

function dedupeEvents(candidates: TimedEvent[]): TimedEvent[] {
  // Drop exact (source, id) duplicates first.
  const seenKeys = new Set<string>();
  const unique: TimedEvent[] = [];
  for (const item of candidates) {
    const key = `${item.event.source}\0${item.event.id}`;
    if (seenKeys.has(key)) continue;
    seenKeys.add(key);
    unique.push(item);
  }

  // Collapse "merge"-kind events sharing a non-null PR number.
  const mergesByNumber = new Map<number, TimedEvent[]>();
  const passthrough: TimedEvent[] = [];
  for (const item of unique) {
    if (item.event.kind === "merge" && item.event.number !== null) {
      let bucket = mergesByNumber.get(item.event.number);
      if (!bucket) {
        bucket = [];
        mergesByNumber.set(item.event.number, bucket);
      }
      bucket.push(item);
    } else {
      passthrough.push(item);
    }
  }

  for (const bucket of mergesByNumber.values()) {
    bucket.sort((a, b) => SOURCE_PRIORITY[a.event.source] - SOURCE_PRIORITY[b.event.source]);
    const winner = bucket[0];
    let lane = winner.event.lane;
    let link = winner.event.link;
    const sourcesSet = new Set<EventSource>();
    for (const member of bucket) {
      sourcesSet.add(member.event.source);
      if (lane === null && member.event.lane !== null) lane = member.event.lane;
      if (link === null && member.event.link !== null) link = member.event.link;
    }
    const sources = [...sourcesSet].sort((a, b) => SOURCE_PRIORITY[a] - SOURCE_PRIORITY[b]);
    passthrough.push({
      ms: winner.ms,
      event: {
        ...winner.event,
        lane,
        link,
        sources,
      },
    });
  }

  return passthrough;
}

function groupBursts(sorted: TimedEvent[], burstWindowMs: number, burstMin: number): StreamEntry[] {
  const consumed = new Array<boolean>(sorted.length).fill(false);
  const entries: StreamEntry[] = [];

  for (let i = 0; i < sorted.length; i++) {
    if (consumed[i]) continue;
    const head = sorted[i];
    if (head.event.lane === null) {
      consumed[i] = true;
      entries.push({ type: "event", event: head.event });
      continue;
    }

    const memberIndices: number[] = [];
    for (let j = i; j < sorted.length; j++) {
      if (head.ms - sorted[j].ms > burstWindowMs) break;
      if (consumed[j]) continue;
      if (sorted[j].event.kind === head.event.kind && sorted[j].event.lane === head.event.lane) {
        memberIndices.push(j);
      }
    }

    if (memberIndices.length >= burstMin) {
      for (const idx of memberIndices) consumed[idx] = true;
      const members = memberIndices.map((idx) => sorted[idx].event);
      const newest = members[0];
      const oldest = members[members.length - 1];
      entries.push({
        type: "group",
        group: {
          id: `group:${newest.id}`,
          kind: head.event.kind,
          lane: head.event.lane,
          at: newest.at,
          from: oldest.at,
          title: `${members.length} ${GROUP_NOUNS[head.event.kind]} by ${head.event.lane.toUpperCase()}`,
          events: members,
        },
      });
    } else {
      consumed[i] = true;
      entries.push({ type: "event", event: head.event });
    }
  }

  return entries;
}

/** Build a unified, deduplicated, newest-first daily event stream for the Europe/Paris day containing `now`. */
export function buildEventStream(
  state: EventStateInput,
  now: number | Date,
  options?: EventStreamOptions,
): EventStream {
  const { dateKey: dayKey, startMs, endMs } = parisDayBounds(now);
  const burstWindowMs = options?.burstWindowMs ?? DEFAULT_BURST_WINDOW_MS;
  const burstMin = options?.burstMin ?? DEFAULT_BURST_MIN;
  const missing = detectMissing(state);
  const candidates: TimedEvent[] = [];
  let undated = 0;

  const pushIfInDay = (rawAt: string | null | undefined, build: () => BoardEvent): "added" | "undated" | "out-of-day" => {
    const ms = parseIsoMs(rawAt);
    if (ms === null) return "undated";
    if (!inDay(ms, startMs, endMs)) return "out-of-day";
    candidates.push({ ms, event: build() });
    return "added";
  };

  // 1. items (merged PRs)
  for (const item of state.items ?? []) {
    if (item.kind !== "pr" || item.state !== "merged") continue;
    pushIfInDay(item.updatedAt, () => ({
      id: `merge:${item.number}`,
      kind: "merge",
      at: item.updatedAt,
      lane: normalizeLane(item.lane),
      title: item.title,
      link: item.url || null,
      source: "items",
      sources: ["items"],
      number: item.number,
    }));
  }

  // 2. board.timeline (pr-merged entries)
  const boardEntries = state.board?.timeline?.entries ?? [];
  for (let i = 0; i < boardEntries.length; i++) {
    const entry = boardEntries[i];
    if (entry.kind !== "pr-merged") continue;
    pushIfInDay(entry.at, () => ({
      id: entry.number !== null ? `merge:${entry.number}` : `board:${entry.at}:${i}`,
      kind: "merge",
      at: entry.at!,
      lane: normalizeLane(entry.lane),
      title: entry.title,
      link: entry.url ?? null,
      source: "board",
      sources: ["board"],
      number: entry.number,
    }));
  }

  // 3. boardReport.timeline
  if (state.boardReport?.timeline?.reported) {
    const matchLane = buildLaneMatcher(state.lanes);
    const tlEntries = state.boardReport.timeline.entries;
    for (let i = 0; i < tlEntries.length; i++) {
      const entry = tlEntries[i];
      const status = pushIfInDay(entry.at, () => ({
        id: `timeline:${entry.at}:${i}`,
        kind: classifyTimelineKind(entry.event),
        at: entry.at!,
        lane: matchLane(entry.event),
        title: entry.event,
        link: extractHttpsUrl(entry.event),
        source: "board-timeline",
        sources: ["board-timeline"],
        number: extractPrNumber(entry.event),
      }));
      if (status === "undated") undated++;
    }
  }

  // 4. operatorDecisions
  for (const decision of state.operatorDecisions ?? []) {
    const status = pushIfInDay(decision.since, () => {
      const text = decision.short?.trim() ? decision.short : decision.question;
      return {
        id: `decision:${decision.id}`,
        kind: "decision",
        at: decision.since!,
        lane: normalizeLane(decision.lane),
        title: singleLineCap(text, 120),
        link: decision.link ?? null,
        source: "decisions",
        sources: ["decisions"],
        number: decision.items.length > 0 ? decision.items[0] : null,
      };
    });
    if (status === "undated") undated++;
  }

  // 5. held sessions
  for (const h of state.held ?? []) {
    pushIfInDay(h.heldAt, () => ({
      id: `held:${h.sessionKey}:${h.heldAt}`,
      kind: "window",
      at: h.heldAt,
      lane: null,
      title: `Held: ${h.label}`,
      link: null,
      source: "held",
      sources: ["held"],
      number: null,
    }));
  }

  // 6. holds & release.freezeUntil
  const holds = state.holds ?? [];
  for (let i = 0; i < holds.length; i++) {
    const hold = holds[i];
    const status = pushIfInDay(hold.until, () => ({
      id: `hold:${i}`,
      kind: "window",
      at: hold.until!,
      lane: normalizeLane(hold.by),
      title: `Hold ends: ${hold.what}`,
      link: null,
      source: "holds",
      sources: ["holds"],
      number: null,
    }));
    if (status === "undated") undated++;
  }

  if (state.release?.freezeUntil) {
    pushIfInDay(state.release.freezeUntil, () => ({
      id: "release:freeze-lifts",
      kind: "window",
      at: state.release!.freezeUntil!,
      lane: null,
      title: "Freeze lifts",
      link: null,
      source: "release",
      sources: ["release"],
      number: null,
    }));
  }

  // 7. release.lastShipped
  const shipped = state.release?.lastShipped;
  if (shipped) {
    pushIfInDay(shipped.at, () => ({
      id: `release:shipped:${shipped.name}`,
      kind: "release",
      at: shipped.at,
      lane: null,
      title: `Released ${shipped.name}`,
      link: shipped.url || null,
      source: "release",
      sources: ["release"],
      number: null,
    }));
  }

  // 8. releaseRun
  const run = state.releaseRun;
  if (run) {
    const runUrl = run.url || null;
    pushIfInDay(run.dispatchedAt, () => ({
      id: `run:${run.id}:dispatched`,
      kind: "release",
      at: run.dispatchedAt,
      lane: null,
      title: "Release run dispatched",
      link: runUrl,
      source: "release",
      sources: ["release"],
      number: null,
    }));
    pushIfInDay(run.approvedAt, () => ({
      id: `run:${run.id}:approved`,
      kind: "release",
      at: run.approvedAt!,
      lane: null,
      title: run.approvedBy?.trim() ? `Release run approved by ${run.approvedBy.trim()}` : "Release run approved",
      link: runUrl,
      source: "release",
      sources: ["release"],
      number: null,
    }));
    pushIfInDay(run.deployedAt, () => ({
      id: `run:${run.id}:deployed`,
      kind: "release",
      at: run.deployedAt!,
      lane: null,
      title: "Release run deployed",
      link: runUrl,
      source: "release",
      sources: ["release"],
      number: null,
    }));
    if (run.status === "failed") {
      const failedAt = run.recordedAt ?? run.deployedAt ?? run.dispatchedAt;
      pushIfInDay(failedAt, () => ({
        id: `run:${run.id}:failed`,
        kind: "incident",
        at: failedAt,
        lane: null,
        title: run.failedJob?.trim() ? `Release run failed: ${run.failedJob.trim()}` : "Release run failed",
        link: runUrl,
        source: "release",
        sources: ["release"],
        number: null,
      }));
    }
  }

  // 9. pendingDeploys
  for (const deploy of state.pendingDeploys ?? []) {
    pushIfInDay(deploy.since, () => ({
      id: `deploy:${deploy.id}`,
      kind: "release",
      at: deploy.since,
      lane: null,
      title: `Deploy waiting: ${deploy.sha.slice(0, 7)}`,
      link: deploy.url || null,
      source: "deploys",
      sources: ["deploys"],
      number: null,
    }));
  }

  const deduped = dedupeEvents(candidates);
  deduped.sort((a, b) => {
    if (b.ms !== a.ms) return b.ms - a.ms;
    return a.event.id < b.event.id ? -1 : a.event.id > b.event.id ? 1 : 0;
  });

  const events = deduped.map((d) => d.event);
  const entries = groupBursts(deduped, burstWindowMs, burstMin);

  return {
    dayKey,
    startMs,
    endMs,
    entries,
    events,
    missing,
    undated,
  };
}
