"use strict";

// Debug flag: ?calm=1 treats the Needs You list as empty so the calm state can be reviewed.
const DEBUG_CALM = new URLSearchParams(location.search).get("calm") === "1";
const POLL_MS = 15_000;
const PARIS_TZ = "Europe/Paris";
const TIMELINE_LIMIT = 8;

// ------------------------------------------------------------------ Formatters (Europe/Paris, 24h)
const fmt = (opts, loc = "en-GB") => new Intl.DateTimeFormat(loc, { timeZone: PARIS_TZ, ...opts });
const F_TIME = fmt({ hour: "2-digit", minute: "2-digit", hourCycle: "h23" });
const F_HOUR = fmt({ hour: "2-digit", hourCycle: "h23" });
const F_SHORT = fmt({ day: "numeric", month: "short" });
const F_FULL = fmt({ day: "numeric", month: "short", year: "numeric" });
const F_DAY = fmt({ year: "numeric", month: "2-digit", day: "2-digit" }, "en-CA");

function parseDate(iso) {
  if (!iso) return null;
  const d = iso instanceof Date ? iso : new Date(iso);
  return Number.isNaN(d.getTime()) ? null : d;
}
const fmtDate = (f, iso) => { const d = parseDate(iso); return d ? f.format(d) : null; };
const parisTime = (iso) => fmtDate(F_TIME, iso);
const parisHour = (iso) => { const h = fmtDate(F_HOUR, iso); return h ? `${h}:00` : null; };

function formatAgeMs(ms) {
  if (ms == null || !Number.isFinite(ms)) return null;
  const c = Math.max(0, ms);
  if (c < 60_000) return "< 1 min";
  if (c < 3_600_000) return `${Math.round(c / 60_000)} min`;
  if (c < 48 * 3_600_000) return `${Math.round(c / 3_600_000)} h`;
  return `${Math.round(c / 86_400_000)} d`;
}
const ageMsIso = (iso) => { const d = parseDate(iso); return d ? Math.max(0, Date.now() - d.getTime()) : null; };
const ageMsHours = (h) => (typeof h === "number" && Number.isFinite(h) && h >= 0 ? h * 3_600_000 : null);

const cleanText = (s) => String(s).replace(/\{\{\s*ticket\s*:\s*(\d+)\s*\}\}/gi, "ticket #$1").trim();
const normQ = (s) => cleanText(s ?? "").toLowerCase().replace(/\s+/g, " ");
function safeUrl(u) {
  if (typeof u !== "string" || !u.trim()) return null;
  try {
    const p = new URL(u, location.href);
    return p.protocol === "http:" || p.protocol === "https:" ? p.href : null;
  } catch { return null; }
}
// Explicit fallback for absent fields.
function val(x, fallback = "not reported") {
  if (x != null && String(x).trim() !== "") return document.createTextNode(cleanText(x));
  return el("span", { className: "not-reported" }, fallback);
}

// ------------------------------------------------------------------ Safe DOM & static SVG icons
function el(tag, props, ...children) {
  const n = document.createElement(tag);
  if (props) {
    for (const [k, v] of Object.entries(props)) {
      if (v == null || v === false) continue;
      if (k === "className") n.className = v;
      else if (k === "dataset") Object.assign(n.dataset, v);
      else if (k.startsWith("on") && typeof v === "function") n.addEventListener(k.slice(2).toLowerCase(), v);
      else n.setAttribute(k, v === true ? "" : String(v));
    }
  }
  for (const c of children.flat()) {
    if (c != null && c !== false) n.append(typeof c === "string" ? document.createTextNode(c) : c);
  }
  return n;
}

const ICONS = {
  check: [["circle", { cx: 12, cy: 12, r: 9 }], ["path", { d: "M8.5 12.5l2.3 2.3 4.7-5" }]],
  chevron: [["path", { d: "M9 6l6 6-6 6" }]],
  external: [["path", { d: "M14 5h5v5M19 5l-8 8" }], ["path", { d: "M19 14v4a1 1 0 0 1-1 1H6a1 1 0 0 1-1-1V6a1 1 0 0 1 1-1h4" }]],
  terminal: [["rect", { x: 3.5, y: 4.5, width: 17, height: 15, rx: 2.5 }], ["path", { d: "M7.5 10l3 2.5-3 2.5M12.5 15h4" }]],
  pause: [["rect", { x: 6.5, y: 5, width: 3.5, height: 14, rx: 1 }], ["rect", { x: 14, y: 5, width: 3.5, height: 14, rx: 1 }]],
  play: [["path", { d: "M7 5.5l11 6.5-11 6.5z" }]],
};
function icon(name, extra = "") {
  const ns = "http://www.w3.org/2000/svg";
  const svg = document.createElementNS(ns, "svg");
  svg.setAttribute("class", extra ? `ic ${extra}` : "ic");
  svg.setAttribute("viewBox", "0 0 24 24");
  svg.setAttribute("aria-hidden", "true");
  for (const [shape, attrs] of ICONS[name] ?? []) {
    const s = document.createElementNS(ns, shape);
    for (const [k, v] of Object.entries(attrs)) s.setAttribute(k, String(v));
    svg.append(s);
  }
  return svg;
}

