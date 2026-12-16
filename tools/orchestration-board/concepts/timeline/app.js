/* Timeline — Orchestration Board Concept Application */

// Apply ?theme=light|dark synchronously before first paint (no inline script needed).
(function applyInitialTheme() {
  try {
    const t = new URLSearchParams(window.location.search).get("theme");
    if (t === "light" || t === "dark") document.documentElement.dataset.theme = t;
  } catch (_) {
    // Ignore restricted location environments.
  }
})();

(function initTimelineApp() {
  "use strict";

  const TZ = "Europe/Paris";
  const NOT_REPORTED = "not reported";
  const POLL_INTERVAL_MS = 15_000;
  const FETCH_TIMEOUT_MS = 10_000;
  const STALE_AFTER_MS = 45_000;
  const CLOCK_TICK_MS = 30_000;
  const FRESH_TICK_MS = 5_000;
  const WAIT_STUB_MS = 40 * 60_000; // Visual stub width when a wait has no `since`
  const DEFAULT_LANE_NAMES = [
    "HIST", "RELEASE", "CICD", "DESIGN", "TRIAGE", "FIXES", "TABS", "ROOF", "RELY",
  ];

  const fmtHM = new Intl.DateTimeFormat("en-GB", { timeZone: TZ, hour: "2-digit", minute: "2-digit", hourCycle: "h23" });
  const fmtHMS = new Intl.DateTimeFormat("en-GB", { timeZone: TZ, hour: "2-digit", minute: "2-digit", second: "2-digit", hourCycle: "h23" });
  const fmtDateShort = new Intl.DateTimeFormat("en-GB", { timeZone: TZ, day: "numeric", month: "short" });
  const fmtParts = new Intl.DateTimeFormat("en-GB", {
    timeZone: TZ, year: "numeric", month: "2-digit", day: "2-digit",
    hour: "2-digit", minute: "2-digit", second: "2-digit", hourCycle: "h23",
  });

  // =========================================================================
  // Pure helpers: defensive parsing, Paris DST time math, classification
  // =========================================================================

  const asObject = (v) => (v && typeof v === "object" && !Array.isArray(v) ? v : null);
  const asArray = (v) => (Array.isArray(v) ? v : []);
  const isSafeHttpsUrl = (v) => typeof v === "string" && v.startsWith("https://");
  const clamp = (n, lo, hi) => Math.min(hi, Math.max(lo, n));
  const escapeRegExp = (s) => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

  function nonEmptyStr(v) {
    if (typeof v !== "string") return null;
    const s = v.trim();
    return s.length > 0 ? s : null;
  }

  function parseIsoMs(v) {
    if (typeof v !== "string" || !v.trim()) return null;
    const ms = Date.parse(v);
    return Number.isFinite(ms) ? ms : null;
  }

  function trimText(text, maxLen) {
    if (!text || text.length <= maxLen) return text || "";
    return text.slice(0, Math.max(1, maxLen - 1)).trimEnd() + "…";
  }

  function getParisParts(ms) {
    const parts = fmtParts.formatToParts(new Date(ms));
    const m = {};
    for (let i = 0; i < parts.length; i++) {
      if (parts[i].type !== "literal") m[parts[i].type] = Number(parts[i].value);
    }
    return { year: m.year, month: m.month, day: m.day, hour: m.hour === 24 ? 0 : m.hour, minute: m.minute, second: m.second };
  }

  // Convert a Europe/Paris local wall-clock time to exact UTC epoch ms (DST-safe).
  function parisWallToUtcMs(year, month, day, hour, minute, second) {
    const targetWall = Date.UTC(year, month - 1, day, hour || 0, minute || 0, second || 0);
    let utc = targetWall;
    for (let i = 0; i < 3; i++) {
      const p = getParisParts(utc);
      const diff = Date.UTC(p.year, p.month - 1, p.day, p.hour, p.minute, p.second) - targetWall;
      if (diff === 0) break;
      utc -= diff;
    }
    return utc;
  }

  // Compute today's real [00:00, 24:00] boundaries in Europe/Paris (handles 23h/25h DST days).
  function getParisDayBounds(nowMs) {
    const p = getParisParts(nowMs);
    const startMs = parisWallToUtcMs(p.year, p.month, p.day, 0, 0, 0);
    const nextDate = new Date(Date.UTC(p.year, p.month - 1, p.day + 1));
    const endMs = parisWallToUtcMs(nextDate.getUTCFullYear(), nextDate.getUTCMonth() + 1, nextDate.getUTCDate(), 0, 0, 0);
    const durationMs = Math.max(3600_000, endMs - startMs);
    const hours = [];
    for (let t = startMs; t <= endMs; t += 3600_000) {
      const pct = ((t - startMs) / durationMs) * 100;
      const isStart = t === startMs;
      const isEnd = t === endMs;
      const isBoundary = isStart || isEnd;
      const hp = getParisParts(t);
      const isMajor = isBoundary || (hp.hour % 3 === 0 && hp.minute === 0);
      const label = isStart ? "00:00" : isEnd ? "24:00" : isMajor ? fmtHM.format(new Date(t)) : null;
      hours.push({ ms: t, pct, label, isMajor, isBoundary, isStart, isEnd });
    }
    return { startMs, endMs, durationMs, dateLabel: fmtDateShort.format(new Date(nowMs)), hours };
  }

  const formatParisHM = (ms) => (Number.isFinite(ms) ? fmtHM.format(new Date(ms)) : NOT_REPORTED);
  const formatParisHMS = (ms) => (Number.isFinite(ms) ? fmtHMS.format(new Date(ms)) : NOT_REPORTED);

  function formatRelativeAge(fromMs, nowMs) {
    if (!Number.isFinite(fromMs) || !Number.isFinite(nowMs)) return NOT_REPORTED;
    const diffMin = Math.round((nowMs - fromMs) / 60_000);
    if (diffMin < 0) return "in " + Math.abs(diffMin) + " min";
    if (diffMin === 0) return "0 min ago";
    if (diffMin < 60) return diffMin + " min ago";
    const h = Math.floor(diffMin / 60);
    const m = diffMin % 60;
    if (h < 24) return m > 0 ? h + " h " + m + " min ago" : h + " h ago";
    return Math.floor(h / 24) + " d ago";
  }

  function formatFreshAge(ageMs) {
    const sec = Math.max(0, Math.floor(ageMs / 1000));
    if (sec < 60) return sec + " s ago";
    const min = Math.floor(sec / 60);
    if (min < 60) return min + " min ago";
    return Math.floor(min / 60) + " h ago";
  }

  function isNoWaitText(text) {
    const l = text.toLowerCase();
    return l === "none" || l === "nothing" || l === "-" || l === "—" || l === "n/a";
  }

  // Classify who a lane waits on: operator -> another lane -> CI -> review -> other.
  function classifyWaitingOn(rawText, ownLaneName, allLaneNames) {
    const text = nonEmptyStr(rawText);
    if (!text || isNoWaitText(text)) return null;
    const lower = text.toLowerCase();

    if (
      lower.includes("your call") || lower.includes("you ") || lower.includes("you)") ||
      lower.includes("operator") || lower.includes("your") || /\byou\b/.test(lower)
    ) {
      return { kind: "operator", targetLane: null, shortLabel: "you", fullLabel: "You (operator)" };
    }

    const ownUpper = (ownLaneName || "").toUpperCase();
    for (let i = 0; i < allLaneNames.length; i++) {
      const candidate = allLaneNames[i];
      if (!candidate || candidate === ownUpper) continue;
      if (new RegExp("\\b" + escapeRegExp(candidate) + "\\b", "i").test(text)) {
        return { kind: "lane", targetLane: candidate, shortLabel: candidate, fullLabel: "Lane " + candidate };
      }
    }

    // CI is tested AFTER operator and lane names so e.g. CICD classifies as a lane.
    if (/\bci\b|check|runner|build|pipeline|workflow/i.test(text)) {
      return { kind: "ci", targetLane: null, shortLabel: "CI", fullLabel: "CI / checks" };
    }
    if (/review/i.test(text)) {
      return { kind: "review", targetLane: null, shortLabel: "review", fullLabel: "Review" };
    }
    return { kind: "other", targetLane: null, shortLabel: "wait", fullLabel: "Other" };
  }

  function isAskResolved(ask) {
    const st = (nonEmptyStr(ask?.status) || "").toLowerCase();
    if (st === "replied" || st === "answered" || st === "resolved" || st === "done" || st === "closed") return true;
    return nonEmptyStr(ask?.answer) !== null;
  }

  // Greedy pixel-space clustering so markers closer than minGapPx merge cleanly.
  function clusterByPixel(items, dayBounds, trackWidthPx, minGapPx) {
    if (!items.length) return [];
    const sorted = items.slice().sort((a, b) => a.atMs - b.atMs);
    const width = Math.max(320, trackWidthPx || 960);
    const clusters = [];
    for (let i = 0; i < sorted.length; i++) {
      const item = sorted[i];
      const pct = clamp(((item.atMs - dayBounds.startMs) / dayBounds.durationMs) * 100, 0, 100);
      const x = (pct / 100) * width;
      const prev = clusters[clusters.length - 1];
      if (prev && x - prev.lastX < minGapPx) {
        prev.items.push(item);
        prev.sumPct += pct;
        prev.lastX = x;
        prev.pct = prev.sumPct / prev.items.length;
      } else {
        clusters.push({ items: [item], sumPct: pct, pct, lastX: x });
      }
    }
    return clusters;
  }

  // =========================================================================
  // Payload normalization & span geometry
  // =========================================================================

  function normalizePayload(raw, nowMs) {
    const dayBounds = getParisDayBounds(nowMs);
    const clampedNowMs = clamp(nowMs, dayBounds.startMs, dayBounds.endMs);
    const nowPct = clamp(((nowMs - dayBounds.startMs) / dayBounds.durationMs) * 100, 0, 100);
    const root = asObject(raw);
    const board = asObject(root?.board);
    const report = asObject(root?.boardReport);

    // Top-level lanes fallback (names & liveness)
    const topLaneById = new Map();
    const topLanesRaw = asArray(root?.lanes);
    for (let i = 0; i < topLanesRaw.length; i++) {
      const tl = asObject(topLanesRaw[i]);
      const id = nonEmptyStr(tl?.id);
      if (!id) continue;
      const sess = asObject(tl?.session);
      topLaneById.set(id.toLowerCase(), {
        id,
        name: nonEmptyStr(tl?.name),
        live: typeof sess?.live === "boolean" ? sess.live : null,
        working: typeof sess?.working === "boolean" ? sess.working : null,
      });
    }

    // Self-reported lane entries keyed by uppercase lane NAME
    const reportLaneByName = new Map();
    const repLaneEntries = asArray(asObject(report?.lanes)?.entries);
    for (let i = 0; i < repLaneEntries.length; i++) {
      const e = asObject(repLaneEntries[i]);
      const ln = nonEmptyStr(e?.lane);
      if (ln) reportLaneByName.set(ln.toUpperCase(), e);
    }

    let rawLanes = asArray(board?.lanes);
    if (!rawLanes.length && topLanesRaw.length) {
      rawLanes = topLanesRaw.map((tl) => {
        const s = asObject(tl?.session);
        return { id: tl?.id, name: tl?.name, state: typeof s?.working === "boolean" ? (s.working ? "working" : "idle") : null, live: typeof s?.live === "boolean" ? s.live : null };
      });
    }

    // Canonical id <-> name maps (handles e.g. suivi <-> TRIAGE, ticket <-> FIXES)
    const laneNameSet = new Set(DEFAULT_LANE_NAMES);
    const keyToLaneId = new Map();
    const laneIdToName = new Map();
    for (let i = 0; i < rawLanes.length; i++) {
      const rl = asObject(rawLanes[i]);
      if (!rl) continue;
      const id = nonEmptyStr(rl.id) || ("lane-" + i);
      const top = topLaneById.get(id.toLowerCase());
      const name = (nonEmptyStr(rl.name) || top?.name || id).toUpperCase();
      laneNameSet.add(name);
      keyToLaneId.set(id.toLowerCase(), id);
      keyToLaneId.set(name.toLowerCase(), id);
      laneIdToName.set(id, name);
    }
    const allLaneNames = Array.from(laneNameSet);
    const resolveLaneId = (k) => { const s = nonEmptyStr(k); return s ? keyToLaneId.get(s.toLowerCase()) || null : null; };

    // Pending asks from board.asks: partition group "yours" (asked to operator) vs queued ("agents"/"later"/other)
    const yoursAsks = [];
    const queuedAsks = [];
    const yoursAsksByLaneId = new Map();
    const queuedAsksByLaneId = new Map();
    const rawAsks = asArray(board?.asks);
    for (let i = 0; i < rawAsks.length; i++) {
      const a = asObject(rawAsks[i]);
      if (!a || isAskResolved(a)) continue;
      const laneId = resolveLaneId(a.lane);
      const laneName = laneId ? laneIdToName.get(laneId) : nonEmptyStr(a.lane);
      const group = (nonEmptyStr(a.group) || "").toLowerCase();
      const ask = {
        laneId,
        laneName: laneName ? laneName.toUpperCase() : null,
        group: group || null,
        label: nonEmptyStr(a.label),
        question: nonEmptyStr(a.question),
        sinceMs: parseIsoMs(a.since),
        unblocksNum: typeof a.unblocks === "number" && Number.isFinite(a.unblocks) && a.unblocks > 0 ? a.unblocks : null,
      };
      if (group === "yours") {
        yoursAsks.push(ask);
        if (laneId) {
          if (!yoursAsksByLaneId.has(laneId)) yoursAsksByLaneId.set(laneId, []);
          yoursAsksByLaneId.get(laneId).push(ask);
        }
      } else {
        queuedAsks.push(ask);
        if (laneId) {
          if (!queuedAsksByLaneId.has(laneId)) queuedAsksByLaneId.set(laneId, []);
          queuedAsksByLaneId.get(laneId).push(ask);
        }
      }
    }

    // Header "Needs you": prefer boardReport.needsYou when reported, else fall back to group "yours" asks only
    const repNeedsObj = asObject(report?.needsYou);
    const hasReportNeeds = repNeedsObj?.reported === true && Array.isArray(repNeedsObj.entries);
    const reportNeedsItems = hasReportNeeds
      ? repNeedsObj.entries.map((entry) => {
          const e = asObject(entry);
          return e ? { label: nonEmptyStr(e.question) || NOT_REPORTED, question: nonEmptyStr(e.question), unblocksText: nonEmptyStr(e.unblocks), askedMs: parseIsoMs(e.asked) } : null;
        }).filter(Boolean)
      : [];
    const headerNeedsItems = hasReportNeeds
      ? reportNeedsItems
      : yoursAsks.map((a) => ({
          label: a.label || a.question || NOT_REPORTED,
          question: a.question || a.label,
          unblocksText: a.unblocksNum !== null ? "unblocks " + a.unblocksNum + (a.unblocksNum === 1 ? " item" : " items") : null,
          askedMs: a.sinceMs,
        }));

    // Timeline entries (today in Europe/Paris): global events + fallback PR merges
    const timelineMergesByLaneId = new Map();
    const globalEvents = [];
    const tlEntries = asArray(asObject(board?.timeline)?.entries);
    for (let i = 0; i < tlEntries.length; i++) {
      const e = asObject(tlEntries[i]);
      const atMs = parseIsoMs(e?.at);
      if (!e || atMs === null || atMs < dayBounds.startMs || atMs > dayBounds.endMs) continue;
      if (e.kind === "event" && e.lane == null) {
        globalEvents.push({ atMs, title: nonEmptyStr(e.title) || NOT_REPORTED });
      } else if (e.kind === "pr-merged") {
        const lid = resolveLaneId(e.lane);
        if (!lid) continue;
        if (!timelineMergesByLaneId.has(lid)) timelineMergesByLaneId.set(lid, []);
        timelineMergesByLaneId.get(lid).push({
          number: typeof e.number === "number" && Number.isFinite(e.number) ? e.number : null,
          title: nonEmptyStr(e.title),
          atMs,
          url: isSafeHttpsUrl(e.url) ? e.url : null,
        });
      }
    }
    if (!globalEvents.length) {
      const repTl = asArray(asObject(report?.timeline)?.entries);
      for (let i = 0; i < repTl.length; i++) {
        const e = asObject(repTl[i]);
        const atMs = parseIsoMs(e?.at);
        if (atMs === null || atMs < dayBounds.startMs || atMs > dayBounds.endMs) continue;
        globalEvents.push({ atMs, title: nonEmptyStr(e?.event) || NOT_REPORTED });
      }
    }
    globalEvents.sort((a, b) => a.atMs - b.atMs);

    // Holds placed by lanes (ignore top-level `held[]`, which tracks muted sessions)
    const holdsByLaneId = new Map();
    const rawHolds = asArray(root?.holds);
    for (let i = 0; i < rawHolds.length; i++) {
      const hd = asObject(rawHolds[i]);
      const lid = resolveLaneId(hd?.by);
      if (!hd || !lid) continue;
      if (!holdsByLaneId.has(lid)) holdsByLaneId.set(lid, []);
      holdsByLaneId.get(lid).push({ what: nonEmptyStr(hd.what), until: nonEmptyStr(hd.until), ref: nonEmptyStr(hd.ref) });
    }

    // Build per-lane view models
    const lanes = [];
    for (let i = 0; i < rawLanes.length; i++) {
      const rl = asObject(rawLanes[i]);
      if (!rl) continue;
      const id = nonEmptyStr(rl.id) || ("lane-" + i);
      const top = topLaneById.get(id.toLowerCase());
      const name = (nonEmptyStr(rl.name) || top?.name || id).toUpperCase();
      const boardObj = asObject(rl.board);
      const repObj = reportLaneByName.get(name);

      const stateStr = nonEmptyStr(rl.state) || (top?.working === true ? "working" : top?.working === false ? "idle" : null);
      const live = typeof rl.live === "boolean" ? rl.live : top?.live ?? null;
      const forText = nonEmptyStr(boardObj?.for) ?? nonEmptyStr(repObj?.for);
      const nowText = nonEmptyStr(rl.now);
      const waitingText = nonEmptyStr(boardObj?.waitingOn) ?? nonEmptyStr(repObj?.waitingOn);
      const waitingSinceMs = parseIsoMs(boardObj?.since) ?? parseIsoMs(repObj?.since);
      const waitingClass = classifyWaitingOn(waitingText, name, allLaneNames);
      const manifestMs = parseIsoMs(rl.manifestUpdatedAt);

      // Deduplicated merges for today: prefer landedToday, fall back to board.timeline
      const mergeMap = new Map();
      const landed = asArray(rl.landedToday);
      for (let j = 0; j < landed.length; j++) {
        const m = asObject(landed[j]);
        if (!m) continue;
        const mState = nonEmptyStr(m.state);
        if (mState && mState.toLowerCase() !== "merged") continue;
        const atMs = parseIsoMs(m.updatedAt);
        if (atMs === null || atMs < dayBounds.startMs || atMs > dayBounds.endMs) continue;
        const num = typeof m.number === "number" && Number.isFinite(m.number) ? m.number : null;
        const key = num !== null ? "pr-" + num : "t-" + atMs + "-" + j;
        if (!mergeMap.has(key)) {
          mergeMap.set(key, { number: num, title: nonEmptyStr(m.title), atMs, url: isSafeHttpsUrl(m.url) ? m.url : null });
        }
      }
      const tlMerges = timelineMergesByLaneId.get(id) || [];
      for (let j = 0; j < tlMerges.length; j++) {
        const m = tlMerges[j];
        const key = m.number !== null ? "pr-" + m.number : "tl-" + m.atMs + "-" + j;
        if (!mergeMap.has(key)) mergeMap.set(key, m);
      }
      const merges = Array.from(mergeMap.values()).sort((a, b) => a.atMs - b.atMs);

      const laneYoursAsks = yoursAsksByLaneId.get(id) || [];
      const laneQueuedAsks = queuedAsksByLaneId.get(id) || [];
      const timedYoursAsks = [];
      const unplacedYoursAsks = [];
      for (let j = 0; j < laneYoursAsks.length; j++) {
        const a = laneYoursAsks[j];
        if (a.sinceMs !== null && a.sinceMs >= dayBounds.startMs && a.sinceMs <= dayBounds.endMs) {
          timedYoursAsks.push({ ask: a, atMs: a.sinceMs });
        } else {
          unplacedYoursAsks.push(a);
        }
      }
      const timedQueuedAsks = [];
      const unplacedQueuedAsks = [];
      for (let j = 0; j < laneQueuedAsks.length; j++) {
        const a = laneQueuedAsks[j];
        if (a.sinceMs !== null && a.sinceMs >= dayBounds.startMs && a.sinceMs <= dayBounds.endMs) {
          timedQueuedAsks.push({ ask: a, atMs: a.sinceMs });
        } else {
          unplacedQueuedAsks.push(a);
        }
      }

      const needsYouCount = laneYoursAsks.length;
      const spans = computeLaneSpans({
        stateStr,
        waitingClass,
        waitingText,
        waitingSinceMs,
        merges,
        timedAsks: timedYoursAsks.concat(timedQueuedAsks),
        manifestMs,
        dayBounds,
        clampedNowMs,
      });

      lanes.push({
        index: i, id, name, state: stateStr, live, forText, nowText, waitingText, waitingSinceMs,
        waitingClass, needsYouCount, yoursAsks: laneYoursAsks, queuedAsks: laneQueuedAsks,
        timedYoursAsks, unplacedYoursAsks, timedQueuedAsks, unplacedQueuedAsks, merges,
        holds: holdsByLaneId.get(id) || [], spans,
      });
    }

    // Order: waiting-on-operator first, then lanes with group "yours" asks, then original order.
    lanes.sort((a, b) => {
      const tier = (ln) => (ln.waitingClass?.kind === "operator" ? 0 : ln.needsYouCount > 0 ? 1 : 2);
      const d = tier(a) - tier(b);
      return d !== 0 ? d : a.index - b.index;
    });

    return {
      dayBounds, nowMs, clampedNowMs, nowPct, lanes, globalEvents,
      headerNeedsItems, reportNeedsItems, yoursAsks, queuedAsks, hasReportNeeds,
      needsReported: hasReportNeeds || Array.isArray(board?.asks),
      release: normalizeRelease(root, board, report),
    };
  }

  function computeLaneSpans({ stateStr, waitingClass, waitingText, waitingSinceMs, merges, timedAsks, manifestMs, dayBounds, clampedNowMs }) {
    const isIdle = (stateStr || "").toLowerCase() === "idle";
    const toPct = (ms) => clamp(((ms - dayBounds.startMs) / dayBounds.durationMs) * 100, 0, 100);

    let waitSpan = null;
    if (waitingClass) {
      if (waitingSinceMs !== null) {
        const startMs = clamp(waitingSinceMs, dayBounds.startMs, clampedNowMs);
        const leftPct = toPct(startMs);
        waitSpan = {
          kind: waitingClass.kind, targetLane: waitingClass.targetLane,
          shortLabel: waitingClass.shortLabel, fullLabel: waitingClass.fullLabel,
          text: waitingText, sinceMs: waitingSinceMs, startMs, endMs: clampedNowMs,
          leftPct, widthPct: Math.max(0.4, toPct(clampedNowMs) - leftPct),
          clippedLeft: waitingSinceMs < dayBounds.startMs, isStub: false,
        };
      } else {
        const stubStartMs = Math.max(dayBounds.startMs, clampedNowMs - WAIT_STUB_MS);
        const leftPct = toPct(stubStartMs);
        waitSpan = {
          kind: waitingClass.kind, targetLane: waitingClass.targetLane,
          shortLabel: waitingClass.shortLabel, fullLabel: waitingClass.fullLabel,
          text: waitingText, sinceMs: null, startMs: stubStartMs, endMs: clampedNowMs,
          leftPct, widthPct: Math.max(2.6, toPct(clampedNowMs) - leftPct),
          clippedLeft: false, isStub: true,
        };
      }
    }

    const eventTimes = [];
    for (let i = 0; i < merges.length; i++) if (merges[i].atMs <= clampedNowMs) eventTimes.push(merges[i].atMs);
    for (let i = 0; i < timedAsks.length; i++) if (!timedAsks[i].beforeToday && timedAsks[i].atMs <= clampedNowMs) eventTimes.push(timedAsks[i].atMs);
    const activityTimes = eventTimes.slice();
    if (manifestMs !== null && manifestMs >= dayBounds.startMs && manifestMs <= clampedNowMs) activityTimes.push(manifestMs);

    const firstActivityMs = activityTimes.length ? Math.min.apply(null, activityTimes) : null;
    const lastEventMs = eventTimes.length ? Math.max.apply(null, eventTimes) : null;

    let workSpan = null;
    if (isIdle) {
      // Idle lanes get a thin dashed baseline and no working span after their last event today.
      const firstEventMs = eventTimes.length ? Math.min.apply(null, eventTimes) : null;
      if (firstEventMs !== null && lastEventMs !== null && lastEventMs > firstEventMs) {
        const capEnd = waitSpan && !waitSpan.isStub ? Math.min(lastEventMs, waitSpan.startMs) : lastEventMs;
        if (capEnd > firstEventMs) {
          const leftPct = toPct(firstEventMs);
          workSpan = { startMs: firstEventMs, endMs: capEnd, leftPct, widthPct: Math.max(0.4, toPct(capEnd) - leftPct), inferred: true, startNotReported: false };
        }
      }
    } else {
      const workEndMs = waitSpan && !waitSpan.isStub ? waitSpan.startMs : clampedNowMs;
      if (firstActivityMs !== null && firstActivityMs < workEndMs) {
        const leftPct = toPct(firstActivityMs);
        workSpan = { startMs: firstActivityMs, endMs: workEndMs, leftPct, widthPct: Math.max(0.5, toPct(workEndMs) - leftPct), inferred: true, startNotReported: false };
      } else if (!waitSpan && (stateStr || "").toLowerCase() === "working") {
        const stubStart = Math.max(dayBounds.startMs, clampedNowMs - 25 * 60_000);
        const leftPct = toPct(stubStart);
        workSpan = { startMs: stubStart, endMs: clampedNowMs, leftPct, widthPct: Math.max(1.8, toPct(clampedNowMs) - leftPct), inferred: true, startNotReported: true };
      }
    }
    return { isIdle, idleEndPct: toPct(clampedNowMs), workSpan, waitSpan };
  }

  function normalizeRelease(root, board, report) {
    const checklist = asObject(board?.releaseChecklist);
    const boardRel = asObject(board?.release);
    const reportRel = asObject(report?.release);
    const topRel = asObject(root?.release);

    const rawSteps = Array.isArray(checklist?.steps)
      ? checklist.steps
      : Array.isArray(boardRel?.steps)
        ? boardRel.steps
        : Array.isArray(reportRel?.entries)
          ? reportRel.entries
          : null;

    const steps = rawSteps
      ? rawSteps.map((s) => {
          const o = asObject(s);
          return o ? { done: o.done === true, text: nonEmptyStr(o.text), owner: nonEmptyStr(o.owner) } : null;
        }).filter(Boolean)
      : [];

    const computedDone = steps.filter((s) => s.done).length;
    const doneCount = typeof checklist?.doneCount === "number" && Number.isFinite(checklist.doneCount) ? checklist.doneCount : steps.length ? computedDone : null;
    const remCount = typeof checklist?.remainingCount === "number" && Number.isFinite(checklist.remainingCount) ? checklist.remainingCount : steps.length ? steps.length - computedDone : null;
    const totalCount = steps.length ? steps.length : doneCount !== null && remCount !== null ? doneCount + remCount : null;

    const rawTone = (nonEmptyStr(checklist?.tone) || nonEmptyStr(boardRel?.tone) || nonEmptyStr(boardRel?.light) || "").toLowerCase();
    const tone = rawTone === "red" || rawTone === "amber" || rawTone === "green" ? rawTone : "neutral";
    const statusLabel = nonEmptyStr(checklist?.label) || nonEmptyStr(checklist?.status) || nonEmptyStr(boardRel?.label) || null;
    const nextIdx = steps.findIndex((s) => !s.done);
    const lastShippedObj = asObject(topRel?.lastShipped) || asObject(boardRel?.lastShipped);
    const declaredObj = asObject(topRel?.declared) || boardRel;

    return {
      steps, doneCount, totalCount, tone, statusLabel, nextIdx,
      nextStep: nextIdx >= 0 ? steps[nextIdx] : null,
      lastShipped: lastShippedObj ? { name: nonEmptyStr(lastShippedObj.name), atMs: parseIsoMs(lastShippedObj.at), url: isSafeHttpsUrl(lastShippedObj.url) ? lastShippedObj.url : null } : null,
      declared: declaredObj ? { state: nonEmptyStr(declaredObj.state), eta: nonEmptyStr(declaredObj.eta), blocker: nonEmptyStr(declaredObj.blocker) } : null,
    };
  }

  // =========================================================================
  // Safe DOM helpers (never innerHTML)
  // =========================================================================

  function h(tag, attrs, children) {
    const el = document.createElement(tag);
    if (attrs) {
      const keys = Object.keys(attrs);
      for (let i = 0; i < keys.length; i++) {
        const k = keys[i];
        const v = attrs[k];
        if (v === null || v === undefined || v === false) continue;
        if (k === "className") el.className = v;
        else if (k === "text") el.textContent = String(v);
        else if (k === "style" && typeof v === "object") Object.assign(el.style, v);
        else if (k === "dataset" && typeof v === "object") {
          const dk = Object.keys(v);
          for (let j = 0; j < dk.length; j++) el.dataset[dk[j]] = String(v[dk[j]]);
        } else if (k.startsWith("on") && typeof v === "function") {
          el.addEventListener(k.slice(2).toLowerCase(), v);
        } else {
          el.setAttribute(k, v === true ? "" : String(v));
        }
      }
    }
    if (children !== undefined && children !== null) {
      const list = Array.isArray(children) ? children : [children];
      for (let i = 0; i < list.length; i++) {
        const c = list[i];
        if (c === null || c === undefined || c === false) continue;
        el.appendChild(typeof c === "string" || typeof c === "number" ? document.createTextNode(String(c)) : c);
      }
    }
    return el;
  }

  const elNotReported = (prefix) => h("span", { className: "not-reported", text: (prefix ? prefix + ": " : "") + NOT_REPORTED });
  const clearEl = (el) => { while (el.firstChild) el.removeChild(el.firstChild); };

  // =========================================================================
  // Application state & render layer
  // =========================================================================

  const state = {
    raw: null,
    model: null,
    serverGeneratedMs: null,
    fetchedAtLocalMs: null,
    lastSuccessLocalMs: null,
    lastFetchFailed: false,
    drawer: null, // null | { kind: "lane", laneId, expandMerges? } | { kind: "needs-you" | "release" | "events" }
    hasInitialScrolled: false,
    trackWidthPx: 960,
  };

  let dom = null;
  let lastFocusedBeforeDrawer = null;
  let pollTimerId = null;
  let clockTimerId = null;
  let freshTimerId = null;
  let fetchInFlight = false;

  function getCurrentNowMs() {
    if (state.serverGeneratedMs !== null && state.fetchedAtLocalMs !== null) {
      return state.serverGeneratedMs + Math.max(0, Date.now() - state.fetchedAtLocalMs);
    }
    return Date.now();
  }

  function renderClockAndFreshness() {
    if (!dom) return;
    const nowMs = getCurrentNowMs();
    dom.parisClock.textContent = formatParisHM(nowMs);
    dom.parisClock.title = "Europe/Paris: " + formatParisHMS(nowMs);

    if (state.lastFetchFailed) {
      dom.freshness.dataset.state = "offline";
      dom.freshnessText.textContent = "offline";
      return;
    }
    if (state.lastSuccessLocalMs === null) {
      dom.freshness.dataset.state = "loading";
      dom.freshnessText.textContent = "loading…";
      return;
    }
    const ageMs = Math.max(0, Date.now() - state.lastSuccessLocalMs);
    dom.freshness.dataset.state = ageMs > STALE_AFTER_MS ? "stale" : "fresh";
    dom.freshnessText.textContent = "updated " + formatFreshAge(ageMs);
  }

  function renderHeaderNeeds(model) {
    clearEl(dom.hdrNeeds);
    const items = model.headerNeedsItems;
    const count = items.length;
    dom.hdrNeeds.appendChild(h("span", { className: "group-label", text: "Needs you" }));

    if (count === 0) {
      dom.hdrNeeds.appendChild(h("button", {
        type: "button", className: "needs-calm", dataset: { focusKey: "hdr-needs-calm" },
        onClick: () => openDrawer({ kind: "needs-you" }), title: "Open decisions list", text: model.needsReported ? "Nothing needs you" : NOT_REPORTED,
      }));
      return;
    }

    dom.hdrNeeds.appendChild(h("button", {
      type: "button", className: "needs-count-btn", dataset: { focusKey: "hdr-needs-count" },
      "aria-label": "Needs you: " + count + " items. Open details.",
      onClick: () => openDrawer({ kind: "needs-you" }),
    }, [
      h("span", { className: "needs-count-num", text: String(count) }),
      h("span", { text: count === 1 ? "item" : "items" }),
    ]));

    const chipsWrap = h("div", { className: "needs-chips" });
    const visible = items.slice(0, 3);
    for (let i = 0; i < visible.length; i++) {
      const item = visible[i];
      const qFull = item.label || NOT_REPORTED;
      const uFull = item.unblocksText || NOT_REPORTED;
      chipsWrap.appendChild(h("button", {
        type: "button", className: "ask-chip", title: qFull + " → " + uFull,
        dataset: { focusKey: "hdr-ask-" + i }, onClick: () => openDrawer({ kind: "needs-you" }),
      }, [
        h("span", { className: "ask-chip-q", text: qFull }),
        h("span", { className: "ask-chip-unblock" }, [
          h("span", { className: "ask-chip-arrow", "aria-hidden": "true", text: "→" }),
          h("span", { className: item.unblocksText ? "ask-chip-u trunc" : "ask-chip-u trunc not-reported", text: uFull }),
        ]),
      ]));
    }
    if (count > 3) {
      chipsWrap.appendChild(h("button", {
        type: "button", className: "more-chip", dataset: { focusKey: "hdr-needs-more" },
        onClick: () => openDrawer({ kind: "needs-you" }), text: "+" + (count - 3) + " more",
      }));
    }
    dom.hdrNeeds.appendChild(chipsWrap);
  }

  function renderHeaderRelease(model) {
    clearEl(dom.hdrRelease);
    const rel = model.release;
    const btn = h("button", {
      type: "button", className: "release-btn", dataset: { focusKey: "hdr-release" },
      "aria-label": "Release path details", onClick: () => openDrawer({ kind: "release" }),
    });

    const topRow = h("div", { className: "release-top" }, [h("span", { className: "group-label", text: "Release path" })]);
    if (rel.steps.length > 0) {
      const segBar = h("div", { className: "seg-bar", "aria-hidden": "true" });
      for (let i = 0; i < rel.steps.length; i++) {
        segBar.appendChild(h("span", { className: rel.steps[i].done ? "seg done" : i === rel.nextIdx ? "seg next" : "seg" }));
      }
      topRow.appendChild(segBar);
    } else {
      topRow.appendChild(elNotReported());
    }

    const ratioText = rel.doneCount !== null && rel.totalCount !== null ? rel.doneCount + "/" + rel.totalCount : NOT_REPORTED;
    topRow.appendChild(h("span", { className: rel.totalCount !== null ? "release-count" : "release-count not-reported", text: ratioText }));
    topRow.appendChild(h("span", { className: rel.statusLabel ? "tone-pill " + rel.tone : "tone-pill not-reported", text: rel.statusLabel || NOT_REPORTED }));
    btn.appendChild(topRow);

    const nextRow = h("div", { className: "release-next" });
    if (rel.nextStep) {
      const stepText = rel.nextStep.text || NOT_REPORTED;
      const ownerText = rel.nextStep.owner || NOT_REPORTED;
      btn.title = (rel.statusLabel || NOT_REPORTED) + " (" + ratioText + ") · Next: " + stepText + " — " + ownerText;
      nextRow.appendChild(h("span", { className: "trunc", text: "Next: " + stepText }));
      nextRow.appendChild(h("span", { "aria-hidden": "true", text: "·" }));
      nextRow.appendChild(h("span", { className: rel.nextStep.owner ? "release-next-owner" : "release-next-owner not-reported", text: ownerText }));
    } else if (rel.steps.length > 0) {
      nextRow.appendChild(h("span", { className: "trunc", text: "All steps complete" }));
      btn.title = "Release path: all steps complete (" + ratioText + ")";
    } else {
      nextRow.appendChild(elNotReported("Next step"));
      btn.title = "Release path: " + NOT_REPORTED;
    }
    btn.appendChild(nextRow);
    dom.hdrRelease.appendChild(btn);
  }

  function renderGridLines(trackEl, hours) {
    for (let i = 0; i < hours.length; i++) {
      const hr = hours[i];
      const cls = hr.isBoundary ? "track-grid-line boundary" : hr.isMajor ? "track-grid-line major" : "track-grid-line";
      trackEl.appendChild(h("span", { className: cls, style: { left: hr.pct.toFixed(4) + "%" }, "aria-hidden": "true" }));
    }
  }

  function renderTimeline(model) {
    const grid = dom.timelineGrid;
    clearEl(grid);
    const { dayBounds, nowPct, lanes, globalEvents } = model;
    grid.style.setProperty("--lane-count", String(Math.max(1, lanes.length)));
    const futureWidthPct = Math.max(0, 100 - nowPct);

    // 1. Sticky axis row
    const axisTrack = h("div", { className: "axis-track", "aria-hidden": "true" });
    for (let i = 0; i < dayBounds.hours.length; i++) {
      const hr = dayBounds.hours[i];
      axisTrack.appendChild(h("span", { className: hr.isBoundary ? "axis-tick boundary" : hr.isMajor ? "axis-tick major" : "axis-tick", style: { left: hr.pct.toFixed(4) + "%" } }));
      if (hr.label) {
        axisTrack.appendChild(h("span", { className: hr.isStart ? "axis-label edge-start" : hr.isEnd ? "axis-label edge-end" : "axis-label", style: { left: hr.pct.toFixed(4) + "%" }, text: hr.label }));
      }
    }
    axisTrack.appendChild(h("span", { className: "now-chip", dataset: { nowEl: "chip" }, style: { left: nowPct.toFixed(4) + "%" }, text: formatParisHM(model.nowMs) }));

    grid.appendChild(h("div", { className: "tl-row axis-row" }, [
      h("div", { className: "axis-corner" }, [
        h("span", { className: "axis-day", text: "Today · " + dayBounds.dateLabel }),
        h("span", { className: "axis-tz", text: "Europe/Paris" }),
      ]),
      axisTrack,
      h("div", { className: "unplaced-head", text: "Unplaced" }),
    ]));

    // 2. Global Events row
    const eventsTrack = h("div", { className: "events-track" });
    renderGridLines(eventsTrack, dayBounds.hours);
    eventsTrack.appendChild(h("div", { className: "future-shade", dataset: { nowEl: "future" }, style: { width: futureWidthPct.toFixed(4) + "%" }, "aria-hidden": "true" }));
    eventsTrack.appendChild(h("div", { className: "now-line", dataset: { nowEl: "line" }, style: { left: nowPct.toFixed(4) + "%" }, "aria-hidden": "true" }));

    const evClusters = clusterByPixel(globalEvents, dayBounds, state.trackWidthPx, 10);
    for (let i = 0; i < evClusters.length; i++) {
      const cl = evClusters[i];
      const isMulti = cl.items.length > 1;
      eventsTrack.appendChild(h("span", {
        className: isMulti ? "event-tick cluster" : "event-tick",
        style: { left: cl.pct.toFixed(4) + "%" },
        title: cl.items.map((ev) => formatParisHM(ev.atMs) + " — " + ev.title).join("\n"),
        text: isMulti ? String(cl.items.length) : "",
      }));
    }

    grid.appendChild(h("div", {
      className: "tl-row events-row", role: "button", tabindex: "0", dataset: { focusKey: "row-events" },
      "aria-label": "Today's global events: " + globalEvents.length + ". Press Enter for list.",
      onClick: () => openDrawer({ kind: "events" }),
      onKeydown: (e) => { if (e.key === "Enter" || e.key === " ") { e.preventDefault(); openDrawer({ kind: "events" }); } },
    }, [
      h("div", { className: "events-gutter" }, [h("span", { text: "Events" }), h("span", { text: String(globalEvents.length) })]),
      eventsTrack,
      h("div", { className: "unplaced-slot", "aria-hidden": "true" }),
    ]));

    // 3. Swimlanes
    if (!lanes.length) {
      grid.appendChild(h("div", { className: "empty-state", text: "No sessions reported" }));
      return;
    }
    for (let i = 0; i < lanes.length; i++) {
      grid.appendChild(renderLaneRow(lanes[i], model, futureWidthPct));
    }
  }

  function renderLaneRow(lane, model, futureWidthPct) {
    const { dayBounds, nowPct, nowMs } = model;
    const isSelected = state.drawer?.kind === "lane" && state.drawer.laneId === lane.id;
    const dotCls = lane.live === false ? "lane-dot offline" : (lane.state || "").toLowerCase() === "working" ? "lane-dot working" : "lane-dot idle";

    const gutterHead = h("div", { className: "lane-head" }, [
      h("span", { className: dotCls, title: lane.state ? lane.state + (lane.live === false ? " (offline)" : "") : NOT_REPORTED, "aria-hidden": "true" }),
      h("span", { className: "lane-name trunc", text: lane.name }),
    ]);
    if (lane.needsYouCount > 0) {
      gutterHead.appendChild(h("span", {
        className: "lane-needs-badge",
        title: lane.needsYouCount + (lane.needsYouCount === 1 ? " item needs you" : " items need you"),
        "aria-label": lane.needsYouCount + " items need you",
        text: String(lane.needsYouCount),
      }));
    } else if (lane.waitingClass?.kind === "operator") {
      gutterHead.appendChild(h("span", {
        className: "lane-you-tag",
        title: "Waiting on you",
        "aria-label": "Waiting on you",
        text: "you",
      }));
    }

    const gutter = h("div", { className: "lane-gutter" }, [
      gutterHead,
      h("span", { className: lane.forText ? "lane-for trunc" : "lane-for trunc not-reported", title: lane.forText || NOT_REPORTED, text: lane.forText || NOT_REPORTED }),
    ]);

    const track = h("div", { className: "lane-track" });
    renderGridLines(track, dayBounds.hours);
    track.appendChild(h("div", { className: "future-shade", dataset: { nowEl: "future" }, style: { width: futureWidthPct.toFixed(4) + "%" }, "aria-hidden": "true" }));
    track.appendChild(h("div", { className: "now-line", dataset: { nowEl: "line" }, style: { left: nowPct.toFixed(4) + "%" }, "aria-hidden": "true" }));

    if (lane.spans.isIdle) {
      track.appendChild(h("div", { className: "idle-baseline", style: { width: lane.spans.idleEndPct.toFixed(4) + "%" }, "aria-hidden": "true" }));
    }

    if (lane.spans.workSpan) {
      const ws = lane.spans.workSpan;
      track.appendChild(h("div", {
        className: ws.inferred ? "span-bar span-working inferred" : "span-bar span-working",
        style: { left: ws.leftPct.toFixed(4) + "%", width: ws.widthPct.toFixed(4) + "%" },
        title: ws.startNotReported ? "Working (start time: " + NOT_REPORTED + ")" : "Working (inferred): " + formatParisHM(ws.startMs) + "–" + formatParisHM(ws.endMs),
      }));
    }

    if (lane.spans.waitSpan) {
      const w = lane.spans.waitSpan;
      const barPx = (w.widthPct / 100) * Math.max(320, state.trackWidthPx);
      const cls = ["span-bar", "span-wait-" + w.kind, w.clippedLeft ? "clipped-left" : "", w.isStub ? "span-wait-stub" : ""].filter(Boolean).join(" ");
      const sinceDesc = w.isStub ? "since: " + NOT_REPORTED : "since " + formatParisHM(w.sinceMs) + " (" + formatRelativeAge(w.sinceMs, nowMs) + ")";
      const children = [];
      if (w.kind === "lane" && w.targetLane) {
        if (barPx >= w.targetLane.length * 7 + 16) children.push(h("span", { className: "span-lane-chip", text: w.targetLane }));
      } else {
        const lbl = w.isStub && barPx >= 115 ? w.shortLabel + " · since: " + NOT_REPORTED : w.shortLabel;
        if (barPx >= lbl.length * 7 + 12) children.push(document.createTextNode(lbl));
      }
      track.appendChild(h("div", {
        className: cls,
        style: { left: w.leftPct.toFixed(4) + "%", width: w.widthPct.toFixed(4) + "%" },
        title: "Waiting on " + w.fullLabel + ": " + w.text + " · " + sinceDesc,
      }, children));
    }

    // Merge markers (clustered when closer than ~10px)
    const mergeClusters = clusterByPixel(lane.merges, dayBounds, state.trackWidthPx, 11);
    for (let i = 0; i < mergeClusters.length; i++) {
      const cl = mergeClusters[i];
      const isMulti = cl.items.length > 1;
      const tip = isMulti
        ? cl.items.length + " merges (" + formatParisHM(cl.items[0].atMs) + "–" + formatParisHM(cl.items[cl.items.length - 1].atMs) + ")\n" +
          cl.items.slice(-4).reverse().map((m) => (m.number !== null ? "#" + m.number : "PR") + " " + trimText(m.title || NOT_REPORTED, 54)).join("\n")
        : (cl.items[0].number !== null ? "#" + cl.items[0].number + " · " : "") + formatParisHM(cl.items[0].atMs) + " · " + (cl.items[0].title || NOT_REPORTED);
      track.appendChild(h("span", {
        className: isMulti ? "marker-merge cluster" : "marker-merge",
        style: { left: cl.pct.toFixed(4) + "%" },
        title: tip,
        text: isMulti ? String(cl.items.length) : "",
      }));
    }

    // Timed decision markers: group "yours" (amber) and queued (neutral outlined)
    const yoursClusters = clusterByPixel(lane.timedYoursAsks, dayBounds, state.trackWidthPx, 12);
    for (let i = 0; i < yoursClusters.length; i++) {
      const cl = yoursClusters[i];
      const isMulti = cl.items.length > 1;
      const tip = cl.items.map((d) => "Needs you (" + formatParisHM(d.atMs) + "): " + (d.ask.label || d.ask.question || NOT_REPORTED)).join("\n");
      track.appendChild(h("span", {
        className: isMulti ? "marker-decision cluster" : "marker-decision",
        style: { left: cl.pct.toFixed(4) + "%" },
        title: tip,
      }, isMulti ? h("span", { className: "marker-decision-num", text: String(cl.items.length) }) : null));
    }

    const queuedClusters = clusterByPixel(lane.timedQueuedAsks, dayBounds, state.trackWidthPx, 12);
    for (let i = 0; i < queuedClusters.length; i++) {
      const cl = queuedClusters[i];
      const isMulti = cl.items.length > 1;
      const tip = cl.items.map((d) => "Queued decision (" + formatParisHM(d.atMs) + "): " + (d.ask.label || d.ask.question || NOT_REPORTED)).join("\n");
      track.appendChild(h("span", {
        className: isMulti ? "marker-decision queued cluster" : "marker-decision queued",
        style: { left: cl.pct.toFixed(4) + "%" },
        title: tip,
      }, isMulti ? h("span", { className: "marker-decision-num", text: String(cl.items.length) }) : null));
    }

    // Unplaced right-end slot (unplaced "yours" decisions, queued decisions, and holds)
    const unplaced = h("div", { className: "unplaced-slot" });
    if (lane.unplacedYoursAsks.length > 0) {
      const tip = lane.unplacedYoursAsks.map((a) => "Needs you (no time): " + (a.label || a.question || NOT_REPORTED)).join("\n");
      unplaced.appendChild(h("span", { className: "unplaced-pill decision", title: tip }, [
        h("span", { className: "shape-diamond", "aria-hidden": "true" }),
        h("span", { className: "trunc", text: lane.unplacedYoursAsks.length > 1 ? lane.unplacedYoursAsks.length + " no time" : "no time" }),
      ]));
    }
    if (lane.unplacedQueuedAsks.length > 0) {
      const tip = lane.unplacedQueuedAsks.map((a) => "Queued (not asked yet): " + (a.label || a.question || NOT_REPORTED)).join("\n");
      unplaced.appendChild(h("span", { className: "unplaced-pill queued", title: tip }, [
        h("span", { className: "shape-diamond-queued", "aria-hidden": "true" }),
        h("span", { className: "trunc", text: lane.unplacedQueuedAsks.length + " queued" }),
      ]));
    }
    if (lane.holds.length > 0) {
      const tip = lane.holds.map((hd) => "Hold: " + (hd.what || NOT_REPORTED) + " (until: " + (hd.until || NOT_REPORTED) + ")").join("\n");
      unplaced.appendChild(h("span", { className: "unplaced-pill hold", title: tip }, [
        h("span", { className: "shape-hold", "aria-hidden": "true" }),
        h("span", { className: "trunc", text: lane.holds.length > 1 ? lane.holds.length + " holds" : "hold" }),
      ]));
    }

    const ariaLabel = [
      "Lane " + lane.name, "state " + (lane.state || NOT_REPORTED),
      lane.forText ? "working toward " + lane.forText : "",
      lane.waitingClass ? "waiting on " + lane.waitingClass.fullLabel : "",
      lane.needsYouCount > 0 ? lane.needsYouCount + " items need you" : "",
      "Press Enter for details",
    ].filter(Boolean).join(", ");

    return h("div", {
      className: isSelected ? "tl-row lane-row is-selected" : "tl-row lane-row",
      role: "button", tabindex: "0", dataset: { focusKey: "lane-" + lane.id, laneId: lane.id },
      "aria-label": ariaLabel,
      onClick: () => openDrawer({ kind: "lane", laneId: lane.id }),
      onKeydown: (e) => { if (e.key === "Enter" || e.key === " ") { e.preventDefault(); openDrawer({ kind: "lane", laneId: lane.id }); } },
    }, [gutter, track, unplaced]);
  }

  function renderLegend() {
    clearEl(dom.legend);
    const entries = [
      ["leg-bar work", "Working"], ["leg-bar inferred", "Inferred"],
      ["leg-bar operator", "Waiting on you"], ["leg-bar ci", "On CI"],
      ["leg-bar lane", "On another lane"], ["leg-bar review", "On review"], ["leg-bar other", "Other wait"],
      ["leg-circle", "Merge"], ["shape-diamond", "Needs you"], ["shape-diamond-queued", "Decision queued"], ["shape-hold", "Hold"], ["leg-event", "Event"],
    ];
    for (let i = 0; i < entries.length; i++) {
      dom.legend.appendChild(h("span", { className: "legend-item" }, [
        h("span", { className: entries[i][0], "aria-hidden": "true" }),
        entries[i][1],
      ]));
    }
  }

  // =========================================================================
  // Detail Drawer (lane, needs-you, release, events)
  // =========================================================================

  function openDrawer(descriptor) {
    const wasOpen = state.drawer !== null;
    if (!wasOpen) lastFocusedBeforeDrawer = document.activeElement instanceof HTMLElement ? document.activeElement : null;
    state.drawer = descriptor;
    dom.drawerScrim.hidden = false;
    dom.drawer.hidden = false;
    renderDrawer(state.model);
    updateSelectedLaneStyle();
    if (!wasOpen) dom.drawer.focus({ preventScroll: true });
  }

  function closeDrawer() {
    if (!state.drawer) return;
    state.drawer = null;
    dom.drawer.hidden = true;
    dom.drawerScrim.hidden = true;
    updateSelectedLaneStyle();
    if (lastFocusedBeforeDrawer && lastFocusedBeforeDrawer.isConnected) {
      lastFocusedBeforeDrawer.focus({ preventScroll: true });
    }
    lastFocusedBeforeDrawer = null;
  }

  function updateSelectedLaneStyle() {
    if (!dom) return;
    const rows = dom.timelineGrid.querySelectorAll(".lane-row");
    const selId = state.drawer?.kind === "lane" ? state.drawer.laneId : null;
    for (let i = 0; i < rows.length; i++) rows[i].classList.toggle("is-selected", rows[i].dataset.laneId === selId);
  }

  function renderDrawer(model) {
    if (!state.drawer || !dom) return;
    const savedScroll = dom.drawerBody.scrollTop;
    clearEl(dom.drawerHeadContent);
    clearEl(dom.drawerBody);

    if (!model) {
      dom.drawerHeadContent.appendChild(h("h2", { id: "drawer-title", className: "drawer-title", text: "Details" }));
      dom.drawerBody.appendChild(elNotReported("Data"));
      return;
    }

    if (state.drawer.kind === "lane") {
      const lane = model.lanes.find((l) => l.id === state.drawer.laneId);
      if (!lane) {
        dom.drawerHeadContent.appendChild(h("h2", { id: "drawer-title", className: "drawer-title", text: "Session" }));
        dom.drawerBody.appendChild(h("p", { className: "not-reported", text: "Session no longer reported." }));
      } else {
        renderLaneDrawer(lane, model);
      }
    } else if (state.drawer.kind === "needs-you") {
      renderNeedsYouDrawer(model);
    } else if (state.drawer.kind === "release") {
      renderReleaseDrawer(model);
    } else if (state.drawer.kind === "events") {
      renderEventsDrawer(model);
    }
    dom.drawerBody.scrollTop = savedScroll;
  }

  function renderLaneDrawer(lane, model) {
    // 1. Header: lane name, state, working toward, now
    const stateTone = (lane.state || "").toLowerCase() === "working" ? "green" : "neutral";
    dom.drawerHeadContent.appendChild(h("div", { className: "drawer-title-row" }, [
      h("h2", { id: "drawer-title", className: "drawer-title", text: lane.name }),
      h("span", { className: lane.state ? "tone-pill " + stateTone : "tone-pill not-reported", text: lane.state || NOT_REPORTED }),
      lane.live === false ? h("span", { className: "tone-pill red", text: "offline" }) : null,
    ]));
    dom.drawerHeadContent.appendChild(h("p", { className: "drawer-sub" }, [h("strong", { text: "working toward: " }), lane.forText ? document.createTextNode(lane.forText) : elNotReported()]));
    dom.drawerHeadContent.appendChild(h("p", { className: "drawer-sub" }, [h("strong", { text: "now: " }), lane.nowText ? document.createTextNode(lane.nowText) : elNotReported()]));

    // 2. Waiting on
    const waitSec = h("section", { className: "d-sec" }, [h("h3", { className: "d-sec-title", text: "Waiting on" })]);
    if (lane.waitingClass) {
      const sinceNode = lane.waitingSinceMs !== null
        ? h("span", { text: "since " + formatParisHM(lane.waitingSinceMs) + " (" + formatRelativeAge(lane.waitingSinceMs, model.nowMs) + ")" })
        : elNotReported("since");
      waitSec.appendChild(h("div", { className: lane.waitingClass.kind === "operator" ? "d-card attn" : "d-card" }, [
        h("div", { text: lane.waitingText }),
        h("div", { className: "d-meta" }, [h("span", { className: "d-who " + lane.waitingClass.kind, text: lane.waitingClass.fullLabel }), sinceNode]),
      ]));
    } else {
      waitSec.appendChild(h("div", { className: "d-card" }, [lane.waitingText ? document.createTextNode(lane.waitingText) : elNotReported()]));
    }
    dom.drawerBody.appendChild(waitSec);

    // 3. Needs you (group "yours")
    const asksSec = h("section", { className: "d-sec" }, [h("h3", { className: "d-sec-title", text: "Needs you (" + lane.yoursAsks.length + ")" })]);
    if (!lane.yoursAsks.length) {
      asksSec.appendChild(h("div", { className: "d-card not-reported", text: "Nothing needs you on this lane." }));
    } else {
      for (let i = 0; i < lane.yoursAsks.length; i++) {
        const a = lane.yoursAsks[i];
        const fullQ = a.question || a.label || NOT_REPORTED;
        asksSec.appendChild(h("div", { className: "d-card attn" }, [
          h("div", { title: fullQ, text: trimText(fullQ, 140) }),
          h("div", { className: "d-meta" }, [
            a.unblocksNum !== null ? h("span", { text: "Unblocks " + a.unblocksNum + (a.unblocksNum === 1 ? " item" : " items") }) : elNotReported("unblocks"),
            a.sinceMs !== null ? h("span", { text: "since " + formatParisHM(a.sinceMs) }) : elNotReported("since"),
          ]),
        ]));
      }
    }
    dom.drawerBody.appendChild(asksSec);

    // 4. Queued (not asked yet)
    const queuedSec = h("section", { className: "d-sec" }, [h("h3", { className: "d-sec-title", text: "Queued (not asked yet) (" + lane.queuedAsks.length + ")" })]);
    if (!lane.queuedAsks.length) {
      queuedSec.appendChild(h("div", { className: "d-card not-reported", text: "No queued decisions." }));
    } else {
      for (let i = 0; i < lane.queuedAsks.length; i++) {
        const a = lane.queuedAsks[i];
        const fullQ = a.question || a.label || NOT_REPORTED;
        queuedSec.appendChild(h("div", { className: "d-card" }, [
          h("div", { title: fullQ, text: trimText(fullQ, 140) }),
          h("div", { className: "d-meta" }, [
            a.unblocksNum !== null ? h("span", { text: "Unblocks " + a.unblocksNum + (a.unblocksNum === 1 ? " item" : " items") }) : elNotReported("unblocks"),
            a.sinceMs !== null ? h("span", { text: "since " + formatParisHM(a.sinceMs) }) : elNotReported("since"),
          ]),
        ]));
      }
    }
    dom.drawerBody.appendChild(queuedSec);

    // 5. Landed today (last ~8 merged PRs + "+N more")
    const mergesNewest = lane.merges.slice().reverse();
    const landedSec = h("section", { className: "d-sec" }, [h("h3", { className: "d-sec-title", text: "Landed today (" + mergesNewest.length + ")" })]);
    if (!mergesNewest.length) {
      landedSec.appendChild(h("div", { className: "d-card not-reported", text: "No merges today." }));
    } else {
      const limit = state.drawer.expandMerges ? mergesNewest.length : 8;
      const list = h("ul", { className: "d-list" });
      for (let i = 0; i < Math.min(limit, mergesNewest.length); i++) {
        const m = mergesNewest[i];
        const numLbl = m.number !== null ? "#" + m.number : NOT_REPORTED;
        const numNode = m.url && m.number !== null
          ? h("a", { className: "d-pr-num", href: m.url, target: "_blank", rel: "noopener noreferrer", text: numLbl })
          : h("span", { className: m.number !== null ? "d-pr-num" : "d-pr-num not-reported", text: numLbl });
        list.appendChild(h("li", { className: "d-pr-item" }, [
          numNode,
          h("span", { className: m.title ? "trunc" : "trunc not-reported", title: m.title || NOT_REPORTED, text: m.title || NOT_REPORTED }),
          h("span", { className: "d-pr-time", text: formatParisHM(m.atMs) }),
        ]));
      }
      landedSec.appendChild(list);
      if (!state.drawer.expandMerges && mergesNewest.length > 8) {
        landedSec.appendChild(h("button", {
          type: "button", className: "more-chip",
          onClick: () => { state.drawer.expandMerges = true; renderDrawer(state.model); },
          text: "+" + (mergesNewest.length - 8) + " more",
        }));
      }
    }
    dom.drawerBody.appendChild(landedSec);

    // 6. Holds placed by this lane
    const holdsSec = h("section", { className: "d-sec" }, [h("h3", { className: "d-sec-title", text: "Holds placed by this lane (" + lane.holds.length + ")" })]);
    if (!lane.holds.length) {
      holdsSec.appendChild(h("div", { className: "d-card not-reported", text: "No holds placed." }));
    } else {
      for (let i = 0; i < lane.holds.length; i++) {
        const hd = lane.holds[i];
        holdsSec.appendChild(h("div", { className: "d-card" }, [
          h("div", { text: hd.what || NOT_REPORTED }),
          h("div", { className: "d-meta" }, [
            hd.until ? h("span", { text: "Until: " + hd.until }) : elNotReported("Until"),
            hd.ref ? h("span", { text: "Ref: " + hd.ref }) : null,
          ]),
        ]));
      }
    }
    dom.drawerBody.appendChild(holdsSec);
  }

  function renderNeedsYouDrawer(model) {
    dom.drawerHeadContent.appendChild(h("div", { className: "drawer-title-row" }, [
      h("h2", { id: "drawer-title", className: "drawer-title", text: "Needs you" }),
      h("span", { className: "tone-pill amber", text: String(model.headerNeedsItems.length) }),
    ]));

    if (model.hasReportNeeds) {
      const repSec = h("section", { className: "d-sec" }, [h("h3", { className: "d-sec-title", text: "Board asks (" + model.reportNeedsItems.length + ")" })]);
      if (!model.reportNeedsItems.length) {
        repSec.appendChild(h("div", { className: "d-card not-reported", text: "Nothing needs you right now." }));
      } else {
        for (let i = 0; i < model.reportNeedsItems.length; i++) {
          const item = model.reportNeedsItems[i];
          const qFull = item.question || NOT_REPORTED;
          repSec.appendChild(h("div", { className: "d-card attn" }, [
            h("div", { title: qFull, text: trimText(qFull, 140) }),
            h("div", { className: "d-meta" }, [
              item.unblocksText ? h("span", { text: "→ " + item.unblocksText }) : elNotReported("Unblocks"),
              item.askedMs !== null ? h("span", { text: formatParisHM(item.askedMs) + " (" + formatRelativeAge(item.askedMs, model.nowMs) + ")" }) : elNotReported("asked"),
            ]),
          ]));
        }
      }
      dom.drawerBody.appendChild(repSec);
    }

    const yoursSec = h("section", { className: "d-sec" }, [h("h3", { className: "d-sec-title", text: "Asked to you by lane (" + model.yoursAsks.length + ")" })]);
    if (!model.yoursAsks.length) {
      yoursSec.appendChild(h("div", { className: "d-card not-reported", text: "No lane-level asks to you." }));
    } else {
      for (let i = 0; i < model.yoursAsks.length; i++) {
        const a = model.yoursAsks[i];
        const qFull = a.question || a.label || NOT_REPORTED;
        const laneNode = a.laneId
          ? h("button", { type: "button", className: "d-lane-jump", onClick: () => openDrawer({ kind: "lane", laneId: a.laneId }), text: a.laneName || NOT_REPORTED })
          : h("span", { className: "not-reported", text: a.laneName || NOT_REPORTED });
        yoursSec.appendChild(h("div", { className: "d-card attn" }, [
          h("div", { title: qFull, text: trimText(qFull, 140) }),
          h("div", { className: "d-meta" }, [
            laneNode,
            a.unblocksNum !== null ? h("span", { text: "Unblocks " + a.unblocksNum + (a.unblocksNum === 1 ? " item" : " items") }) : elNotReported("unblocks"),
            a.sinceMs !== null ? h("span", { text: "since " + formatParisHM(a.sinceMs) }) : elNotReported("since"),
          ]),
        ]));
      }
    }
    dom.drawerBody.appendChild(yoursSec);

    const queuedSec = h("section", { className: "d-sec" }, [h("h3", { className: "d-sec-title", text: "Queued (not asked yet) (" + model.queuedAsks.length + ")" })]);
    if (!model.queuedAsks.length) {
      queuedSec.appendChild(h("div", { className: "d-card not-reported", text: "No queued decisions." }));
    } else {
      for (let i = 0; i < model.queuedAsks.length; i++) {
        const a = model.queuedAsks[i];
        const qFull = a.question || a.label || NOT_REPORTED;
        const laneNode = a.laneId
          ? h("button", { type: "button", className: "d-lane-jump", onClick: () => openDrawer({ kind: "lane", laneId: a.laneId }), text: a.laneName || NOT_REPORTED })
          : h("span", { className: "not-reported", text: a.laneName || NOT_REPORTED });
        queuedSec.appendChild(h("div", { className: "d-card" }, [
          h("div", { title: qFull, text: trimText(qFull, 140) }),
          h("div", { className: "d-meta" }, [
            laneNode,
            a.unblocksNum !== null ? h("span", { text: "Unblocks " + a.unblocksNum + (a.unblocksNum === 1 ? " item" : " items") }) : elNotReported("unblocks"),
            a.sinceMs !== null ? h("span", { text: "since " + formatParisHM(a.sinceMs) }) : elNotReported("since"),
          ]),
        ]));
      }
    }
    dom.drawerBody.appendChild(queuedSec);
  }

  function renderReleaseDrawer(model) {
    const rel = model.release;
    dom.drawerHeadContent.appendChild(h("div", { className: "drawer-title-row" }, [
      h("h2", { id: "drawer-title", className: "drawer-title", text: "Release path" }),
      h("span", { className: rel.statusLabel ? "tone-pill " + rel.tone : "tone-pill not-reported", text: rel.statusLabel || NOT_REPORTED }),
    ]));

    const summary = h("div", { className: "d-card" }, [
      h("div", { className: rel.totalCount !== null ? "" : "not-reported", text: rel.doneCount !== null && rel.totalCount !== null ? rel.doneCount + " of " + rel.totalCount + " steps done" : NOT_REPORTED }),
    ]);
    if (rel.lastShipped) {
      const nameNode = rel.lastShipped.url && rel.lastShipped.name
        ? h("a", { href: rel.lastShipped.url, target: "_blank", rel: "noopener noreferrer", text: rel.lastShipped.name })
        : rel.lastShipped.name ? document.createTextNode(rel.lastShipped.name) : elNotReported();
      summary.appendChild(h("div", { className: "d-meta" }, [
        document.createTextNode("Last shipped: "), nameNode,
        rel.lastShipped.atMs !== null ? h("span", { text: formatParisHM(rel.lastShipped.atMs) + " (" + formatRelativeAge(rel.lastShipped.atMs, model.nowMs) + ")" }) : elNotReported("at"),
      ]));
    }
    if (rel.declared) {
      summary.appendChild(h("div", { className: "d-meta" }, [document.createTextNode("ETA: "), rel.declared.eta ? h("span", { text: rel.declared.eta }) : elNotReported()]));
      if (rel.declared.blocker) summary.appendChild(h("div", { className: "d-meta", text: "Blocker: " + rel.declared.blocker }));
    }
    dom.drawerBody.appendChild(summary);

    const stepSec = h("section", { className: "d-sec" }, [h("h3", { className: "d-sec-title", text: "Checklist (" + rel.steps.length + ")" })]);
    if (!rel.steps.length) {
      stepSec.appendChild(h("div", { className: "d-card not-reported", text: "Checklist " + NOT_REPORTED }));
    } else {
      const list = h("ul", { className: "d-list" });
      for (let i = 0; i < rel.steps.length; i++) {
        const s = rel.steps[i];
        const isNext = i === rel.nextIdx;
        list.appendChild(h("li", { className: s.done ? "d-step done" : isNext ? "d-step next" : "d-step" }, [
          h("span", { className: "d-step-mark", "aria-hidden": "true", text: s.done ? "✓" : isNext ? "→" : "○" }),
          h("div", { className: "d-step-body" }, [
            h("div", { className: "d-step-text", text: s.text || NOT_REPORTED }),
            h("div", { className: "d-step-owner" }, [document.createTextNode(isNext ? "Next · Owner: " : "Owner: "), s.owner ? document.createTextNode(s.owner) : elNotReported()]),
          ]),
        ]));
      }
      stepSec.appendChild(list);
    }
    dom.drawerBody.appendChild(stepSec);
  }

  function renderEventsDrawer(model) {
    dom.drawerHeadContent.appendChild(h("div", { className: "drawer-title-row" }, [
      h("h2", { id: "drawer-title", className: "drawer-title", text: "Events today" }),
      h("span", { className: "tone-pill", text: String(model.globalEvents.length) }),
    ]));
    if (!model.globalEvents.length) {
      dom.drawerBody.appendChild(h("div", { className: "d-card not-reported", text: "No events reported today." }));
      return;
    }
    const list = h("ul", { className: "d-list" });
    const newestFirst = model.globalEvents.slice().reverse();
    for (let i = 0; i < newestFirst.length; i++) {
      const ev = newestFirst[i];
      list.appendChild(h("li", { className: "d-pr-item" }, [
        h("span", { className: "d-pr-num", text: formatParisHM(ev.atMs) }),
        h("span", { text: ev.title }),
        h("span", { className: "d-pr-time", text: formatRelativeAge(ev.atMs, model.nowMs) }),
      ]));
    }
    dom.drawerBody.appendChild(list);
  }

  // =========================================================================
  // Full render, smooth now-line tick, polling, keyboard & bootstrap
  // =========================================================================

  function measureTrackWidth() {
    const trackEl = dom?.timelineGrid.querySelector(".axis-track");
    if (trackEl && trackEl.clientWidth > 0) state.trackWidthPx = trackEl.clientWidth;
  }

  function scrollNowIntoViewOnce(model) {
    if (state.hasInitialScrolled || state.raw === null || !dom || !model) return;
    const sc = dom.timelineScroll;
    if (sc.scrollWidth <= sc.clientWidth + 2) {
      state.hasInitialScrolled = true;
      return;
    }
    const trackEl = dom.timelineGrid.querySelector(".axis-track");
    if (!trackEl) return;
    const nowX = trackEl.offsetLeft + (model.nowPct / 100) * trackEl.clientWidth;
    sc.scrollLeft = clamp(nowX - sc.clientWidth * 0.72, 0, sc.scrollWidth - sc.clientWidth);
    state.hasInitialScrolled = true;
  }

  function render(optionalRawPayload) {
    if (optionalRawPayload !== undefined) {
      state.raw = optionalRawPayload;
      const genMs = parseIsoMs(optionalRawPayload?.generatedAt);
      if (genMs !== null) {
        state.serverGeneratedMs = genMs;
        state.fetchedAtLocalMs = Date.now();
      }
    }
    if (!dom) return;

    const focusKey = document.activeElement?.dataset?.focusKey || null;
    const savedScrollLeft = dom.timelineScroll.scrollLeft;
    const savedScrollTop = dom.timelineScroll.scrollTop;

    state.model = normalizePayload(state.raw, getCurrentNowMs());
    renderClockAndFreshness();
    renderHeaderNeeds(state.model);
    renderHeaderRelease(state.model);
    renderTimeline(state.model);
    if (state.drawer) renderDrawer(state.model);

    if (!state.hasInitialScrolled && state.raw !== null) {
      measureTrackWidth();
      scrollNowIntoViewOnce(state.model);
    } else {
      dom.timelineScroll.scrollLeft = savedScrollLeft;
      dom.timelineScroll.scrollTop = savedScrollTop;
    }

    if (focusKey && document.activeElement === document.body) {
      const esc = typeof CSS !== "undefined" && typeof CSS.escape === "function" ? CSS.escape(focusKey) : focusKey.replace(/"/g, '\\"');
      const nextEl = document.querySelector('[data-focus-key="' + esc + '"]');
      if (nextEl instanceof HTMLElement) nextEl.focus({ preventScroll: true });
    }
  }

  function tickNowLine() {
    if (!dom) return;
    renderClockAndFreshness();
    if (!state.model) return;
    const nowMs = getCurrentNowMs();
    const { dayBounds } = state.model;
    if (nowMs >= dayBounds.endMs || nowMs < dayBounds.startMs) {
      render();
      return;
    }
    const nowPct = clamp(((nowMs - dayBounds.startMs) / dayBounds.durationMs) * 100, 0, 100);
    const futureWidthPct = Math.max(0, 100 - nowPct);
    state.model.nowMs = nowMs;
    state.model.nowPct = nowPct;

    const chip = dom.timelineGrid.querySelector('[data-now-el="chip"]');
    if (chip) { chip.style.left = nowPct.toFixed(4) + "%"; chip.textContent = formatParisHM(nowMs); }
    const lines = dom.timelineGrid.querySelectorAll('[data-now-el="line"]');
    for (let i = 0; i < lines.length; i++) lines[i].style.left = nowPct.toFixed(4) + "%";
    const shades = dom.timelineGrid.querySelectorAll('[data-now-el="future"]');
    for (let i = 0; i < shades.length; i++) shades[i].style.width = futureWidthPct.toFixed(4) + "%";
  }

  async function fetchState() {
    if (fetchInFlight) return;
    fetchInFlight = true;
    const controller = new AbortController();
    const timeoutId = window.setTimeout(() => controller.abort(), FETCH_TIMEOUT_MS);
    try {
      const res = await fetch("/state.json", { cache: "no-store", signal: controller.signal });
      if (!res.ok) throw new Error("HTTP " + res.status);
      const data = await res.json();
      const nowLocal = Date.now();
      state.raw = data;
      const genMs = parseIsoMs(data?.generatedAt);
      state.serverGeneratedMs = genMs !== null ? genMs : nowLocal;
      state.fetchedAtLocalMs = nowLocal;
      state.lastSuccessLocalMs = nowLocal;
      state.lastFetchFailed = false;
      render();
    } catch (_) {
      state.lastFetchFailed = true;
      renderClockAndFreshness();
      if (!state.model) render();
    } finally {
      window.clearTimeout(timeoutId);
      fetchInFlight = false;
    }
  }

  function startPolling() {
    stopPolling();
    pollTimerId = window.setInterval(() => { if (!document.hidden) fetchState(); }, POLL_INTERVAL_MS);
    clockTimerId = window.setInterval(tickNowLine, CLOCK_TICK_MS);
    freshTimerId = window.setInterval(renderClockAndFreshness, FRESH_TICK_MS);
  }

  function stopPolling() {
    if (pollTimerId !== null) window.clearInterval(pollTimerId);
    if (clockTimerId !== null) window.clearInterval(clockTimerId);
    if (freshTimerId !== null) window.clearInterval(freshTimerId);
    pollTimerId = clockTimerId = freshTimerId = null;
  }

  function handleVisibilityChange() {
    if (document.hidden) {
      stopPolling();
    } else {
      fetchState();
      startPolling();
    }
  }

  function handleGlobalKeydown(e) {
    if (!state.drawer) return;
    if (e.key === "Escape") { e.preventDefault(); closeDrawer(); return; }
    if (e.key === "Tab") {
      const focusable = dom.drawer.querySelectorAll('button:not([disabled]), a[href], [tabindex]:not([tabindex="-1"])');
      if (!focusable.length) return;
      const first = focusable[0];
      const last = focusable[focusable.length - 1];
      if (e.shiftKey && (document.activeElement === first || document.activeElement === dom.drawer)) {
        e.preventDefault();
        last.focus();
      } else if (!e.shiftKey && document.activeElement === last) {
        e.preventDefault();
        first.focus();
      }
    }
  }

  function boot() {
    dom = {
      parisClock: document.getElementById("paris-clock"),
      freshness: document.getElementById("freshness"),
      freshnessText: document.getElementById("freshness-text"),
      hdrNeeds: document.getElementById("hdr-needs"),
      hdrRelease: document.getElementById("hdr-release"),
      timelineScroll: document.getElementById("timeline-scroll"),
      timelineGrid: document.getElementById("timeline-grid"),
      legend: document.getElementById("legend"),
      drawer: document.getElementById("drawer"),
      drawerScrim: document.getElementById("drawer-scrim"),
      drawerHeadContent: document.getElementById("drawer-head-content"),
      drawerBody: document.getElementById("drawer-body"),
      drawerClose: document.getElementById("drawer-close"),
    };

    dom.drawerClose.addEventListener("click", closeDrawer);
    dom.drawerScrim.addEventListener("click", closeDrawer);
    document.addEventListener("keydown", handleGlobalKeydown);
    document.addEventListener("visibilitychange", handleVisibilityChange);

    if (typeof ResizeObserver === "function") {
      let raf = 0;
      new ResizeObserver(() => {
        if (raf) return;
        raf = window.requestAnimationFrame(() => {
          raf = 0;
          const prev = state.trackWidthPx;
          measureTrackWidth();
          if (Math.abs(state.trackWidthPx - prev) >= 16 && state.model) render();
        });
      }).observe(dom.timelineScroll);
    }

    renderLegend();
    renderClockAndFreshness();
    fetchState();
    startPolling();
  }

  // Expose single self-check hook (no other globals).
  window.__timeline = { state, render };

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", boot, { once: true });
  } else {
    boot();
  }
})();
