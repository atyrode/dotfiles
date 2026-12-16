(() => {
  "use strict";

  const STORAGE_KEY = "brief.lastSeen.v1";
  const STATE_URL = "/state.json";
  const POLL_MS = 15000;
  const AUTO_SEEN_SECONDS = 60;
  const MAX_GOALS = 8;
  const MAX_TIMELINE = 6;
  const PARIS_TZ = "Europe/Paris";

  // Apply explicit ?theme=light|dark before first paint when present.
  try {
    const t = new URLSearchParams(window.location.search).get("theme");
    if (t === "light" || t === "dark") document.documentElement.dataset.theme = t;
  } catch { /* ignore */ }

  const fmtFullDate = new Intl.DateTimeFormat("en-GB", {
    timeZone: PARIS_TZ, weekday: "long", day: "numeric", month: "long", year: "numeric",
  });
  const fmtTime = new Intl.DateTimeFormat("en-GB", {
    timeZone: PARIS_TZ, hour: "2-digit", minute: "2-digit", hour12: false,
  });
  const fmtShortDate = new Intl.DateTimeFormat("en-GB", { timeZone: PARIS_TZ, day: "numeric", month: "short" });
  const fmtDayKey = new Intl.DateTimeFormat("en-GB", { timeZone: PARIS_TZ, year: "numeric", month: "2-digit", day: "2-digit" });

  const appState = {
    lastGoodState: null, lastGoodAtMs: null, connectionLost: false, initialError: false,
    baselineSnapshot: null, latestSignature: null, autoSaved: false, visibleSeconds: 0,
    pollTimer: null, tickTimer: null, inFlight: false, openLanes: new Set(), queuedOpen: false,
  };

  /* -------------------- Pure formatting & utility helpers -------------------- */

  const str = (v) => (typeof v === "string" && v.trim() ? v.trim() : null);
  const cap = (s) => (s ? s.charAt(0).toUpperCase() + s.slice(1) : "");
  const trimPunct = (s) => String(s || "").trim().replace(/[.!?]+$/, "");
  const isNoBlocker = (s) => !s || /^(?:none|nothing|no blockers?)$/i.test(String(s).trim());
  const parseIso = (v) => { const ms = typeof v === "string" && v.trim() ? Date.parse(v) : NaN; return Number.isFinite(ms) ? ms : null; };
  const formatParisTime = (ms) => (typeof ms === "number" && Number.isFinite(ms) ? fmtTime.format(new Date(ms)) : "not reported");

  function formatDuration(ms) {
    if (typeof ms !== "number" || !Number.isFinite(ms)) return "not reported";
    const c = Math.max(0, ms);
    const mins = Math.round(c / 60000);
    if (mins < 1) return "< 1 min";
    if (mins < 60) return `${mins} min`;
    const hours = Math.round(c / 3600000);
    if (hours < 24) return `${hours} h`;
    const days = Math.round(c / 86400000);
    return days === 1 ? "1 day" : `${days} days`;
  }

  function formatUpdatedAgo(ms) {
    if (typeof ms !== "number" || !Number.isFinite(ms)) return "updated time not reported";
    const secs = Math.max(0, Math.floor(ms / 1000));
    if (secs < 5) return "updated just now";
    if (secs < 60) return `updated ${secs}s ago`;
    return `updated ${formatDuration(ms)} ago`;
  }

  function numberToWords(n) {
    const w = ["no", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve"];
    return Number.isInteger(n) && n >= 0 && n < w.length ? w[n] : String(n);
  }

  function decapLead(text) {
    const t = String(text || "").trim();
    return !t || /^(?:[A-Z0-9]{2,}|#|n°)/.test(t) ? t : t.charAt(0).toLowerCase() + t.slice(1);
  }

  function shortenText(text, maxLen) {
    const clean = String(text || "").replace(/\s+/g, " ").trim();
    if (clean.length <= maxLen) return clean;
    const cut = clean.slice(0, maxLen).replace(/\s+\S*$/, "").replace(/[,;:\-–—]+$/, "");
    return `${cut || clean.slice(0, maxLen)}…`;
  }

  function excerptWords(text, maxWords) {
    const clean = String(text || "").replace(/\s+/g, " ").trim();
    if (!clean) return "not reported";
    const words = clean.split(" ");
    return words.length <= maxWords ? clean : `${words.slice(0, maxWords).join(" ").replace(/[,;:\-–—]+$/, "")}…`;
  }

  function safeHttpUrl(raw) {
    if (typeof raw !== "string" || !raw.trim()) return null;
    try { const u = new URL(raw); return u.protocol === "http:" || u.protocol === "https:" ? u.href : null; }
    catch { return null; }
  }

  const normalizeKey = (t) => String(t || "").toLowerCase().replace(/^(?:#\d+:?\s*)+/, "").replace(/[^a-z0-9]+/g, " ").trim();

  function extractRefNumbers(text) {
    const out = [];
    const re = /(?:^|[^A-Za-z0-9_])(?:#|pr-)(\d+)\b/gi;
    let m;
    while ((m = re.exec(String(text || ""))) !== null) out.push(Number(m[1]));
    return out;
  }

  function buildItemIndex(state) {
    const index = new Map();
    for (const it of Array.isArray(state?.items) ? state.items : []) {
      if (!it || typeof it.number !== "number" || index.has(it.number)) continue;
      index.set(it.number, {
        number: it.number,
        kind: it.kind === "pr" ? "PR" : it.kind === "issue" ? "Issue" : "Item",
        title: typeof it.title === "string" ? it.title : "",
        state: typeof it.state === "string" ? it.state : "",
        ci: typeof it.ci === "string" ? it.ci : null,
        blocker: typeof it.blocker === "string" ? it.blocker : null,
        waitingOnOperator: Boolean(it.waitingOnOperator),
        url: safeHttpUrl(it.url),
      });
    }
    return index;
  }

  /* -------------------- Pure domain derivations -------------------- */

  function deriveReleaseTruth(state) {
    const rep = state?.boardReport?.release;
    const cl = state?.board?.releaseChecklist;
    const br = state?.board?.release;
    const decl = state?.release?.declared;

    const steps = rep?.reported === true && Array.isArray(rep.entries) ? rep.entries
      : cl?.reported === true && Array.isArray(cl.steps) ? cl.steps
      : Array.isArray(cl?.steps) && cl.steps.length > 0 ? cl.steps : null;

    const total = steps ? steps.length : null;
    const doneCount = steps ? steps.filter((s) => Boolean(s?.done)).length : typeof cl?.doneCount === "number" ? cl.doneCount : null;
    const remainingCount = steps ? steps.filter((s) => !s?.done).length : typeof cl?.remainingCount === "number" ? cl.remainingCount : null;
    const undoneSteps = steps ? steps.filter((s) => !s?.done) : [];

    const clStatus = str(cl?.status)?.toLowerCase() || null;
    const declState = (str(br?.state) || str(decl?.state))?.toLowerCase() || null;
    const reported = Boolean(steps !== null || cl?.reported === true || declState !== null);

    // Checklist / boardReport truth wins over board.release.state when they disagree.
    let status = null;
    if (clStatus === "blocked") status = "blocked";
    else if (remainingCount !== null && remainingCount > 0) {
      status = clStatus && clStatus !== "shipped" && clStatus !== "done"
        ? clStatus
        : (state?.release?.freeze || br?.blocker || decl?.blocker) ? "blocked" : "in progress";
    } else if (total !== null && total > 0 && remainingCount === 0) {
      status = declState === "shipped" ? "shipped" : "ready";
    } else if (declState) {
      status = declState;
    }

    const disagreements = [];
    if (declState === "shipped" && (status === "blocked" || (remainingCount !== null && remainingCount > 0))) {
      const rem = remainingCount !== null && total !== null ? ` (${remainingCount} of ${total} steps remaining)` : "";
      disagreements.push(`release state says “shipped”, while the checklist is ${status}${rem}`);
    } else if (str(br?.light)?.toLowerCase() === "green" && status === "blocked") {
      disagreements.push("release light is green, while the checklist is blocked");
    }
    if (rep?.reported === true && Array.isArray(rep.entries) && typeof cl?.doneCount === "number" && doneCount !== cl.doneCount) {
      disagreements.push(`report lists ${doneCount} done steps, while board checklist counts ${cl.doneCount}`);
    }

    const lastShipped = br?.lastShipped || state?.release?.lastShipped || null;
    return {
      reported, status, total, doneCount, remainingCount, steps: steps || [], undoneSteps,
      blocker: br?.blocker || decl?.blocker || null,
      lastShipped: lastShipped && typeof lastShipped === "object" ? lastShipped : null,
      sourcesDisagree: disagreements.length > 0, disagreementNote: disagreements.join("; "),
    };
  }

  function deriveNeedsYou(state, nowMs, itemIndex) {
    const rep = state?.boardReport?.needsYou;
    const repReported = rep?.reported === true;
    const seen = new Set();
    const items = [];

    if (repReported && Array.isArray(rep.entries)) {
      for (const e of rep.entries) {
        const question = str(e?.question);
        if (!question) continue;
        const key = normalizeKey(question);
        if (key && seen.has(key)) continue;
        if (key) seen.add(key);
        const sinceMs = parseIso(e.asked);
        items.push({ question, unblocks: str(e.unblocks), sinceIso: sinceMs !== null ? e.asked : null, sinceMs, context: null, url: null, key });
      }
    }

    const liveItems = [];
    for (const ask of Array.isArray(state?.liveAsks) ? state.liveAsks : []) {
      const question = str(ask?.question);
      if (!question) continue;
      const key = normalizeKey(question);
      if (key && seen.has(key)) continue;
      if (key) seen.add(key);
      const sinceMs = parseIso(ask.since);
      const title = str(ask.title);
      const where = [ask.tab, ask.session !== "self" ? ask.session : null].filter(str).join(" / ");
      const extra = typeof ask.more === "number" && ask.more > 0 ? ` (+${ask.more} more in session)` : "";
      liveItems.push({
        question, unblocks: title ? `${title}${extra}` : where ? `${where}${extra}` : null,
        sinceIso: sinceMs !== null ? ask.since : null, sinceMs,
        context: where ? `live · ${where}` : "live session", url: safeHttpUrl(ask.url), key,
      });
    }
    liveItems.sort((a, b) => (a.sinceMs ?? Infinity) - (b.sinceMs ?? Infinity));
    items.push(...liveItems);

    const queued = [];
    for (const dec of Array.isArray(state?.operatorDecisions) ? state.operatorDecisions : []) {
      const question = str(dec?.question);
      if (!question) continue;
      const st = str(dec.status)?.toLowerCase() || "";
      if (st === "replied" || st === "answered" || st === "done" || st === "resolved") continue;
      // Exclude manifest decisions whose sole subject PRs/issues have already merged.
      const subjects = Array.isArray(dec.subjects) ? dec.subjects : [];
      if (subjects.length > 0 && itemIndex && subjects.every((num) => itemIndex.get(num)?.state === "merged")) continue;
      const key = normalizeKey(question);
      if (key && seen.has(key)) continue;
      if (key) seen.add(key);
      queued.push({ lane: str(dec.lane)?.toUpperCase() || null, question: shortenText(question, 140) });
    }

    let oldestSinceMs = null;
    for (const it of items) {
      if (it.sinceMs !== null && (oldestSinceMs === null || it.sinceMs < oldestSinceMs)) oldestSinceMs = it.sinceMs;
    }

    return {
      reported: repReported || Array.isArray(state?.liveAsks),
      items, queued, oldestSinceMs,
      oldestAgeMs: oldestSinceMs !== null ? Math.max(0, nowMs - oldestSinceMs) : null,
    };
  }

  function deriveHeadline(state, nowMs) {
    const itemIndex = buildItemIndex(state);
    const release = deriveReleaseTruth(state);
    const needs = deriveNeedsYou(state, nowMs, itemIndex);
    const clauses = [];

    if (release.reported && release.status) {
      if (release.status === "blocked" && release.remainingCount !== null && release.total !== null) {
        clauses.push(`the next release is blocked on ${release.remainingCount} of ${release.total} steps`);
      } else if (release.status === "blocked") clauses.push("the next release is blocked");
      else if (release.remainingCount !== null && release.remainingCount > 0 && release.total !== null) {
        clauses.push(`the next release has ${release.remainingCount} of ${release.total} steps left`);
      } else if (release.status === "shipped") clauses.push("the latest release has shipped");
      else if (release.status === "ready") clauses.push("the next release is ready to ship");
      else clauses.push(`the next release is ${release.status}`);
    }

    if (needs.reported) {
      const n = needs.items.length;
      clauses.push(n === 0 ? "nothing is waiting on you" : n === 1 ? "one decision is waiting on you" : `${numberToWords(n)} decisions are waiting on you`);
    }

    if (needs.items.length > 0 && needs.oldestAgeMs !== null) {
      const dur = formatDuration(needs.oldestAgeMs);
      clauses.push(needs.items.length === 1 ? `it has waited ${dur}` : `the oldest has waited ${dur}`);
    } else {
      let oldestGoalMs = null;
      for (const g of Array.isArray(state?.boardReport?.goals?.entries) ? state.boardReport.goals.entries : []) {
        const ts = parseIso(g?.since);
        if (ts !== null && !isNoBlocker(g?.waitingOn) && (oldestGoalMs === null || ts < oldestGoalMs)) oldestGoalMs = ts;
      }
      if (oldestGoalMs !== null) clauses.push(`the oldest goal blocker has waited ${formatDuration(nowMs - oldestGoalMs)}`);
      else if (release.blocker) clauses.push(`the main blocker is ${shortenText(release.blocker, 55)}`);
      else if (Array.isArray(state?.stale) && state.stale.length > 0) clauses.push(`${state.stale.length} items are stale`);
    }

    if (clauses.length === 0) return "Current status is not reported.";
    if (clauses.length === 1) return `${cap(clauses[0])}.`;
    if (clauses.length === 2) return `${cap(clauses[0])}, and ${clauses[1]}.`;
    return `${cap(clauses[0])}, ${clauses[1]}, and ${clauses[2]}.`;
  }

  function deriveGoalSentences(goal, state, nowMs, itemIndex) {
    const rawGoal = str(goal?.goal) ? trimPunct(goal.goal) : null;
    const rawWait = str(goal?.waitingOn) ? trimPunct(goal.waitingOn) : null;
    const owner = str(goal?.owner);
    const sinceMs = parseIso(goal?.since);
    const ageMs = sinceMs !== null ? Math.max(0, nowMs - sinceMs) : null;
    const staleHours = typeof state?.thresholds?.stalePrHours === "number" ? state.thresholds.stalePrHours : 24;

    const noBlocker = isNoBlocker(rawWait);
    const refs = extractRefNumbers(`${rawGoal || ""} ${rawWait || ""}`);
    const hasBlockedItem = refs.some((num) => {
      const it = itemIndex?.get(num);
      return Boolean(it && (it.state === "blocked" || it.ci === "red" || it.blocker || it.waitingOnOperator));
    });
    const asksOrBlocked = !noBlocker && /\b(your call|you|operator|approval|sign-off|blocked|freeze|broken|failed)\b/i.test(rawWait);

    let chipLabel = "on track";
    let chipTone = "ok";
    if (!noBlocker && ageMs !== null && ageMs >= staleHours * 3600000) { chipLabel = "stale"; chipTone = "alert"; }
    else if (!noBlocker && (asksOrBlocked || hasBlockedItem)) { chipLabel = "blocked"; chipTone = "alert"; }
    else if (!noBlocker) { chipLabel = "waiting"; chipTone = "neutral"; }

    const sentence1 = !rawGoal
      ? (owner ? `${owner} owns this goal, though its description is not reported.` : "Goal details are not reported.")
      : owner ? `${owner} is working to ${decapLead(rawGoal)}.` : `The aim is to ${decapLead(rawGoal)}, with no single lane assigned.`;

    return {
      heading: rawGoal ? shortenText(rawGoal, 62) : "Goal not reported",
      owner, chipLabel, chipTone, sentence1,
      waitLead: chipLabel === "waiting" ? " on " : chipLabel === "on track" ? ", with no active blocker reported" : ", waiting on ",
      waitingOn: noBlocker ? null : rawWait,
      sinceIso: sinceMs !== null ? goal.since : null,
      durationText: ageMs !== null ? formatDuration(ageMs) : null,
    };
  }

  function deriveLaneStatus(lane, thresholds) {
    const staleLaneMs = (typeof thresholds?.staleLaneMinutes === "number" ? thresholds.staleLaneMinutes : 30) * 60000;
    const staleManifestHours = typeof thresholds?.staleManifestHours === "number" ? thresholds.staleManifestHours : 12;
    const session = lane?.session;
    const mAge = typeof lane?.manifestAgeHours === "number" ? lane.manifestAgeHours : null;

    if (!session || typeof session !== "object") return mAge !== null && mAge >= staleManifestHours ? "stale" : "unknown";
    if (session.live === false || (mAge !== null && mAge >= staleManifestHours)) return "stale";
    if (session.working === false && typeof session.quietMs === "number" && session.quietMs >= staleLaneMs) return "stale";
    return session.working === true ? "working" : session.working === false ? "quiet" : "unknown";
  }

  function deriveTimeline(state) {
    const rep = state?.boardReport?.timeline;
    const btl = state?.board?.timeline;
    let raw = null;
    if (rep?.reported === true && Array.isArray(rep.entries)) {
      raw = rep.entries.map((e) => ({ at: e?.at || null, ts: parseIso(e?.at), title: str(e?.event) || "", url: null, number: null }));
    } else if (btl && btl.eventsReported !== false && Array.isArray(btl.entries)) {
      raw = btl.entries.map((e) => ({ at: e?.at || null, ts: parseIso(e?.at), title: str(e?.title) || "", url: safeHttpUrl(e?.url), number: typeof e?.number === "number" ? e.number : null }));
    }
    if (!raw) return { reported: false, entries: [] };
    return { reported: true, entries: raw.filter((e) => e.title).sort((a, b) => (b.ts ?? -Infinity) - (a.ts ?? -Infinity)) };
  }

  function deriveSignature(state, nowMs) {
    const itemIndex = buildItemIndex(state);
    const needs = deriveNeedsYou(state, nowMs, itemIndex);
    const release = deriveReleaseTruth(state);
    const timeline = deriveTimeline(state);

    const goals = {};
    for (const g of Array.isArray(state?.boardReport?.goals?.entries) ? state.boardReport.goals.entries : []) {
      const k = normalizeKey(g?.goal);
      if (k) goals[k] = str(g?.waitingOn) || "";
    }
    const mergedItems = [...itemIndex.values()].filter((i) => i.state === "merged").map((i) => i.number).sort((a, b) => a - b);

    return {
      v: 1, at: new Date(nowMs).toISOString(),
      needsYou: needs.items.map((i) => i.key).filter(Boolean).sort(),
      goals, release: { done: release.doneCount, total: release.total, status: release.status },
      mergedItems,
      timelineKeys: timeline.entries.slice(0, 40).map((e) => `${e.at || ""}|${normalizeKey(e.title).slice(0, 48)}`),
    };
  }

  function diffSignature(oldSig, newSig) {
    if (!oldSig || !newSig) return [];
    const diffs = [];

    const oldNeeds = new Set(Array.isArray(oldSig.needsYou) ? oldSig.needsYou : []);
    const newNeeds = Array.isArray(newSig.needsYou) ? newSig.needsYou : [];
    const addedNeeds = newNeeds.filter((k) => !oldNeeds.has(k)).length;
    const newNeedsSet = new Set(newNeeds);
    const clearedNeeds = [...oldNeeds].filter((k) => !newNeedsSet.has(k)).length;
    if (addedNeeds > 0) diffs.push(addedNeeds === 1 ? "1 new thing needs you" : `${addedNeeds} new things need you`);
    if (clearedNeeds > 0) diffs.push(clearedNeeds === 1 ? "1 decision cleared" : `${clearedNeeds} decisions cleared`);

    const oRel = oldSig.release || {};
    const nRel = newSig.release || {};
    if (typeof oRel.done === "number" && typeof nRel.done === "number" && oRel.done !== nRel.done) {
      diffs.push(`Release went from ${oRel.done} to ${nRel.done} steps done`);
    } else if (oRel.status && nRel.status && oRel.status !== nRel.status) {
      diffs.push(`Release status changed from ${oRel.status} to ${nRel.status}`);
    }

    const oldMerged = new Set(Array.isArray(oldSig.mergedItems) ? oldSig.mergedItems : []);
    const newlyMerged = (Array.isArray(newSig.mergedItems) ? newSig.mergedItems : []).filter((n) => !oldMerged.has(n));
    if (newlyMerged.length > 0) {
      diffs.push(
        newlyMerged.length <= 3
          ? `${newlyMerged.map((n) => `#${n}`).join(", ")} merged`
          : `${newlyMerged.slice(0, 2).map((n) => `#${n}`).join(", ")} and ${newlyMerged.length - 2} other PRs merged`
      );
    }

    const oGoals = oldSig.goals && typeof oldSig.goals === "object" ? oldSig.goals : {};
    const nGoals = newSig.goals && typeof newSig.goals === "object" ? newSig.goals : {};
    const goalChanges = Object.entries(nGoals).filter(([k, w]) => !(k in oGoals) || oGoals[k] !== w).length;
    if (goalChanges > 0) diffs.push(goalChanges === 1 ? "1 goal wait changed" : `${goalChanges} goal waits changed`);

    const oldTl = new Set(Array.isArray(oldSig.timelineKeys) ? oldSig.timelineKeys : []);
    const addedEv = (Array.isArray(newSig.timelineKeys) ? newSig.timelineKeys : []).filter((k) => !oldTl.has(k)).length;
    if (addedEv > 0) diffs.push(addedEv === 1 ? "1 new event" : `${addedEv} new events`);

    return diffs;
  }

  /* -------------------- Safe DOM & storage helpers -------------------- */

  function appendChildren(node, child) {
    if (child === null || child === undefined || child === false) return;
    if (Array.isArray(child)) {
      for (const item of child) appendChildren(node, item);
      return;
    }
    node.appendChild(
      typeof child === "string" || typeof child === "number"
        ? document.createTextNode(String(child))
        : child
    );
  }

  function h(tag, attrs, ...children) {
    const node = document.createElement(tag);
    if (typeof attrs === "string") {
      if (attrs) node.className = attrs;
    } else if (attrs) {
      for (const [k, v] of Object.entries(attrs)) {
        if (v === null || v === undefined || v === false) continue;
        if (k === "class") node.className = v;
        else if (k === "open" || k === "disabled" || k === "hidden" || k === "type" || k === "href" || k === "target" || k === "rel" || k === "title") node[k] = v;
        else if (k.startsWith("on") && typeof v === "function") node.addEventListener(k.slice(2), v);
        else node.setAttribute(k, String(v));
      }
    }
    appendChildren(node, children);
    return node;
  }

  const makeChip = (label, tone) => h("span", `chip chip--${tone || "neutral"}`, label);
  const makeLink = (href, label, cls, title) => h("a", { class: cls || "", href, target: "_blank", rel: "noopener noreferrer", title: title || null }, label);
  const makeTime = (iso, label, cls) => h("time", { class: cls || "", datetime: iso || null }, label);

  function proseNodes(text, itemIndex) {
    const s = String(text || "");
    if (!s) return [];
    const nodes = [];
    const re = /(^|[^A-Za-z0-9_])((?:#|pr-)(\d+)\b|n°\s*\d+\b)/gi;
    let last = 0;
    let m;
    while ((m = re.exec(s)) !== null) {
      const token = m[2];
      const numStr = m[3];
      const start = m.index + (m[1] || "").length;
      if (start > last) nodes.push(s.slice(last, start));
      if (numStr) {
        const it = itemIndex ? itemIndex.get(Number(numStr)) : null;
        if (it && it.url) {
          const tip = it.title ? `${it.kind} #${it.number}: ${it.title}${it.state ? ` (${it.state})` : ""}` : "";
          nodes.push(makeLink(it.url, token, "ref-link", tip));
        } else nodes.push(token);
      } else {
        nodes.push(h("span", "ticket-ref", token));
      }
      last = re.lastIndex;
    }
    if (last < s.length) nodes.push(s.slice(last));
    return nodes;
  }

  function readStoredSnapshot() {
    try {
      const parsed = JSON.parse(window.localStorage.getItem(STORAGE_KEY) || "null");
      return parsed && typeof parsed === "object" && parsed.v === 1 ? parsed : null;
    } catch { return null; }
  }

  function writeStoredSnapshot(sig) {
    if (!sig) return;
    try { window.localStorage.setItem(STORAGE_KEY, JSON.stringify(sig)); } catch { /* private mode */ }
  }

  /* -------------------- Section renderers -------------------- */

  function renderSectionSafely(id, fn) {
    const node = document.getElementById(id);
    if (!node) return;
    try { fn(node); }
    catch { node.replaceChildren(h("p", "muted-note", "Section unavailable: not reported")); }
  }

  function renderMasthead(state, nowMs) {
    const repoEl = document.getElementById("masthead-repo");
    const dateEl = document.getElementById("masthead-date");
    const updatedEl = document.getElementById("masthead-updated");
    const presenceEl = document.getElementById("masthead-presence");
    const noticeEl = document.getElementById("connection-notice");

    if (repoEl) repoEl.textContent = str(state?.repo) || "";
    const genMs = parseIso(state?.generatedAt);
    const displayMs = genMs ?? appState.lastGoodAtMs ?? nowMs;
    if (dateEl) {
      dateEl.setAttribute("datetime", new Date(displayMs).toISOString());
      dateEl.textContent = `${fmtFullDate.format(new Date(displayMs))}, ${formatParisTime(displayMs)} Paris`;
    }
    if (updatedEl) {
      const refMs = appState.lastGoodAtMs ?? genMs;
      updatedEl.textContent = refMs !== null ? formatUpdatedAgo(nowMs - refMs) : "not reported";
    }
    if (presenceEl) {
      const mode = str(state?.presence?.mode);
      const tone = appState.connectionLost ? "stale" : state ? (mode === "away" ? "quiet" : "working") : "unknown";
      const label = appState.connectionLost ? "offline" : mode ? `live · ${mode}` : state ? "live" : "not reported";
      presenceEl.replaceChildren(
        h("span", { class: `status-dot status-dot--${tone}`, "aria-hidden": "true" }),
        h("span", "masthead-presence-label", label)
      );
    }
    if (noticeEl) {
      if (appState.connectionLost && appState.lastGoodAtMs !== null) {
        noticeEl.textContent = `Connection lost, showing data from ${formatParisTime(parseIso(state?.generatedAt) ?? appState.lastGoodAtMs)}`;
        noticeEl.hidden = false;
      } else if (appState.initialError && !state) {
        noticeEl.textContent = "Unable to load /state.json. Retrying every 15 s.";
        noticeEl.hidden = false;
      } else {
        noticeEl.textContent = "";
        noticeEl.hidden = true;
      }
    }
  }

  function renderSinceStrip(state, nowMs, itemIndex) {
    renderSectionSafely("since-body", (container) => {
      const baseline = appState.baselineSnapshot;
      let summary;
      if (!baseline) {
        summary = h("div", "since-summary", "First visit on this browser: nothing to compare yet.");
      } else {
        const diffs = diffSignature(baseline, appState.latestSignature);
        const sinceLabel = parseIso(baseline.at) !== null ? formatParisTime(parseIso(baseline.at)) : "last visit";
        summary = diffs.length === 0
          ? h("div", "since-summary", `No changes since ${sinceLabel}.`)
          : h("div", "since-summary",
              h("span", "", `Changes since ${sinceLabel}:`),
              h("ul", "since-list", diffs.map((s) => h("li", "", proseNodes(s, itemIndex))))
            );
      }
      const btn = h("button", {
        class: "quiet-btn", type: "button", disabled: !appState.latestSignature,
        onclick: () => {
          if (!appState.lastGoodState) return;
          const fresh = deriveSignature(appState.lastGoodState, Date.now());
          appState.latestSignature = fresh;
          appState.baselineSnapshot = fresh;
          appState.autoSaved = true;
          writeStoredSnapshot(fresh);
          renderSinceStrip(appState.lastGoodState, Date.now(), buildItemIndex(appState.lastGoodState));
        },
      }, "Mark as seen");
      container.replaceChildren(summary, btn);
    });
  }

  function renderNeedsYou(state, nowMs, itemIndex) {
    const section = document.getElementById("section-needs-you");
    const countEl = document.getElementById("needs-you-count");

    renderSectionSafely("needs-you-body", (container) => {
      const needs = deriveNeedsYou(state, nowMs, itemIndex);
      const count = needs.items.length;
      if (section) section.classList.toggle("needs-you--clear", needs.reported && count === 0);
      if (countEl) {
        countEl.textContent = !needs.reported ? "not reported"
          : count === 0 ? "No decisions" : count === 1 ? "One decision" : `${cap(numberToWords(count))} decisions`;
      }

      const nodes = [];
      if (!needs.reported) nodes.push(h("p", "muted-note", "Needs you: not reported."));
      else if (count === 0) nodes.push(h("p", "needs-you-empty", "Nothing needs you."));
      else {
        const staleMs = (typeof state?.thresholds?.stalePrHours === "number" ? state.thresholds.stalePrHours : 24) * 3600000;
        nodes.push(h("ul", "needs-list", needs.items.map((item) => {
          const ageMs = item.sinceMs !== null ? Math.max(0, nowMs - item.sinceMs) : null;
          return h("li", "needs-item",
            h("p", "needs-question", proseNodes(item.question, itemIndex), item.url ? [" ", makeLink(item.url, "open", "ref-link")] : null),
            h("p", "needs-meta",
              h("span", "needs-unblocks", "Unblocks: ", item.unblocks ? proseNodes(item.unblocks, itemIndex) : "not reported"),
              ageMs !== null
                ? h("span", ageMs >= staleMs ? "needs-wait needs-wait--stale" : "needs-wait", "waited ", makeTime(item.sinceIso, formatDuration(ageMs)))
                : h("span", "needs-wait", "wait time not reported"),
              item.context ? h("span", "", item.context) : null
            )
          );
        })));
      }

      if (needs.queued.length > 0) {
        const details = h("details", {
          class: "queued-decisions", open: appState.queuedOpen,
          ontoggle: (ev) => { appState.queuedOpen = Boolean(ev?.target?.open ?? details.open); },
        },
          h("summary", "", `${needs.queued.length} queued manifest ${needs.queued.length === 1 ? "decision" : "decisions"} (not actively asked)`),
          h("ul", "queued-list",
            needs.queued.slice(0, 12).map((d) => h("li", "queued-item", d.lane ? h("span", "queued-lane", d.lane) : null, proseNodes(d.question, itemIndex))),
            needs.queued.length > 12 ? h("li", "queued-item", `Plus ${needs.queued.length - 12} more queued in manifests.`) : null
          )
        );
        nodes.push(details);
      }
      container.replaceChildren(...nodes);
    });
  }

  function renderGoals(state, nowMs, itemIndex) {
    renderSectionSafely("goals-body", (container) => {
      const gb = state?.boardReport?.goals;
      if (!gb || gb.reported !== true || !Array.isArray(gb.entries)) {
        container.replaceChildren(h("p", "muted-note", "Goals: not reported."));
        return;
      }
      if (gb.entries.length === 0) {
        container.replaceChildren(h("p", "muted-note", "No active goals reported."));
        return;
      }

      const nodes = gb.entries.slice(0, MAX_GOALS).map((entry) => {
        const g = deriveGoalSentences(entry, state, nowMs, itemIndex);
        const s2Tail = g.waitingOn
          ? [proseNodes(g.waitingOn, itemIndex), g.durationText ? [" for ", makeTime(g.sinceIso, g.durationText)] : ", with no start time reported"]
          : g.durationText ? [" for ", makeTime(g.sinceIso, g.durationText)] : null;
        return h("article", "goal-item",
          h("div", "goal-head", h("h3", "goal-title", proseNodes(g.heading, itemIndex)), g.owner ? h("span", "owner-tag", g.owner) : null),
          h("p", "goal-prose", proseNodes(g.sentence1, itemIndex), " It is ", makeChip(g.chipLabel, g.chipTone), g.waitLead, s2Tail, ".")
        );
      });

      if (gb.entries.length > MAX_GOALS) {
        const rest = gb.entries.slice(MAX_GOALS);
        const restWaiting = rest.filter((e) => !isNoBlocker(e?.waitingOn)).length;
        nodes.push(h("p", "goals-overflow", `Plus ${rest.length} more ${rest.length === 1 ? "goal" : "goals"} not shown here (${restWaiting} waiting on a dependency).`));
      }
      container.replaceChildren(...nodes);
    });
  }

  function renderRelease(state, nowMs, itemIndex) {
    renderSectionSafely("release-body", (container) => {
      const rel = deriveReleaseTruth(state);
      if (!rel.reported) {
        container.replaceChildren(h("p", "muted-note", "Release path: not reported."));
        return;
      }

      const chipTone = rel.status === "blocked" ? "alert" : (rel.status === "ready" || rel.status === "shipped") ? "ok" : "neutral";
      const nodes = [
        h("p", "release-lead",
          rel.doneCount !== null && rel.total !== null ? `Release path: ${rel.doneCount} of ${rel.total} steps done` : "Release path: step count not reported",
          rel.status ? makeChip(rel.status, chipTone) : null
        ),
      ];

      if (rel.steps.length > 0) {
        nodes.push(h("div", { class: "release-segments", role: "img", "aria-label": `${rel.doneCount} of ${rel.total} release steps done` },
          rel.steps.map((s) => h("span", s?.done ? "release-segment release-segment--done" : "release-segment"))
        ));
      }

      if (rel.steps.length === 0) nodes.push(h("p", "release-prose", "Checklist steps are not reported."));
      else if (rel.undoneSteps.length === 0) nodes.push(h("p", "release-prose", `All ${rel.total} checklist steps are done.`));
      else {
        const nextThree = rel.undoneSteps.slice(0, 3);
        const extra = rel.undoneSteps.length - nextThree.length;
        nodes.push(h("p", "release-prose", "Next up: ",
          nextThree.map((s, idx) => [
            idx > 0 ? (idx === nextThree.length - 1 ? ", and " : ", ") : null,
            proseNodes(trimPunct(s?.text || "unnamed step"), itemIndex),
            str(s?.owner) ? ` (${s.owner.trim()})` : null,
          ]),
          extra > 0 ? ` — plus ${extra} more ${extra === 1 ? "step" : "steps"} remaining.` : "."
        ));
      }

      if (rel.sourcesDisagree) {
        nodes.push(h("p", "release-disagree", makeChip("sources disagree", "alert"), ` ${cap(rel.disagreementNote)}.`));
      }
      if (rel.lastShipped && str(rel.lastShipped.name)) {
        const shippedUrl = safeHttpUrl(rel.lastShipped.url);
        const atMs = parseIso(rel.lastShipped.at);
        nodes.push(h("p", "release-footnote", "Last shipped: ",
          shippedUrl ? makeLink(shippedUrl, rel.lastShipped.name.trim()) : rel.lastShipped.name.trim(),
          atMs !== null ? [" (", makeTime(rel.lastShipped.at, `${formatDuration(nowMs - atMs)} ago`), ")"] : null,
          "."
        ));
      }
      container.replaceChildren(...nodes);
    });
  }

  function formatLaneCounts(counts) {
    if (!counts || typeof counts !== "object") return "not reported";
    const parts = [];
    const prs = counts.prs && typeof counts.prs === "object" ? counts.prs : {};
    const prOpen = typeof counts.prTotal === "number" ? counts.prTotal : 0;
    const detail = ["draft", "ready", "approved", "blocked"].filter((k) => typeof prs[k] === "number" && prs[k] > 0).map((k) => `${prs[k]} ${k}`);
    if (prOpen > 0) parts.push(`${prOpen} open ${prOpen === 1 ? "PR" : "PRs"}${detail.length ? ` (${detail.join(", ")})` : ""}`);
    if (typeof counts.issueTotal === "number" && counts.issueTotal > 0) parts.push(`${counts.issueTotal} open ${counts.issueTotal === 1 ? "issue" : "issues"}`);
    if (typeof prs.merged === "number" && prs.merged > 0) parts.push(`${prs.merged} merged`);
    return parts.length > 0 ? parts.join(", ") : "none open";
  }

  function renderSessions(state, nowMs, itemIndex) {
    const countEl = document.getElementById("sessions-count");
    renderSectionSafely("sessions-body", (container) => {
      const lanes = Array.isArray(state?.lanes) ? state.lanes : [];
      const repLanes = Array.isArray(state?.boardReport?.lanes?.entries) ? state.boardReport.lanes.entries : [];
      if (lanes.length === 0 && repLanes.length === 0) {
        if (countEl) countEl.textContent = "";
        container.replaceChildren(h("p", "muted-note", "Sessions: not reported."));
        return;
      }

      const repByName = new Map(repLanes.filter((r) => str(r?.lane)).map((r) => [r.lane.trim().toUpperCase(), r]));
      const merged = [];
      const seen = new Set();
      for (const lane of lanes) {
        if (!lane || typeof lane !== "object") continue;
        const name = str(lane.name) || str(lane.id) || "Unknown";
        const key = name.toUpperCase();
        seen.add(key);
        merged.push({ key, name, lane, rep: repByName.get(key) || (lane.id ? repByName.get(String(lane.id).toUpperCase()) : null) });
      }
      for (const rl of repLanes) {
        const name = str(rl?.lane);
        if (!name || seen.has(name.toUpperCase())) continue;
        seen.add(name.toUpperCase());
        merged.push({ key: name.toUpperCase(), name, lane: null, rep: rl });
      }

      const workingCount = merged.filter((m) => deriveLaneStatus(m.lane, state?.thresholds) === "working").length;
      if (countEl) countEl.textContent = `${workingCount}/${merged.length} working`;

      const row = (label, ...val) => h("p", "session-dl-row", h("span", "session-dl-label", `${label}:`), ...val);

      container.replaceChildren(h("ul", "sessions-list", merged.map((item) => {
        const status = deriveLaneStatus(item.lane, state?.thresholds);
        const nowText = str(item.lane?.now) || str(item.rep?.for) || str(item.lane?.session?.title);
        const qMs = item.lane?.session?.quietMs;
        const wSince = parseIso(item.rep?.since);
        const mAge = item.lane?.manifestAgeHours;
        const mIso = item.lane?.manifestUpdatedAt;
        const mNode = typeof mAge === "number" && Number.isFinite(mAge)
          ? makeTime(mIso || "", `${formatDuration(mAge * 3600000)} old`)
          : parseIso(mIso) !== null ? makeTime(mIso, `${formatDuration(nowMs - parseIso(mIso))} old`) : "not reported";

        const details = h("details", {
          class: "session-details", open: appState.openLanes.has(item.key),
          ontoggle: () => { if (details.open) appState.openLanes.add(item.key); else appState.openLanes.delete(item.key); },
        },
          h("summary", "",
            h("span", { class: `status-dot status-dot--${status}`, "aria-hidden": "true", title: status }),
            h("span", "session-name", item.name, h("span", "sr-only", ` (${status})`)),
            h("span", "session-excerpt", nowText ? excerptWords(nowText, 5) : "not reported")
          ),
          h("div", "session-panel", h("div", "session-dl",
            row("Status", typeof qMs === "number" && qMs >= 60000 ? `${status} (quiet ${formatDuration(qMs)})` : status),
            row("Now", str(item.lane?.now) ? proseNodes(item.lane.now, itemIndex) : "not reported"),
            row("Waiting on", str(item.rep?.waitingOn)
              ? [proseNodes(item.rep.waitingOn, itemIndex), wSince !== null ? [" for ", makeTime(item.rep.since, formatDuration(nowMs - wSince))] : null]
              : "not reported"),
            row("Owns", str(item.lane?.owns) ? proseNodes(item.lane.owns.trim(), itemIndex) : "not reported"),
            row("Manifest", mNode),
            row("Counts", formatLaneCounts(item.lane?.counts))
          ))
        );
        return h("li", "session-item", details);
      })));
    });
  }

  function renderToday(state, nowMs, itemIndex) {
    renderSectionSafely("today-body", (container) => {
      const tl = deriveTimeline(state);
      if (!tl.reported) { container.replaceChildren(h("p", "muted-note", "Today: not reported.")); return; }
      const items = tl.entries.slice(0, MAX_TIMELINE);
      if (items.length === 0) { container.replaceChildren(h("p", "muted-note", "No events reported yet.")); return; }

      const todayKey = fmtDayKey.format(new Date(nowMs));
      container.replaceChildren(h("ul", "today-list", items.map((ev) => {
        const tLabel = ev.ts === null ? "—"
          : fmtDayKey.format(new Date(ev.ts)) === todayKey ? formatParisTime(ev.ts)
          : `${fmtShortDate.format(new Date(ev.ts))} ${formatParisTime(ev.ts)}`;
        const shortTitle = shortenText(ev.title, 76);
        return h("li", "today-item",
          makeTime(ev.at || "", tLabel, "today-time"),
          h("span", { class: "today-title", title: shortTitle !== ev.title ? ev.title : null },
            ev.url && ev.number ? [makeLink(ev.url, `#${ev.number}`, "ref-link"), " "] : null,
            proseNodes(shortTitle, itemIndex)
          )
        );
      })));
    });
  }

  function render(state) {
    const nowMs = Date.now();
    const itemIndex = buildItemIndex(state);
    appState.latestSignature = deriveSignature(state, nowMs);

    renderMasthead(state, nowMs);
    renderSectionSafely("headline-text", (node) => { node.textContent = deriveHeadline(state, nowMs); });
    renderSinceStrip(state, nowMs, itemIndex);
    renderNeedsYou(state, nowMs, itemIndex);
    renderGoals(state, nowMs, itemIndex);
    renderRelease(state, nowMs, itemIndex);
    renderSessions(state, nowMs, itemIndex);
    renderToday(state, nowMs, itemIndex);
  }

  /* -------------------- Polling & visibility lifecycle -------------------- */

  async function fetchState() {
    if (appState.inFlight) return;
    appState.inFlight = true;
    try {
      const response = await fetch(STATE_URL, { cache: "no-store" });
      if (!response.ok) throw new Error(`HTTP ${response.status}`);
      const data = await response.json();
      if (!data || typeof data !== "object") throw new Error("Invalid state payload");
      appState.lastGoodState = data;
      appState.lastGoodAtMs = Date.now();
      appState.connectionLost = false;
      appState.initialError = false;
      render(data);
    } catch {
      if (appState.lastGoodState) {
        appState.connectionLost = true;
        renderMasthead(appState.lastGoodState, Date.now());
      } else {
        appState.initialError = true;
        renderMasthead(null, Date.now());
        renderSectionSafely("headline-text", (n) => { n.textContent = "Briefing unavailable: waiting for /state.json."; });
      }
    } finally {
      appState.inFlight = false;
    }
  }

  function startPolling() {
    if (appState.pollTimer === null) {
      appState.pollTimer = window.setInterval(() => { if (!document.hidden) fetchState(); }, POLL_MS);
    }
  }

  function stopPolling() {
    if (appState.pollTimer !== null) { window.clearInterval(appState.pollTimer); appState.pollTimer = null; }
  }

  function handleTick() {
    if (document.hidden || !appState.lastGoodState) return;
    const nowMs = Date.now();
    const updatedEl = document.getElementById("masthead-updated");
    const refMs = appState.lastGoodAtMs ?? parseIso(appState.lastGoodState.generatedAt);
    if (updatedEl && refMs !== null) updatedEl.textContent = formatUpdatedAgo(nowMs - refMs);

    if (!appState.autoSaved && appState.latestSignature) {
      appState.visibleSeconds += 1;
      if (appState.visibleSeconds >= AUTO_SEEN_SECONDS) {
        // Persist snapshot for next visit without discarding this session's baseline diff.
        writeStoredSnapshot(appState.latestSignature);
        appState.autoSaved = true;
      }
    }
  }

  function init() {
    appState.baselineSnapshot = readStoredSnapshot();
    fetchState();
    if (!document.hidden) startPolling();
    appState.tickTimer = window.setInterval(handleTick, 1000);

    document.addEventListener("visibilitychange", () => {
      if (document.hidden) {
        stopPolling();
        if (appState.latestSignature) { writeStoredSnapshot(appState.latestSignature); appState.autoSaved = true; }
      } else {
        fetchState();
        startPolling();
      }
    });
  }

  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", init);
  else init();
})();