// ------------------------------------------------------------------ Preserved UI & poll state
let state = null;
let loadedOnce = false;
let offline = false;
let paused = document.visibilityState === "hidden";
let stateVersion = 0;
let pollTimer = null;

const expandedQuestions = new Set();
const expandedSessions = new Set();
const focusFeedback = new Map(); // paneId -> { text, ok, timer }
const holdBusy = new Set();
let queuedOpen = false;
let heldOpen = false;
let selectedStepIdx = null;
let everythingOpen = false;
let timelineShowAll = false;

function patchSection(host, ...nodes) {
  const active = document.activeElement;
  const focusId = active && host.contains(active) ? active.dataset?.focusId : null;
  const scrollX = new Map([...host.querySelectorAll("[data-scroll-x]")].map((s) => [s.dataset.scrollX, s.scrollLeft]));
  host.replaceChildren(...nodes.flat().filter(Boolean));
  for (const s of host.querySelectorAll("[data-scroll-x]")) {
    if (scrollX.has(s.dataset.scrollX)) s.scrollLeft = scrollX.get(s.dataset.scrollX);
  }
  if (focusId) host.querySelector(`[data-focus-id="${CSS.escape(focusId)}"]`)?.focus({ preventScroll: true });
}
const secHead = (id, title, meta) => el("div", { className: "sec-head" },
  el("h2", { id, className: "sec-title" }, title), meta ?? null);
const emptySection = (host, id, title, msg = "Not reported", cls = "not-reported") =>
  patchSection(host, secHead(id, title), el("p", { className: cls }, msg));

// ------------------------------------------------------------------ Selectors
const heldSet = (s) => new Set((s?.held ?? []).map((h) => h?.sessionKey).filter(Boolean));

function collectNeedsYou(s, heldKeys) {
  const br = s?.boardReport?.needsYou?.entries;
  const live = s?.liveAsks;
  const asks = s?.board?.asks;
  const hasAny = Boolean(s?.boardReport?.needsYou?.reported || Array.isArray(br) || Array.isArray(live) || Array.isArray(asks));
  const byKey = new Map();
  const urgent = [];

  for (const e of br ?? []) {
    if (!e?.question || !String(e.question).trim()) continue;
    const key = normQ(e.question);
    if (byKey.has(key)) continue;
    const item = {
      id: `br:${key.slice(0, 40)}`, question: cleanText(e.question), unblocks: e.unblocks ?? null,
      since: e.asked ?? e.since ?? null, source: e.lane ? String(e.lane).toUpperCase() : null,
      paneId: e.paneId ?? null, sessionKey: e.sessionKey ?? null, url: safeUrl(e.url),
    };
    byKey.set(key, item);
    urgent.push(item);
  }
  for (let i = 0; i < (live?.length ?? 0); i++) {
    const a = live[i];
    if (!a?.question || !String(a.question).trim()) continue;
    const key = normQ(a.question);
    const source = a.lane ? String(a.lane).toUpperCase() : [a.session, a.tab].filter(Boolean).join(" › ") || null;
    if (byKey.has(key)) {
      const ex = byKey.get(key);
      ex.paneId ??= a.paneId ?? null;
      ex.sessionKey ||= a.sessionKey ?? null;
      ex.source ||= source;
      ex.url ||= safeUrl(a.url);
      ex.since ||= a.since ?? null;
      continue;
    }
    const item = {
      id: a.id ? `live:${a.id}` : `live:${i}`, question: cleanText(a.question), unblocks: a.unblocks ?? null,
      since: a.since ?? null, source, paneId: a.paneId ?? null, sessionKey: a.sessionKey ?? null, url: safeUrl(a.url),
    };
    byKey.set(key, item);
    urgent.push(item);
  }
  for (const it of urgent) {
    it.ageMs = ageMsIso(it.since);
    it.held = Boolean(it.sessionKey && heldKeys.has(it.sessionKey));
  }
  // Held asks were postponed on purpose: they leave the urgent column and wait in a quiet disclosure.
  const byAge = (a, b) => (b.ageMs ?? -1) - (a.ageMs ?? -1);
  const active = urgent.filter((x) => !x.held).sort(byAge);
  const held = urgent.filter((x) => x.held).sort(byAge);

  const laneNames = new Map((s?.board?.lanes ?? []).map((l) => [String(l.id).toLowerCase(), l.name]));
  const queued = [];
  const qSeen = new Set();
  for (const a of asks ?? []) {
    if (!a || a.status === "replied" || !a.question || !String(a.question).trim()) continue;
    const key = normQ(a.question);
    if (byKey.has(key) || qSeen.has(key)) continue;
    qSeen.add(key);
    queued.push({
      id: a.id || `q:${queued.length}`, question: cleanText(a.question), unblocks: a.unblocks,
      lane: laneNames.get(String(a.lane ?? "").toLowerCase()) || (a.lane ? String(a.lane).toUpperCase() : null),
      ageMs: ageMsIso(a.since) ?? ageMsHours(a.ageHours),
      url: safeUrl(a.answer?.url) || (a.refs ?? []).map((r) => safeUrl(r?.url)).find(Boolean) || null,
      paneId: a.answer?.paneId ?? null,
    });
  }
  return { hasAny, urgent: DEBUG_CALM ? [] : active, held: DEBUG_CALM ? [] : held, queued: DEBUG_CALM ? [] : queued };
}

