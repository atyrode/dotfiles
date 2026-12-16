"use strict";

(function () {
  const POLL_INTERVAL_MS = 15000;
  const AGE_TICK_MS = 5000;
  const COUNTDOWN_TICK_MS = 1000;
  const MOVED_HIGHLIGHT_MS = 45000;
  const TOAST_DURATION_MS = 6000;
  const STALE_SNAPSHOT_MS = 5 * 60 * 1000;
  const WORKING_QUIET_LIMIT_MS = 5 * 60 * 1000;
  const OTHER_QUIET_PARK_MS = 2 * 60 * 60 * 1000;
  const PARKED_INITIAL_LIMIT = 4;
  const TIMELINE_INITIAL_LIMIT = 6;
  const TIMELINE_EXPANDED_LIMIT = 40;

  const COLUMNS = [
    { id: "working", title: "Working", subtitle: "producing output", tone: "blue", sortByWait: false },
    { id: "waiting-session", title: "Waiting on a session", subtitle: "needs another lane", tone: "violet", sortByWait: true },
    { id: "waiting-you", title: "Waiting on you", subtitle: "needs your answer", tone: "amber", sortByWait: true },
    { id: "blocked", title: "Blocked", subtitle: "stuck on something external", tone: "red", sortByWait: true },
    { id: "parked", title: "Parked", subtitle: "idle or held by you", tone: "gray", sortByWait: false },
    { id: "done", title: "Done today", subtitle: "landed today", tone: "green", sortByWait: false },
  ];

  const COL_BY_ID = new Map(COLUMNS.map((c) => [c.id, c]));

  const parisFullFmt = new Intl.DateTimeFormat("en-GB", {
    timeZone: "Europe/Paris",
    hour: "2-digit",
    minute: "2-digit",
    second: "2-digit",
    hour12: false,
  });

  const parisShortFmt = new Intl.DateTimeFormat("en-GB", {
    timeZone: "Europe/Paris",
    hour: "2-digit",
    minute: "2-digit",
    hour12: false,
  });

  const reducedMotionQuery = window.matchMedia("(prefers-reduced-motion: reduce)");

  // Runtime state
  let latestState = null;
  let latestFetchedAt = 0;
  let lastGoodGeneratedAtMs = null;
  let lastError = null;
  let nextPollAt = Date.now() + POLL_INTERVAL_MS;
  let pollTimerId = null;
  let requestSeq = 0;
  let appliedSeq = 0;
  let isFirstRender = true;
  let activeHighlightLane = null;

  const cardRegistry = new Map();
  const expandedKeys = new Set();
  const pendingActionKeys = new Set();
  let parkedExpanded = false;
  let timelineExpanded = false;
  let lastReleaseSig = "";
  let lastQuestionsSig = "";
  let lastTimelineSig = "";

  // DOM references
  const dom = {
    liveDot: document.getElementById("live-dot"),
    updatedAt: document.getElementById("updated-at"),
    nextRefresh: document.getElementById("next-refresh"),
    refreshBtn: document.getElementById("refresh-btn"),
    releasePill: document.getElementById("release-pill"),
    releaseProgress: document.getElementById("release-progress"),
    releaseLastShipped: document.getElementById("release-last-shipped"),
    releaseSteps: document.getElementById("release-steps"),
    releaseNext: document.getElementById("release-next"),
    noticeStrip: document.getElementById("notice-strip"),
    toastRegion: document.getElementById("toast-region"),
    cols: new Map(),
  };

  for (const col of COLUMNS) {
    const section = document.querySelector(`.column[data-col="${col.id}"]`);
    dom.cols.set(col.id, {
      section,
      count: section.querySelector(`[data-count-for="${col.id}"]`),
      list: section.querySelector(`[data-list-for="${col.id}"]`),
      extra: section.querySelector(`[data-extra-for="${col.id}"]`),
      empty: section.querySelector(`[data-empty-for="${col.id}"]`),
    });
  }

  // ---------- Helpers ----------

  function nonEmptyString(val) {
    if (typeof val !== "string") return null;
    const trimmed = val.trim();
    return trimmed.length > 0 ? trimmed : null;
  }

  function safeArray(val) {
    return Array.isArray(val) ? val : [];
  }

  function parseIsoMs(iso) {
    if (typeof iso !== "string" || !iso.trim()) return null;
    const ms = Date.parse(iso);
    return Number.isFinite(ms) ? ms : null;
  }

  function safeHttpUrl(url) {
    if (typeof url !== "string") return null;
    const trimmed = url.trim();
    if (/^https?:\/\//i.test(trimmed)) return trimmed;
    return null;
  }

  function escapeRegex(str) {
    return str.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  }

  function formatParisFull(ms) {
    if (!Number.isFinite(ms)) return "--:--:--";
    return parisFullFmt.format(new Date(ms));
  }

  function formatParisShort(ms) {
    if (!Number.isFinite(ms)) return "--:--";
    return parisShortFmt.format(new Date(ms));
  }

  function formatDuration(ms) {
    if (!Number.isFinite(ms)) return "0 s";
    const clamped = Math.max(0, ms);
    const secs = Math.floor(clamped / 1000);
    if (secs < 60) return `${secs} s`;
    const mins = Math.floor(secs / 60);
    if (mins < 60) return `${mins} min`;
    const hours = Math.floor(mins / 60);
    if (hours < 24) return `${hours} h`;
    const days = Math.floor(hours / 24);
    return `${days} d`;
  }

  function formatAgeText(mode, elapsedMs, extraLimit) {
    if (!Number.isFinite(elapsedMs)) return "not reported";
    const clamped = Math.max(0, elapsedMs);
    switch (mode) {
      case "working":
        return clamped < 15000 ? "active" : `quiet ${formatDuration(clamped)}`;
      case "waiting":
        return `waiting ${formatDuration(clamped)}`;
      case "held":
        return `held ${formatDuration(clamped)}`;
      case "quiet":
        return `quiet ${formatDuration(clamped)}`;
      case "quiet-reason":
        return `Quiet for ${formatDuration(clamped)}`;
      case "ago":
        return `${formatDuration(clamped)} ago`;
      case "stale":
        return `Stale: status note last updated ${formatDuration(clamped)} ago (limit ${extraLimit || 30} min)`;
      default:
        return formatDuration(clamped);
    }
  }

  function laneHue(name) {
    const str = String(name || "");
    let hash = 2166136261;
    for (let i = 0; i < str.length; i++) {
      hash ^= str.charCodeAt(i);
      hash = Math.imul(hash, 16777619);
    }
    return Math.abs(hash) % 360;
  }

  function laneColor(name) {
    return `hsl(${laneHue(name)} 45% 42%)`;
  }

  function monogramText(name) {
    const clean = String(name || "").replace(/[^A-Za-z0-9]/g, "");
    if (clean.length >= 2) return clean.slice(0, 2).toUpperCase();
    if (clean.length === 1) return clean.toUpperCase();
    return "?";
  }

  function el(tag, className, text) {
    const node = document.createElement(tag);
    if (className) node.className = className;
    if (text !== undefined && text !== null) node.textContent = String(text);
    return node;
  }

  function notReportedEl() {
    return el("span", "not-reported", "not reported");
  }

  function clearChildren(node) {
    while (node.firstChild) {
      node.removeChild(node.firstChild);
    }
  }

  function makeTickingTime(sinceMs, mode, className, limitMin) {
    const t = document.createElement("time");
    if (className) t.className = className;
    if (Number.isFinite(sinceMs)) {
      t.dateTime = new Date(sinceMs).toISOString();
      t.dataset.since = String(sinceMs);
      t.dataset.ageMode = mode;
      if (limitMin !== undefined && limitMin !== null) {
        t.dataset.limit = String(limitMin);
      }
      t.textContent = formatAgeText(mode, Date.now() - sinceMs, limitMin);
    } else {
      t.classList.add("not-reported");
      t.textContent = "not reported";
    }
    return t;
  }

  function makeLaneChip(laneName, compact) {
    const chip = el("span", "lane-chip");
    const dot = el("span", "lane-chip-dot", monogramText(laneName));
    dot.style.backgroundColor = laneColor(laneName);
    chip.appendChild(dot);
    if (!compact) {
      chip.appendChild(el("span", null, laneName));
    }
    chip.title = laneName;
    return chip;
  }

  // ---------- Wait parsing & column rules ----------

  function isMeaninglessWait(text) {
    if (!text) return true;
    return /^(none|nothing|nothing declared|n\/a|-|—|--)$/i.test(text.trim());
  }

  function parseWait(lane, laneNameSet, laneIdToName) {
    const board = lane.board && typeof lane.board === "object" ? lane.board : null;
    const rawText = nonEmptyString(board ? board.waitingOn : null);
    const sinceIso = nonEmptyString(board ? board.since : null);
    const sinceMs = parseIsoMs(sinceIso);

    if (rawText && !isMeaninglessWait(rawText)) {
      if (/\b(you|your|yours)\b/i.test(rawText)) {
        return { kind: "you", text: rawText, sinceIso, sinceMs, targets: [] };
      }
      const matched = [];
      for (const other of laneNameSet) {
        if (other === lane.name) continue;
        const re = new RegExp(`\\b${escapeRegex(other)}\\b`);
        const m = re.exec(rawText);
        if (m) {
          matched.push({ name: other, index: m.index });
        }
      }
      if (matched.length > 0) {
        matched.sort((a, b) => a.index - b.index);
        return {
          kind: "session",
          text: rawText,
          sinceIso,
          sinceMs,
          targets: matched.map((m) => m.name),
        };
      }
      return { kind: "external", text: rawText, sinceIso, sinceMs, targets: [] };
    }

    // Fallback: lane.waitingOn[] array
    const arr = safeArray(lane.waitingOn);
    if (arr.length > 0) {
      const labels = arr
        .map((item) => nonEmptyString(item && (item.label || item.on)))
        .filter(Boolean);
      const joined = labels.join(", ");

      if (joined && /\b(you|your|yours)\b/i.test(joined)) {
        return { kind: "you", text: joined, sinceIso, sinceMs, targets: [] };
      }

      const targets = [];
      for (const item of arr) {
        if (item && item.lane === true) {
          const candidate =
            laneIdToName.get(String(item.on || "").toLowerCase()) ||
            nonEmptyString(item.on) ||
            nonEmptyString(item.label);
          if (candidate) {
            const upper = candidate.toUpperCase();
            if (upper !== lane.name && !targets.includes(upper)) {
              targets.push(upper);
            }
          }
        }
      }
      if (targets.length > 0) {
        return { kind: "session", text: joined || targets.join(", "), sinceIso, sinceMs, targets };
      }
      if (joined) {
        return { kind: "external", text: joined, sinceIso, sinceMs, targets: [] };
      }
    }

    if (board && board.reported === false) {
      return { kind: "unknown", text: null, sinceIso: null, sinceMs: null, targets: [] };
    }
    if (!board) {
      return { kind: "unknown", text: null, sinceIso: null, sinceMs: null, targets: [] };
    }

    return { kind: "none", text: null, sinceIso: null, sinceMs: null, targets: [] };
  }

  function stripTargetPrefix(text, targets) {
    if (!text) return "";
    let rest = text.trim();
    for (const target of targets) {
      const re = new RegExp(`^${escapeRegex(target)}\\b\\s*(?:[,:&/+\\-–—]|and\\b)?\\s*`);
      rest = rest.replace(re, "");
    }
    return rest.trim();
  }

  function classifyLane(lane, wait, heldEntry, needsYouCount) {
    // 1. Held by operator -> Parked
    if (heldEntry) {
      return { colId: "parked", reason: "Held by you", reasonTone: "parked" };
    }
    // 2. light === "red" -> Blocked
    if (lane.light === "red") {
      return {
        colId: "blocked",
        reason: nonEmptyString(lane.why) || "Blocked",
        reasonTone: "blocked",
      };
    }
    // 3. state === "no session" -> Parked
    if (lane.effectiveState === "no session") {
      return { colId: "parked", reason: "No session running", reasonTone: "parked" };
    }
    // 4. wait ON YOU, or needsYou > 0, or state === "waiting on you" -> Waiting on you
    if (wait.kind === "you" || needsYouCount > 0 || lane.effectiveState === "waiting on you") {
      return { colId: "waiting-you", reason: null, reasonTone: null };
    }
    // 5. working and quietMs under 5 minutes -> Working
    const isWorking = lane.effectiveState === "working";
    if (isWorking && (lane.quietMs == null || lane.quietMs < WORKING_QUIET_LIMIT_MS)) {
      return { colId: "working", reason: null, reasonTone: null };
    }
    // 6. wait ON A SESSION -> Waiting on a session
    if (wait.kind === "session") {
      return { colId: "waiting-session", reason: null, reasonTone: null };
    }
    // 7. wait EXTERNAL -> Blocked
    if (wait.kind === "external") {
      return { colId: "blocked", reason: wait.text, reasonTone: "blocked" };
    }
    // 8. working but quiet for 5+ minutes without a wait -> Working
    if (isWorking) {
      return { colId: "working", reason: null, reasonTone: null };
    }
    // 9. idle, landedToday.length > 0, no workingOn, no queued -> Done today
    if (
      lane.effectiveState === "idle" &&
      lane.landedTodayCount > 0 &&
      lane.workingOnCount === 0 &&
      lane.queuedCount === 0
    ) {
      return { colId: "done", reason: null, reasonTone: null };
    }
    // 10. otherwise Parked (Idle)
    return { colId: "parked", reason: "Idle", reasonTone: "parked" };
  }

  function classifyOtherSession(sess, heldEntry, asks, quietAnchorMs) {
    if (heldEntry) {
      return { colId: "parked", reason: "Held by you", reasonSinceMs: null };
    }
    if (asks.length > 0) {
      return { colId: "waiting-you", reason: null, reasonSinceMs: null };
    }
    if (typeof sess.quietMs === "number" && sess.quietMs > OTHER_QUIET_PARK_MS) {
      return {
        colId: "parked",
        reason: `Quiet for ${formatDuration(sess.quietMs)}`,
        reasonSinceMs: quietAnchorMs,
      };
    }
    if (sess.working === true) {
      return { colId: "working", reason: null, reasonSinceMs: null };
    }
    return { colId: "parked", reason: "Idle", reasonSinceMs: null };
  }

  // ---------- View-model builder ----------

  function buildViewModel(state, fetchedAt) {
    const safeState = state && typeof state === "object" ? state : {};
    const staleLimitMin =
      typeof safeState.thresholds?.staleLaneMinutes === "number"
        ? safeState.thresholds.staleLaneMinutes
        : 30;

    // Held map by sessionKey
    const heldByKey = new Map();
    for (const h of safeArray(safeState.held)) {
      if (h && typeof h.sessionKey === "string") {
        heldByKey.set(h.sessionKey, h);
      }
    }

    // Live asks grouped by sessionKey
    const asksByKey = new Map();
    for (const a of safeArray(safeState.liveAsks)) {
      if (a && typeof a.sessionKey === "string") {
        if (!asksByKey.has(a.sessionKey)) asksByKey.set(a.sessionKey, []);
        asksByKey.get(a.sessionKey).push(a);
      }
    }

    // Board lanes by id
    const boardLanesById = new Map();
    for (const bl of safeArray(safeState.board?.lanes)) {
      if (bl && typeof bl.id === "string") {
        boardLanesById.set(bl.id, bl);
      }
    }

    // Fallback boardReport.lanes.entries by uppercase lane name
    const reportLanesReported = safeState.boardReport?.lanes?.reported !== false;
    const reportByName = new Map();
    if (reportLanesReported) {
      for (const entry of safeArray(safeState.boardReport?.lanes?.entries)) {
        if (entry && typeof entry.lane === "string") {
          reportByName.set(entry.lane.trim().toUpperCase(), entry);
        }
      }
    }

    // Collect lanes (skipping id === "unlabelled")
    const rawLanes = safeArray(safeState.lanes).filter(
      (l) => l && l.id !== "unlabelled" && String(l.id || "").toLowerCase() !== "unlabelled"
    );

    const laneNameSet = new Set();
    const laneIdToName = new Map();
    for (const l of rawLanes) {
      const name = nonEmptyString(l.name) || String(l.id || "LANE").toUpperCase();
      laneNameSet.add(name);
      if (l.id) laneIdToName.set(String(l.id).toLowerCase(), name);
    }

    const colBuckets = new Map(COLUMNS.map((c) => [c.id, []]));

    rawLanes.forEach((raw, idx) => {
      const id = String(raw.id || `lane-${idx}`);
      const bl = boardLanesById.get(id) || null;
      const merged = bl
        ? { ...raw, ...bl, session: raw.session ?? bl.session ?? null }
        : { ...raw, session: raw.session ?? null };

      const name = nonEmptyString(merged.name) || id.toUpperCase();
      const tab = nonEmptyString(merged.tab) || nonEmptyString(merged.session?.tab);
      const sessionKey = nonEmptyString(merged.session?.sessionKey);
      const heldEntry = sessionKey ? heldByKey.get(sessionKey) || null : null;

      // Resolve board report fallback
      let boardInfo = merged.board && typeof merged.board === "object" ? merged.board : null;
      if (!boardInfo) {
        const rep = reportByName.get(name);
        if (rep) {
          boardInfo = {
            reported: true,
            for: rep.for ?? null,
            waitingOn: rep.waitingOn ?? null,
            since: rep.since ?? null,
          };
        } else if (!reportLanesReported) {
          boardInfo = { reported: false, for: null, waitingOn: null, since: null };
        }
      }
      merged.board = boardInfo;

      // Resolve effective state
      let effectiveState = nonEmptyString(merged.state);
      if (!effectiveState) {
        if (!merged.session || merged.session.live === false) {
          effectiveState = "no session";
        } else if (merged.session.working === true) {
          effectiveState = "working";
        } else {
          effectiveState = "idle";
        }
      }
      merged.effectiveState = effectiveState;

      const quietMs =
        typeof merged.quietMs === "number"
          ? merged.quietMs
          : typeof merged.session?.quietMs === "number"
            ? merged.session.quietMs
            : null;
      merged.quietMs = quietMs;
      const quietAnchorMs = quietMs !== null ? fetchedAt - Math.max(0, quietMs) : null;

      const workingOnCount = safeArray(merged.workingOn).length;
      const queuedCount = safeArray(merged.queued).length;
      const landedTodayCount = safeArray(merged.landedToday).length;
      merged.workingOnCount = workingOnCount;
      merged.queuedCount = queuedCount;
      merged.landedTodayCount = landedTodayCount;

      const matchingAsks = sessionKey ? asksByKey.get(sessionKey) || [] : [];
      const needsYouCount = Math.max(
        typeof merged.needsYou === "number" ? merged.needsYou : 0,
        matchingAsks.length
      );

      const wait = parseWait(merged, laneNameSet, laneIdToName);
      const placement = classifyLane(merged, wait, heldEntry, needsYouCount);

      const goalText =
        boardInfo && boardInfo.reported !== false ? nonEmptyString(boardInfo.for) : null;
      const nowText = nonEmptyString(merged.now) || nonEmptyString(raw.now);
      const ownsText = formatTextOrList(raw.owns) || formatTextOrList(merged.goal);
      const doesNotOwnText = formatTextOrList(raw.doesNotOwn) || formatTextOrList(merged.notTheirs);

      const manifestUpdatedAtMs = parseIsoMs(merged.manifestUpdatedAt);
      const manifestAgeHours =
        typeof merged.manifestAgeHours === "number" ? merged.manifestAgeHours : null;
      const heldAtMs = parseIsoMs(heldEntry?.heldAt);

      // Compute primary age display spec
      let ageSpec;
      if (placement.colId === "working") {
        ageSpec = { kind: "time", mode: "working", sinceMs: quietAnchorMs };
      } else if (
        placement.colId === "waiting-session" ||
        placement.colId === "waiting-you" ||
        placement.colId === "blocked"
      ) {
        ageSpec = { kind: "time", mode: "waiting", sinceMs: wait.sinceMs };
      } else if (placement.colId === "parked") {
        if (heldEntry) {
          ageSpec = { kind: "time", mode: "held", sinceMs: heldAtMs };
        } else if (quietAnchorMs !== null) {
          ageSpec = { kind: "time", mode: "quiet", sinceMs: quietAnchorMs };
        } else {
          ageSpec = { kind: "static", text: effectiveState === "no session" ? "offline" : "idle" };
        }
      } else {
        ageSpec = { kind: "static", text: `${landedTodayCount} landed` };
      }

      const card = {
        key: `lane:${id}`,
        kind: "lane",
        id,
        name,
        displayName: name,
        tab,
        sessionKey,
        isHeld: Boolean(heldEntry),
        colId: placement.colId,
        reason: placement.reason,
        reasonTone: placement.reasonTone,
        stale: merged.stale === true,
        staleLimitMin,
        manifestUpdatedAtMs,
        manifestAgeHours,
        goalText,
        nowText,
        ownsText,
        doesNotOwnText,
        wait,
        ageSpec,
        waitSinceMs: wait.sinceMs,
        workingOnCount,
        queuedCount,
        landedTodayCount,
        asksCount: needsYouCount,
        orderIndex: idx,
        isLane: true,
      };

      // Signature excludes moving quietAnchorMs so unchanged cards do not re-render on quiet ticks
      card.sig = JSON.stringify({
        kind: card.kind,
        name: card.name,
        tab: card.tab,
        sessionKey: card.sessionKey,
        isHeld: card.isHeld,
        colId: card.colId,
        reason: card.reason,
        stale: card.stale,
        staleLimitMin: card.staleLimitMin,
        manifestUpdatedAtMs: card.manifestUpdatedAtMs,
        manifestAgeHours: card.manifestAgeHours,
        goalText: card.goalText,
        nowText: card.nowText,
        ownsText: card.ownsText,
        doesNotOwnText: card.doesNotOwnText,
        wait: card.wait,
        ageMode: card.ageSpec.kind === "static" ? card.ageSpec.text : card.ageSpec.mode,
        ageHasSince: card.ageSpec.kind === "time" ? Number.isFinite(card.ageSpec.sinceMs) : true,
        workingOnCount: card.workingOnCount,
        queuedCount: card.queuedCount,
        landedTodayCount: card.landedTodayCount,
        asksCount: card.asksCount,
      });

      colBuckets.get(placement.colId).push(card);
    });

    // Other sessions
    safeArray(safeState.otherSessions).forEach((sess, idx) => {
      if (!sess || typeof sess !== "object") return;
      const sessionKey = nonEmptyString(sess.sessionKey);
      const sessionName = nonEmptyString(sess.session) || "session";
      const tab = nonEmptyString(sess.tab);
      const key = sessionKey ? `session:${sessionKey}` : `session:${sessionName}:${tab || idx}`;
      const heldEntry = sessionKey ? heldByKey.get(sessionKey) || null : null;
      const asks = sessionKey ? asksByKey.get(sessionKey) || [] : [];
      const quietMs = typeof sess.quietMs === "number" ? sess.quietMs : null;
      const quietAnchorMs = quietMs !== null ? fetchedAt - Math.max(0, quietMs) : null;
      const heldAtMs = parseIsoMs(heldEntry?.heldAt);

      const placement = classifyOtherSession(sess, heldEntry, asks, quietAnchorMs);

      const firstAsk = asks[0] || null;
      const earliestAskMs = asks.reduce((min, a) => {
        const ms = parseIsoMs(a?.since);
        if (ms === null) return min;
        return min === null ? ms : Math.min(min, ms);
      }, null);

      let ageSpec;
      if (placement.colId === "working") {
        ageSpec = { kind: "time", mode: "working", sinceMs: quietAnchorMs };
      } else if (placement.colId === "waiting-you") {
        ageSpec = { kind: "time", mode: "waiting", sinceMs: earliestAskMs };
      } else if (heldEntry) {
        ageSpec = { kind: "time", mode: "held", sinceMs: heldAtMs };
      } else if (quietAnchorMs !== null) {
        ageSpec = { kind: "time", mode: "quiet", sinceMs: quietAnchorMs };
      } else {
        ageSpec = { kind: "static", text: "idle" };
      }

      const card = {
        key,
        kind: "other",
        name: sessionName,
        displayName: tab ? `${sessionName} (${tab})` : sessionName,
        tab,
        sessionKey,
        isHeld: Boolean(heldEntry),
        colId: placement.colId,
        reason: placement.reason,
        reasonSinceMs: placement.reasonSinceMs,
        firstQuestion: nonEmptyString(firstAsk?.question),
        asksCount: asks.length,
        asks: asks.map((a) => ({
          question: nonEmptyString(a?.question),
          sinceMs: parseIsoMs(a?.since),
        })),
        ageSpec,
        waitSinceMs: earliestAskMs,
        orderIndex: idx,
        isLane: false,
      };

      card.sig = JSON.stringify({
        kind: card.kind,
        name: card.name,
        tab: card.tab,
        sessionKey: card.sessionKey,
        isHeld: card.isHeld,
        colId: card.colId,
        reason: card.reasonSinceMs ? "quiet-dynamic" : card.reason,
        firstQuestion: card.firstQuestion,
        asksCount: card.asksCount,
        ageMode: card.ageSpec.kind === "static" ? card.ageSpec.text : card.ageSpec.mode,
      });

      colBuckets.get(placement.colId).push(card);
    });

    // Sort cards inside each column
    for (const col of COLUMNS) {
      const cards = colBuckets.get(col.id);
      if (col.sortByWait) {
        cards.sort((a, b) => {
          const aHas = Number.isFinite(a.waitSinceMs);
          const bHas = Number.isFinite(b.waitSinceMs);
          if (aHas && bHas && a.waitSinceMs !== b.waitSinceMs) {
            return a.waitSinceMs - b.waitSinceMs; // longest wait (earliest timestamp) first
          }
          if (aHas !== bHas) return aHas ? -1 : 1;
          if (a.isLane !== b.isLane) return a.isLane ? -1 : 1;
          return a.orderIndex - b.orderIndex;
        });
      } else {
        cards.sort((a, b) => {
          if (a.isLane !== b.isLane) return a.isLane ? -1 : 1;
          if (!a.isLane && col.id === "parked" && a.isHeld !== b.isHeld) {
            return a.isHeld ? -1 : 1;
          }
          return a.orderIndex - b.orderIndex;
        });
      }
    }

    return {
      generatedAtMs: parseIsoMs(safeState.generatedAt),
      laneNameSet,
      laneIdToName,
      colBuckets,
      release: buildReleaseModel(safeState, laneNameSet),
      openQuestions: buildQuestionsModel(safeState),
      timeline: buildTimelineModel(safeState, laneIdToName),
    };
  }

  function formatTextOrList(val) {
    if (typeof val === "string") return nonEmptyString(val);
    if (Array.isArray(val)) {
      const items = val.map((x) => nonEmptyString(String(x ?? ""))).filter(Boolean);
      return items.length > 0 ? items.join(", ") : null;
    }
    return null;
  }

  function buildReleaseModel(state, laneNameSet) {
    const checklist = state.board?.releaseChecklist;
    const reportRelease = state.boardReport?.release;
    const releaseObj = state.board?.release;

    const checklistReported = checklist && typeof checklist === "object" && checklist.reported !== false;
    const reportReported = reportRelease && typeof reportRelease === "object" && reportRelease.reported !== false;

    let steps = null;
    if (checklistReported && Array.isArray(checklist.steps)) {
      steps = checklist.steps;
    } else if (reportReported && Array.isArray(reportRelease.entries)) {
      steps = reportRelease.entries;
    }

    const validTones = new Set(["red", "amber", "green", "gray", "blue"]);
    let pillLabel = null;
    let pillTone = "gray";
    let pillNotReported = false;

    if (checklistReported) {
      pillLabel = nonEmptyString(checklist.label) || nonEmptyString(checklist.status);
      const tone = nonEmptyString(checklist.tone);
      if (tone && validTones.has(tone)) {
        pillTone = tone;
      } else if (steps) {
        const remaining = steps.filter((s) => !s?.done).length;
        pillTone = remaining > 0 ? "amber" : "green";
      }
      if (!pillLabel) pillNotReported = true;
    } else if (steps) {
      const remaining = steps.filter((s) => !s?.done).length;
      pillLabel = remaining > 0 ? "In progress" : "Ready";
      pillTone = remaining > 0 ? "amber" : "green";
    } else if (nonEmptyString(releaseObj?.state)) {
      // Fall back to board.release.state ONLY when checklist is not reported, labelled clearly as last release
      pillLabel = `Last release: ${releaseObj.state.trim()}`;
      const light = nonEmptyString(releaseObj.light);
      pillTone = light && validTones.has(light) ? light : "gray";
    } else {
      pillNotReported = true;
    }

    const doneCount = steps ? steps.filter((s) => Boolean(s && s.done)).length : null;
    const totalCount = steps ? steps.length : null;
    const firstNotDoneIdx = steps ? steps.findIndex((s) => !(s && s.done)) : -1;

    const lastShipped = releaseObj?.lastShipped && typeof releaseObj.lastShipped === "object"
      ? {
          name: nonEmptyString(releaseObj.lastShipped.name),
          atMs: parseIsoMs(releaseObj.lastShipped.at),
          ageHours:
            typeof releaseObj.lastShipped.ageHours === "number"
              ? releaseObj.lastShipped.ageHours
              : null,
          url: safeHttpUrl(releaseObj.lastShipped.url),
        }
      : null;

    const normalizedSteps = steps
      ? steps.map((s, idx) => {
          const owner = nonEmptyString(s?.owner);
          return {
            done: Boolean(s && s.done),
            isNext: idx === firstNotDoneIdx,
            text: nonEmptyString(s?.text),
            owner,
            ownerIsLane: Boolean(owner && laneNameSet.has(owner)),
          };
        })
      : null;

    const nextStep =
      normalizedSteps && firstNotDoneIdx >= 0 ? normalizedSteps[firstNotDoneIdx] : null;

    return {
      pillLabel,
      pillTone,
      pillNotReported,
      doneCount,
      totalCount,
      lastShipped,
      steps: normalizedSteps,
      nextStep,
      sig: JSON.stringify({
        pillLabel,
        pillTone,
        pillNotReported,
        doneCount,
        totalCount,
        lastShipped,
        normalizedSteps,
      }),
    };
  }

  function buildQuestionsModel(state) {
    const ny = state.boardReport?.needsYou;
    if (!ny || typeof ny !== "object" || ny.reported === false) {
      return { reported: false, entries: [], sig: "unreported" };
    }
    const entries = safeArray(ny.entries).map((e) => ({
      question: nonEmptyString(e?.question),
      unblocks: nonEmptyString(e?.unblocks),
      askedMs: parseIsoMs(e?.asked),
    }));
    return {
      reported: true,
      entries,
      sig: JSON.stringify(entries),
    };
  }

  function buildTimelineModel(state, laneIdToName) {
    const tl = state.board?.timeline;
    if (!tl || !Array.isArray(tl.entries)) {
      return { reported: false, total: 0, entries: [], sig: "unreported" };
    }
    const entries = tl.entries.slice(0, TIMELINE_EXPANDED_LIMIT).map((e) => {
      const laneRaw = nonEmptyString(e?.lane);
      const laneName = laneRaw
        ? laneIdToName.get(laneRaw.toLowerCase()) || laneRaw.toUpperCase()
        : null;
      return {
        kind: nonEmptyString(e?.kind) || "event",
        atMs: parseIsoMs(e?.at),
        title: nonEmptyString(e?.title),
        laneName,
        url: safeHttpUrl(e?.url),
      };
    });
    return {
      reported: true,
      total: tl.entries.length,
      entries,
      sig: JSON.stringify({ total: tl.entries.length, entries }),
    };
  }

  // ---------- Highlighting lane from Release bar ----------

  function setLaneHighlight(laneName, on) {
    if (activeHighlightLane && activeHighlightLane !== laneName) {
      applyHighlightClass(activeHighlightLane, false);
    }
    activeHighlightLane = on ? laneName : null;
    applyHighlightClass(laneName, on);
  }

  function applyHighlightClass(laneName, on) {
    for (const entry of cardRegistry.values()) {
      if (entry.isLane && entry.laneName === laneName) {
        entry.el.classList.toggle("is-highlighted", on);
      }
    }
  }

  // ---------- Rendering: Release bar ----------

  function renderReleaseBar(rel) {
    if (rel.sig === lastReleaseSig) return;
    lastReleaseSig = rel.sig;

    // Pill
    dom.releasePill.dataset.tone = rel.pillTone;
    clearChildren(dom.releasePill);
    if (rel.pillNotReported) {
      dom.releasePill.appendChild(notReportedEl());
    } else {
      dom.releasePill.textContent = rel.pillLabel;
    }

    // Progress
    clearChildren(dom.releaseProgress);
    if (rel.doneCount !== null && rel.totalCount !== null) {
      dom.releaseProgress.textContent = `${rel.doneCount} of ${rel.totalCount} steps`;
    } else {
      dom.releaseProgress.appendChild(notReportedEl());
    }

    // Last shipped
    clearChildren(dom.releaseLastShipped);
    dom.releaseLastShipped.appendChild(el("span", null, "Last shipped"));
    if (rel.lastShipped && rel.lastShipped.name) {
      if (rel.lastShipped.url) {
        const link = el("a", null, rel.lastShipped.name);
        link.href = rel.lastShipped.url;
        link.target = "_blank";
        link.rel = "noopener noreferrer";
        dom.releaseLastShipped.appendChild(link);
      } else {
        dom.releaseLastShipped.appendChild(el("span", null, rel.lastShipped.name));
      }
      if (rel.lastShipped.atMs !== null) {
        dom.releaseLastShipped.appendChild(el("span", null, "·"));
        dom.releaseLastShipped.appendChild(
          makeTickingTime(rel.lastShipped.atMs, "ago", "tabular")
        );
      } else if (rel.lastShipped.ageHours !== null) {
        dom.releaseLastShipped.appendChild(el("span", null, "·"));
        dom.releaseLastShipped.appendChild(
          el("span", "tabular", `${Math.floor(rel.lastShipped.ageHours)} h ago`)
        );
      }
    } else {
      dom.releaseLastShipped.appendChild(notReportedEl());
    }

    // Steps track
    clearChildren(dom.releaseSteps);
    if (!rel.steps || rel.steps.length === 0) {
      dom.releaseSteps.appendChild(notReportedEl());
    } else {
      for (const step of rel.steps) {
        const seg = el("div", "release-step");
        seg.setAttribute("role", "listitem");
        seg.dataset.state = step.done ? "done" : step.isNext ? "next" : "pending";
        seg.dataset.tone = rel.pillTone;

        const textEl = el("div", "release-step-text");
        if (step.text) {
          textEl.textContent = step.text;
          textEl.title = step.text;
        } else {
          textEl.appendChild(notReportedEl());
        }
        seg.appendChild(textEl);

        const ownerRow = el("div", "release-step-owner");
        if (step.ownerIsLane) {
          seg.classList.add("has-lane-owner");
          seg.tabIndex = 0;
          seg.setAttribute("aria-label", `${step.text || "Step"}, owner ${step.owner}`);
          ownerRow.appendChild(makeLaneChip(step.owner, false));
          seg.addEventListener("mouseenter", () => setLaneHighlight(step.owner, true));
          seg.addEventListener("mouseleave", () => setLaneHighlight(step.owner, false));
          seg.addEventListener("focus", () => setLaneHighlight(step.owner, true));
          seg.addEventListener("blur", () => setLaneHighlight(step.owner, false));
        } else if (step.owner) {
          const span = el("span", "release-step-owner-text", step.owner);
          span.title = step.owner;
          ownerRow.appendChild(span);
        } else {
          ownerRow.appendChild(el("span", "not-reported", "no owner"));
        }
        seg.appendChild(ownerRow);
        dom.releaseSteps.appendChild(seg);
      }
    }

    // Row 3: Next step summary
    clearChildren(dom.releaseNext);
    if (rel.nextStep) {
      dom.releaseNext.hidden = false;
      dom.releaseNext.appendChild(el("span", "release-next-label", "Next:"));
      dom.releaseNext.appendChild(
        rel.nextStep.text ? el("span", null, rel.nextStep.text) : notReportedEl()
      );
      dom.releaseNext.appendChild(el("span", null, "·"));
      if (rel.nextStep.ownerIsLane) {
        dom.releaseNext.appendChild(makeLaneChip(rel.nextStep.owner, false));
      } else if (rel.nextStep.owner) {
        dom.releaseNext.appendChild(el("span", null, rel.nextStep.owner));
      } else {
        dom.releaseNext.appendChild(el("span", "not-reported", "no owner"));
      }
    } else {
      dom.releaseNext.hidden = true;
    }
  }

  // ---------- Rendering: Cards ----------

  function buildWaitValueNode(wait) {
    if (wait.kind === "unknown") {
      return notReportedEl();
    }
    if (wait.kind === "none") {
      return el("span", "wait-none", "Nothing declared");
    }

    const wrap = el("div", "wait-line");
    if (wait.text) wrap.title = wait.text;

    if (wait.kind === "session") {
      for (const target of wait.targets) {
        wrap.appendChild(makeLaneChip(target, false));
      }
      const rest = stripTargetPrefix(wait.text, wait.targets);
      if (rest) {
        wrap.appendChild(el("span", "wait-text", rest));
      }
    } else if (wait.kind === "you") {
      wrap.appendChild(el("span", "you-chip", "You"));
      if (wait.text) {
        wrap.appendChild(el("span", "wait-text", wait.text));
      }
    } else if (wait.kind === "external") {
      const marker = el("span", "stop-marker");
      marker.setAttribute("aria-hidden", "true");
      wrap.appendChild(marker);
      if (wait.text) {
        wrap.appendChild(el("span", "wait-text", wait.text));
      }
    }
    return wrap;
  }

  function populateLaneCard(article, card, movedFromTitle) {
    clearChildren(article);
    article.className = "card card--lane";
    article.dataset.cardKey = card.key;
    article.dataset.laneName = card.name;
    if (card.stale) article.classList.add("is-stale");
    if (movedFromTitle) article.classList.add("is-moved");
    if (activeHighlightLane === card.name) article.classList.add("is-highlighted");

    const dimmable = el("div", "card-dimmable");

    // Head
    const head = el("div", "card-head");
    const avatar = el("span", "avatar", monogramText(card.name));
    avatar.style.backgroundColor = laneColor(card.name);
    avatar.setAttribute("aria-hidden", "true");
    head.appendChild(avatar);

    const ident = el("div", "card-identity");
    const nameEl = el("div", "card-name", card.name);
    nameEl.title = card.name;
    ident.appendChild(nameEl);

    const tabEl = el("div", "card-tab");
    if (card.tab) {
      tabEl.textContent = card.tab;
      tabEl.title = card.tab;
    } else {
      tabEl.appendChild(notReportedEl());
    }
    ident.appendChild(tabEl);
    head.appendChild(ident);

    if (card.ageSpec.kind === "time") {
      const timeEl = makeTickingTime(
        card.ageSpec.sinceMs,
        card.ageSpec.mode,
        "card-age tabular"
      );
      timeEl.dataset.role = "primary-age";
      head.appendChild(timeEl);
    } else {
      const ageEl = el("span", "card-age tabular", card.ageSpec.text);
      ageEl.dataset.role = "primary-age";
      head.appendChild(ageEl);
    }
    dimmable.appendChild(head);

    // Tags (column reason + moved-from)
    const tags = el("div", "card-tags");
    tags.dataset.role = "card-tags";
    if (card.reason && (card.colId === "blocked" || card.colId === "parked")) {
      const reasonTag = el("span", `tag tag--reason-${card.reasonTone || "parked"}`, card.reason);
      reasonTag.title = card.reason;
      tags.appendChild(reasonTag);
    }
    if (movedFromTitle) {
      const movedTag = el("span", "tag tag--moved", `from ${movedFromTitle}`);
      movedTag.dataset.role = "moved-tag";
      tags.appendChild(movedTag);
    }
    dimmable.appendChild(tags);

    // Fields: GOAL, NOW, WAITS
    const fields = el("div", "card-fields");

    // GOAL
    const goalRow = el("div", "field-row");
    goalRow.appendChild(el("span", "field-label", "Goal"));
    const goalVal = el("div", "field-value clamp-2");
    if (card.goalText) {
      goalVal.textContent = card.goalText;
      goalVal.title = card.goalText;
    } else {
      goalVal.appendChild(notReportedEl());
    }
    goalRow.appendChild(goalVal);
    fields.appendChild(goalRow);

    // NOW
    const nowRow = el("div", "field-row");
    nowRow.appendChild(el("span", "field-label", "Now"));
    const nowVal = el("div", "field-value clamp-1");
    if (card.nowText) {
      nowVal.textContent = card.nowText;
      nowVal.title = card.nowText;
    } else {
      nowVal.appendChild(notReportedEl());
    }
    nowRow.appendChild(nowVal);
    fields.appendChild(nowRow);

    // WAITS
    const waitsRow = el("div", "field-row");
    if (card.colId === "working" && card.wait.kind !== "none" && card.wait.kind !== "unknown") {
      waitsRow.classList.add("is-muted");
    }
    waitsRow.appendChild(el("span", "field-label", "Waits"));
    const waitsVal = el("div", "field-value");
    waitsVal.appendChild(buildWaitValueNode(card.wait));
    waitsRow.appendChild(waitsVal);
    fields.appendChild(waitsRow);

    dimmable.appendChild(fields);

    // Inline details drawer
    const isExpanded = expandedKeys.has(card.key);
    const details = el("div", "card-details");
    details.hidden = !isExpanded;
    details.dataset.role = "details-panel";

    details.appendChild(makeDetailBlock("Full goal", card.goalText));
    details.appendChild(makeDetailBlock("Owns", card.ownsText));
    details.appendChild(makeDetailBlock("Does not own", card.doesNotOwnText));

    const countsBlock = el("div", "detail-block");
    countsBlock.appendChild(el("div", "detail-heading", "Activity"));
    const countsRow = el("div", "detail-counts tabular");
    countsRow.appendChild(makeCountChip("Working on", card.workingOnCount));
    countsRow.appendChild(makeCountChip("Queued", card.queuedCount));
    countsRow.appendChild(makeCountChip("Landed today", card.landedTodayCount));
    countsBlock.appendChild(countsRow);
    details.appendChild(countsBlock);

    // Full wait text & since time (Paris HH:MM)
    const waitDetail = el("div", "detail-block");
    waitDetail.appendChild(el("div", "detail-heading", "Wait details"));
    const waitDetailText = el("div", "detail-text");
    if (card.wait.kind === "unknown") {
      waitDetailText.appendChild(notReportedEl());
    } else if (card.wait.kind === "none") {
      waitDetailText.textContent = "Nothing declared";
    } else {
      waitDetailText.appendChild(el("span", null, card.wait.text));
      waitDetailText.appendChild(el("span", "meta-muted", " · since "));
      if (card.wait.sinceMs !== null) {
        waitDetailText.appendChild(
          el("span", "tabular", formatParisShort(card.wait.sinceMs))
        );
      } else {
        waitDetailText.appendChild(notReportedEl());
      }
    }
    waitDetail.appendChild(waitDetailText);
    details.appendChild(waitDetail);

    // Status note updated time
    const noteDetail = el("div", "detail-block");
    noteDetail.appendChild(el("div", "detail-heading", "Status note updated"));
    const noteDetailText = el("div", "detail-text tabular");
    if (card.manifestUpdatedAtMs !== null) {
      noteDetailText.appendChild(
        el("span", null, `${formatParisShort(card.manifestUpdatedAtMs)} (`)
      );
      noteDetailText.appendChild(makeTickingTime(card.manifestUpdatedAtMs, "ago", "tabular"));
      noteDetailText.appendChild(el("span", null, ")"));
    } else if (card.manifestAgeHours !== null) {
      noteDetailText.textContent = `${card.manifestAgeHours.toFixed(1)} h ago`;
    } else {
      noteDetailText.appendChild(notReportedEl());
    }
    noteDetail.appendChild(noteDetailText);
    details.appendChild(noteDetail);

    dimmable.appendChild(details);

    // Footer
    const footer = el("div", "card-footer");
    const badges = el("div", "card-badges");
    if (card.landedTodayCount > 0) {
      badges.appendChild(
        el("span", "badge badge--landed tabular", `${card.landedTodayCount} landed today`)
      );
    }
    if (card.asksCount > 0) {
      badges.appendChild(
        el(
          "span",
          "badge badge--asks tabular",
          `${card.asksCount} ${card.asksCount === 1 ? "ask" : "asks"}`
        )
      );
    }
    footer.appendChild(badges);

    const actions = el("div", "card-actions");
    if (card.sessionKey) {
      const holdBtn = el("button", "btn btn-subtle", card.isHeld ? "Resume" : "Park");
      holdBtn.type = "button";
      holdBtn.dataset.holdKey = card.sessionKey;
      holdBtn.disabled = pendingActionKeys.has(card.sessionKey);
      holdBtn.addEventListener("click", (ev) => {
        ev.stopPropagation();
        toggleHold(card.sessionKey, !card.isHeld, holdBtn);
      });
      actions.appendChild(holdBtn);
    }

    const detailsBtn = el("button", "btn btn-subtle", isExpanded ? "Hide" : "Details");
    detailsBtn.type = "button";
    detailsBtn.setAttribute("aria-expanded", String(isExpanded));
    detailsBtn.dataset.role = "details-btn";
    detailsBtn.addEventListener("click", (ev) => {
      ev.stopPropagation();
      toggleCardExpanded(card.key, article);
    });
    actions.appendChild(detailsBtn);

    footer.appendChild(actions);
    dimmable.appendChild(footer);

    article.appendChild(dimmable);

    // Stale banner: direct child of article so it stays at full contrast
    if (card.stale) {
      const staleBox = el("div", "card-stale");
      if (card.manifestUpdatedAtMs !== null) {
        staleBox.appendChild(
          makeTickingTime(card.manifestUpdatedAtMs, "stale", "tabular", card.staleLimitMin)
        );
      } else if (card.manifestAgeHours !== null) {
        staleBox.textContent = `Stale: status note last updated ${card.manifestAgeHours.toFixed(1)} h ago (limit ${card.staleLimitMin} min)`;
      } else {
        staleBox.textContent = `Stale: status note outdated (reason not reported)`;
      }
      article.appendChild(staleBox);
    }
  }

  function makeDetailBlock(heading, text) {
    const block = el("div", "detail-block");
    block.appendChild(el("div", "detail-heading", heading));
    const val = el("div", "detail-text");
    if (text) {
      val.textContent = text;
    } else {
      val.appendChild(notReportedEl());
    }
    block.appendChild(val);
    return block;
  }

  function makeCountChip(label, count) {
    const span = el("span", null);
    span.appendChild(el("span", null, `${label}: `));
    span.appendChild(el("strong", null, String(count)));
    return span;
  }

  function populateOtherCard(article, card, movedFromTitle) {
    clearChildren(article);
    article.className = "card card--other";
    article.dataset.cardKey = card.key;
    if (movedFromTitle) article.classList.add("is-moved");

    // Head
    const head = el("div", "card-head");
    const avatar = el("span", "avatar avatar--other", monogramText(card.name));
    avatar.setAttribute("aria-hidden", "true");
    head.appendChild(avatar);

    const ident = el("div", "card-identity");
    const nameEl = el("div", "card-name", card.name);
    nameEl.title = card.name;
    ident.appendChild(nameEl);

    const tabEl = el("div", "card-tab");
    if (card.tab) {
      tabEl.textContent = card.tab;
      tabEl.title = card.tab;
    } else {
      tabEl.appendChild(notReportedEl());
    }
    ident.appendChild(tabEl);
    head.appendChild(ident);

    if (card.ageSpec.kind === "time") {
      const timeEl = makeTickingTime(
        card.ageSpec.sinceMs,
        card.ageSpec.mode,
        "card-age tabular"
      );
      timeEl.dataset.role = "primary-age";
      head.appendChild(timeEl);
    } else {
      const ageEl = el("span", "card-age tabular", card.ageSpec.text);
      ageEl.dataset.role = "primary-age";
      head.appendChild(ageEl);
    }
    article.appendChild(head);

    // Tags (reason + moved)
    const tags = el("div", "card-tags");
    tags.dataset.role = "card-tags";
    if (card.reason) {
      if (card.reasonSinceMs !== null) {
        const tagEl = el("span", "tag tag--reason-parked");
        const t = makeTickingTime(card.reasonSinceMs, "quiet-reason", "tabular");
        t.dataset.role = "reason-age";
        tagEl.appendChild(t);
        tags.appendChild(tagEl);
      } else {
        const tagEl = el("span", "tag tag--reason-parked", card.reason);
        tagEl.title = card.reason;
        tags.appendChild(tagEl);
      }
    }
    if (movedFromTitle) {
      const movedTag = el("span", "tag tag--moved", `from ${movedFromTitle}`);
      movedTag.dataset.role = "moved-tag";
      tags.appendChild(movedTag);
    }
    article.appendChild(tags);

    // Waiting on you: show first question
    if (card.colId === "waiting-you") {
      const qEl = el("div", "other-question clamp-2");
      if (card.firstQuestion) {
        qEl.textContent = card.firstQuestion;
        qEl.title = card.firstQuestion;
      } else {
        qEl.appendChild(notReportedEl());
      }
      article.appendChild(qEl);
    }

    // Footer
    const footer = el("div", "card-footer");
    const badges = el("div", "card-badges");
    if (card.asksCount > 0) {
      badges.appendChild(
        el(
          "span",
          "badge badge--asks tabular",
          `${card.asksCount} ${card.asksCount === 1 ? "ask" : "asks"}`
        )
      );
    }
    footer.appendChild(badges);

    const actions = el("div", "card-actions");
    if (card.sessionKey) {
      const holdBtn = el("button", "btn btn-subtle", card.isHeld ? "Resume" : "Park");
      holdBtn.type = "button";
      holdBtn.dataset.holdKey = card.sessionKey;
      holdBtn.disabled = pendingActionKeys.has(card.sessionKey);
      holdBtn.addEventListener("click", (ev) => {
        ev.stopPropagation();
        toggleHold(card.sessionKey, !card.isHeld, holdBtn);
      });
      actions.appendChild(holdBtn);
    }
    footer.appendChild(actions);
    article.appendChild(footer);
  }

  function createCardElement(card) {
    const article = document.createElement("article");
    if (card.kind === "lane") {
      article.addEventListener("click", (ev) => {
        if (ev.target.closest("button, a")) return;
        const selection = window.getSelection();
        if (selection && selection.toString().length > 0) return;
        toggleCardExpanded(card.key, article);
      });
      populateLaneCard(article, card, null);
    } else {
      populateOtherCard(article, card, null);
    }
    return article;
  }

  function syncCardTimesInPlace(article, card) {
    const primary = article.querySelector('[data-role="primary-age"]');
    if (primary && primary.tagName === "TIME" && card.ageSpec.kind === "time") {
      if (Number.isFinite(card.ageSpec.sinceMs)) {
        primary.dataset.since = String(card.ageSpec.sinceMs);
        primary.dataset.ageMode = card.ageSpec.mode;
        primary.dateTime = new Date(card.ageSpec.sinceMs).toISOString();
      }
    }
    if (card.kind === "other" && card.reasonSinceMs !== null) {
      const reasonAge = article.querySelector('[data-role="reason-age"]');
      if (reasonAge && reasonAge.tagName === "TIME") {
        reasonAge.dataset.since = String(card.reasonSinceMs);
        reasonAge.dateTime = new Date(card.reasonSinceMs).toISOString();
      }
    }
  }

  function toggleCardExpanded(key, article) {
    const nowExpanded = !expandedKeys.has(key);
    if (nowExpanded) expandedKeys.add(key);
    else expandedKeys.delete(key);

    const panel = article.querySelector('[data-role="details-panel"]');
    const btn = article.querySelector('[data-role="details-btn"]');
    if (panel) panel.hidden = !nowExpanded;
    if (btn) {
      btn.setAttribute("aria-expanded", String(nowExpanded));
      btn.textContent = nowExpanded ? "Hide" : "Details";
    }
  }

  // ---------- Rendering: Column extras ----------

  function renderWaitingYouExtras(questions) {
    const container = dom.cols.get("waiting-you").extra;
    if (questions.sig === lastQuestionsSig) {
      return !questions.reported || questions.entries.length > 0;
    }
    lastQuestionsSig = questions.sig;
    clearChildren(container);

    if (!questions.reported) {
      container.hidden = false;
      container.appendChild(el("h3", "extra-heading", "Open questions"));
      container.appendChild(notReportedEl());
      return true;
    }

    if (questions.entries.length === 0) {
      container.hidden = true;
      return false;
    }

    container.hidden = false;
    container.appendChild(
      el("h3", "extra-heading tabular", `Open questions · ${questions.entries.length}`)
    );

    for (const q of questions.entries) {
      const box = el("div", "question-card");

      const qText = el("div", "question-text clamp-2");
      if (q.question) {
        qText.textContent = q.question;
        qText.title = q.question;
      } else {
        qText.appendChild(notReportedEl());
      }
      box.appendChild(qText);

      const unblocks = el("div", "question-unblocks clamp-2");
      unblocks.appendChild(el("span", null, "Unblocks: "));
      if (q.unblocks) {
        unblocks.appendChild(el("span", null, q.unblocks));
        unblocks.title = `Unblocks: ${q.unblocks}`;
      } else {
        unblocks.appendChild(notReportedEl());
      }
      box.appendChild(unblocks);

      const age = makeTickingTime(q.askedMs, "ago", "question-age tabular");
      box.appendChild(age);

      container.appendChild(box);
    }
    return true;
  }

  function renderParkedToggle(parkedCards) {
    const container = dom.cols.get("parked").extra;
    clearChildren(container);

    const hiddenCount = Math.max(0, parkedCards.length - PARKED_INITIAL_LIMIT);
    if (hiddenCount === 0) {
      container.hidden = true;
      return;
    }

    container.hidden = false;
    const btn = el(
      "button",
      "btn btn-expand",
      parkedExpanded ? "Show fewer" : `+${hiddenCount} more`
    );
    btn.type = "button";
    btn.setAttribute("aria-expanded", String(parkedExpanded));
    btn.addEventListener("click", () => {
      parkedExpanded = !parkedExpanded;
      applyParkedVisibility(parkedCards);
      renderParkedToggle(parkedCards);
    });
    container.appendChild(btn);
  }

  function applyParkedVisibility(parkedCards) {
    parkedCards.forEach((card, idx) => {
      const entry = cardRegistry.get(card.key);
      if (!entry) return;
      entry.el.hidden = !parkedExpanded && idx >= PARKED_INITIAL_LIMIT;
    });
  }

  function renderDoneTimeline(timeline, force) {
    const container = dom.cols.get("done").extra;
    if (!force && timeline.sig === lastTimelineSig) {
      return !timeline.reported || timeline.entries.length > 0;
    }
    lastTimelineSig = timeline.sig;
    clearChildren(container);

    if (!timeline.reported) {
      container.hidden = false;
      container.appendChild(el("h3", "extra-heading", "Landed today"));
      container.appendChild(notReportedEl());
      return true;
    }

    if (timeline.entries.length === 0) {
      container.hidden = true;
      return false;
    }

    container.hidden = false;
    container.appendChild(
      el("h3", "extra-heading tabular", `Landed today · ${timeline.total}`)
    );

    const limit = timelineExpanded ? TIMELINE_EXPANDED_LIMIT : TIMELINE_INITIAL_LIMIT;
    const shown = timeline.entries.slice(0, limit);

    const list = el("div", "timeline-list");
    for (const item of shown) {
      const row = el("div", "timeline-row");
      const top = el("div", "timeline-row-top");

      const timeSpan = el("span", "timeline-time tabular");
      if (item.atMs !== null) {
        timeSpan.textContent = formatParisShort(item.atMs);
      } else {
        timeSpan.appendChild(notReportedEl());
      }
      top.appendChild(timeSpan);

      if (item.laneName) {
        top.appendChild(makeLaneChip(item.laneName, false));
      }
      row.appendChild(top);

      const titleDiv = el("div", "timeline-title clamp-2");
      if (item.title) {
        titleDiv.title = item.title;
        if (item.url) {
          const link = el("a", null, item.title);
          link.href = item.url;
          link.target = "_blank";
          link.rel = "noopener noreferrer";
          titleDiv.appendChild(link);
        } else {
          titleDiv.textContent = item.title;
        }
      } else {
        titleDiv.appendChild(notReportedEl());
      }
      row.appendChild(titleDiv);
      list.appendChild(row);
    }
    container.appendChild(list);

    const revealableTotal = Math.min(timeline.total, TIMELINE_EXPANDED_LIMIT);
    const remaining = Math.max(0, revealableTotal - TIMELINE_INITIAL_LIMIT);
    if (remaining > 0) {
      const label = timelineExpanded
        ? timeline.total > TIMELINE_EXPANDED_LIMIT
          ? `Show fewer (showing ${revealableTotal} of ${timeline.total})`
          : "Show fewer"
        : `+${remaining} more`;
      const btn = el("button", "btn btn-expand", label);
      btn.type = "button";
      btn.setAttribute("aria-expanded", String(timelineExpanded));
      btn.addEventListener("click", () => {
        timelineExpanded = !timelineExpanded;
        renderDoneTimeline(timeline, true);
      });
      container.appendChild(btn);
    }
    return true;
  }

  // ---------- Notices & Header ----------

  function renderHeaderAndNotices() {
    const now = Date.now();
    if (lastGoodGeneratedAtMs !== null) {
      dom.updatedAt.textContent = `Updated ${formatParisFull(lastGoodGeneratedAtMs)}`;
    } else if (latestFetchedAt > 0) {
      dom.updatedAt.textContent = `Updated ${formatParisFull(latestFetchedAt)}`;
    } else {
      dom.updatedAt.textContent = "Updated --:--:--";
    }

    const notices = [];
    if (lastError) {
      const timeRef = lastGoodGeneratedAtMs ?? (latestFetchedAt || null);
      const suffix = timeRef ? ` (showing data from ${formatParisShort(timeRef)})` : "";
      notices.push({
        level: "error",
        text: `Cannot reach the board: ${lastError}${suffix}`,
      });
    }

    const isSnapshotOld =
      lastGoodGeneratedAtMs !== null && now - lastGoodGeneratedAtMs > STALE_SNAPSHOT_MS;
    if (isSnapshotOld) {
      notices.push({
        level: "warn",
        text: `Snapshot from ${formatParisShort(lastGoodGeneratedAtMs)}, ${formatDuration(now - lastGoodGeneratedAtMs)} ago`,
      });
    }

    if (lastError) {
      dom.liveDot.dataset.state = "error";
    } else if (isSnapshotOld) {
      dom.liveDot.dataset.state = "stale";
    } else {
      dom.liveDot.dataset.state = "live";
    }

    clearChildren(dom.noticeStrip);
    if (notices.length === 0) {
      dom.noticeStrip.hidden = true;
    } else {
      dom.noticeStrip.hidden = false;
      for (const n of notices) {
        const item = el("div", "notice-item");
        item.dataset.level = n.level;
        const marker = el("span", "notice-marker");
        marker.setAttribute("aria-hidden", "true");
        item.appendChild(marker);
        item.appendChild(el("span", null, n.text));
        dom.noticeStrip.appendChild(item);
      }
    }
  }

  // ---------- Toasts & Move tracking ----------

  function showToast(message) {
    const toast = el("div", "toast", message);
    dom.toastRegion.appendChild(toast);

    window.setTimeout(() => {
      toast.classList.add("is-leaving");
      window.setTimeout(() => {
        if (toast.parentNode) toast.parentNode.removeChild(toast);
      }, 240);
    }, TOAST_DURATION_MS);
  }

  function clearMovedState(entry) {
    if (entry.movedTimer) {
      window.clearTimeout(entry.movedTimer);
      entry.movedTimer = null;
    }
    entry.movedUntil = 0;
    entry.prevColTitle = null;
    entry.el.classList.remove("is-moved");
    const movedTag = entry.el.querySelector('[data-role="moved-tag"]');
    if (movedTag && movedTag.parentNode) {
      movedTag.parentNode.removeChild(movedTag);
    }
  }

  function markCardMoved(entry, fromTitle) {
    if (entry.movedTimer) {
      window.clearTimeout(entry.movedTimer);
    }
    entry.prevColTitle = fromTitle;
    entry.movedUntil = Date.now() + MOVED_HIGHLIGHT_MS;
    entry.el.classList.add("is-moved");

    const tags = entry.el.querySelector('[data-role="card-tags"]');
    if (tags) {
      let tag = tags.querySelector('[data-role="moved-tag"]');
      if (!tag) {
        tag = el("span", "tag tag--moved");
        tag.dataset.role = "moved-tag";
        tags.appendChild(tag);
      }
      tag.textContent = `from ${fromTitle}`;
    }

    entry.movedTimer = window.setTimeout(() => {
      clearMovedState(entry);
    }, MOVED_HIGHLIGHT_MS);
  }

  // ---------- Main Render with FLIP ----------

  function render(state, fetchedAt) {
    const vm = buildViewModel(state, fetchedAt);
    lastGoodGeneratedAtMs = vm.generatedAtMs;

    renderHeaderAndNotices();
    renderReleaseBar(vm.release);

    // FLIP step 1: record First rects for all currently visible cards
    const firstRects = new Map();
    if (!isFirstRender) {
      for (const [key, entry] of cardRegistry.entries()) {
        if (entry.el.isConnected && !entry.el.hidden) {
          const rect = entry.el.getBoundingClientRect();
          if (rect.width > 0 && rect.height > 0) {
            firstRects.set(key, rect);
          }
        }
      }
    }

    const seenKeys = new Set();
    const moves = [];
    const newKeys = new Set();
    const now = Date.now();

    for (const col of COLUMNS) {
      const colDom = dom.cols.get(col.id);
      const cards = vm.colBuckets.get(col.id);

      // Update column count badge
      colDom.count.textContent = String(cards.length);
      colDom.count.title = `${cards.length} ${cards.length === 1 ? "session" : "sessions"} in ${col.title}`;
      // Done today is mostly event rows ("Landed today · N" below); a bare 0 next to them reads as a contradiction.
      colDom.count.style.display = col.id === "done" && cards.length === 0 ? "none" : "";

      for (let i = 0; i < cards.length; i++) {
        const card = cards[i];
        seenKeys.add(card.key);

        let entry = cardRegistry.get(card.key);
        if (!entry) {
          const cardEl = createCardElement(card);
          entry = {
            el: cardEl,
            colId: col.id,
            sig: card.sig,
            movedUntil: 0,
            prevColTitle: null,
            movedTimer: null,
            isLane: card.isLane,
            laneName: card.isLane ? card.name : null,
          };
          cardRegistry.set(card.key, entry);
          if (!isFirstRender) {
            newKeys.add(card.key);
          }
        } else {
          const moved = entry.colId !== col.id;
          let prevTitle = entry.movedUntil > now ? entry.prevColTitle : null;

          if (moved) {
            prevTitle = COL_BY_ID.get(entry.colId)?.title || entry.colId;
            moves.push({
              entry,
              name: card.displayName,
              fromTitle: prevTitle,
              toTitle: col.title,
            });
            entry.colId = col.id;
          }

          if (moved || entry.sig !== card.sig) {
            if (card.kind === "lane") {
              populateLaneCard(entry.el, card, prevTitle);
            } else {
              populateOtherCard(entry.el, card, prevTitle);
            }
            entry.sig = card.sig;
          } else {
            syncCardTimesInPlace(entry.el, card);
          }
        }

        // Parked collapse visibility
        if (col.id === "parked") {
          entry.el.hidden = !parkedExpanded && i >= PARKED_INITIAL_LIMIT;
        } else {
          entry.el.hidden = false;
        }

        // Maintain exact sorted DOM order without unnecessary re-insertions
        const desiredChild = colDom.list.children[i];
        if (desiredChild !== entry.el) {
          colDom.list.insertBefore(entry.el, desiredChild || null);
        }
      }
    }

    // Remove disappeared cards
    for (const [key, entry] of Array.from(cardRegistry.entries())) {
      if (!seenKeys.has(key)) {
        if (entry.movedTimer) window.clearTimeout(entry.movedTimer);
        if (entry.el.parentNode) entry.el.parentNode.removeChild(entry.el);
        cardRegistry.delete(key);
        expandedKeys.delete(key);
      }
    }

    // Column extras and empty placeholders
    const hasQuestionsExtra = renderWaitingYouExtras(vm.openQuestions);
    renderParkedToggle(vm.colBuckets.get("parked"));
    const hasDoneExtra = renderDoneTimeline(vm.timeline, false);

    for (const col of COLUMNS) {
      const colDom = dom.cols.get(col.id);
      const cardCount = vm.colBuckets.get(col.id).length;
      const hasExtra =
        (col.id === "waiting-you" && hasQuestionsExtra) ||
        (col.id === "done" && hasDoneExtra);
      const isEmpty = cardCount === 0 && !hasExtra;

      colDom.empty.hidden = !isEmpty;
      colDom.section.classList.toggle("is-empty", isEmpty);
    }

    // FLIP step 2: Last + Invert + Play
    const shouldAnimate = !isFirstRender && !reducedMotionQuery.matches;
    if (shouldAnimate) {
      for (const [key, entry] of cardRegistry.entries()) {
        if (entry.el.hidden) continue;

        if (newKeys.has(key)) {
          if (typeof entry.el.animate === "function") {
            entry.el.animate(
              [
                { opacity: 0, transform: "translateY(6px)" },
                { opacity: 1, transform: "translateY(0)" },
              ],
              { duration: 280, easing: "ease-out" }
            );
          }
          continue;
        }

        const first = firstRects.get(key);
        if (!first) continue;
        const last = entry.el.getBoundingClientRect();
        const dx = first.left - last.left;
        const dy = first.top - last.top;

        if (Math.abs(dx) > 1 || Math.abs(dy) > 1) {
          if (typeof entry.el.animate === "function") {
            entry.el.classList.add("is-flying");
            const anim = entry.el.animate(
              [
                { transform: `translate(${dx}px, ${dy}px)` },
                { transform: "translate(0, 0)" },
              ],
              { duration: 650, easing: "cubic-bezier(0.22, 1, 0.36, 1)" }
            );
            const cleanup = () => entry.el.classList.remove("is-flying");
            anim.onfinish = cleanup;
            anim.oncancel = cleanup;
          }
        }
      }
    }

    // Announce column moves (active even under prefers-reduced-motion)
    for (const move of moves) {
      markCardMoved(move.entry, move.fromTitle);
      showToast(`${move.name} moved: ${move.fromTitle} -> ${move.toTitle}`);
    }

    isFirstRender = false;
    tickAges();
  }

  // ---------- Timers (ages & countdown) ----------

  function tickAges() {
    const now = Date.now();
    const nodes = document.querySelectorAll("time[data-since]");
    for (const node of nodes) {
      const sinceMs = Number(node.dataset.since);
      const mode = node.dataset.ageMode;
      if (!Number.isFinite(sinceMs) || !mode) continue;
      node.textContent = formatAgeText(mode, now - sinceMs, node.dataset.limit);
    }
    if (latestState !== null || lastError !== null) {
      renderHeaderAndNotices();
    }
  }

  function tickCountdown() {
    const remainingSec = Math.max(0, Math.ceil((nextPollAt - Date.now()) / 1000));
    dom.nextRefresh.textContent = `next refresh in ${remainingSec} s`;
  }

  function scheduleNextPoll() {
    if (pollTimerId) window.clearTimeout(pollTimerId);
    nextPollAt = Date.now() + POLL_INTERVAL_MS;
    tickCountdown();
    pollTimerId = window.setTimeout(() => {
      fetchState("/state.json", { method: "GET" });
    }, POLL_INTERVAL_MS);
  }

  // ---------- Network calls ----------

  async function fetchState(path, init) {
    const seq = ++requestSeq;
    try {
      const resp = await fetch(path, { cache: "no-store", ...init });
      if (!resp.ok) {
        const text = (await resp.text().catch(() => "")).trim();
        throw new Error(text ? `HTTP ${resp.status}: ${text}` : `HTTP ${resp.status}`);
      }
      const data = await resp.json();
      if (seq < appliedSeq) return;
      appliedSeq = seq;
      latestState = data;
      latestFetchedAt = Date.now();
      lastError = null;
      render(latestState, latestFetchedAt);
    } catch (err) {
      if (seq < appliedSeq) return;
      lastError = err instanceof Error ? err.message : String(err);
      renderHeaderAndNotices();
    } finally {
      scheduleNextPoll();
    }
  }

  async function triggerManualRefresh() {
    dom.refreshBtn.disabled = true;
    try {
      await fetchState("/refresh", { method: "POST" });
    } finally {
      dom.refreshBtn.disabled = false;
    }
  }

  async function toggleHold(sessionKey, hold, buttonEl) {
    if (!sessionKey || pendingActionKeys.has(sessionKey)) return;
    pendingActionKeys.add(sessionKey);
    if (buttonEl) buttonEl.disabled = true;
    try {
      await fetchState(hold ? "/hold" : "/unhold", {
        method: "POST",
        headers: { "content-type": "text/plain; charset=utf-8" },
        body: sessionKey,
      });
    } finally {
      pendingActionKeys.delete(sessionKey);
      const buttons = document.querySelectorAll("button[data-hold-key]");
      for (const btn of buttons) {
        if (btn.dataset.holdKey === sessionKey) {
          btn.disabled = false;
        }
      }
    }
  }

  // ---------- Init ----------

  dom.refreshBtn.addEventListener("click", () => {
    triggerManualRefresh();
  });

  window.setInterval(tickAges, AGE_TICK_MS);
  window.setInterval(tickCountdown, COUNTDOWN_TICK_MS);

  fetchState("/state.json", { method: "GET" });
})();
