/**
 * Pure health classification for orchestration lanes and other agent sessions.
 *
 * Given one dashboard Snapshot, classifies each non-unlabelled lane and each other session into
 * a primary health status plus all applicable flags, explaining the decisive evidence and
 * reporting absent signals explicitly as "no data" rather than guessing.
 */
import { STALE_LANE_MINUTES } from "./collect.ts";
import type { HeldSession, Item, Lane, LiveAsk, Snapshot, Stale } from "./collect.ts";
import { matchBoardLane } from "./derive.ts";

export type HealthStatus = "contradictory" | "restless" | "parked" | "waiting" | "stale" | "working" | "idle";
export const NO_DATA = "no data" as const;
export type NoData = typeof NO_DATA;

export interface WaitTarget {
  on: string;
  via: "live ask" | "item" | "dependency" | "freeze" | "ci capacity" | "board report";
  detail: string;
}

export interface RestlessVerdict {
  verdict: "yes" | "no" | NoData;
  reason: string;
}

export interface HealthEvidence {
  live: boolean | NoData;
  working: boolean | NoData;
  quietMs: number | NoData;
  manifestAgeHours: number | NoData;
  newestItemUpdateAt: string | NoData;
  held: boolean | NoData;
  wakes: NoData;
  waitingOn: WaitTarget[];
  contradictions: string[];
}

export interface SessionHealth {
  status: HealthStatus;
  flags: HealthStatus[];
  reason: string;
  restless: RestlessVerdict;
  evidence: HealthEvidence;
}

export interface LaneHealth extends SessionHealth {
  id: string;
  name: string;
}

export interface OtherSessionHealth extends SessionHealth {
  sessionKey: string;
  session: string;
  tab: string;
}

export interface HealthReport {
  generatedAt: string;
  lanes: LaneHealth[];
  sessions: OtherSessionHealth[];
  counts: Record<HealthStatus, number>;
}

export const RESTLESS_ACTIVE_MS = 10 * 60_000;

const MANIFEST_DRIFT_RE = /^(\S+) manifest lists #(\d+) as ([^;]+); GitHub says (merged|closed)$/;
const NOW_CLAUSE_SPLIT_RE = /[.;]|\s+[-—]\s+/;
const NOW_ACTIVE_RE = /\b(draft|open|active|in review|ready|pending|in progress|wip)\b/i;
const NOW_DONE_RE = /\b(merged|closed|landed|shipped|reverted)\b/i;
const PR_NUM_RE = /#(\d+)\b/g;

function formatHours(hours: number): string {
  return `${Number(hours.toFixed(1))} h`;
}

function formatMinutes(ms: number): string {
  return `${Number((ms / 60_000).toFixed(1))} min`;
}

function formatDurationMs(ms: number): string {
  if (ms < 60_000) return `${Math.max(0, Math.round(ms / 1000))} s`;
  return formatMinutes(ms);
}

function capitalize(text: string): string {
  return text ? text.charAt(0).toUpperCase() + text.slice(1) : text;
}

function normalizeSessionKey(value: string | null | undefined): string | null {
  if (typeof value !== "string") return null;
  const trimmed = value.trim();
  return trimmed.length > 0 ? trimmed : null;
}

function finiteNumberOrNoData(value: number | null | undefined): number | NoData {
  return typeof value === "number" && Number.isFinite(value) ? value : NO_DATA;
}

function booleanOrNoData(value: boolean | null | undefined): boolean | NoData {
  return typeof value === "boolean" ? value : NO_DATA;
}

function emptyCounts(): Record<HealthStatus, number> {
  return {
    contradictory: 0,
    restless: 0,
    parked: 0,
    waiting: 0,
    stale: 0,
    working: 0,
    idle: 0,
  };
}