function lastResolvedNote(s) {
  const replied = (s?.board?.asks ?? [])
    .filter((a) => a?.status === "replied")
    .map((a) => parseDate(a.resolvedAt || a.updatedAt || a.since))
    .filter(Boolean).sort((a, b) => b - a);
  if (replied.length) return `Last resolved ${formatAgeMs(Date.now() - replied[0].getTime())} ago`;
  const shipped = s?.board?.release?.lastShipped?.at || s?.release?.lastShipped?.at;
  if (parseDate(shipped)) return `Last release ${fmtDate(F_SHORT, shipped)}`;
  const tl = s?.board?.timeline?.entries ?? s?.boardReport?.timeline?.entries ?? [];
  const latest = tl.map((e) => parseDate(e?.at)).filter(Boolean).sort((a, b) => b - a)[0];
  return latest ? `Last event ${fmtDate(F_SHORT, latest)} at ${parisTime(latest)}` : null;
}

function collectRelease(s) {
  const rc = s?.board?.releaseChecklist;
  const rel = s?.board?.release ?? s?.release?.declared ?? s?.release;
  const steps = Array.isArray(rc?.steps) && rc.steps.length ? rc.steps
    : (Array.isArray(s?.boardReport?.release?.entries) ? s.boardReport.release.entries : []);
  if (!steps.length && !rc?.reported && !rel) return null;

  const blockers = Array.isArray(rc?.blockers) ? rc.blockers : [];
  const isBlocked = (st) => !st?.done && blockers.some((b) => b?.text === st?.text && (b?.owner ?? null) === (st?.owner ?? null));
  const doneCount = typeof rc?.doneCount === "number" ? rc.doneCount : steps.filter((x) => x?.done).length;
  const totalCount = steps.length || (doneCount + (rc?.remainingCount ?? 0));
  const nextIdx = steps.findIndex((st) => !st?.done);

  const parts = [];
  if (totalCount > 0) parts.push(`${doneCount} of ${totalCount}`);
  if (blockers.length > 0) parts.push(`blocked by ${blockers.length}`);
  else if (rc?.label && rc.status !== "not-reported") parts.push(rc.label.toLowerCase());

  const checklistBlocked = rc?.status === "blocked" || blockers.length > 0;
  const relState = rel?.state ? String(rel.state).toLowerCase() : null;
  let contradiction = null;
  if (relState && checklistBlocked && ["shipped", "ready", "green"].includes(relState)) {
    contradiction = `state says ${rel.state}, checklist is ${rc?.status || "blocked"}`;
  } else if (relState === "blocked" && rc?.status === "ready") {
    contradiction = `state says ${rel.state}, checklist is ready`;
  }
  const pillLabel = rc?.reported ? (rc.label || rc.status) : (rel?.state || null);
  const pillTone = checklistBlocked ? "red"
    : ["teal", "green"].includes(rc?.tone) || rel?.light === "green" ? "green"
    : rc?.tone === "amber" || rel?.light === "amber" ? "amber"
    : rc?.tone === "red" || rel?.light === "red" ? "red" : "quiet";

  return {
    steps, blockers, isBlocked, nextIdx, summary: parts.join(" · ") || null,
    pillLabel, pillTone, contradiction, eta: rel?.eta || null, blocker: rel?.blocker || null,
  };
}

/* Session classification rules (applied in order):
 * 1. Parked (held): held[] contains the session's sessionKey.
 * 2. Stale: lane flagged stale or manifestAgeHours > thresholds.staleManifestHours;
 *    for otherSessions, quietMs > staleLaneMinutes (working) or staleManifestHours (idle).
 * 3. Waiting: the lane has a waitingOn (boardReport.lanes[] or board.lanes[].waitingOn) and is idle,
 *    or it waits on the operator ("your call…"). A working lane that waits on a peer stays Working.
 * 4. Parked: idle with nothing awaited.
 * 5. Working: state === "working" otherwise.
 */
function classifySession(sess, heldKeys, thresholds) {
  if (sess.sessionKey && heldKeys.has(sess.sessionKey)) return "parked";
  const staleManifestH = thresholds?.staleManifestHours ?? 12;
  const staleLaneMs = (thresholds?.staleLaneMinutes ?? 30) * 60_000;
  if (sess.isOther) {
    const limit = sess.state === "working" ? staleLaneMs : staleManifestH * 3_600_000;
    if (typeof sess.quietMs === "number" && sess.quietMs > limit) return "stale";
    return sess.state === "working" ? "working" : "parked";
  }
  if (sess.stale || (typeof sess.manifestAgeHours === "number" && sess.manifestAgeHours > staleManifestH)) return "stale";
  if (sess.waitingOn && (sess.state !== "working" || /^(your|you)\b/i.test(sess.waitingOn))) return "waiting";
  return sess.state === "working" ? "working" : "parked";
}