/** Collect manifest and `now:` contradictions for a lane, de-duplicated in order. */
function collectContradictions(
  lane: Lane,
  staleEntries: readonly Stale[],
  mergedPrNumbers: ReadonlySet<number>,
): string[] {
  const out: string[] = [];
  const seen = new Set<string>();
  const add = (msg: string) => {
    if (!seen.has(msg)) {
      seen.add(msg);
      out.push(msg);
    }
  };

  const laneIdKey = lane.id.trim().toLowerCase();
  const laneNameKey = lane.name.trim().toLowerCase();

  for (const entry of staleEntries) {
    const match = MANIFEST_DRIFT_RE.exec(entry.reason.trim());
    if (!match) continue;
    const owner = (entry.lane && entry.lane.trim() ? entry.lane : match[1]).trim().toLowerCase();
    if (owner !== laneIdKey && owner !== laneNameKey) continue;
    add(`manifest lists #${match[2]} as ${match[3]}; GitHub says ${match[4]}`);
  }

  if (lane.now) {
    for (const clause of lane.now.split(NOW_CLAUSE_SPLIT_RE)) {
      if (!clause.trim()) continue;
      const activeMatch = NOW_ACTIVE_RE.exec(clause);
      if (!activeMatch || NOW_DONE_RE.test(clause)) continue;
      const statusText = activeMatch[1].toLowerCase();
      for (const numMatch of clause.matchAll(PR_NUM_RE)) {
        const prNumber = Number(numMatch[1]);
        if (!mergedPrNumbers.has(prNumber)) continue;
        add(`now line lists #${prNumber} as ${statusText}; GitHub says merged`);
      }
    }
  }

  return out;
}

/** Find the newest parseable `updatedAt` timestamp across a lane's tracked items. */
function findNewestItemUpdate(items: readonly Item[]): { at: string | NoData; ms: number } {
  let newestMs = -Infinity;
  let newestAt: string | NoData = NO_DATA;
  for (const item of items) {
    const ms = Date.parse(item.updatedAt);
    if (Number.isFinite(ms) && ms > newestMs) {
      newestMs = ms;
      newestAt = item.updatedAt;
    }
  }
  return { at: newestAt, ms: newestMs };
}

/**
 * Evaluate the restlessness proxy from session activity, manifest age, and newest item update.
 * Because snapshots carry no wake counter, a positive verdict explicitly notes it is a proxy.
 */
function evaluateRestless(params: {
  live: boolean | NoData;
  quietMs: number | NoData;
  manifestAgeHours: number | NoData;
  manifestUpdatedAt: string | null;
  newestItemUpdateAt: string | NoData;
  newestItemMs: number;
  staleManifestHours: number;
  nowMs: number;
  hasManifestSurface: boolean;
}): RestlessVerdict {
  const {
    live,
    quietMs,
    manifestAgeHours,
    manifestUpdatedAt,
    newestItemUpdateAt,
    newestItemMs,
    staleManifestHours,
    nowMs,
    hasManifestSurface,
  } = params;

  const missing: string[] = [];
  if (quietMs === NO_DATA) missing.push("quietMs");
  if (manifestAgeHours === NO_DATA) missing.push(hasManifestSurface ? "manifestAgeHours" : "manifest");
  if (missing.length > 0) {
    return {
      verdict: NO_DATA,
      reason: `Cannot judge restlessness: ${missing.join(" and ")} ${missing.length === 1 ? "is" : "are"} no data (wakes: no data).`,
    };
  }

  if (live === false) {
    return {
      verdict: "no",
      reason: "Session is not live.",
    };
  }

  const activeQuietMs = quietMs as number;
  const ageHours = manifestAgeHours as number;

  if (activeQuietMs >= RESTLESS_ACTIVE_MS) {
    return {
      verdict: "no",
      reason: `Not recently active (quiet for ${formatMinutes(activeQuietMs)}, active window ${formatMinutes(RESTLESS_ACTIVE_MS)}).`,
    };
  }

  if (ageHours < staleManifestHours) {
    return {
      verdict: "no",
      reason: `Manifest was updated recently (${formatHours(ageHours)} ago, threshold ${formatHours(staleManifestHours)}).`,
    };
  }

  if (newestItemUpdateAt === NO_DATA || !Number.isFinite(newestItemMs)) {
    return {
      verdict: NO_DATA,
      reason: "Lane has no tracked items to show new work.",
    };
  }

  let manifestMs = manifestUpdatedAt != null ? Date.parse(manifestUpdatedAt) : NaN;
  if (!Number.isFinite(manifestMs)) {
    manifestMs = nowMs - ageHours * 3_600_000;
  }
  if (!Number.isFinite(manifestMs)) {
    return {
      verdict: NO_DATA,
      reason: "Cannot judge restlessness: manifest timestamp is no data (wakes: no data).",
    };
  }

  if (newestItemMs > manifestMs) {
    return {
      verdict: "no",
      reason: `An item moved after the manifest update (${newestItemUpdateAt}).`,
    };
  }

  return {
    verdict: "yes",
    reason: `Proxy verdict (wakes: no data): active ${formatDurationMs(activeQuietMs)} ago, manifest silent for ${formatHours(ageHours)}, and no item moved since ${newestItemUpdateAt}.`,
  };
}