function collectSessions(s, heldKeys) {
  const bLanes = s?.board?.lanes ?? [], rLanes = s?.lanes ?? [];
  const repLanes = s?.boardReport?.lanes?.entries ?? [], others = s?.otherSessions ?? [];
  if (!bLanes.length && !rLanes.length && !repLanes.length && !others.length) return null;

  const rawBy = new Map(rLanes.map((l) => [String(l?.name ?? l?.id ?? "").toLowerCase(), l]));
  const repBy = new Map(repLanes.map((l) => [String(l?.lane ?? "").toLowerCase(), l]));
  const seen = new Set(), list = [];

  const addLane = (bl, rl, rep) => {
    const name = bl?.name || rl?.name || rep?.lane || bl?.id || rl?.id || "Unknown";
    const key = String(name).toLowerCase();
    if (seen.has(key)) return;
    seen.add(key);
    const wArr = Array.isArray(bl?.waitingOn) ? bl.waitingOn.filter(Boolean) : [];
    const waitTxt = rep?.waitingOn || bl?.board?.waitingOn || (wArr.length ? wArr.join(", ") : null);
    const sess = rl?.session ?? null;
    list.push({
      id: `lane:${bl?.id || rl?.id || key}`, name, isOther: false,
      state: bl?.state || (sess?.working ? "working" : "idle"),
      goal: bl?.goal || rep?.for || bl?.board?.for || null, why: bl?.why || null,
      now: bl?.now || rl?.now || null, owns: rl?.owns || null, doesNotOwn: rl?.doesNotOwn || bl?.notTheirs || null,
      waitingOn: waitTxt ? cleanText(waitTxt) : null, waitingSince: rep?.since || bl?.board?.since || null,
      stale: Boolean(bl?.stale), manifestAgeHours: bl?.manifestAgeHours ?? rl?.manifestAgeHours ?? null,
      paneId: bl?.paneId ?? sess?.paneId ?? null, tab: bl?.tab || sess?.tab || rl?.tab || null,
      quietMs: bl?.quietMs ?? sess?.quietMs ?? null, sessionKey: sess?.sessionKey ?? null,
      landedToday: Array.isArray(bl?.landedToday) ? bl.landedToday : null,
    });
  };

  for (const bl of bLanes) { const k = String(bl?.name ?? bl?.id ?? "").toLowerCase(); addLane(bl, rawBy.get(k), repBy.get(k)); }
  for (const rl of rLanes) {
    if (String(rl?.id).toLowerCase() === "unlabelled" && !rl?.session) continue;
    const k = String(rl?.name ?? rl?.id ?? "").toLowerCase();
    addLane(null, rl, repBy.get(k));
  }
  for (const rep of repLanes) { const k = String(rep?.lane ?? "").toLowerCase(); addLane(null, rawBy.get(k), rep); }
  others.forEach((o, i) => o && list.push({
    id: `other:${o.sessionKey || o.paneId || i}`, isOther: true,
    name: [o.session, o.tab].filter(Boolean).join(" › ") || null,
    state: o.working ? "working" : "idle", now: o.working ? "Active session" : "Idle session",
    paneId: o.paneId ?? null, tab: o.tab ?? null, sessionName: o.session ?? null,
    quietMs: o.quietMs ?? null, sessionKey: o.sessionKey ?? null,
  }));

  const groups = { working: [], waiting: [], parked: [], stale: [] };
  for (const sess of list) {
    sess.held = Boolean(sess.sessionKey && heldKeys.has(sess.sessionKey));
    sess.group = classifySession(sess, heldKeys, s?.thresholds);
    groups[sess.group].push(sess);
  }
  return { total: list.length, groups };
}

function collectTimeline(s) {
  const b = s?.board?.timeline?.entries, r = s?.boardReport?.timeline?.entries;
  const src = Array.isArray(b) && b.length ? b
    : Array.isArray(r) && r.length ? r.map((e) => ({ kind: "event", at: e?.at, title: e?.event }))
    : (Array.isArray(b) || Array.isArray(r)) ? [] : null;
  if (!src) return null;

  const laneNames = new Map((s?.board?.lanes ?? []).map((l) => [String(l.id).toLowerCase(), l.name]));
  const parsed = src.map((e) => {
    const d = parseDate(e?.at);
    return d ? {
      kind: e.kind || "event", at: e.at, ts: d.getTime(), dayKey: fmtDate(F_DAY, d),
      hour: parisHour(d), time: parisTime(d), title: e.title ? cleanText(e.title) : null,
      lane: e.lane ? (laneNames.get(String(e.lane).toLowerCase()) || String(e.lane).toUpperCase()) : null,
      number: e.number ?? null, url: safeUrl(e.url),
    } : null;
  }).filter(Boolean).sort((a, b) => b.ts - a.ts);

  if (!parsed.length) return { entries: [], dateNote: null };
  const today = parsed.filter((e) => e.dayKey === fmtDate(F_DAY, new Date()));
  if (today.length) return { entries: today, dateNote: null };
  return { entries: parsed.filter((e) => e.dayKey === parsed[0].dayKey), dateNote: fmtDate(F_FULL, parsed[0].at) };
}