/** Collect waiting targets for a lane ordered operator first, then lanes, then the rest. */
function collectLaneWaitTargets(
  lane: Lane,
  sessionKey: string | null,
  laneItems: readonly Item[],
  state: Snapshot,
  itemByNumber: ReadonlyMap<number, Item>,
): WaitTarget[] {
  const targets: WaitTarget[] = [];

  for (const ask of state.liveAsks ?? []) {
    if (ask.lane === lane.id || (sessionKey != null && ask.sessionKey === sessionKey)) {
      targets.push({
        on: "operator",
        via: "live ask",
        detail: ask.question.trim() || ask.since,
      });
    }
  }

  const openItems = laneItems.filter((item) => item.state !== "merged");
  const openItemNumbers = new Set(openItems.map((item) => item.number));

  for (const item of openItems) {
    if (item.waitingOnOperator) {
      targets.push({
        on: "operator",
        via: "item",
        detail: `#${item.number}`,
      });
    }
  }

  const seenDeps = new Set<string>();
  const laneIdLower = lane.id.toLowerCase();
  for (const dep of state.dependencies ?? []) {
    if (!openItemNumbers.has(dep.fromNumber)) continue;
    if (!dep.toLane || !dep.toLane.trim() || dep.toLane.trim().toLowerCase() === laneIdLower) continue;
    if (dep.toNumber != null && itemByNumber.get(dep.toNumber)?.state === "merged") continue;
    const on = dep.toLane;
    const detail = dep.toNumber != null ? `#${dep.fromNumber} waits on #${dep.toNumber}` : dep.reason;
    const key = `${on}\0${detail}`;
    if (seenDeps.has(key)) continue;
    seenDeps.add(key);
    targets.push({ on, via: "dependency", detail });
  }

  const freezeItems = openItems.filter((item) => item.blockerKind === "freeze");
  if (freezeItems.length > 0) {
    targets.push({
      on: "freeze",
      via: "freeze",
      detail: freezeItems.map((item) => `#${item.number}`).join(", "),
    });
  }

  const ciItems = openItems.filter((item) => item.blockerKind === "ci-capacity");
  if (ciItems.length > 0) {
    targets.push({
      on: "ci capacity",
      via: "ci capacity",
      detail: ciItems.map((item) => `#${item.number}`).join(", "),
    });
  }

  const board = matchBoardLane(lane, state.boardReport?.lanes);
  if (board.reported && board.waitingOn != null && board.waitingOn.trim().length > 0) {
    targets.push({
      on: board.waitingOn,
      via: "board report",
      detail: board.since ? `since ${board.since}` : "no since",
    });
  }

  return targets;
}

/** Collect waiting targets for an other session (live asks only). */
function collectOtherSessionWaitTargets(sessionKey: string | null, liveAsks: readonly LiveAsk[]): WaitTarget[] {
  if (sessionKey == null) return [];
  const targets: WaitTarget[] = [];
  for (const ask of liveAsks) {
    if (ask.sessionKey === sessionKey) {
      targets.push({
        on: "operator",
        via: "live ask",
        detail: ask.question.trim() || ask.since,
      });
    }
  }
  return targets;
}

function formatWaitingReason(waitingOn: readonly WaitTarget[]): string {
  const first = waitingOn[0];
  const suffix = waitingOn.length > 1 ? ` (${waitingOn.length} wait targets total)` : "";
  return `Waiting on ${first.on} via ${first.via}: ${first.detail}${suffix}.`;
}

function formatIdleReason(hasSessionObject: boolean, live: boolean | NoData, working: boolean | NoData, quietMs: number | NoData): string {
  if (!hasSessionObject) return "No live session.";
  if (live === false) return "Session not live.";
  if (live === NO_DATA) return "Session liveness: no data.";
  if (working === NO_DATA) return "Session activity: no data.";
  if (quietMs !== NO_DATA) return `Session is live and idle (quiet for ${formatDurationMs(quietMs)}).`;
  return "Session is live and idle (quietMs: no data).";
}

function formatWorkingReason(quietMs: number | NoData): string {
  if (quietMs !== NO_DATA) return `Session is live and working (quiet for ${formatDurationMs(quietMs)}).`;
  return "Session is live and working (quietMs: no data).";
}