// ------------------------------------------------------------------ Shared controls & renderers
function focusControls(paneId, focusId) {
  const key = paneId != null ? String(paneId) : null;
  const fb = key ? focusFeedback.get(key) : null;
  const btn = el("button", {
    type: "button", className: "btn", disabled: !key,
    title: key ? `Focus pane ${key}` : "Pane ID not reported for this item",
    dataset: { focusId }, onClick: () => key && postFocus(key),
  }, icon("terminal", "ic-sm"), "Jump to tab");
  return fb ? [btn, el("span", { className: `action-feedback${fb.ok ? "" : " is-err"}`, role: "status", "aria-live": "polite" }, fb.text)] : [btn];
}

function holdControl(sessionKey, isHeld, focusId) {
  if (!sessionKey) return null;
  return el("button", {
    type: "button", className: "btn btn-ghost", disabled: holdBusy.has(sessionKey),
    dataset: { focusId }, onClick: () => postHoldToggle(sessionKey, isHeld),
  }, icon(isHeld ? "play" : "pause", "ic-sm"), isHeld ? "Release hold" : "Hold session");
}

function renderHeader(needs, release, sessions) {
  const repo = state?.repo ? String(state.repo).split("/").pop() : null;
  let phrase = loadedOnce && !state ? "Unable to reach board" : "Loading…";
  if (state) {
    const active = needs.urgent.length;
    const working = sessions?.groups.working.length ?? 0;
    const blocked = release?.pillTone === "red" ? " · release blocked" : "";
    if (active > 0) phrase = `${active} item${active === 1 ? "" : "s"} need${active === 1 ? "s" : ""} you${blocked}`;
    else if (needs.held.length > 0) phrase = `Nothing urgent · ${needs.held.length} held${blocked}`;
    else phrase = `Nothing needs you${blocked || (working ? ` · ${working} working` : "")}`;
  }
  const clock = parisTime(state?.generatedAt);
  const pollCls = offline ? "poll-pill is-offline" : paused ? "poll-pill is-paused" : "poll-pill";
  patchSection(document.getElementById("header"),
    el("div", { className: "header-left" },
      el("h1", { className: "brand" }, "Inbox", repo ? el("span", { className: "brand-repo" }, ` · ${repo}`) : null),
      el("span", { className: "status-phrase" }, phrase)),
    el("div", { className: "header-right" },
      el("span", null, offline ? `offline — last update ${clock ?? "not reported"}` : `updated ${clock ?? "not reported"}`),
      el("span", { className: pollCls, title: "Refreshes every 15 s while visible" },
        el("span", { className: "poll-dot", "aria-hidden": "true" }), offline ? "Offline" : paused ? "Paused" : "Live")));
}

function renderQueued(queued) {
  if (!queued.length) return null;
  return el("details", {
    className: "quiet-details", open: queuedOpen,
    onToggle: (e) => { if (e.currentTarget.isConnected) queuedOpen = e.currentTarget.open; },
  },
    el("summary", { className: "quiet-summary", dataset: { focusId: "queued-summary" } }, icon("chevron", "ic-sm chev"), `Queued asks (${queued.length})`),
    el("ul", { className: "queued-list" }, queued.map((q) => {
      const unblocks = typeof q.unblocks === "number" ? `Unblocks ${q.unblocks} item${q.unblocks === 1 ? "" : "s"}` : (q.unblocks ? `Unblocks: ${cleanText(q.unblocks)}` : null);
      return el("li", { className: "queued-row" },
        el("div", { className: "queued-q clamped" }, q.question),
        el("div", { className: "queued-meta" },
          q.lane ? el("span", { className: "lane-tag" }, q.lane) : val(null),
          unblocks ? el("span", null, unblocks) : null,
          el("span", { className: q.ageMs != null ? "" : "not-reported" }, q.ageMs != null ? `waiting ${formatAgeMs(q.ageMs)}` : "age not reported"),
          q.url ? el("a", { className: "inline-link", href: q.url, target: "_blank", rel: "noopener" }, "Open") : null));
    })));
}

function needCard(it) {
  const exp = expandedQuestions.has(it.id);
  const ageH = it.ageMs != null ? it.ageMs / 3_600_000 : null;
  const urgCls = it.held ? " is-held" : ageH >= 12 ? " is-urgent" : ageH >= 2 ? " is-aged" : "";
  const unblocks = typeof it.unblocks === "number" ? `${it.unblocks} item${it.unblocks === 1 ? "" : "s"}` : val(it.unblocks);
  return el("article", { className: `need-card${urgCls}` },
    el("div", { className: "need-top" },
      el("div", { className: "need-source" }, it.source ? el("span", { className: "lane-tag" }, it.source) : el("span", { className: "not-reported" }, "session not reported"), it.held ? el("span", { className: "held-tag" }, "Held") : null),
      el("span", { className: it.ageMs != null ? "need-age" : "need-age not-reported" }, it.ageMs != null ? `waiting ${formatAgeMs(it.ageMs)}` : "age not reported")),
    el("button", {
      type: "button", className: "need-q-btn", "aria-expanded": String(exp), dataset: { focusId: `q:${it.id}` },
      onClick: () => { exp ? expandedQuestions.delete(it.id) : expandedQuestions.add(it.id); render(); },
    }, el("span", { className: exp ? "" : "clamped" }, it.question), it.question.length > 72 ? el("span", { className: "need-expand-hint" }, exp ? "Show less" : "Show full") : null),
    el("p", { className: "need-unblocks" }, el("span", { className: "need-unblocks-label" }, "Unblocks: "), unblocks),
    el("div", { className: "need-actions" },
      it.url ? el("a", { className: "btn btn-accent", href: it.url, target: "_blank", rel: "noopener" }, "Open", icon("external", "ic-sm")) : null,
      ...focusControls(it.paneId, `focus:${it.id}`), holdControl(it.sessionKey, it.held, `hold:${it.id}`)));
}

function renderHeld(held) {
  if (!held.length) return null;
  return el("details", {
    className: "quiet-details", open: heldOpen,
    onToggle: (e) => { if (e.currentTarget.isConnected) heldOpen = e.currentTarget.open; },
  },
    el("summary", { className: "quiet-summary", dataset: { focusId: "held-summary" } }, icon("chevron", "ic-sm chev"), `Held by you (${held.length})`),
    el("div", { className: "needs-list" }, held.map(needCard)));
}

function renderNeedsYou(needs) {
  const host = document.getElementById("sec-needs");
  if (!state || !needs.hasAny) return emptySection(host, "h-needs", "Needs you");
  if (!needs.urgent.length) {
    const sub = lastResolvedNote(state);
    return patchSection(host,
      el("h2", { id: "h-needs", className: "sr-only" }, "Needs you"),
      el("div", { className: "calm-line" },
        el("span", { className: "calm-check" }, icon("check")),
        el("span", { className: "calm-text" }, "Nothing needs you."),
        sub ? el("span", { className: "calm-sub" }, sub) : null),
      renderHeld(needs.held),
      renderQueued(needs.queued));
  }

  patchSection(host, secHead("h-needs", "Needs you", el("span", { className: "sec-meta" }, `${needs.urgent.length} awaiting`)),
    el("div", { className: "needs-list" }, needs.urgent.map(needCard)), renderHeld(needs.held), renderQueued(needs.queued));
}

function renderReleasePath(rel) {
  const host = document.getElementById("sec-release");
  if (!state || !rel) return emptySection(host, "h-release", "Release path");
  if (selectedStepIdx != null && selectedStepIdx >= rel.steps.length) selectedStepIdx = null;
  const sel = selectedStepIdx != null ? rel.steps[selectedStepIdx] : null;
  const stepStatus = (st, i) => (st?.done ? "Done" : rel.isBlocked(st) ? "Blocked" : i === rel.nextIdx ? "Next" : "Pending");

  const nodes = rel.steps.map((st, idx) => {
    const status = stepStatus(st, idx);
    const text = st?.text ? cleanText(st.text) : "not reported";
    const owner = st?.owner ? cleanText(st.owner) : "not reported";
    const cls = `step-item${st?.done ? " is-done" : ""}${rel.isBlocked(st) ? " is-blocked" : ""}${idx === rel.nextIdx ? " is-next" : ""}`;
    return el("li", { className: cls }, el("button", {
      type: "button", className: "step-btn", title: `${text} · Owner: ${owner} (${status})`,
      "aria-label": `Step ${idx + 1} of ${rel.steps.length}: ${text} — Owner: ${owner} (${status})`,
      "aria-expanded": String(selectedStepIdx === idx), dataset: { focusId: `step:${idx}` },
      onClick: () => { selectedStepIdx = selectedStepIdx === idx ? null : idx; render(); },
    }, el("span", { className: "step-dot", "aria-hidden": "true" }, st?.done ? "✓" : rel.isBlocked(st) ? "!" : ""),
      el("span", { className: "step-label clamped" }, text)));
  });

  patchSection(host,
    secHead("h-release", "Release path", rel.pillLabel ? el("span", { className: `state-pill ${rel.pillTone}` }, rel.pillLabel) : null),
    el("div", { className: "release-summary-line" }, rel.summary ? el("strong", null, rel.summary) : val(null), rel.eta ? el("span", { className: "muted" }, `ETA: ${cleanText(rel.eta)}`) : null),
    rel.steps.length ? el("div", { className: "stepper-scroll", dataset: { scrollX: "stepper" } }, el("ol", { className: "stepper" }, nodes)) : el("p", { className: "not-reported" }, "Checklist steps not reported"),
    sel ? el("div", { className: "step-detail" }, el("strong", null, sel.text ? cleanText(sel.text) : "not reported"), el("span", { className: "muted" }, "Owner: ", val(sel.owner), ` · ${stepStatus(sel, selectedStepIdx)}`)) : null,
    rel.blocker ? el("p", { className: "release-note" }, "Blocker: ", val(rel.blocker)) : null,
    rel.contradiction ? el("p", { className: "release-note release-contradiction" }, `Note: ${rel.contradiction}`) : null);
}