function buildSessionHealth(params: {
  hasSessionObject: boolean;
  live: boolean | NoData;
  working: boolean | NoData;
  quietMs: number | NoData;
  manifestAgeHours: number | NoData;
  newestItemUpdateAt: string | NoData;
  heldEntry: HeldSession | null;
  held: boolean | NoData;
  waitingOn: WaitTarget[];
  contradictions: string[];
  restless: RestlessVerdict;
  manifestStaleEntry: Stale | null;
  staleManifestHours: number;
  staleLaneMinutes: number;
}): SessionHealth {
  const {
    hasSessionObject,
    live,
    working,
    quietMs,
    manifestAgeHours,
    newestItemUpdateAt,
    heldEntry,
    held,
    waitingOn,
    contradictions,
    restless,
    manifestStaleEntry,
    staleManifestHours,
    staleLaneMinutes,
  } = params;

  const isContradictory = contradictions.length > 0;
  const isRestless = restless.verdict === "yes";
  const isParked = held === true;

  const hasLiveAsk = waitingOn.some((target) => target.via === "live ask");
  const isWaiting = hasLiveAsk || (waitingOn.length > 0 && working !== true);

  const manifestAgeStale = manifestAgeHours !== NO_DATA && manifestAgeHours >= staleManifestHours;
  const manifestStale = manifestStaleEntry != null || manifestAgeStale;
  const staleLaneMs = staleLaneMinutes * 60_000;
  const workingSilent = working === true && quietMs !== NO_DATA && quietMs >= staleLaneMs;
  const isStale = manifestStale || workingSilent;

  const isWorking = live === true && working === true;

  const flags: HealthStatus[] = [];
  if (isContradictory) flags.push("contradictory");
  if (isRestless) flags.push("restless");
  if (isParked) flags.push("parked");
  if (isWaiting) flags.push("waiting");
  if (isStale) flags.push("stale");
  if (isWorking) flags.push("working");
  if (flags.length === 0) flags.push("idle");

  const status = flags[0];
  let reason: string;
  switch (status) {
    case "contradictory":
      reason = contradictions.length === 1
        ? `${capitalize(contradictions[0])}.`
        : `${contradictions.length} contradictions, including ${contradictions[0]}.`;
      break;
    case "restless":
      reason = restless.reason;
      break;
    case "parked":
      reason = `Parked (${heldEntry!.label}) since ${heldEntry!.heldAt}.`;
      break;
    case "waiting":
      reason = formatWaitingReason(waitingOn);
      break;
    case "stale": {
      const parts: string[] = [];
      if (manifestStale) {
        if (manifestAgeStale) {
          parts.push(`manifest silent for ${formatHours(manifestAgeHours as number)} (threshold ${formatHours(staleManifestHours)})`);
        } else if (manifestStaleEntry) {
          parts.push(`manifest flagged stale (${manifestStaleEntry.reason})`);
        }
      }
      if (workingSilent) {
        parts.push(`session marked working but quiet for ${formatMinutes(quietMs as number)} (threshold ${staleLaneMinutes} min)`);
      }
      reason = `${capitalize(parts.join(" and "))}.`;
      break;
    }
    case "working":
      reason = formatWorkingReason(quietMs);
      break;
    case "idle":
      reason = formatIdleReason(hasSessionObject, live, working, quietMs);
      break;
  }

  return {
    status,
    flags,
    reason,
    restless,
    evidence: {
      live,
      working,
      quietMs,
      manifestAgeHours,
      newestItemUpdateAt,
      held,
      wakes: NO_DATA,
      waitingOn,
      contradictions,
    },
  };
}