function renderSessionDetail(sess) {
  if (sess.isOther) {
    const quiet = formatAgeMs(sess.quietMs);
    return el("div", { className: "session-detail" },
      el("dl", { className: "detail-grid" },
        el("dt", null, "Session"), el("dd", null, val(sess.sessionName)),
        el("dt", null, "Tab"), el("dd", null, val(sess.tab)),
        el("dt", null, "Activity"), el("dd", null, `${sess.state === "working" ? "Working" : "Idle"}${sess.held ? " · held" : ""}${quiet ? ` · quiet ${quiet}` : ""}`)),
      el("div", { className: "need-actions" }, ...focusControls(sess.paneId, `sf:${sess.id}`), holdControl(sess.sessionKey, sess.held, `sh:${sess.id}`)));
  }
  const wClock = parisTime(sess.waitingSince), wAge = formatAgeMs(ageMsIso(sess.waitingSince));
  const waitNode = sess.waitingOn ? el("span", null, sess.waitingOn, wClock ? el("span", { className: "muted" }, ` (since ${wClock}${wAge ? ` · ${wAge}` : ""})`) : null) : val(null);
  const landed = sess.landedToday == null ? val(null) : !sess.landedToday.length ? el("span", { className: "muted" }, "None today") : el("ul", { className: "landed-list" },
    sess.landedToday.slice(0, 3).map((it) => {
      const u = safeUrl(it?.url), txt = `${it?.number ? `#${it.number} ` : ""}${it?.title ? cleanText(it.title) : "not reported"}`;
      return el("li", { className: "landed-item" }, u ? el("a", { href: u, target: "_blank", rel: "noopener" }, txt) : txt);
    }),
    sess.landedToday.length > 3 ? el("li", { className: "muted" }, `+ ${sess.landedToday.length - 3} more today`) : null);

  return el("div", { className: "session-detail" },
    el("dl", { className: "detail-grid" },
      el("dt", null, "Goal"), el("dd", null, val(sess.goal)),
      el("dt", null, "Why"), el("dd", null, val(sess.why)),
      el("dt", null, "Waiting on"), el("dd", null, waitNode),
      el("dt", null, "Owns"), el("dd", null, val(sess.owns)),
      el("dt", null, "Does not own"), el("dd", null, val(sess.doesNotOwn)),
      el("dt", null, "Landed today"), el("dd", null, landed)),
    el("div", { className: "need-actions" }, ...focusControls(sess.paneId, `sf:${sess.id}`), holdControl(sess.sessionKey, sess.held, `sh:${sess.id}`)));
}

// One-line row text: what a waiting lane waits on, else what it is doing now.
const rowText = (sess) => (sess.group === "waiting" && sess.waitingOn ? `Waiting on ${sess.waitingOn}` : sess.now || sess.goal);

function sessionRowAge(sess) {
  const wait = formatAgeMs(ageMsIso(sess.waitingSince)), quiet = formatAgeMs(sess.quietMs), manifest = formatAgeMs(ageMsHours(sess.manifestAgeHours));
  if (sess.group === "waiting") return wait || quiet || manifest;
  if (sess.group === "stale") return (sess.isOther ? quiet : manifest) || quiet || wait;
  return quiet || manifest || wait;
}

function renderSessions(sessions) {
  const host = document.getElementById("sec-sessions");
  if (!state || !sessions) return emptySection(host, "h-sessions", "Everything else");
  const order = [["working", "Working"], ["waiting", "Waiting"], ["parked", "Parked"], ["stale", "Stale"]];
  const groups = order.filter(([k]) => sessions.groups[k].length).map(([k, title]) => el("div", null,
    el("h3", { className: "group-head" }, el("span", { className: `dot ${k}`, "aria-hidden": "true" }), `${title} · ${sessions.groups[k].length}`),
    el("ul", { className: "session-list" }, sessions.groups[k].map((sess) => {
      const open = expandedSessions.has(sess.id), age = sessionRowAge(sess);
      const panelId = `panel-${sess.id.replace(/[^a-z0-9_-]/gi, "_")}`;
      return el("li", { className: "session-entry" },
        el("button", {
          type: "button", className: "session-row-btn", "aria-expanded": String(open), "aria-controls": panelId,
          dataset: { focusId: `sess:${sess.id}` },
          onClick: () => { open ? expandedSessions.delete(sess.id) : expandedSessions.add(sess.id); render(); },
        },
          el("span", { className: `dot ${k}`, "aria-hidden": "true" }),
          el("span", { className: `session-name${sess.isOther ? " is-other" : ""}` }, sess.name ?? "not reported"),
          el("span", { className: "session-now" }, rowText(sess) ? cleanText(rowText(sess)) : val(null)),
          el("span", { className: age ? "session-age" : "session-age not-reported", title: { waiting: "Waiting for", stale: sess.isOther ? "Quiet for" : "Manifest last updated", parked: "Quiet for", working: "Quiet for" }[sess.group] }, age ?? "age not reported")),
        open ? el("div", { id: panelId }, renderSessionDetail(sess)) : null);
    }))));

  patchSection(host, el("details", {
    open: everythingOpen,
    onToggle: (e) => { if (e.currentTarget.isConnected) everythingOpen = e.currentTarget.open; },
  },
    el("summary", { className: "everything-summary", dataset: { focusId: "everything-summary" } },
      icon("chevron", "ic-sm chev"), `Everything else · ${sessions.total} session${sessions.total === 1 ? "" : "s"}`),
    el("div", { className: "session-groups" }, groups)));
}

function renderToday(tl) {
  const host = document.getElementById("sec-today");
  if (!state || !tl) return emptySection(host, "h-today", "Today");
  if (!tl.entries.length) return emptySection(host, "h-today", "Today", "No events reported today.", "muted");

  const visible = timelineShowAll ? tl.entries : tl.entries.slice(0, TIMELINE_LIMIT);
  const byHour = [];
  for (const it of visible) {
    const last = byHour[byHour.length - 1];
    if (last && last.hour === it.hour) last.items.push(it);
    else byHour.push({ hour: it.hour || "Time", items: [it] });
  }
  const hours = byHour.map((g) => el("div", { className: "hour-group" },
    el("h3", { className: "hour-label" }, g.hour),
    el("ul", { className: "timeline-list" }, g.items.map((it) => {
      const text = it.title ? (it.number && !it.title.includes(`#${it.number}`) ? `${it.title} (#${it.number})` : it.title) : null;
      const titleEl = it.url
        ? el("a", { className: "tl-title clamped", href: it.url, target: "_blank", rel: "noopener" }, text ?? "not reported")
        : el("span", { className: "tl-title clamped" }, text ?? val(null));
      return el("li", { className: "tl-row" },
        el("span", { className: "tl-time" }, it.time ?? "—"),
        el("span", { className: `tl-kind ${it.kind === "pr-merged" ? "pr-merged" : "event"}`, title: it.kind, "aria-hidden": "true" }),
        el("div", { className: "tl-body" }, titleEl, it.lane ? el("span", { className: "lane-tag" }, it.lane) : null));
    }))));

  const toggle = tl.entries.length > TIMELINE_LIMIT ? el("button", {
    type: "button", className: "btn tl-toggle", dataset: { focusId: "tl-toggle" },
    onClick: () => { timelineShowAll = !timelineShowAll; render(); },
  }, timelineShowAll ? "Show fewer" : `Show all (${tl.entries.length})`) : null;

  patchSection(host,
    secHead("h-today", "Today", el("span", { className: "sec-meta" }, tl.dateNote ? `Showing ${tl.dateNote} · ${tl.entries.length} events` : `${tl.entries.length} event${tl.entries.length === 1 ? "" : "s"}`)),
    hours, toggle);
}

function render() {
  const heldKeys = heldSet(state);
  const needs = collectNeedsYou(state, heldKeys);
  const release = collectRelease(state);
  const sessions = collectSessions(state, heldKeys);
  renderHeader(needs, release, sessions);
  renderNeedsYou(needs);
  renderReleasePath(release);
  renderSessions(sessions);
  renderToday(collectTimeline(state));
}

// ------------------------------------------------------------------ Network & polling
async function fetchState() {
  const v = ++stateVersion;
  try {
    const res = await fetch("/state.json", { cache: "no-store" });
    if (v !== stateVersion) return;
    if (!res.ok) throw new Error(`HTTP ${res.status}`);
    const data = await res.json();
    if (v !== stateVersion) return;
    state = data;
    offline = false;
  } catch {
    if (v === stateVersion) offline = true;
  } finally {
    loadedOnce = true;
    render();
  }
}

async function postFocus(paneId) {
  const prev = focusFeedback.get(paneId);
  if (prev?.timer) clearTimeout(prev.timer);
  try {
    const res = await fetch("/focus", { method: "POST", body: paneId });
    const timer = setTimeout(() => { focusFeedback.delete(paneId); render(); }, 3500);
    focusFeedback.set(paneId, { text: res.ok ? "Focused tab" : "Could not focus tab", ok: res.ok, timer });
  } catch {
    const timer = setTimeout(() => { focusFeedback.delete(paneId); render(); }, 3500);
    focusFeedback.set(paneId, { text: "Server unreachable", ok: false, timer });
  }
  render();
}

async function postHoldToggle(sessionKey, isHeld) {
  holdBusy.add(sessionKey);
  render();
  try {
    const res = await fetch(isHeld ? "/unhold" : "/hold", { method: "POST", body: sessionKey });
    if (!res.ok) { await fetchState(); return; }
    const next = await res.json();
    if (next && typeof next === "object") { ++stateVersion; state = next; offline = false; }
    else await fetchState();
  } catch {
    offline = true;
  } finally {
    holdBusy.delete(sessionKey);
    render();
  }
}

function schedulePoll() {
  clearTimeout(pollTimer);
  if (document.visibilityState === "hidden") return;
  pollTimer = setTimeout(async () => { await fetchState(); schedulePoll(); }, POLL_MS);
}

document.addEventListener("visibilitychange", () => {
  paused = document.visibilityState === "hidden";
  if (paused) { clearTimeout(pollTimer); render(); }
  else fetchState().then(schedulePoll);
});

render();
fetchState().then(schedulePoll);