/** Classify every non-unlabelled lane and every other session in a Snapshot. */
export function classifySessionHealth(state: Snapshot, now = Date.parse(state.generatedAt)): HealthReport {
  const items = state.items ?? [];
  const staleEntries = state.stale ?? [];
  const liveAsks = state.liveAsks ?? [];
  const staleManifestHours = state.thresholds.staleManifestHours;
  const staleLaneMinutes = state.thresholds.staleLaneMinutes ?? STALE_LANE_MINUTES;

  const itemByNumber = new Map<number, Item>();
  const itemsByLane = new Map<string, Item[]>();
  const mergedPrNumbers = new Set<number>();

  for (const item of items) {
    itemByNumber.set(item.number, item);
    const list = itemsByLane.get(item.lane);
    if (list) list.push(item);
    else itemsByLane.set(item.lane, [item]);
    if (item.kind === "pr" && item.state === "merged") mergedPrNumbers.add(item.number);
  }

  const heldByKey = new Map<string, HeldSession>();
  for (const entry of state.held ?? []) {
    const key = normalizeSessionKey(entry.sessionKey);
    if (key != null) heldByKey.set(key, entry);
  }

  const manifestStaleByLane = new Map<string, Stale>();
  for (const entry of staleEntries) {
    if (entry.item.toLowerCase().startsWith("manifest:")) {
      const laneKey = entry.item.slice("manifest:".length).trim().toLowerCase();
      if (laneKey && !manifestStaleByLane.has(laneKey)) {
        manifestStaleByLane.set(laneKey, entry);
      }
    }
  }

  const counts = emptyCounts();
  const lanes: LaneHealth[] = [];

  for (const lane of state.lanes ?? []) {
    if (lane.id === "unlabelled") continue;

    const laneItems = itemsByLane.get(lane.id) ?? [];
    const hasSessionObject = lane.session != null;
    const live: boolean | NoData = hasSessionObject ? booleanOrNoData(lane.session!.live) : false;
    const working = hasSessionObject ? booleanOrNoData(lane.session!.working) : NO_DATA;
    const quietMs = hasSessionObject ? finiteNumberOrNoData(lane.session!.quietMs) : NO_DATA;
    const manifestAgeHours = finiteNumberOrNoData(lane.manifestAgeHours);
    const { at: newestItemUpdateAt, ms: newestItemMs } = findNewestItemUpdate(laneItems);

    const sessionKey = normalizeSessionKey(lane.session?.sessionKey);
    const heldEntry = sessionKey != null ? heldByKey.get(sessionKey) ?? null : null;
    const held: boolean | NoData = sessionKey != null ? heldEntry != null : NO_DATA;

    const contradictions = collectContradictions(lane, staleEntries, mergedPrNumbers);
    const waitingOn = collectLaneWaitTargets(lane, sessionKey, laneItems, state, itemByNumber);
    const restless = evaluateRestless({
      live,
      quietMs,
      manifestAgeHours,
      manifestUpdatedAt: lane.manifestUpdatedAt,
      newestItemUpdateAt,
      newestItemMs,
      staleManifestHours,
      nowMs: now,
      hasManifestSurface: true,
    });
    const manifestStaleEntry = manifestStaleByLane.get(lane.id.trim().toLowerCase()) ?? null;

    const health = buildSessionHealth({
      hasSessionObject,
      live,
      working,
      quietMs,
      manifestAgeHours,
      newestItemUpdateAt,
      heldEntry,
      held,
      waitingOn,
      contradictions,
      restless,
      manifestStaleEntry,
      staleManifestHours,
      staleLaneMinutes,
    });

    counts[health.status]++;
    lanes.push({ id: lane.id, name: lane.name, ...health });
  }

  const sessions: OtherSessionHealth[] = [];
  for (const other of state.otherSessions ?? []) {
    const working = booleanOrNoData(other.working);
    const quietMs = finiteNumberOrNoData(other.quietMs);
    const sessionKey = normalizeSessionKey(other.sessionKey);
    const heldEntry = sessionKey != null ? heldByKey.get(sessionKey) ?? null : null;
    const held: boolean | NoData = sessionKey != null ? heldEntry != null : NO_DATA;

    const waitingOn = collectOtherSessionWaitTargets(sessionKey, liveAsks);
    const restless = evaluateRestless({
      live: true,
      quietMs,
      manifestAgeHours: NO_DATA,
      manifestUpdatedAt: null,
      newestItemUpdateAt: NO_DATA,
      newestItemMs: -Infinity,
      staleManifestHours,
      nowMs: now,
      hasManifestSurface: false,
    });

    const health = buildSessionHealth({
      hasSessionObject: true,
      live: true,
      working,
      quietMs,
      manifestAgeHours: NO_DATA,
      newestItemUpdateAt: NO_DATA,
      heldEntry,
      held,
      waitingOn,
      contradictions: [],
      restless,
      manifestStaleEntry: null,
      staleManifestHours,
      staleLaneMinutes,
    });

    counts[health.status]++;
    sessions.push({
      sessionKey: other.sessionKey ?? "",
      session: other.session,
      tab: other.tab,
      ...health,
    });
  }

  return {
    generatedAt: state.generatedAt,
    lanes,
    sessions,
    counts,
  };
}
