"use strict";

var PARIS_TZ = "Europe/Paris";
var POLL_MS = 15000;
var AGE_TICK_MS = 30000;
var USAGE_REOPEN_TTL_MS = 60000;
var USAGE_STALE_MS = 15 * 60000;
var FRESHNESS_SHOW_AGE_MS = 5 * 60000;
var FRESHNESS_STALE_MS = 15 * 60000;
var MERGED_CHUNK_SIZE = 40;
var THEME_STORAGE_KEY = "orch-board-theme";
var SVG_NS = "http://www.w3.org/2000/svg";
var ISO_RE = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})$/;
var FEAT_RE = /^feat(?:\([^)]*\))?!?:/i;
var PAGE_LOAD_TIME = Date.now();

var HEALTH_ORDER = [
  "contradictory",
  "restless",
  "stale",
  "waiting",
  "working",
  "parked",
  "idle"
];

var HEALTH_META = {
  contradictory: { status: "blocked", icon: "ob-ic-blocked", label: "Contradictory", word: "contradictory" },
  restless: { status: "stale", icon: "ob-ic-stale", label: "Restless", word: "restless" },
  stale: { status: "stale", icon: "ob-ic-stale", label: "Stale", word: "stale" },
  waiting: { status: "waiting-session", icon: "ob-ic-waiting-session", label: "Waiting", word: "waiting" },
  working: { status: "working", icon: "ob-ic-working", label: "Working", word: "working" },
  parked: { status: "parked", icon: "ob-ic-parked", label: "Parked", word: "parked" },
  idle: { status: "parked", icon: "ob-ic-parked", label: "Idle", word: "idle" },
  unknown: { status: "unknown", icon: "ob-ic-unknown", label: "Unknown", word: "unknown" }
};

var FLOW_STATUS_META = {
  done: { status: "done", step: "done", icon: "ob-ic-done", label: "Done" },
  active: { status: "working", step: "working", icon: "ob-ic-working", label: "In progress" },
  blocked: { status: "blocked", step: "blocked", icon: "ob-ic-blocked", label: "Blocked" },
  "needs-you": { status: "waiting-you", step: "waiting-you", icon: "ob-ic-waiting-you", label: "Waiting for you" },
  queued: { status: "parked", step: "pending", icon: "ob-ic-clock", label: "Queued" },
  unknown: { status: "unknown", step: "unknown", icon: "ob-ic-unknown", label: "Unknown" }
};

var RELEASE_STATUS_META = {
  blocked: { status: "blocked", icon: "ob-ic-blocked", label: "Blocked" },
  preparing: { status: "working", icon: "ob-ic-working", label: "Preparing" },
  ready: { status: "waiting-you", icon: "ob-ic-waiting-you", label: "Needs you" },
  shipping: { status: "working", icon: "ob-ic-working", label: "Shipping" },
  unknown: { status: "unknown", icon: "ob-ic-unknown", label: "Not reported" }
};

var EVENT_KIND_META = {
  merge: { status: "done", icon: "ob-ic-done" },
  decision: { status: "waiting-you", icon: "ob-ic-waiting-you" },
  window: { status: "waiting-session", icon: "ob-ic-clock" },
  incident: { status: "blocked", icon: "ob-ic-blocked" },
  release: { status: "working", icon: "ob-ic-arrow-right" },
  other: { status: "parked", icon: "ob-ic-clock" }
};

var RECEIPT_ORDER = [
  ["conflicting", "Conflicting receipts"],
  ["missing", "Missing receipt"],
  ["unreachable", "Agent unavailable"],
  ["paused", "Paused · open form"],
  ["held", "On hold"],
  ["pending", "Pending · not sent"],
  ["sent", "Sent · not confirmed"],
  ["acknowledged", "Acknowledged"]
];

var PR_STATE_META = {
  blocked: { label: "Blocked", status: "blocked", icon: "ob-ic-blocked" },
  changes: { label: "Changes requested", status: "stale", icon: "ob-ic-stale" },
  ready: { label: "In review", status: "working", icon: "ob-ic-working" },
  approved: { label: "Approved", status: "done", icon: "ob-ic-done" },
  draft: { label: "Draft", status: "parked", icon: "ob-ic-parked" },
  open: { label: "Open", status: "parked", icon: "ob-ic-clock" },
  merged: { label: "Merged", status: "done", icon: "ob-ic-done" }
};

var ASK_STATUS_TEXT = {
  asked: function (a) { return "Waiting on you" + (a.ageText ? " for " + a.ageText : ""); },
  flagged: function (a) { return "Decision flagged in Suivi" + (a.ageText ? " " + a.ageText + " ago" : ""); },
  replied: function () { return "Replied — waiting on lane follow-up"; },
  "not-asked": function () { return "Queued by lane — not asked yet"; },
  unspecified: function () { return "Queued by lane — not asked yet"; },
  "not-due": function () { return "Not due yet"; },
  delegated: function () { return "Handled by release owner"; }
};

/* --------------------------------------------------------------------------
   Intl Formatters (Europe/Paris, 24h)
   -------------------------------------------------------------------------- */

var dtfParisHHMM = new Intl.DateTimeFormat("en-GB", {
  timeZone: PARIS_TZ,
  hour: "2-digit",
  minute: "2-digit",
  hour12: false
});

var dtfParisDate = new Intl.DateTimeFormat("en-GB", {
  timeZone: PARIS_TZ,
  weekday: "short",
  day: "numeric",
  month: "short"
});

var dtfParisShortDate = new Intl.DateTimeFormat("en-GB", {
  timeZone: PARIS_TZ,
  day: "numeric",
  month: "short"
});

var dtfParisIsoDay = new Intl.DateTimeFormat("en-CA", {
  timeZone: PARIS_TZ,
  year: "numeric",
  month: "2-digit",
  day: "2-digit"
});

/* --------------------------------------------------------------------------
   Runtime State
   -------------------------------------------------------------------------- */

var appState = {
  flow: null,
  legacy: null,
  shiftedFixture: null,
  fixtureUsage: null,
  lastRenderKey: null,
  lastGoodAtMs: null,
  isFixture: false,
  forceFixture: false,
  offline: false,
  served: typeof location !== "undefined" && String(location.protocol || "").indexOf("http") === 0,
  themeMode: "auto",
  displayedDay: null,
  stateVersion: 0,
  pollTimer: null,
  ageTimer: null,
  toastTimer: null,
  drawer: null,
  drawerStack: [],
  prFilter: { status: "all", lane: "all" },
  sessionFilter: null,
  releaseNotesExpanded: false,
  lanesExpanded: false,
  laneWorkExpanded: new Set(),
  mergedTodayLoaded: false,
  mergedLimits: { feat: MERGED_CHUNK_SIZE, rest: MERGED_CHUNK_SIZE },
  goalTitlesById: Object.create(null),
  usage: {
    data: null,
    error: false,
    inflight: null,
    lastAttempt: 0
  },
  motion: {
    prev: new Map(),
    running: new Set()
  },
  gauges: {
    needsSig: null,
    releaseSig: null,
    sessionsSig: null,
    capSig: null,
    terrainWidth: 0,
    resizeTimer: null
  },
  presenceBusy: false,
  finder: {
    results: [],
    active: -1,
    opener: null,
    skipFocusReturn: false
  }
};

/* --------------------------------------------------------------------------
   DOM & Validation Helpers
   -------------------------------------------------------------------------- */

function el(tag, attrs, children) {
  var node = document.createElement(tag);
  if (attrs) {
    var keys = Object.keys(attrs);
    for (var i = 0; i < keys.length; i++) {
      var k = keys[i];
      var v = attrs[k];
      if (v === null || v === undefined || v === false) continue;
      if (k === "className") {
        node.className = v;
      } else if (k === "text") {
        node.textContent = v;
      } else if (k === "onClick") {
        node.addEventListener("click", v);
      } else if (k === "style" && typeof v === "object") {
        var skeys = Object.keys(v);
        for (var j = 0; j < skeys.length; j++) {
          node.style.setProperty(skeys[j], v[skeys[j]]);
        }
      } else if (v === true) {
        node.setAttribute(k, "");
      } else {
        node.setAttribute(k, String(v));
      }
    }
  }
  if (children !== undefined && children !== null) {
    appendChildren(node, children);
  }
  return node;
}

function appendChildren(parent, children) {
  if (Array.isArray(children)) {
    for (var i = 0; i < children.length; i++) {
      appendChildren(parent, children[i]);
    }
  } else if (typeof children === "string") {
    parent.appendChild(document.createTextNode(children));
  } else if (children && typeof children === "object") {
    parent.appendChild(children);
  }
}

function svgEl(tag, attrs, children) {
  var node = document.createElementNS(SVG_NS, tag);
  if (attrs) {
    var keys = Object.keys(attrs);
    for (var i = 0; i < keys.length; i++) {
      var k = keys[i];
      var v = attrs[k];
      if (v === null || v === undefined || v === false) continue;
      if (k === "text") node.textContent = v;
      else node.setAttribute(k, String(v));
    }
  }
  if (children) appendChildren(node, children);
  return node;
}

function svgIcon(symbolId, extraClass) {
  return svgEl(
    "svg",
    { class: extraClass ? "ob-icon " + extraClass : "ob-icon", "aria-hidden": "true" },
    [svgEl("use", { href: "#" + symbolId })]
  );
}

function clearNode(node) {
  while (node && node.firstChild) {
    node.removeChild(node.firstChild);
  }
}

function isPlainObject(val) {
  return Boolean(val && typeof val === "object" && !Array.isArray(val));
}

function escapeRegex(s) {
  return String(s).replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

function flashElement(node) {
  if (!node || isReducedMotion()) return;
  node.classList.remove("syn-flash");
  void node.offsetWidth;
  node.classList.add("syn-flash");
}


function cleanStr(val) {
  if (typeof val !== "string") return null;
  var t = val.trim();
  return t.length > 0 ? t : null;
}

function cleanTokens(val) {
  return String(val == null ? "" : val).replace(/\{\{\s*ticket\s*:\s*(\d+)\s*\}\}/gi, "ticket #$1");
}

function cap(s) {
  return s ? s.charAt(0).toUpperCase() + s.slice(1) : "";
}

function isValidPaneId(val) {
  return typeof val === "number" && Number.isFinite(val);
}

function safeHttpUrl(val) {
  var s = cleanStr(val);
  if (!s) return null;
  try {
    var u = new URL(s);
    if (u.protocol === "http:" || u.protocol === "https:") return u.href;
  } catch (_) {
    return null;
  }
  return null;
}

function parseIsoMs(val) {
  var s = cleanStr(val);
  if (!s) return null;
  var ms = Date.parse(s);
  return Number.isFinite(ms) ? ms : null;
}

function shiftIsoStrings(value, deltaMs) {
  if (typeof value === "string") {
    if (ISO_RE.test(value)) {
      var ms = Date.parse(value);
      if (Number.isFinite(ms)) return new Date(ms + deltaMs).toISOString();
    }
    return value;
  }
  if (Array.isArray(value)) {
    var arr = new Array(value.length);
    for (var i = 0; i < value.length; i++) {
      arr[i] = shiftIsoStrings(value[i], deltaMs);
    }
    return arr;
  }
  if (isPlainObject(value)) {
    var out = {};
    var keys = Object.keys(value);
    for (var j = 0; j < keys.length; j++) {
      out[keys[j]] = shiftIsoStrings(value[keys[j]], deltaMs);
    }
    return out;
  }
  return value;
}

function getClockNowMs() {
  return Date.now();
}

/* --------------------------------------------------------------------------
   Time & Status Formatting
   -------------------------------------------------------------------------- */

function fmtParisHHMM(ms) {
  if (!Number.isFinite(ms)) return null;
  try {
    return dtfParisHHMM.format(new Date(ms)).replace(/^24:/, "00:");
  } catch (_) {
    return null;
  }
}

function fmtParisDate(ms) {
  if (!Number.isFinite(ms)) return null;
  try {
    return dtfParisDate.format(new Date(ms)).replace(/,/g, "");
  } catch (_) {
    return null;
  }
}

function fmtParisShortDate(ms) {
  if (!Number.isFinite(ms)) return null;
  try {
    return dtfParisShortDate.format(new Date(ms)).replace(/,/g, "");
  } catch (_) {
    return null;
  }
}

function fmtParisAbs(ms) {
  var d = fmtParisDate(ms);
  var t = fmtParisHHMM(ms);
  if (!d || !t) return null;
  return d + ", " + t + " (Paris)";
}

function fmtParisShortAbs(ms) {
  var d = fmtParisShortDate(ms);
  var t = fmtParisHHMM(ms);
  if (!d || !t) return null;
  return d + ", " + t;
}

function fmtParisIsoDay(ms) {
  if (!Number.isFinite(ms)) return null;
  try {
    return dtfParisIsoDay.format(new Date(ms));
  } catch (_) {
    return null;
  }
}

function fmtAge(deltaMs) {
  if (!Number.isFinite(deltaMs)) return null;
  var mins = Math.floor(Math.max(0, deltaMs) / 60000);
  if (mins < 1) return "now";
  if (mins < 60) return mins + " min";
  if (mins < 240) {
    var h = Math.floor(mins / 60);
    var m = mins % 60;
    return m > 0 ? h + " h " + m + " m" : h + " h";
  }
  if (mins < 1440) {
    return Math.floor(mins / 60) + " h";
  }
  return Math.floor(mins / 1440) + " d";
}

function fmtAgePhrase(deltaMs, prefix, suffix) {
  var core = fmtAge(deltaMs);
  if (!core) return "";
  if (core === "now") {
    if (suffix && !prefix) return "just now";
    return (prefix || "") + "now";
  }
  return (prefix || "") + core + (suffix || "");
}

function makeTimeEl(isoStr, opts) {
  var ms = parseIsoMs(isoStr);
  if (ms === null) return null;
  var options = opts || {};
  var abs = fmtParisAbs(ms);
  var prefix = options.prefix || "";
  var suffix = options.suffix || "";
  var nowMs = getClockNowMs();
  var deltaMs = Math.max(0, nowMs - ms);
  var display = options.fixedText !== undefined ? options.fixedText : fmtAgePhrase(deltaMs, prefix, suffix);
  var classes = ["ob-time"];
  if (options.align === "start") classes.push("ob-time--align-start");
  if (options.align === "end") classes.push("ob-time--align-end");
  if (options.staleAfterMs && deltaMs >= options.staleAfterMs) classes.push("ob-time--stale");
  if (options.extraClass) classes.push(options.extraClass);

  var attrs = {
    className: classes.join(" "),
    datetime: isoStr,
    title: abs,
    "data-abs": abs,
    text: display
  };
  if (options.focusable !== false) attrs.tabindex = "0";
  if (options.fixedText === undefined) {
    attrs["data-age-iso"] = isoStr;
    attrs["data-age-prefix"] = prefix;
    attrs["data-age-suffix"] = suffix;
    if (options.staleAfterMs) attrs["data-age-stale-ms"] = String(options.staleAfterMs);
  }
  return el("time", attrs);
}

function getFlowStatusMeta(raw) {
  var key = typeof raw === "string" ? raw : "unknown";
  return Object.prototype.hasOwnProperty.call(FLOW_STATUS_META, key)
    ? FLOW_STATUS_META[key]
    : FLOW_STATUS_META.unknown;
}

function getHealthMeta(raw) {
  var key = typeof raw === "string" ? raw : "unknown";
  return Object.prototype.hasOwnProperty.call(HEALTH_META, key)
    ? HEALTH_META[key]
    : HEALTH_META.unknown;
}

function getReleaseStatusMeta(raw) {
  var key = typeof raw === "string" ? raw : "unknown";
  return Object.prototype.hasOwnProperty.call(RELEASE_STATUS_META, key)
    ? RELEASE_STATUS_META[key]
    : RELEASE_STATUS_META.unknown;
}

function makePill(meta, small, extraIconClass) {
  var cls = small ? "ob-pill ob-pill--sm" : "ob-pill";
  if (meta.pillClass) cls += " " + meta.pillClass;
  return el(
    "span",
    {
      className: cls,
      "data-status": meta.status
    },
    [
      svgIcon(meta.icon, extraIconClass ? "ob-icon--sm " + extraIconClass : "ob-icon--sm"),
      el("span", { text: meta.label })
    ]
  );
}

function makeCalmNote(iconId, text, status) {
  return el("p", { className: "syn-calm-note", "data-status": status || null }, [
    svgIcon(iconId || "ob-ic-done", "ob-icon--sm syn-calm-note__ic"),
    el("span", { text: text })
  ]);
}

function makeEmpty(title, hint) {
  return makeCalmNote("ob-ic-done", hint ? title + " — " + hint : title, "done");
}

function makeUnreported(hint) {
  return makeCalmNote("ob-ic-unknown", hint || "Not reported", "unknown");
}

function makeInlineUnreported() {
  return el("span", { className: "flow-muted", text: "not reported" });
}

/* --------------------------------------------------------------------------
   Flow & Legacy Selectors (prefer FlowView fields, fallback to legacy)
   -------------------------------------------------------------------------- */

function getLegacy() {
  return isPlainObject(appState.legacy) ? appState.legacy : null;
}

function getBoard() {
  var S = getLegacy();
  return S && isPlainObject(S.board) ? S.board : null;
}

function getFlowLanes() {
  return appState.flow && Array.isArray(appState.flow.lanes)
    ? appState.flow.lanes.filter(isPlainObject)
    : [];
}

function getRawLanes() {
  var S = getLegacy();
  return S && Array.isArray(S.lanes) ? S.lanes.filter(isPlainObject) : [];
}

function getBoardLanes() {
  var B = getBoard();
  return B && Array.isArray(B.lanes) ? B.lanes.filter(isPlainObject) : [];
}

function findRawLane(id) {
  var list = getRawLanes();
  for (var i = 0; i < list.length; i++) {
    if (list[i].id === id) return list[i];
  }
  return null;
}

function findBoardLane(id) {
  var list = getBoardLanes();
  for (var i = 0; i < list.length; i++) {
    if (list[i].id === id) return list[i];
  }
  return null;
}

function findFlowLane(id) {
  var list = getFlowLanes();
  for (var i = 0; i < list.length; i++) {
    if (list[i].id === id) return list[i];
  }
  return null;
}

function getLaneName(id) {
  var fl = findFlowLane(id);
  if (fl && cleanStr(fl.name)) return fl.name;
  var bl = findBoardLane(id);
  if (bl && cleanStr(bl.name)) return bl.name;
  var rl = findRawLane(id);
  if (rl && cleanStr(rl.name)) return rl.name;
  return id ? String(id).toUpperCase() : "Session";
}

function getItems() {
  var S = getLegacy();
  return S && Array.isArray(S.items) ? S.items.filter(isPlainObject) : [];
}

function findItem(num) {
  var list = getItems();
  for (var i = 0; i < list.length; i++) {
    if (list[i].number === num) return list[i];
  }
  return null;
}

function itemGithubUrl(num) {
  if (typeof num !== "number" || !Number.isFinite(num)) return null;
  var it = findItem(num);
  if (it && safeHttpUrl(it.url)) return safeHttpUrl(it.url);
  var S = getLegacy();
  var repo = S && cleanStr(S.repo);
  if (repo) return safeHttpUrl("https://github.com/" + repo + "/issues/" + num);
  return null;
}

function getHeld() {
  var S = getLegacy();
  if (S && Array.isArray(S.held)) return S.held.filter(isPlainObject);
  // Fallback from flow.lanes + flow.sessions when legacy held[] is absent
  var out = [];
  var lanes = getFlowLanes();
  for (var i = 0; i < lanes.length; i++) {
    if (lanes[i].held && cleanStr(lanes[i].sessionKey)) {
      out.push({ sessionKey: lanes[i].sessionKey, label: cleanStr(lanes[i].name) || lanes[i].sessionKey, heldAt: null });
    }
  }
  var sessions = getOtherSessions();
  for (var j = 0; j < sessions.length; j++) {
    if (sessions[j].held && cleanStr(sessions[j].sessionKey)) {
      out.push({ sessionKey: sessions[j].sessionKey, label: sessions[j].name, heldAt: null });
    }
  }
  return out;
}

function isSessionHeld(sessionKey, fallbackHeld) {
  var S = getLegacy();
  if (sessionKey && S && Array.isArray(S.held)) {
    for (var i = 0; i < S.held.length; i++) {
      if (isPlainObject(S.held[i]) && S.held[i].sessionKey === sessionKey) return true;
    }
    return false;
  }
  if (typeof fallbackHeld === "boolean") return fallbackHeld;
  if (sessionKey) {
    var fl = getFlowLanes();
    for (var j = 0; j < fl.length; j++) {
      if (fl[j].sessionKey === sessionKey) return Boolean(fl[j].held);
    }
    var sess = appState.flow && Array.isArray(appState.flow.sessions) ? appState.flow.sessions : [];
    for (var k = 0; k < sess.length; k++) {
      if (isPlainObject(sess[k]) && sess[k].sessionKey === sessionKey) return Boolean(sess[k].held);
    }
  }
  return false;
}

function sessionKeyForPane(paneId) {
  if (!isValidPaneId(paneId)) return null;
  var fl = getFlowLanes();
  for (var a = 0; a < fl.length; a++) {
    if (fl[a].paneId === paneId && cleanStr(fl[a].sessionKey)) return fl[a].sessionKey;
  }
  var fs = appState.flow && Array.isArray(appState.flow.sessions) ? appState.flow.sessions : [];
  for (var b = 0; b < fs.length; b++) {
    if (isPlainObject(fs[b]) && fs[b].paneId === paneId && cleanStr(fs[b].sessionKey)) return fs[b].sessionKey;
  }
  var S = getLegacy();
  if (!S) return null;
  if (Array.isArray(S.liveAsks)) {
    for (var i = 0; i < S.liveAsks.length; i++) {
      var la = S.liveAsks[i];
      if (isPlainObject(la) && la.paneId === paneId && cleanStr(la.sessionKey)) return la.sessionKey;
    }
  }
  var lanes = getRawLanes();
  for (var j = 0; j < lanes.length; j++) {
    var s = lanes[j].session;
    if (isPlainObject(s) && s.paneId === paneId && cleanStr(s.sessionKey)) return s.sessionKey;
  }
  if (Array.isArray(S.otherSessions)) {
    for (var k = 0; k < S.otherSessions.length; k++) {
      var o = S.otherSessions[k];
      if (isPlainObject(o) && o.paneId === paneId && cleanStr(o.sessionKey)) return o.sessionKey;
    }
  }
  return null;
}

function getOtherSessions() {
  // Prefer flow.sessions[] from final FlowView contract
  if (appState.flow && Array.isArray(appState.flow.sessions)) {
    return appState.flow.sessions.filter(isPlainObject).map(function (s, idx) {
      var sk = cleanStr(s.sessionKey);
      var name = [cleanStr(s.session), cleanStr(s.tab)].filter(Boolean).join(" › ") || sk || "Session";
      return {
        id: sk || "session-" + idx,
        sessionKey: sk,
        session: cleanStr(s.session),
        tab: cleanStr(s.tab),
        name: name,
        paneId: isValidPaneId(s.paneId) ? s.paneId : null,
        health: cleanStr(s.health),
        reason: cleanStr(s.reason),
        working: typeof s.working === "boolean" ? s.working : null,
        quietMs: typeof s.quietMs === "number" && Number.isFinite(s.quietMs) ? s.quietMs : null,
        held: Boolean(s.held),
        waitingOn: cleanStr(s.waitingOn)
      };
    });
  }
  // Fallback to legacy state.otherSessions
  var S = getLegacy();
  if (!S || !Array.isArray(S.otherSessions)) return [];
  return S.otherSessions.filter(isPlainObject).map(function (o, idx) {
    var sk = cleanStr(o.sessionKey);
    var name = [cleanStr(o.session), cleanStr(o.tab)].filter(Boolean).join(" › ") || sk || "Session";
    return {
      id: sk || "other-" + idx,
      sessionKey: sk,
      session: cleanStr(o.session),
      tab: cleanStr(o.tab),
      name: name,
      paneId: isValidPaneId(o.paneId) ? o.paneId : null,
      health: o.working ? "working" : "idle",
      reason: null,
      working: Boolean(o.working),
      quietMs: typeof o.quietMs === "number" && Number.isFinite(o.quietMs) ? o.quietMs : null,
      held: isSessionHeld(sk, false),
      waitingOn: null
    };
  });
}

function findOtherSession(key) {
  var list = getOtherSessions();
  for (var i = 0; i < list.length; i++) {
    if (list[i].id === key || list[i].sessionKey === key) return list[i];
  }
  return null;
}

function getFlowDependencies() {
  if (appState.flow && Array.isArray(appState.flow.dependencies)) {
    return appState.flow.dependencies.filter(isPlainObject).map(function (d) {
      return {
        fromNumber: typeof d.fromNumber === "number" ? d.fromNumber : null,
        fromLane: cleanStr(d.fromLane),
        toNumber: typeof d.toNumber === "number" ? d.toNumber : null,
        toLane: cleanStr(d.toLane),
        reason: cleanStr(d.reason),
        source: cleanStr(d.source),
        goalId: cleanStr(d.goalId),
        fromRaw: null,
        toRaw: null
      };
    });
  }
  var S = getLegacy();
  if (!S || !Array.isArray(S.dependencies)) return [];
  return S.dependencies.filter(isPlainObject).map(function (d) {
    var fromRaw = cleanStr(d.from);
    var toRaw = cleanStr(d.to);
    var fromLaneGuess = fromRaw && fromRaw.indexOf(":") !== -1 ? getLaneName(fromRaw.split(":")[0]) : null;
    return {
      fromNumber: typeof d.fromNumber === "number" ? d.fromNumber : null,
      fromLane: fromLaneGuess,
      toNumber: typeof d.toNumber === "number" ? d.toNumber : null,
      toLane: cleanStr(d.toLane) ? getLaneName(d.toLane) : null,
      reason: cleanStr(d.reason),
      source: cleanStr(d.source),
      goalId: null,
      fromRaw: fromRaw,
      toRaw: toRaw
    };
  });
}

function getLiveAsks() {
  var S = getLegacy();
  return S && Array.isArray(S.liveAsks) ? S.liveAsks.filter(isPlainObject) : [];
}

function computeActiveAsks() {
  var S = getLegacy();
  if (!S) return [];
  var heldSet = new Set();
  var held = getHeld();
  for (var h = 0; h < held.length; h++) {
    if (cleanStr(held[h].sessionKey)) heldSet.add(held[h].sessionKey);
  }
  var out = [];
  var live = getLiveAsks();
  for (var i = 0; i < live.length; i++) {
    var a = live[i];
    if (a.sessionKey && heldSet.has(a.sessionKey)) continue;
    var laneId = cleanStr(a.lane) || "";
    var otherLabel = !laneId
      ? [cleanStr(a.session), cleanStr(a.tab)].filter(Boolean).join(" › ") || "Session"
      : null;
    var tickets = Array.isArray(a.tickets) ? a.tickets : [];
    var refs = [];
    for (var t = 0; t < tickets.length; t++) {
      refs.push({ text: "n° " + tickets[t], url: safeHttpUrl(a.url) });
    }
    out.push({
      id: "live:" + a.paneId + ":" + (a.id || i),
      lane: laneId,
      laneLabel: otherLabel,
      sessionKey: cleanStr(a.sessionKey),
      paneId: isValidPaneId(a.paneId) ? a.paneId : null,
      question: cleanStr(a.question) || "Needs your input",
      label: cleanStr(a.question) || "Needs your input",
      group: "yours",
      status: "asked",
      since: cleanStr(a.since),
      more: typeof a.more === "number" && a.more > 0 ? a.more : 0,
      openUrl: safeHttpUrl(a.url),
      changelog: null,
      deploy: false,
      refs: refs,
      action: isValidPaneId(a.paneId) ? { label: "Answer in Tern", url: null, paneId: a.paneId } : null,
      answer: isValidPaneId(a.paneId) ? { where: "tern", paneId: a.paneId, url: null } : null
    });
  }

  var run = isPlainObject(S.releaseRun) ? S.releaseRun : null;
  var completedRunId = run && (run.status === "deployed" || run.status === "failed") ? run.id : null;
  var pending = Array.isArray(S.pendingDeploys) ? S.pendingDeploys.filter(isPlainObject) : [];
  for (var d = 0; d < pending.length; d++) {
    var dep = pending[d];
    if (completedRunId != null && dep.id === completedRunId) continue;
    var title = cleanStr(dep.sha) ? "Approve release " + dep.sha.slice(0, 8) : "Review deployment #" + dep.id;
    out.push({
      id: "deploy:" + dep.id,
      lane: "release",
      laneLabel: null,
      sessionKey: null,
      paneId: null,
      question: title,
      label: title,
      group: "yours",
      status: "asked",
      since: cleanStr(dep.since),
      more: 0,
      openUrl: safeHttpUrl(dep.url),
      changelog: safeHttpUrl(dep.changelog),
      deploy: true,
      refs: [],
      action: safeHttpUrl(dep.url) ? { label: "Approve on GitHub", url: safeHttpUrl(dep.url), paneId: null } : null,
      answer: safeHttpUrl(dep.url) ? { where: "github", url: safeHttpUrl(dep.url), paneId: null } : null
    });
  }
  return out;
}

function getAllBoardAsks() {
  var active = computeActiveAsks();
  var B = getBoard();
  var rest = B && Array.isArray(B.asks)
    ? B.asks.filter(function (a) { return isPlainObject(a) && a.group !== "yours"; })
    : [];
  return active.concat(rest);
}

function isOpenPR(it) {
  return isPlainObject(it) && it.kind === "pr" && it.state !== "merged";
}

function prBucket(it) {
  if (
    it.state === "blocked" ||
    (Array.isArray(it.heldBy) && it.heldBy.length > 0) ||
    it.blockerKind === "freeze" ||
    it.blockerKind === "ci-capacity"
  ) {
    return "blocked";
  }
  if (it.state === "draft" || it.draft) return "draft";
  return "review";
}

function itemAgeMs(it) {
  var ms = parseIsoMs(it.updatedAt);
  if (ms !== null) return Math.max(0, getClockNowMs() - ms);
  if (typeof it.ageHours === "number" && Number.isFinite(it.ageHours)) {
    return Math.max(0, it.ageHours * 3600000);
  }
  return 0;
}

function openPrsSummary() {
  var all = getItems().filter(isOpenPR);
  var rank = { blocked: 0, review: 1, draft: 2 };
  all.sort(function (a, b) {
    var diff = rank[prBucket(a)] - rank[prBucket(b)];
    if (diff !== 0) return diff;
    return itemAgeMs(b) - itemAgeMs(a);
  });
  var draft = [];
  var review = [];
  var blocked = [];
  for (var i = 0; i < all.length; i++) {
    var it = all[i];
    if (it.state === "draft" || it.draft) draft.push(it);
    else review.push(it);
    if (prBucket(it) === "blocked") blocked.push(it);
  }
  return { all: all, review: review, draft: draft, blocked: blocked };
}

function getMergedTodayEntries() {
  // Prefer flow.merged[] from final FlowView contract
  if (appState.flow && Array.isArray(appState.flow.merged)) {
    return {
      source: "flow",
      items: appState.flow.merged.filter(isPlainObject).map(function (m) {
        return {
          number: m.number,
          title: cleanStr(m.title) || "#" + m.number,
          lane: cleanStr(m.lane),
          at: cleanStr(m.at),
          url: safeHttpUrl(m.url)
        };
      })
    };
  }
  // Fallback to legacy S.items merged today (Europe/Paris)
  var today = fmtParisIsoDay(getClockNowMs());
  var list = [];
  var items = getItems();
  for (var i = 0; i < items.length; i++) {
    var it = items[i];
    if (it.kind !== "pr" || it.state !== "merged") continue;
    var atMs = parseIsoMs(it.updatedAt);
    if (atMs !== null && fmtParisIsoDay(atMs) === today) {
      list.push({
        number: it.number,
        title: cleanStr(it.title) || "#" + it.number,
        lane: cleanStr(it.lane) ? getLaneName(it.lane) : null,
        laneId: cleanStr(it.lane),
        at: cleanStr(it.updatedAt),
        url: safeHttpUrl(it.url)
      });
    }
  }
  list.sort(function (a, b) {
    return (parseIsoMs(b.at) || 0) - (parseIsoMs(a.at) || 0);
  });
  return { source: "legacy", items: list };
}

function getMergedTodayCount(mergedBundle) {
  var bundle = mergedBundle || getMergedTodayEntries();
  if (bundle.source === "flow") return bundle.items.length;
  var B = getBoard();
  if (B && isPlainObject(B.shipped) && typeof B.shipped.total === "number" && bundle.items.length > 0) {
    return Math.min(B.shipped.total, bundle.items.length);
  }
  return bundle.items.length;
}

function getRecipients() {
  var agents = new Map();
  var lanes = getRawLanes();
  for (var i = 0; i < lanes.length; i++) {
    var l = lanes[i];
    if (l.agent) {
      agents.set(l.id, { id: l.id, name: cleanStr(l.name) || l.id, status: "missing", duplicate: false });
    }
  }
  return agents;
}

function computeRelayReport() {
  var S = getLegacy();
  var agents = getRecipients();
  var presence = S && isPlainObject(S.presence) ? S.presence : null;
  var delivery = S && isPlainObject(S.delivery) ? S.delivery : null;
  var saved = presence && cleanStr(presence.since)
    ? (presence.mode === "away" ? "Away saved" : "Available saved")
    : "No saved availability";

  if (!agents.size) {
    return {
      saved: saved,
      summary: saved + " · No agents to notify",
      shortAlert: "No agents to notify",
      healthy: true,
      groups: null,
      total: 0,
      confirmed: 0,
      duplicates: false
    };
  }
  if (!presence || !cleanStr(presence.since)) {
    return {
      saved: saved,
      summary: saved,
      shortAlert: saved,
      healthy: false,
      groups: null,
      total: agents.size,
      confirmed: 0,
      duplicates: false
    };
  }
  if (!delivery) {
    return {
      saved: saved,
      summary: saved + " · No current report",
      shortAlert: "No current report",
      healthy: false,
      groups: null,
      total: agents.size,
      confirmed: 0,
      duplicates: false
    };
  }
  if (delivery.since !== presence.since) {
    return {
      saved: saved,
      summary: saved + " · Report for a different revision",
      shortAlert: "Report for a different revision",
      healthy: false,
      groups: null,
      total: agents.size,
      confirmed: 0,
      duplicates: false
    };
  }
  if (!Array.isArray(delivery.lanes)) {
    return {
      saved: saved,
      summary: saved + " · Report unavailable",
      shortAlert: "Report unavailable",
      healthy: false,
      groups: null,
      total: agents.size,
      confirmed: 0,
      duplicates: false
    };
  }

  for (var i = 0; i < delivery.lanes.length; i++) {
    var rec = delivery.lanes[i];
    if (!isPlainObject(rec)) continue;
    var entry = agents.get(rec.id);
    if (!entry) continue;
    if (entry.status === "missing") entry.status = rec.status;
    else if (entry.status === rec.status) entry.duplicate = true;
    else {
      entry.status = "conflicting";
      entry.duplicate = false;
    }
  }

  var groups = Object.create(null);
  var duplicates = false;
  agents.forEach(function (entry) {
    if (!groups[entry.status]) groups[entry.status] = [];
    groups[entry.status].push(entry);
    if (entry.duplicate) duplicates = true;
  });

  var confirmed = groups.acknowledged ? groups.acknowledged.length : 0;
  var counts = [confirmed + "/" + agents.size + " confirmed"];
  var hasNonAck = false;
  for (var r = 0; r < RECEIPT_ORDER.length; r++) {
    var key = RECEIPT_ORDER[r][0];
    if (groups[key] && key !== "acknowledged") {
      hasNonAck = true;
      counts.push(groups[key].length + " " + key);
    }
  }
  if (duplicates) counts.push("duplicates ignored");

  return {
    saved: saved,
    summary: saved + " · " + counts.join(" · "),
    shortAlert: confirmed + "/" + agents.size + " confirmed",
    healthy: confirmed === agents.size && !hasNonAck && !duplicates,
    groups: groups,
    total: agents.size,
    confirmed: confirmed,
    duplicates: duplicates
  };
}

/* --------------------------------------------------------------------------
   Mutating Actions: Focus, Hold/Unhold, Refresh, Toast
   -------------------------------------------------------------------------- */

function showToast(msg) {
  var toast = document.getElementById("jump-toast");
  if (!toast) return;
  if (appState.toastTimer) {
    clearTimeout(appState.toastTimer);
    appState.toastTimer = null;
  }
  toast.textContent = msg;
  toast.hidden = false;
  appState.toastTimer = setTimeout(function () {
    toast.hidden = true;
    appState.toastTimer = null;
  }, 5000);
}

function makeJumpButton(paneId, laneName, focusKey, primary, labelText, opts) {
  var options = opts || {};
  var cls =
    options.iconOnly
      ? "ob-btn ob-btn--secondary ob-btn--sm flow-icon-btn tr-icon-action"
      : primary === "ghost"
        ? "ob-btn ob-btn--ghost ob-btn--sm flow-need__btn"
        : primary
          ? "ob-btn ob-btn--primary ob-btn--sm"
          : "ob-btn ob-btn--secondary ob-btn--sm";
  var label = labelText || "Jump to tab";
  var targetName = cleanStr(laneName) || "tab";
  var attrs = {
    type: "button",
    className: cls,
    "data-focus-key": focusKey,
    disabled: !appState.served
  };
  var children = null;
  if (options.iconOnly) {
    attrs["aria-label"] = label + " (" + targetName + ")";
    attrs.title = label + " (" + targetName + ")";
    children = [svgIcon("ob-ic-arrow-right", "ob-icon--sm")];
  } else if (options.withIcon) {
    children = [svgIcon("ob-ic-arrow-right", "ob-icon--sm"), el("span", { text: label })];
  } else {
    attrs.text = label;
  }
  var btn = el("button", attrs, children);
  btn.addEventListener("click", function (ev) {
    ev.stopPropagation();
    handleJump(btn, paneId, laneName);
  });
  return btn;
}

function handleJump(btn, paneId, laneName) {
  if (!isValidPaneId(paneId) || !appState.served) return;
  btn.disabled = true;
  btn.setAttribute("aria-busy", "true");
  var target = cleanStr(laneName) || "tab";
  fetch("/focus", { method: "POST", body: String(paneId) })
    .then(function (res) {
      if (res && res.ok) showToast("Jumped to " + target);
      else showToast("Could not jump: " + (res ? res.status : "error"));
    })
    .catch(function () {
      showToast("Could not jump: offline");
    })
    .finally(function () {
      btn.disabled = !appState.served;
      btn.removeAttribute("aria-busy");
    });
}

function makeHoldButton(sessionKey, labelName, focusKey, opts) {
  var options = opts || {};
  var held = isSessionHeld(sessionKey, options.held);
  var resumeWord = options.resumeLabel || "Restore";
  var ariaText = held ? "Resume session" : "Hold session";
  var titleText = held
    ? "Resume session (restore to Needs you)"
    : "Hold session (hide from Needs you until resumed)";
  var btn;
  if (options.iconOnly) {
    btn = el(
      "button",
      {
        type: "button",
        className: "ob-btn ob-btn--secondary ob-btn--sm flow-icon-btn",
        "data-focus-key": focusKey,
        disabled: !appState.served,
        "aria-label": ariaText,
        title: titleText
      },
      [svgIcon(held ? "ob-ic-restore" : "ob-ic-parked", "ob-icon--sm")]
    );
  } else if (options.withIcon) {
    btn = el(
      "button",
      {
        type: "button",
        className: options.quiet
          ? "ob-btn ob-btn--ghost ob-btn--sm flow-need__btn"
          : "ob-btn ob-btn--secondary ob-btn--sm",
        "data-focus-key": focusKey,
        disabled: !appState.served,
        title: titleText
      },
      [svgIcon(held ? "ob-ic-restore" : "ob-ic-parked", "ob-icon--sm"), el("span", { text: held ? resumeWord : "Hold" })]
    );
  } else {
    btn = el("button", {
      type: "button",
      className: options.quiet
        ? "ob-btn ob-btn--ghost ob-btn--sm flow-need__btn"
        : "ob-btn ob-btn--secondary ob-btn--sm",
      "data-focus-key": focusKey,
      disabled: !appState.served,
      title: titleText,
      text: held ? resumeWord : "Hold"
    });
  }
  btn.addEventListener("click", function (ev) {
    ev.stopPropagation();
    handleHoldToggle(btn, sessionKey, !held, labelName);
  });
  return btn;
}

function handleHoldToggle(btn, sessionKey, holding, labelName) {
  if (!sessionKey || !appState.served) return;
  btn.disabled = true;
  btn.setAttribute("aria-busy", "true");
  var target = cleanStr(labelName) || sessionKey;
  fetch(holding ? "/hold" : "/unhold", { method: "POST", body: sessionKey })
    .then(function (res) {
      if (!res.ok) throw new Error("HTTP " + res.status);
      return res.json();
    })
    .then(function (nextState) {
      appState.stateVersion++;
      applyServerMutation(nextState);
      showToast((holding ? "Held " : "Restored ") + target);
    })
    .catch(function (err) {
      showToast("Could not " + (holding ? "hold" : "restore") + ": " + (err && err.message ? err.message : "offline"));
      load();
    })
    .finally(function () {
      btn.disabled = !appState.served;
      btn.removeAttribute("aria-busy");
    });
}

function handleManualRefresh() {
  var btn = document.getElementById("refresh-btn");
  if (!appState.served) return;
  var ver = ++appState.stateVersion;
  if (btn) {
    btn.setAttribute("aria-busy", "true");
    btn.disabled = true;
  }
  fetch("/refresh", { method: "POST", cache: "no-store" })
    .then(function (res) {
      if (!res.ok) throw new Error("HTTP " + res.status);
      return res.json();
    })
    .then(function (nextState) {
      if (ver !== appState.stateVersion) return;
      applyServerMutation(nextState);
      showToast("Refreshed");
    })
    .catch(function () {
      if (ver !== appState.stateVersion) return;
      appState.offline = true;
      setOfflineBanner(true, appState.lastGoodAtMs);
      updateFreshness();
    })
    .finally(function () {
      if (btn) {
        btn.removeAttribute("aria-busy");
        btn.disabled = false;
      }
    });
}

function applyServerMutation(nextState) {
  if (!isPlainObject(nextState)) return;
  appState.offline = false;
  setOfflineBanner(false);
  appState.legacy = nextState;
  var genMs = parseIsoMs(nextState.generatedAt);
  if (genMs !== null) appState.lastGoodAtMs = genMs;
  if (!appState.isFixture && isPlainObject(nextState.flow)) {
    appState.flow = nextState.flow;
  }
  appState.lastRenderKey = null;
  renderAll();
}

/* --------------------------------------------------------------------------
   Theme Handling (Icon-only button: Auto / Light / Dark)
   -------------------------------------------------------------------------- */

function initTheme() {
  var mode = "auto";
  try {
    var p = new URLSearchParams(window.location.search).get("theme");
    if (p === "light" || p === "dark" || p === "auto") {
      mode = p;
    } else {
      var saved = window.localStorage.getItem(THEME_STORAGE_KEY);
      if (saved === "light" || saved === "dark") mode = saved;
    }
  } catch (_) {}
  applyTheme(mode, false);

  var btn = document.getElementById("theme-btn");
  if (btn) btn.addEventListener("click", cycleTheme);
}

function applyTheme(mode, persist) {
  appState.themeMode = mode;
  if (mode === "light" || mode === "dark") {
    document.documentElement.dataset.theme = mode;
  } else {
    delete document.documentElement.dataset.theme;
  }
  if (persist) {
    try {
      if (mode === "light" || mode === "dark") {
        window.localStorage.setItem(THEME_STORAGE_KEY, mode);
      } else {
        window.localStorage.removeItem(THEME_STORAGE_KEY);
      }
    } catch (_) {}
  }
  var btn = document.getElementById("theme-btn");
  var useEl = document.getElementById("theme-icon-use");
  var label = mode === "light" ? "Light" : mode === "dark" ? "Dark" : "Auto";
  var sym = mode === "light" ? "#ob-ic-theme-light" : mode === "dark" ? "#ob-ic-theme-dark" : "#ob-ic-theme-auto";
  if (useEl) useEl.setAttribute("href", sym);
  if (btn) {
    btn.setAttribute("aria-label", "Theme: " + label);
    btn.setAttribute("title", "Theme: " + label);
  }
}

function cycleTheme() {
  var next =
    appState.themeMode === "auto"
      ? "light"
      : appState.themeMode === "light"
        ? "dark"
        : "auto";
  applyTheme(next, true);
}

/* --------------------------------------------------------------------------
   Header, Freshness & Presence Confirm Dialog
   -------------------------------------------------------------------------- */

function renderHeader() {
  var S = getLegacy();
  var flow = appState.flow;

  var brandEl = document.getElementById("product-name");
  if (brandEl) {
    var repo = S && cleanStr(S.repo);
    if (repo) {
      var shortName = repo.split("/").pop() || repo;
      brandEl.textContent = shortName;
      brandEl.setAttribute("title", repo);
    } else {
      brandEl.textContent = "Orchestration board";
      brandEl.removeAttribute("title");
    }
  }

  var sampleTag = document.getElementById("sample-tag");
  if (sampleTag) sampleTag.hidden = !appState.isFixture;

  updateFreshness();

  // Presence switch
  var presence = S && isPlainObject(S.presence) ? S.presence : null;
  var pBtn = document.getElementById("presence-btn");
  var pLabel = document.getElementById("presence-label");
  var pSince = document.getElementById("presence-since");
  if (pBtn && pLabel && pSince) {
    var away = presence && presence.mode === "away";
    var modeWord = away ? "Away" : "Available";
    var sinceMs = presence ? parseIsoMs(presence.since) : null;
    var sinceClock = sinceMs !== null ? fmtParisHHMM(sinceMs) : null;
    pBtn.disabled = !appState.served || !presence;
    pBtn.setAttribute("aria-checked", away ? "true" : "false");
    pLabel.textContent = modeWord;
    if (sinceClock) {
      pSince.textContent = "since " + sinceClock;
      pSince.hidden = false;
      pBtn.setAttribute("title", modeWord + " since " + fmtParisAbs(sinceMs));
      pBtn.setAttribute("aria-label", modeWord + " since " + sinceClock + ". Switch availability");
    } else {
      pSince.textContent = "";
      pSince.hidden = true;
      pBtn.setAttribute("title", presence ? modeWord : "Availability not reported");
      pBtn.setAttribute("aria-label", presence ? modeWord + ". Switch availability" : "Availability not reported");
    }
  }

  // Review activity button (strictly hidden unless presence.mode === "away")
  var reviewBtn = document.getElementById("review-activity-btn");
  if (reviewBtn) {
    reviewBtn.hidden = !(presence && presence.mode === "away");
  }

  // Relay icon / compact amber chip
  var relayBtn = document.getElementById("relay-btn");
  var relayText = document.getElementById("relay-text");
  if (relayBtn && relayText) {
    if (!presence && !(S && isPlainObject(S.delivery))) {
      relayBtn.hidden = true;
    } else {
      var relay = computeRelayReport();
      relayBtn.hidden = false;
      relayBtn.setAttribute("aria-label", "Relay receipts: " + relay.summary);
      relayBtn.setAttribute("title", "Relay receipts: " + relay.summary);
      if (relay.healthy) {
        relayBtn.className = "ob-btn ob-btn--ghost ob-btn--sm flow-icon-btn";
        relayText.textContent = "";
        relayText.hidden = true;
      } else {
        relayBtn.className = "ob-btn ob-btn--secondary ob-btn--sm flow-relay-alert";
        relayText.textContent = "Relay: " + relay.shortAlert;
        relayText.hidden = false;
      }
    }
  }

  var refreshBtn = document.getElementById("refresh-btn");
  if (refreshBtn) refreshBtn.hidden = !appState.served;

  var hlNode = document.getElementById("headline");
  var hlSub = document.getElementById("headline-sub");
  var needs = getNeedsCards();
  var sess = computeSessionsBreakdown();
  var relObj = appState.flow && isPlainObject(appState.flow.release) ? appState.flow.release : null;
  var relNow = relObj ? (relObj.now === undefined ? deriveReleaseNow(Array.isArray(relObj.steps) ? relObj.steps.filter(isPlainObject) : []) : isPlainObject(relObj.now) ? relObj.now : null) : null;
  // Release is open and waits on someone other than the operator: the headline stays honest about it.
  var relBlocked = !!relNow && relNow.waitingOn !== "you";
  if (hlNode) {
    if (!needs.reported && !sess.reported) {
      hlNode.textContent = "No data yet";
    } else if (!needs.reported) {
      hlNode.textContent = sess.working > 0
        ? sess.working + (sess.working === 1 ? " session working" : " sessions working")
        : "Queue not reported";
    } else if (needs.cards.length === 0) {
      hlNode.textContent = relNow && relNow.waitingOn === "you"
        ? "Release needs you"
        : relBlocked
          ? "Nothing needs you"
          : "All quiet";
    } else if (needs.cards.length === 1) {
      hlNode.textContent = "1 thing needs you";
    } else {
      hlNode.textContent = needs.cards.length + " things need you";
    }
  }
  // Text diet: keep sub-line and action line hidden at rest above the fold; details live in tooltips & sections below.
  if (hlSub) {
    hlSub.textContent = "";
    hlSub.hidden = true;
  }
  var hlAct = document.getElementById("headline-action");
  if (hlAct) {
    clearNode(hlAct);
    hlAct.hidden = true;
  }
}

function updateFreshness() {
  var slot = document.getElementById("updated-slot");
  if (!slot) return;
  clearNode(slot);
  var S = getLegacy();
  var flow = appState.flow;
  var iso = (S && cleanStr(S.generatedAt)) || (flow && cleanStr(flow.generatedAt)) || null;
  var ms = parseIsoMs(iso);
  if (ms === null && appState.lastGoodAtMs !== null) {
    ms = appState.lastGoodAtMs;
    iso = new Date(ms).toISOString();
  }
  if (ms === null) {
    slot.appendChild(
      el("span", {
        className: appState.offline ? "ob-time ob-time--stale" : "flow-muted",
        text: appState.offline ? "Server unreachable" : "Updated not reported"
      })
    );
    return;
  }

  var nowMs = getClockNowMs();
  var deltaMs = Math.max(0, nowMs - ms);
  var isOld = appState.offline || deltaMs > FRESHNESS_STALE_MS;
  var hhmm = fmtParisHHMM(ms);
  var relAgo = fmtAgePhrase(deltaMs, "", " ago");
  var absTip = fmtParisAbs(ms) + " · " + relAgo;

  // Compact timestamp when fresh (text diet); full phrase in title/aria-label
  var label = appState.offline
    ? "Offline · " + relAgo
    : deltaMs > FRESHNESS_SHOW_AGE_MS
      ? hhmm + " · " + relAgo
      : hhmm;

  slot.appendChild(
    el("time", {
      className: isOld ? "ob-time ob-time--align-start ob-time--stale" : "ob-time ob-time--align-start",
      datetime: iso,
      tabindex: "0",
      "data-abs": absTip,
      "aria-label": "Updated " + absTip,
      title: "Updated " + absTip,
      text: label
    })
  );
}

function setOfflineBanner(visible, atMs) {
  var banner = document.getElementById("offline-banner");
  var textEl = document.getElementById("offline-text");
  if (!banner || !textEl) return;
  if (!visible) {
    banner.hidden = true;
    textEl.textContent = "";
    return;
  }
  var hhmm = fmtParisHHMM(atMs);
  textEl.textContent = hhmm
    ? "Offline: showing the data from " + hhmm
    : "Offline: could not load board state";
  banner.hidden = false;
}

function openPresenceDialog() {
  var S = getLegacy();
  var dlg = document.getElementById("presence-dialog");
  if (!S || !isPlainObject(S.presence) || !dlg || appState.presenceBusy || dlg.open) return;

  var away = S.presence.mode !== "away";
  var agents = getRecipients();
  var askIdx = getAskIndex();
  var active = 0;
  var waiting = 0;
  agents.forEach(function (id) {
    var fl = findFlowLane(id);
    var rl = findRawLane(id);
    var bl = findBoardLane(id);
    var candidate = fl || rl || { id: id };
    var sk = extractItemSessionKey(candidate);
    var held = isSessionHeld(sk, fl ? fl.held : undefined);
    if (held) return;
    if (sessionHasAsk(candidate, askIdx, true)) {
      waiting++;
    } else if (
      (fl && (fl.working === true || fl.health === "working" || (Array.isArray(fl.flags) && fl.flags.indexOf("working") !== -1))) ||
      (bl && bl.state === "working")
    ) {
      active++;
    }
  });
  var other = Math.max(0, agents.size - active - waiting);
  var impact = agents.size
    ? active + " working · " + waiting + " waiting · " + other + " idle or offline."
    : "No agents to notify.";

  var titleEl = document.getElementById("presence-dialog-title");
  var descEl = document.getElementById("presence-dialog-desc");
  var errEl = document.getElementById("presence-dialog-error");
  var cancelBtn = document.getElementById("presence-cancel");
  var confirmBtn = document.getElementById("presence-confirm");

  titleEl.textContent = away ? "Switch to away?" : "Switch to available?";
  clearNode(descEl);
  descEl.appendChild(
    el("p", {
      text: away
        ? "Agents will work independently, queue decisions and ask once when blocked. Open forms and holds stay untouched."
        : "Agents will raise unresolved decisions once without repeating open questions. Open forms and holds stay untouched."
    })
  );
  descEl.appendChild(el("p", { text: impact }));

  errEl.textContent = "";
  errEl.hidden = true;
  confirmBtn.hidden = false;
  confirmBtn.disabled = false;
  cancelBtn.disabled = false;
  confirmBtn.textContent = away ? "Switch to away" : "Switch to available";
  dlg.dataset.targetMode = away ? "away" : "available";
  dlg.dataset.since = S.presence.since || "";

  if (typeof dlg.showModal === "function") dlg.showModal();
  else dlg.setAttribute("open", "");
  cancelBtn.focus();
}

function initPresenceDialog() {
  var dlg = document.getElementById("presence-dialog");
  var cancelBtn = document.getElementById("presence-cancel");
  var confirmBtn = document.getElementById("presence-confirm");
  var errEl = document.getElementById("presence-dialog-error");
  var trigger = document.getElementById("presence-btn");

  if (trigger) trigger.addEventListener("click", openPresenceDialog);
  if (!dlg || !cancelBtn || !confirmBtn || !errEl) return;

  dlg.addEventListener("cancel", function (ev) {
    if (appState.presenceBusy) ev.preventDefault();
  });
  dlg.addEventListener("close", function () {
    if (trigger && typeof trigger.focus === "function") trigger.focus({ preventScroll: true });
  });
  cancelBtn.addEventListener("click", function () {
    if (!appState.presenceBusy) dlg.close();
  });

  confirmBtn.addEventListener("click", function () {
    if (appState.presenceBusy) return;
    var targetMode = dlg.dataset.targetMode === "away" ? "away" : "available";
    var sinceHeader = dlg.dataset.since || "";
    appState.presenceBusy = true;
    cancelBtn.disabled = true;
    confirmBtn.disabled = true;
    confirmBtn.textContent = "Switching…";
    errEl.hidden = true;

    fetch("/presence", {
      method: "POST",
      headers: { "X-Presence-Since": sinceHeader },
      body: targetMode
    })
      .then(function (res) {
        if (res.status === 409 || res.status === 412) {
          errEl.textContent = "Availability changed elsewhere; check and retry.";
          errEl.hidden = false;
          load().then(function () {
            var S = getLegacy();
            if (S && isPlainObject(S.presence)) dlg.dataset.since = S.presence.since || "";
          });
          return null;
        }
        if (!res.ok) {
          return res.text().catch(function () { return ""; }).then(function (txt) {
            errEl.textContent = cleanStr(txt) || "Could not change presence (" + res.status + "). Please try again.";
            errEl.hidden = false;
            return null;
          });
        }
        return res.json();
      })
      .then(function (nextState) {
        if (!nextState) return;
        appState.stateVersion++;
        dlg.close();
        applyServerMutation(nextState);
        showToast("Switched to " + targetMode);
      })
      .catch(function () {
        errEl.textContent = "Could not confirm the change. Refresh before trying again; the request may have been received.";
        errEl.hidden = false;
      })
      .finally(function () {
        appState.presenceBusy = false;
        cancelBtn.disabled = false;
        confirmBtn.disabled = false;
        confirmBtn.textContent = targetMode === "away" ? "Switch to away" : "Switch to available";
        if (dlg.open && !errEl.hidden) confirmBtn.focus();
      });
  });
}

/* --------------------------------------------------------------------------
   Gauge Tooltips: every segment answers hover, keyboard focus and a phone tap
   -------------------------------------------------------------------------- */

var TIP_ID = "cp-tip";
var tipState = { node: null, target: null, root: null, pinned: false, timer: 0, pointerType: "mouse", wired: false };

function getTipNode() {
  if (tipState.node && document.body.contains(tipState.node)) return tipState.node;
  var node = el("div", { id: TIP_ID, className: "cp-tip", role: "tooltip", hidden: true });
  document.body.appendChild(node);
  tipState.node = node;
  return node;
}

function wireTipGlobals() {
  if (tipState.wired) return;
  tipState.wired = true;
  document.addEventListener("pointerdown", function (ev) {
    tipState.pointerType = ev.pointerType || "mouse";
    if (tipState.target && tipState.pinned) {
      var inside = tipState.target.contains(ev.target) || (tipState.node && tipState.node.contains(ev.target));
      if (!inside) hideTip();
    }
  }, true);
  document.addEventListener("keydown", function (ev) {
    if (ev.key === "Escape" && tipState.target) hideTip();
  });
  window.addEventListener("scroll", function () {
    if (!tipState.target) return;
    var rect = tipState.target.getBoundingClientRect();
    if (rect.bottom < 0 || rect.top > window.innerHeight) hideTip();
    else positionTip(tipState.target);
  }, true);
  window.addEventListener("resize", function () { if (tipState.target) positionTip(tipState.target); });
}

/** spec: { title, status: {word, status}, rows: [[term, value]], lines: [text], list: [text], listLabel, hint } */
function fillTip(node, spec) {
  clearNode(node);
  node.setAttribute("data-status", spec.status ? spec.status.status : "");
  node.appendChild(el("p", { className: "cp-tip__title", text: spec.title }));
  if (spec.status) {
    node.appendChild(el("p", { className: "cp-tip__status" }, [
      spec.status.icon ? svgIcon(spec.status.icon, "ob-icon--sm") : null,
      el("span", { text: spec.status.word })
    ]));
  }
  if (spec.rows && spec.rows.length > 0) {
    var dl = el("dl", { className: "cp-tip__rows" });
    for (var i = 0; i < spec.rows.length; i++) {
      dl.appendChild(el("dt", { text: spec.rows[i][0] }));
      dl.appendChild(el("dd", { text: spec.rows[i][1] }));
    }
    node.appendChild(dl);
  }
  if (spec.lines) {
    for (var j = 0; j < spec.lines.length; j++) {
      if (spec.lines[j]) node.appendChild(el("p", { className: "cp-tip__line", text: spec.lines[j] }));
    }
  }
  if (spec.list && spec.list.length > 0) {
    var ul = el("ul", { className: "cp-tip__list" });
    for (var k = 0; k < spec.list.length; k++) ul.appendChild(el("li", { text: spec.list[k] }));
    node.appendChild(ul);
  }
  if (spec.hint) node.appendChild(el("p", { className: "cp-tip__hint", text: spec.hint }));
}

function positionTip(target) {
  var node = tipState.node;
  if (!node || !target) return;
  node.style.left = "0px";
  node.style.top = "0px";
  var r = target.getBoundingClientRect();
  var tw = node.offsetWidth;
  var th = node.offsetHeight;
  var vw = document.documentElement.clientWidth;
  var vh = window.innerHeight;
  var gap = 10;
  var edge = 8;
  var left = Math.min(Math.max(edge, r.left + r.width / 2 - tw / 2), Math.max(edge, vw - tw - edge));
  var top = r.top - th - gap;
  if (top < edge) top = r.bottom + gap;
  if (top + th > vh - edge) top = Math.max(edge, vh - th - edge);
  node.style.left = Math.round(left) + "px";
  node.style.top = Math.round(top) + "px";
}

function releaseTipTarget() {
  if (tipState.target) {
    tipState.target.removeAttribute("aria-describedby");
    tipState.target.removeAttribute("data-hl");
  }
  if (tipState.root) tipState.root.removeAttribute("data-hover");
  tipState.target = null;
  tipState.root = null;
}

function showTip(target, spec, pinned) {
  wireTipGlobals();
  clearTimeout(tipState.timer);
  if (tipState.target && tipState.target !== target) releaseTipTarget();
  var node = getTipNode();
  fillTip(node, spec);
  node.hidden = false;
  tipState.target = target;
  tipState.pinned = Boolean(pinned);
  target.setAttribute("aria-describedby", TIP_ID);
  target.setAttribute("data-hl", "true");
  var root = target.closest ? target.closest("[data-tip-root]") : null;
  if (root) {
    root.setAttribute("data-hover", "true");
    tipState.root = root;
  }
  positionTip(target);
}

function hideTip() {
  clearTimeout(tipState.timer);
  releaseTipTarget();
  tipState.pinned = false;
  if (tipState.node) tipState.node.hidden = true;
}

function scheduleTipHide() {
  clearTimeout(tipState.timer);
  tipState.timer = setTimeout(hideTip, 140);
}

/**
 * Make `node` a focusable segment with a tooltip. `getSpec` runs when the tip opens, so it always reads live data.
 * `activate` is the click-through; on a phone the first tap opens the tip and the second activates.
 */
function attachTip(node, getSpec, activate) {
  var native = node.tagName === "BUTTON" || node.tagName === "A" || node.tagName === "SUMMARY";
  if (!node.hasAttribute("tabindex") && !native) node.setAttribute("tabindex", "0");
  if (!node.hasAttribute("data-seg")) node.setAttribute("data-seg", "true");
  node.addEventListener("pointerenter", function (ev) {
    if (ev.pointerType === "mouse") showTip(node, getSpec(), false);
  });
  node.addEventListener("pointerleave", function (ev) {
    if (ev.pointerType === "mouse" && tipState.target === node && !tipState.pinned) scheduleTipHide();
  });
  node.addEventListener("focus", function () {
    if (tipState.target !== node) showTip(node, getSpec(), false);
  });
  node.addEventListener("blur", function () {
    if (tipState.target === node) hideTip();
  });
  node.addEventListener("click", function (ev) {
    var touchLike = ev.detail !== 0 && (tipState.pointerType === "touch" || tipState.pointerType === "pen");
    if (touchLike && activate && !(tipState.target === node && tipState.pinned)) {
      showTip(node, getSpec(), true);
      ev.preventDefault();
      ev.stopPropagation();
      return;
    }
    if (!activate) return;
    hideTip();
    activate(ev);
  });
  if (!native) {
    node.addEventListener("keydown", function (ev) {
      if ((ev.key === "Enter" || ev.key === " ") && activate) {
        ev.preventDefault();
        hideTip();
        activate(ev);
      }
    });
  }
  return node;
}

function tipWhen(ms) {
  return ms !== null ? fmtParisShortAbs(ms) + " Paris" : null;
}

/* --------------------------------------------------------------------------
   Cockpit Helpers: Smooth Scroll, Pure SVG Gauge Geometry & Data Derivation
   -------------------------------------------------------------------------- */

function scrollToTarget(node, focusSelector) {
  if (!node) return;
  var behavior = isReducedMotion() ? "auto" : "smooth";
  if (typeof node.scrollIntoView === "function") {
    node.scrollIntoView({ behavior: behavior, block: "start" });
  }
  if (focusSelector) {
    var focusEl = node.querySelector(focusSelector);
    if (focusEl && typeof focusEl.focus === "function") {
      focusEl.focus({ preventScroll: true });
    }
  } else if (typeof node.focus === "function" && node.hasAttribute("tabindex")) {
    node.focus({ preventScroll: true });
  }
}

/** Deterministic smooth closed topographic contour loop around (cx, cy) using Catmull-Rom cubic Beziers. */
function makeBlobContourPath(cx, cy, rx, ry, seed, count) {
  var n = count || 16;
  var pts = [];
  for (var i = 0; i < n; i++) {
    var theta = (i / n) * Math.PI * 2;
    var wobble =
      1 +
      0.13 * Math.sin(2 * theta + seed) +
      0.085 * Math.cos(3 * theta - seed * 1.6) +
      0.045 * Math.sin(5 * theta + seed * 0.7);
    pts.push({
      x: cx + Math.cos(theta) * rx * wobble,
      y: cy + Math.sin(theta) * ry * wobble
    });
  }
  var d = "M " + pts[0].x.toFixed(1) + " " + pts[0].y.toFixed(1);
  for (var j = 0; j < n; j++) {
    var p0 = pts[(j - 1 + n) % n];
    var p1 = pts[j];
    var p2 = pts[(j + 1) % n];
    var p3 = pts[(j + 2) % n];
    var c1x = p1.x + (p2.x - p0.x) / 6;
    var c1y = p1.y + (p2.y - p0.y) / 6;
    var c2x = p2.x - (p3.x - p1.x) / 6;
    var c2y = p2.y - (p3.y - p1.y) / 6;
    d +=
      " C " +
      c1x.toFixed(1) + " " + c1y.toFixed(1) + ", " +
      c2x.toFixed(1) + " " + c2y.toFixed(1) + ", " +
      p2.x.toFixed(1) + " " + p2.y.toFixed(1);
  }
  return d + " Z";
}

/** Build a smooth open cubic-Bezier path string through an array of {x, y} points (Catmull-Rom). */
function makeSmoothCurvePath(pts) {
  if (!pts || pts.length < 2) return "";
  var d = "M " + pts[0].x.toFixed(1) + " " + pts[0].y.toFixed(1);
  for (var i = 0; i < pts.length - 1; i++) {
    var p0 = pts[Math.max(0, i - 1)];
    var p1 = pts[i];
    var p2 = pts[i + 1];
    var p3 = pts[Math.min(pts.length - 1, i + 2)];
    var c1x = p1.x + (p2.x - p0.x) / 5.5;
    var c1y = p1.y + (p2.y - p0.y) / 5.5;
    var c2x = p2.x - (p3.x - p1.x) / 5.5;
    var c2y = p2.y - (p3.y - p1.y) / 5.5;
    d +=
      " C " +
      c1x.toFixed(1) + " " + c1y.toFixed(1) + ", " +
      c2x.toFixed(1) + " " + c2y.toFixed(1) + ", " +
      p2.x.toFixed(1) + " " + p2.y.toFixed(1);
  }
  return d;
}

/** Exact cubic-Bezier evaluator matching makeSmoothCurvePath(pts) for frac in [0, 1]. */
function evalSmoothCurve(pts, frac) {
  if (!pts || pts.length === 0) return { x: 0, y: 0 };
  if (pts.length === 1 || frac <= 0) return { x: pts[0].x, y: pts[0].y };
  if (frac >= 1) return { x: pts[pts.length - 1].x, y: pts[pts.length - 1].y };
  var segs = pts.length - 1;
  var scaled = frac * segs;
  var idx = Math.min(segs - 1, Math.floor(scaled));
  var t = scaled - idx;
  var u = 1 - t;
  var p0 = pts[Math.max(0, idx - 1)];
  var p1 = pts[idx];
  var p2 = pts[idx + 1];
  var p3 = pts[Math.min(pts.length - 1, idx + 2)];
  var c1x = p1.x + (p2.x - p0.x) / 5.5;
  var c1y = p1.y + (p2.y - p0.y) / 5.5;
  var c2x = p2.x - (p3.x - p1.x) / 5.5;
  var c2y = p2.y - (p3.y - p1.y) / 5.5;
  return {
    x: u * u * u * p1.x + 3 * u * u * t * c1x + 3 * u * t * t * c2x + t * t * t * p2.x,
    y: u * u * u * p1.y + 3 * u * u * t * c1y + 3 * u * t * t * c2y + t * t * t * p2.y
  };
}

/** Deterministic low-contrast page backdrop topographic contours (behind content). */
function renderBackdropContours() {
  var host = document.getElementById("terrain-backdrop");
  if (!host) return;
  clearNode(host);
  var hills = [
    { cx: 160, cy: 170, rx: 280, ry: 210, seed: 1.1, rings: 6 },
    { cx: 1290, cy: 130, rx: 320, ry: 230, seed: 2.7, rings: 6 },
    { cx: 740, cy: 760, rx: 380, ry: 220, seed: 4.2, rings: 5 },
    { cx: 1340, cy: 780, rx: 290, ry: 240, seed: 5.5, rings: 5 }
  ];
  var paths = [];
  for (var i = 0; i < hills.length; i++) {
    var h = hills[i];
    for (var r = 1; r <= h.rings; r++) {
      var scale = 0.28 + (r / h.rings) * 0.92;
      paths.push(
        svgEl("path", {
          class: r % 3 === 0 ? "terrain-bg-contour terrain-bg-contour--index" : "terrain-bg-contour",
          d: makeBlobContourPath(h.cx, h.cy, h.rx * scale, h.ry * scale, h.seed + r * 0.14, 18)
        })
      );
    }
  }
  host.appendChild(
    svgEl(
      "svg",
      {
        class: "terrain-backdrop__svg",
        viewBox: "0 0 1440 900",
        preserveAspectRatio: "xMidYMid slice",
        "aria-hidden": "true"
      },
      paths
    )
  );
}

/** Shared cartographic waypoint glyph (centered at 0,0) for Release Trail and Goal Mini Trails. */
function buildWaypointGlyph(status, isCurrent, scale) {
  var s = scale || 1;
  var kids = [];
  if (isCurrent) {
    kids.push(
      svgEl("circle", {
        class: "tm-wp__reticle",
        cx: "0",
        cy: "0",
        r: (16 * s).toFixed(1)
      })
    );
  }
  if (status === "done") {
    kids.push(
      svgEl("circle", { class: "tm-wp__fill tm-wp__fill--done", cx: "0", cy: "0", r: (9.5 * s).toFixed(1) }),
      svgEl("polyline", {
        class: "tm-wp__mark tm-wp__mark--inv",
        points: (-3.8 * s).toFixed(1) + "," + (0.4 * s).toFixed(1) + " " + (-0.9 * s).toFixed(1) + "," + (3.3 * s).toFixed(1) + " " + (4.2 * s).toFixed(1) + "," + (-3.1 * s).toFixed(1)
      })
    );
  } else if (status === "active") {
    kids.push(
      svgEl("circle", { class: "tm-wp__pulse", cx: "0", cy: "0", r: (14.5 * s).toFixed(1) }),
      svgEl("circle", { class: "tm-wp__fill tm-wp__fill--active", cx: "0", cy: "0", r: (10.5 * s).toFixed(1) }),
      svgEl("circle", { class: "tm-wp__pin-head", cx: "0", cy: (-2.5 * s).toFixed(1), r: (2.3 * s).toFixed(1) }),
      svgEl("path", {
        class: "tm-wp__pin-body",
        d: "M " + (-4 * s).toFixed(1) + " " + (4.2 * s).toFixed(1) + " A " + (4 * s).toFixed(1) + " " + (4 * s).toFixed(1) + " 0 0 1 " + (4 * s).toFixed(1) + " " + (4.2 * s).toFixed(1)
      })
    );
  } else if (status === "needs-you") {
    var dRad = 12 * s;
    kids.push(
      svgEl("circle", { class: "tm-wp__beacon-halo", cx: "0", cy: "0", r: (18 * s).toFixed(1) }),
      svgEl("path", {
        class: "tm-wp__fill tm-wp__fill--needs",
        d: "M 0 " + (-dRad).toFixed(1) + " L " + dRad.toFixed(1) + " 0 L 0 " + dRad.toFixed(1) + " L " + (-dRad).toFixed(1) + " 0 Z"
      }),
      svgEl("circle", { class: "tm-wp__mark-solid", cx: "0", cy: (-2.2 * s).toFixed(1), r: (2.1 * s).toFixed(1) }),
      svgEl("path", {
        class: "tm-wp__mark tm-wp__mark--inv",
        d: "M " + (-3.8 * s).toFixed(1) + " " + (4.2 * s).toFixed(1) + " A " + (3.8 * s).toFixed(1) + " " + (3.8 * s).toFixed(1) + " 0 0 1 " + (3.8 * s).toFixed(1) + " " + (4.2 * s).toFixed(1)
      })
    );
  } else if (status === "blocked") {
    var a = 5.4 * s;
    var b = 10.6 * s;
    kids.push(
      svgEl("polygon", {
        class: "tm-wp__fill tm-wp__fill--blocked",
        points:
          (-a).toFixed(1) + "," + (-b).toFixed(1) + " " +
          a.toFixed(1) + "," + (-b).toFixed(1) + " " +
          b.toFixed(1) + "," + (-a).toFixed(1) + " " +
          b.toFixed(1) + "," + a.toFixed(1) + " " +
          a.toFixed(1) + "," + b.toFixed(1) + " " +
          (-a).toFixed(1) + "," + b.toFixed(1) + " " +
          (-b).toFixed(1) + "," + a.toFixed(1) + " " +
          (-b).toFixed(1) + "," + (-a).toFixed(1)
      }),
      svgEl("line", { class: "tm-wp__mark tm-wp__mark--blocked", x1: (-3.6 * s).toFixed(1), y1: (-3.6 * s).toFixed(1), x2: (3.6 * s).toFixed(1), y2: (3.6 * s).toFixed(1) }),
      svgEl("line", { class: "tm-wp__mark tm-wp__mark--blocked", x1: (3.6 * s).toFixed(1), y1: (-3.6 * s).toFixed(1), x2: (-3.6 * s).toFixed(1), y2: (3.6 * s).toFixed(1) })
    );
  } else if (status === "queued") {
    kids.push(
      svgEl("circle", { class: "tm-wp__fill tm-wp__fill--queued", cx: "0", cy: "0", r: (7.8 * s).toFixed(1) })
    );
  } else {
    kids.push(
      svgEl("circle", { class: "tm-wp__fill tm-wp__fill--unknown", cx: "0", cy: "0", r: (8.5 * s).toFixed(1) }),
      svgEl("path", {
        class: "tm-wp__mark tm-wp__mark--muted",
        d: "M " + (-2.1 * s).toFixed(1) + " " + (-2.4 * s).toFixed(1) + " A " + (2.3 * s).toFixed(1) + " " + (2.3 * s).toFixed(1) + " 0 1 1 " + (0 * s).toFixed(1) + " " + (0.9 * s).toFixed(1)
      }),
      svgEl("circle", { class: "tm-wp__dot-muted", cx: "0", cy: (3.7 * s).toFixed(1), r: (1.1 * s).toFixed(1) })
    );
  }
  return kids;
}

function animateSvgStroke(pathEl, len, shouldAnimate) {
  if (!shouldAnimate || isReducedMotion() || !(len > 0)) return;
  pathEl.setAttribute("stroke-dasharray", len.toFixed(2));
  pathEl.setAttribute("stroke-dashoffset", len.toFixed(2));
  if (typeof requestAnimationFrame === "function") {
    requestAnimationFrame(function () {
      requestAnimationFrame(function () {
        pathEl.setAttribute("stroke-dashoffset", "0");
      });
    });
  } else {
    pathEl.setAttribute("stroke-dashoffset", "0");
  }
}

/** A flow need's `action`, checked: a safe link, a valid tab, or just the words. */
function readNeedAction(raw) {
  if (!isPlainObject(raw)) return null;
  var label = cleanStr(raw.label);
  var url = safeHttpUrl(raw.url);
  var pane = isValidPaneId(raw.paneId) ? raw.paneId : null;
  if (!label && !url && pane === null) return null;
  return { label: label || (url ? "Open the link" : "Answer in Tern"), url: url, paneId: pane };
}

function getNeedsCards() {
  var flow = appState.flow;
  var hasFlowNeeds = Boolean(flow && Array.isArray(flow.needsYou));
  var liveAsks = computeActiveAsks();

  if (!hasFlowNeeds && liveAsks.length === 0) {
    return { reported: false, cards: [] };
  }

  var cards = [];
  var represented = new Set();
  var representedIds = new Set();

  if (hasFlowNeeds) {
    for (var i = 0; i < flow.needsYou.length; i++) {
      var n = flow.needsYou[i];
      if (!isPlainObject(n)) continue;
      var qText = cleanStr(n.question) || "Pending decision";
      var paneId = isValidPaneId(n.paneId) ? n.paneId : null;
      if (paneId !== null) represented.add(paneId + "|" + qText.toLowerCase());
      var nAction = readNeedAction(n.action);
      if (cleanStr(n.id)) representedIds.add(cleanStr(n.id));
      cards.push({
        id: cleanStr(n.id) || "need-" + i,
        question: qText,
        unblocks: cleanStr(n.unblocks),
        askedAt: cleanStr(n.askedAt),
        ms: parseIsoMs(n.askedAt),
        lane: cleanStr(n.lane),
        laneId: cleanStr(n.lane),
        paneId: paneId,
        sessionKey: sessionKeyForPane(paneId),
        more: 0,
        openUrl: null,
        changelog: null,
        deploy: Boolean(cleanStr(n.id) && cleanStr(n.id).indexOf("deploy:") === 0),
        action: nAction,
        answerWhere: nAction && nAction.url ? "link" : paneId !== null ? "tern" : null,
        answerUrl: nAction ? nAction.url : null,
        fromLive: false,
        idx: cards.length
      });
    }
  }

  for (var j = 0; j < liveAsks.length; j++) {
    var a = liveAsks[j];
    var key = a.paneId !== null ? a.paneId + "|" + a.question.toLowerCase() : null;
    if (key && represented.has(key)) continue;
    if (representedIds.has(a.id)) continue;
    cards.push({
      id: a.id,
      question: a.question,
      unblocks: null,
      askedAt: a.since,
      ms: parseIsoMs(a.since),
      lane: a.laneLabel || (a.lane ? getLaneName(a.lane) : null),
      laneId: cleanStr(a.lane),
      paneId: a.paneId,
      sessionKey: a.sessionKey || sessionKeyForPane(a.paneId),
      more: a.more,
      openUrl: a.openUrl,
      changelog: a.changelog,
      deploy: a.deploy,
      action: a.action,
      answerWhere: a.answer ? a.answer.where : null,
      answerUrl: a.answer ? a.answer.url : null,
      fromLive: true,
      idx: cards.length
    });
  }

  cards.sort(function (a, b) {
    if (a.ms !== null && b.ms !== null) return a.ms - b.ms || a.idx - b.idx;
    if (a.ms !== null) return -1;
    if (b.ms !== null) return 1;
    return a.idx - b.idx;
  });

  return { reported: true, cards: cards };
}

function isWaitingOnOperatorText(text) {
  if (!text) return false;
  return /\b(?:you|your|operator)\b/i.test(text);
}

/** True when the text only names the operator ("you", "on you", "the operator"), so it adds nothing next to a claim marker. */
function isBareOperatorText(text) {
  return /^\s*(?:on\s+)?(?:you|the\s+operator|operator)\s*[.!]?\s*$/i.test(text || "");
}

function extractItemPaneId(item) {
  if (!item) return null;
  if (isValidPaneId(item.paneId)) return item.paneId;
  if (isPlainObject(item.session) && isValidPaneId(item.session.paneId)) return item.session.paneId;
  if (cleanStr(item.id)) {
    var rl = findRawLane(item.id);
    if (rl && isPlainObject(rl.session) && isValidPaneId(rl.session.paneId)) return rl.session.paneId;
  }
  return null;
}

function extractItemSessionKey(item) {
  if (!item) return null;
  var direct = cleanStr(item.sessionKey);
  if (direct) return direct;
  if (isPlainObject(item.session) && cleanStr(item.session.sessionKey)) return cleanStr(item.session.sessionKey);
  if (cleanStr(item.id)) {
    var rl = findRawLane(item.id);
    if (rl && isPlainObject(rl.session) && cleanStr(rl.session.sessionKey)) return cleanStr(rl.session.sessionKey);
  }
  return null;
}

function getAskIndex() {
  var idx = {
    lanes: new Set(),
    sessionKeys: new Set(),
    paneIds: new Set()
  };

  function addLaneRef(val) {
    var s = cleanStr(val);
    if (!s) return;
    idx.lanes.add(s.toLowerCase());
    var mapped = getLaneName(s);
    if (cleanStr(mapped)) idx.lanes.add(cleanStr(mapped).toLowerCase());
  }

  var needs = getNeedsCards().cards;
  for (var i = 0; i < needs.length; i++) {
    var c = needs[i];
    if (c.sessionKey && isSessionHeld(c.sessionKey)) continue;
    if (cleanStr(c.laneId)) addLaneRef(c.laneId);
    else if (!c.fromLive && cleanStr(c.lane)) addLaneRef(c.lane);
    if (cleanStr(c.sessionKey)) idx.sessionKeys.add(cleanStr(c.sessionKey));
    if (isValidPaneId(c.paneId)) idx.paneIds.add(c.paneId);
  }

  var activeAsks = computeActiveAsks();
  for (var j = 0; j < activeAsks.length; j++) {
    var a = activeAsks[j];
    if (a.sessionKey && isSessionHeld(a.sessionKey)) continue;
    if (cleanStr(a.lane)) addLaneRef(a.lane);
    if (cleanStr(a.sessionKey)) idx.sessionKeys.add(cleanStr(a.sessionKey));
    if (isValidPaneId(a.paneId)) idx.paneIds.add(a.paneId);
  }

  return idx;
}

function sessionHasAsk(item, askIdx, isLane) {
  if (!item) return false;
  var idx = askIdx || getAskIndex();
  var pid = extractItemPaneId(item);
  if (isValidPaneId(pid) && idx.paneIds.has(pid)) return true;
  var sk = extractItemSessionKey(item);
  if (sk && idx.sessionKeys.has(sk)) return true;
  if (isLane !== false) {
    var idStr = cleanStr(item.id);
    if (idStr && idx.lanes.has(idStr.toLowerCase())) return true;
    var nameStr = cleanStr(item.name);
    if (nameStr && idx.lanes.has(nameStr.toLowerCase())) return true;
  }
  return false;
}

function isUnconfirmedOperatorClaim(item, held, hasAsk) {
  return Boolean(!held && !hasAsk && item && isWaitingOnOperatorText(cleanStr(item.waitingOn)));
}

function getUnconfirmedOperatorClaims(askIdx) {
  var idx = askIdx || getAskIndex();
  var out = [];
  var lanes = getFlowLanes();
  for (var i = 0; i < lanes.length; i++) {
    var l = lanes[i];
    var held = isSessionHeld(extractItemSessionKey(l), l.held);
    var hasAsk = !held && sessionHasAsk(l, idx, true);
    if (isUnconfirmedOperatorClaim(l, held, hasAsk)) {
      out.push({
        kind: "lane",
        id: cleanStr(l.id) || "lane-" + i,
        name: cleanStr(l.name) || (cleanStr(l.id) || "lane-" + i).toUpperCase(),
        waitingOn: cleanStr(l.waitingOn)
      });
    }
  }
  var others = getOtherSessions();
  for (var j = 0; j < others.length; j++) {
    var o = others[j];
    var oHeld = isSessionHeld(extractItemSessionKey(o), o.held);
    var oAsk = !oHeld && sessionHasAsk(o, idx, false);
    if (isUnconfirmedOperatorClaim(o, oHeld, oAsk)) {
      out.push({
        kind: "session",
        id: o.id,
        name: o.name,
        waitingOn: cleanStr(o.waitingOn)
      });
    }
  }
  return out;
}

function getLaneStatusMeta(lane, held, hasAsk, isClaim) {
  if (held) return { status: "held", icon: "ob-ic-parked", label: "Held" };
  if (hasAsk) return { status: "waiting-you", icon: "ob-ic-waiting-you", label: "Waiting on you" };
  if (lane && lane.health === "waiting" && isClaim) {
    return { status: "unknown", icon: "ob-ic-unknown", label: "Waiting · unconfirmed", pillClass: "ob-pill--unconfirmed" };
  }
  if (lane && lane.health === "waiting") {
    return { status: "waiting-session", icon: "ob-ic-waiting-session", label: "Waiting on a session" };
  }
  return getHealthMeta(lane ? lane.health : "unknown");
}

var SESSION_CATEGORY_KEYS = ["working", "waitingYou", "waitingSession", "held", "other"];

function computeSessionsBreakdown() {
  var flow = appState.flow;
  var hasFlowLanes = Boolean(flow && Array.isArray(flow.lanes));
  var managed = hasFlowLanes ? getFlowLanes() : [];
  var other = getOtherSessions();

  var members = { working: [], waitingYou: [], waitingSession: [], held: [], other: [] };

  if (!hasFlowLanes && other.length === 0 && getRawLanes().length === 0) {
    return {
      reported: false,
      total: 0,
      working: 0,
      waitingYou: 0,
      laneWaitingYou: 0,
      otherWaitingYou: 0,
      waitingSession: 0,
      held: 0,
      other: 0,
      members: members
    };
  }

  var askIdx = getAskIndex();

  var counts = {
    reported: true,
    total: 0,
    working: 0,
    waitingYou: 0,
    laneWaitingYou: 0,
    otherWaitingYou: 0,
    waitingSession: 0,
    held: 0,
    other: 0,
    members: members
  };

  function place(key, item, kind) {
    counts[key]++;
    var id = kind === "lane" ? cleanStr(item.id) || null : item.id || null;
    var name = kind === "lane" ? cleanStr(item.name) || (id ? id.toUpperCase() : "Lane") : item.name;
    members[key].push({ kind: kind, id: id, name: name });
  }

  for (var i = 0; i < managed.length; i++) {
    var l = managed[i];
    counts.total++;
    var held = isSessionHeld(extractItemSessionKey(l), l.held);
    if (held) {
      place("held", l, "lane");
      continue;
    }
    var hasAsk = sessionHasAsk(l, askIdx, true);
    var isClaim = isUnconfirmedOperatorClaim(l, false, hasAsk);
    var h = typeof l.health === "string" ? l.health : "unknown";
    var isWorkingLane = h === "working" || l.working === true || (Array.isArray(l.flags) && l.flags.indexOf("working") !== -1);
    if (hasAsk) {
      place("waitingYou", l, "lane");
      counts.laneWaitingYou++;
    } else if (h === "waiting" && isClaim) {
      place("other", l, "lane");
    } else if (h === "waiting") {
      place("waitingSession", l, "lane");
    } else if (isWorkingLane) {
      place("working", l, "lane");
    } else {
      place("other", l, "lane");
    }
  }

  for (var j = 0; j < other.length; j++) {
    var s = other[j];
    counts.total++;
    var sHeld = isSessionHeld(extractItemSessionKey(s), s.held);
    if (sHeld) {
      place("held", s, "session");
      continue;
    }
    var sAsk = sessionHasAsk(s, askIdx, false);
    var sClaim = isUnconfirmedOperatorClaim(s, false, sAsk);
    var sh = typeof s.health === "string" ? s.health : null;
    if (sAsk) {
      place("waitingYou", s, "session");
      counts.otherWaitingYou++;
    } else if (sh === "waiting" && sClaim) {
      place("other", s, "session");
    } else if (sh === "waiting") {
      place("waitingSession", s, "session");
    } else if (sh === "working" || s.working === true) {
      place("working", s, "session");
    } else {
      place("other", s, "session");
    }
  }

  return counts;
}

function computeProviderCapacitySummaries() {
  var u = appState.usage;
  if (!u.data || !Array.isArray(u.data.providers)) return null;
  var providers = u.data.providers.filter(isPlainObject);
  var out = [];

  for (var p = 0; p < providers.length; p++) {
    var prov = providers[p];
    var pName = cleanStr(prov.name) || "Provider";
    var unavailable = Boolean(prov.unavailable);
    var accounts = Array.isArray(prov.accounts) ? prov.accounts.filter(isPlainObject) : [];
    var totalAccounts = accounts.length;
    var limitedAccounts = 0;
    var bestAccount = null;
    var lowestAccountPct = null;
    var anyStale = false;
    var anyUnknown = false;
    var fallbackWin = null;
    var accountDetails = [];

    for (var a = 0; a < accounts.length; a++) {
      var acc = accounts[a];
      var accDetail = { label: cleanStr(acc.label) || "Account " + (a + 1), windows: [] };
      accountDetails.push(accDetail);
      var accTime = cleanStr(acc.asOf) || cleanStr(u.data.asOf);
      var wins = Array.isArray(acc.windows) ? acc.windows.filter(isPlainObject) : [];
      var accLowest = null;
      var accHasLimitedRaw = false;

      for (var w = 0; w < wins.length; w++) {
        var win = wins[w];
        var rawStatus = cleanStr(win.status);
        var rawLow = rawStatus ? rawStatus.toLowerCase() : null;
        var info = usageWindowInfo(win, accTime, unavailable);
        var wLabel = cleanStr(win.label) || "Window";
        var resetMs = parseIsoMs(win.reset);
        var resetStr = resetMs !== null ? fmtParisShortAbs(resetMs) : null;
        if (!fallbackWin) {
          fallbackWin = { label: wLabel, resetStr: resetStr, resetMs: resetMs, rawStatus: rawStatus };
        }
        accDetail.windows.push({
          label: wLabel,
          pct: info.pct,
          text: info.text,
          status: info.status,
          rawStatus: rawLow,
          resetMs: resetMs
        });
        if (info.stale) {
          anyStale = true;
          continue;
        }
        if (rawLow === "unknown" || info.pct === null) {
          anyUnknown = true;
          continue;
        }
        if (rawLow === "limited" || rawLow === "warning" || rawLow === "exhausted") {
          accHasLimitedRaw = true;
        }
        if (!accLowest || info.pct < accLowest.pct) {
          accLowest = {
            pct: info.pct,
            rawLow: rawLow,
            label: wLabel,
            resetStr: resetStr,
            resetMs: resetMs
          };
        }
      }

      if (accLowest !== null) {
        var isAccLimited = accLowest.pct <= 25 || accHasLimitedRaw;
        if (isAccLimited) limitedAccounts++;
        if (lowestAccountPct === null || accLowest.pct < lowestAccountPct) {
          lowestAccountPct = accLowest.pct;
        }
        if (
          !bestAccount ||
          accLowest.pct > bestAccount.pct ||
          (accLowest.pct === bestAccount.pct && bestAccount.isLimited && !isAccLimited)
        ) {
          bestAccount = {
            accIdx: a,
            pct: accLowest.pct,
            rawLow: accLowest.rawLow,
            label: accLowest.label,
            resetStr: accLowest.resetStr,
            resetMs: accLowest.resetMs,
            isLimited: isAccLimited
          };
        }
      }
    }

    if (unavailable) {
      out.push({
        name: pName,
        pct: null,
        status: "unknown",
        badgeText: "Unavailable",
        badgeIcon: "ob-ic-unknown",
        valText: "Unknown",
        subText: "Telemetry unavailable",
        accounts: accountDetails,
        bestIdx: bestAccount ? bestAccount.accIdx : 0,
        accountCount: totalAccounts,
        limitedCount: 0,
        lowestAccountPct: null,
        accountsNote: null
      });
    } else if (bestAccount !== null) {
      var badgeStatus;
      var badgeText;
      var badgeIcon;
      if (bestAccount.pct <= 10 || bestAccount.rawLow === "exhausted") {
        badgeStatus = "blocked";
        badgeText = "Critical";
        badgeIcon = "ob-ic-blocked";
      } else if (bestAccount.rawLow === "limited") {
        badgeStatus = "stale";
        badgeText = "Limited";
        badgeIcon = "ob-ic-stale";
      } else if (bestAccount.pct <= 25 || bestAccount.rawLow === "warning") {
        badgeStatus = "stale";
        badgeText = "Low";
        badgeIcon = "ob-ic-stale";
      } else {
        badgeStatus = "done";
        badgeText = "OK";
        badgeIcon = "ob-ic-done";
      }
      var subParts = [bestAccount.label];
      if (bestAccount.resetStr) subParts.push("resets " + bestAccount.resetStr);
      var accountsNote = totalAccounts > 1 && limitedAccounts > 0
        ? limitedAccounts + " of " + totalAccounts + " accounts limited · lowest " + lowestAccountPct + "%"
        : null;
      out.push({
        name: pName,
        pct: bestAccount.pct,
        status: badgeStatus,
        badgeText: badgeText,
        badgeIcon: badgeIcon,
        valText: bestAccount.pct + "% left",
        subText: subParts.join(" · "),
        accounts: accountDetails,
        bestIdx: bestAccount ? bestAccount.accIdx : 0,
        accountCount: totalAccounts,
        limitedCount: limitedAccounts,
        lowestAccountPct: lowestAccountPct,
        accountsNote: accountsNote
      });
    } else if (anyStale) {
      out.push({
        name: pName,
        pct: null,
        status: "stale",
        badgeText: "Stale",
        badgeIcon: "ob-ic-stale",
        valText: "Stale",
        subText: fallbackWin ? fallbackWin.label + " · snapshot stale" : "Snapshot stale",
        accounts: accountDetails,
        bestIdx: bestAccount ? bestAccount.accIdx : 0,
        accountCount: totalAccounts,
        limitedCount: 0,
        lowestAccountPct: null,
        accountsNote: null
      });
    } else {
      out.push({
        name: pName,
        pct: null,
        status: "unknown",
        badgeText: "Unknown",
        badgeIcon: "ob-ic-unknown",
        valText: "Unknown",
        subText: fallbackWin ? fallbackWin.label + " · not reported" : (anyUnknown ? "Status unknown" : "Not reported"),
        accounts: accountDetails,
        bestIdx: bestAccount ? bestAccount.accIdx : 0,
        accountCount: totalAccounts,
        limitedCount: 0,
        lowestAccountPct: null,
        accountsNote: null
      });
    }
  }

  return out;
}

/* --------------------------------------------------------------------------
   Section: Cockpit Instrument Row (4 Instruments)
   -------------------------------------------------------------------------- */

var SESSION_CATEGORIES = [
  { key: "working", label: "Working", count: "working", status: "working", icon: "ob-ic-working", segCls: "cp-sess-seg--working", means: "An agent is running in the session right now." },
  { key: "waitingYou", label: "On you", count: "waitingYou", status: "waiting-you", icon: "ob-ic-waiting-you", segCls: "cp-sess-seg--waiting-you", means: "The session asked you something and waits for your answer." },
  { key: "waitingSession", label: "On peer", count: "waitingSession", status: "waiting-session", icon: "ob-ic-waiting-session", segCls: "cp-sess-seg--waiting-session", means: "The session waits on another session. Nothing for you." },
  { key: "held", label: "Held", count: "held", status: "parked", icon: "ob-ic-parked", segCls: "cp-sess-seg--held", means: "You put the session on hold. It stays out of your queue." },
  { key: "other", label: "Idle / stale", count: "other", status: "stale", icon: "ob-ic-stale", segCls: "cp-sess-seg--stale", means: "Idle, parked or quiet for long. Nothing asked of you." }
];

function findSessionCategory(key) {
  for (var i = 0; i < SESSION_CATEGORIES.length; i++) {
    if (SESSION_CATEGORIES[i].key === key) return SESSION_CATEGORIES[i];
  }
  return null;
}

function tapWord() {
  return tipState.pointerType === "touch" || tipState.pointerType === "pen" ? "Tap again" : "Click";
}

function jumpToSessions() {
  var sec = document.getElementById("sessions-section");
  if (!sec) return;
  scrollToTarget(sec, ".syn-lane__name-btn");
  if (!sec.querySelector(".syn-lane__name-btn")) {
    var h = document.getElementById("sessions-heading");
    if (h) h.focus({ preventScroll: true });
  }
}

function setSessionFilter(key, scroll) {
  appState.sessionFilter = key;
  hideTip();
  renderSessions();
  renderInstruments();
  if (scroll) jumpToSessions();
  else {
    var back = findByFocusKey("sessions-filter-open") || document.getElementById("inst-sessions");
    if (back && back.querySelector) {
      var f = back.querySelector("[data-seg]");
      if (f) f.focus({ preventScroll: true });
    }
  }
}

function needTipSpec(card, i, total) {
  var act = card.action;
  var doText = act && act.url ? act.label + " (opens GitHub)" : act && isValidPaneId(act.paneId) ? act.label + " (jumps to the tab)" : act && act.label ? act.label : "Answer in the session that asked";
  var askedMs = parseIsoMs(card.askedAt);
  var rows = [];
  if (card.lane) rows.push(["Lane", card.lane]);
  rows.push(["Waiting since", tipWhen(askedMs) || "not reported"]);
  rows.push(["To do", doText]);
  if (card.unblocks) rows.push(["Unblocks", card.unblocks]);
  return {
    title: card.question,
    status: { word: "Needs you · " + (i + 1) + " of " + total, status: "waiting-you", icon: "ob-ic-waiting-you" },
    rows: rows,
    hint: tapWord() + " to jump to this decision"
  };
}

/** First unfinished step and who it waits on, for a payload that predates `release.now`. */
function deriveReleaseNow(steps) {
  var open = steps.filter(function (s) { return s.status !== "done"; });
  var pick = null;
  for (var i = 0; i < open.length && !pick; i++) if (open[i].status === "needs-you") pick = open[i];
  for (var j = 0; j < open.length && !pick; j++) if (open[j].status === "blocked" || open[j].status === "active" || open[j].status === "unknown") pick = open[j];
  if (!pick) pick = open[0] || null;
  if (!pick) return null;
  var owner = cleanStr(pick.owner);
  var mine = pick.status === "needs-you";
  return {
    stepId: cleanStr(pick.id),
    step: cleanStr(pick.label) || "Step in progress",
    waitingOn: mine ? "you" : pick.status === "blocked" ? "stuck" : "lane",
    who: mine ? "you" : owner ? owner.split(",")[0].trim() : null,
    since: cleanStr(pick.since),
    detail: cleanStr(pick.detail),
    action: mine ? { label: "Open on GitHub", url: pick.links && pick.links[0] ? safeHttpUrl(pick.links[0].url) : null, paneId: null } : null
  };
}

function releaseStepSpec(step, idx, n, rel) {
  var meta = getFlowStatusMeta(step.status);
  var label = cleanStr(step.label) || "Release step";
  var owner = cleanStr(step.owner);
  var sinceMs = parseIsoMs(step.since);
  var rows = [["Owner", owner || "Nobody assigned"], ["Since", tipWhen(sinceMs) || "Not reported"]];
  if (step.status !== "done") rows.push(["ETA", (rel && cleanStr(rel.eta)) || "Not reported"]);
  return {
    title: "Step " + (idx + 1) + " of " + n + ": " + label,
    status: { word: meta.label, status: meta.status, icon: meta.icon },
    rows: rows,
    lines: [cleanStr(step.detail)],
    hint: tapWord() + " to open the step"
  };
}

function sessionTipSpec(cat, s) {
  var members = s.members[cat.key] || [];
  var names = members.slice(0, 12).map(function (m) { return m.name; });
  if (members.length > 12) names.push("+" + (members.length - 12) + " more");
  return {
    title: cat.label + " · " + members.length + (members.length === 1 ? " session" : " sessions"),
    status: { word: cat.label, status: cat.status, icon: cat.icon },
    lines: [cat.means],
    list: names,
    hint: tapWord() + " to filter the lanes below"
  };
}

function capWindowSpec(provName, accLabel, win) {
  var status = win.status === "blocked"
    ? { word: "Critical", status: "blocked", icon: "ob-ic-blocked" }
    : win.status === "stale"
      ? { word: win.pct === null ? "Stale" : "Low", status: "stale", icon: "ob-ic-stale" }
      : win.status === "done"
        ? { word: "OK", status: "done", icon: "ob-ic-done" }
        : { word: "Unknown", status: "unknown", icon: "ob-ic-unknown" };
  return {
    title: provName + " · " + win.label,
    status: status,
    rows: [
      ["Provider", provName],
      ["Account", accLabel],
      ["Window", win.label],
      ["Remaining", win.pct !== null ? win.pct + "%" : win.text],
      ["Resets", win.resetMs !== null && win.resetMs !== undefined ? tipWhen(win.resetMs) : "Unknown"]
    ],
    hint: tapWord() + " to open all capacity details"
  };
}

function capProviderSpec(item) {
  var best = item.accounts && item.accounts[item.bestIdx] ? item.accounts[item.bestIdx] : null;
  var list = [];
  if (best) {
    for (var i = 0; i < best.windows.length; i++) {
      var w = best.windows[i];
      list.push(w.label + ": " + (w.pct !== null ? w.pct + "% left" : w.text) + (w.resetMs !== null && w.resetMs !== undefined ? ", resets " + fmtParisShortAbs(w.resetMs) + " Paris" : ""));
    }
  }
  return {
    title: item.name + " · " + item.valText,
    status: { word: item.badgeText, status: item.status, icon: item.badgeIcon },
    rows: [
      ["Provider", item.name],
      ["Account", best ? best.label : "Not reported"]
    ],
    lines: [item.accountsNote],
    list: list,
    hint: tapWord() + " to open all capacity details"
  };
}

/* --------------------------------------------------------------------------
   Terrain Hero Map — Composed Cartographic Landscape
   Pure function of (data + container width): Beacon, Release Trail,
   Sessions Rivers & Capacity Elevation Ridges in one unified inline SVG.
   -------------------------------------------------------------------------- */

function releaseNowTipSpec(now, rel, steps, doneCount, statusWord) {
  var rows = [];
  if (steps.length > 0) rows.push(["Progress", doneCount + " of " + steps.length + " steps done"]);
  if (now) {
    rows.push(["Current step", cleanStr(now.step) || "Step"]);
    rows.push([
      "Waiting on",
      now.waitingOn === "you" ? "You" : cleanStr(now.who) || "Unassigned"
    ]);
    var sinceMs = parseIsoMs(now.since);
    if (sinceMs !== null) rows.push(["Since", tipWhen(sinceMs)]);
  }
  if (rel && cleanStr(rel.eta)) rows.push(["ETA", cleanStr(rel.eta)]);
  var lines = [];
  if (now && cleanStr(now.detail)) lines.push(cleanStr(now.detail));
  else if (!now && steps.length > 0) lines.push("All " + steps.length + " release steps are complete.");
  else if (steps.length === 0) lines.push("Release pipeline not reported yet.");
  var relMeta = getReleaseStatusMeta(rel ? rel.status : "unknown");
  return {
    title: "Next release · " + statusWord,
    status: { word: statusWord, status: relMeta.status, icon: relMeta.icon },
    rows: rows,
    lines: lines,
    hint: tapWord() + " to jump to the release ledger"
  };
}

function makeInlineUse(symbolId, x, y, size, cls) {
  return svgEl("use", {
    href: "#" + symbolId,
    x: x.toFixed(1),
    y: y.toFixed(1),
    width: String(size),
    height: String(size),
    class: cls || "tm-ic"
  });
}

function buildTerrainDefs() {
  var defs = svgEl("defs");

  // Subtle hand-drawn paper edge displacement (static decorative contours/washes ONLY)
  var sketch = svgEl("filter", { id: "tm-sketch", x: "-5%", y: "-5%", width: "110%", height: "110%" }, [
    svgEl("feTurbulence", { type: "fractalNoise", baseFrequency: "0.022", numOctaves: "2", seed: "7", result: "noise" }),
    svgEl("feDisplacementMap", { in: "SourceGraphic", in2: "noise", scale: "1.6", xChannelSelector: "R", yChannelSelector: "G" })
  ]);
  defs.appendChild(sketch);

  // Large warm beacon lantern glow (180px bloom)
  var beaconGlow = svgEl("radialGradient", { id: "tm-beacon-glow", cx: "50%", cy: "50%", r: "50%" }, [
    svgEl("stop", { offset: "0%", class: "tm-grad-beacon-core" }),
    svgEl("stop", { offset: "38%", class: "tm-grad-beacon-mid" }),
    svgEl("stop", { offset: "72%", class: "tm-grad-beacon-warm" }),
    svgEl("stop", { offset: "100%", class: "tm-grad-beacon-edge" })
  ]);
  defs.appendChild(beaconGlow);

  // Summit ready glow
  var summitGlow = svgEl("radialGradient", { id: "tm-summit-glow", cx: "50%", cy: "50%", r: "50%" }, [
    svgEl("stop", { offset: "0%", class: "tm-grad-summit-core" }),
    svgEl("stop", { offset: "100%", class: "tm-grad-beacon-edge" })
  ]);
  defs.appendChild(summitGlow);

  // Warm lantern-lit atmospheric wash across the landscape
  var atmoWash = svgEl("radialGradient", { id: "tm-atmo-light", cx: "20%", cy: "34%", r: "65%" }, [
    svgEl("stop", { offset: "0%", class: "tm-grad-atmo-core" }),
    svgEl("stop", { offset: "100%", class: "tm-grad-atmo-edge" })
  ]);
  defs.appendChild(atmoWash);

  return defs;
}

/** Tiny hand-drawn pine tree cluster (decorative woodland accent, never under text). */
function buildPineCluster(cx, cy, scale) {
  var s = scale || 1;
  var offsets = [
    { dx: -11, dy: 4, h: 13 },
    { dx: 0, dy: -2, h: 17 },
    { dx: 10, dy: 5, h: 12 },
    { dx: -5, dy: 9, h: 11 }
  ];
  var kids = [];
  for (var i = 0; i < offsets.length; i++) {
    var o = offsets[i];
    var tx = cx + o.dx * s;
    var ty = cy + o.dy * s;
    var th = o.h * s;
    var tw = th * 0.44;
    kids.push(
      svgEl("path", {
        class: "tm-tree",
        d:
          "M " + tx.toFixed(1) + " " + (ty - th).toFixed(1) +
          " L " + (tx + tw).toFixed(1) + " " + ty.toFixed(1) +
          " L " + (tx - tw).toFixed(1) + " " + ty.toFixed(1) + " Z"
      }),
      svgEl("line", {
        class: "tm-tree-trunk",
        x1: tx.toFixed(1),
        y1: ty.toFixed(1),
        x2: tx.toFixed(1),
        y2: (ty + 3.2 * s).toFixed(1)
      })
    );
  }
  return svgEl("g", { class: "tm-woodland", "aria-hidden": "true" }, kids);
}

/** Quiet patchwork of irregular agricultural parcel polygons (myParcelle nod). */
function buildParcelsPatchwork(x, y, scale) {
  var s = scale || 1;
  var polys = [
    { cls: "tm-parcel tm-parcel--sage", pts: [[0, 6], [42, 0], [48, 26], [6, 32]] },
    { cls: "tm-parcel tm-parcel--ochre", pts: [[42, 0], [88, 5], [82, 30], [48, 26]] },
    { cls: "tm-parcel tm-parcel--sand", pts: [[6, 32], [48, 26], [44, 54], [0, 50]] },
    { cls: "tm-parcel tm-parcel--clay", pts: [[48, 26], [82, 30], [92, 56], [44, 54]] },
    { cls: "tm-parcel tm-parcel--sage2", pts: [[88, 5], [124, 14], [116, 40], [82, 30]] },
    { cls: "tm-parcel tm-parcel--sand2", pts: [[82, 30], [116, 40], [108, 60], [92, 56]] }
  ];
  var kids = [];
  for (var i = 0; i < polys.length; i++) {
    var p = polys[i];
    var pStr = p.pts
      .map(function (pt) { return (x + pt[0] * s).toFixed(1) + "," + (y + pt[1] * s).toFixed(1); })
      .join(" ");
    kids.push(svgEl("polygon", { class: p.cls, points: pStr }));
  }
  return svgEl("g", { class: "tm-parcels", "aria-hidden": "true" }, kids);
}

/** Ornate 8-point cartographic compass rose (pure graphics, no sub-13px text). */
function buildCompassRose(cx, cy, r) {
  var rad = r || 20;
  var d = rad * 0.56;
  var inner = rad * 0.22;
  return svgEl("g", { class: "tm-compass", transform: "translate(" + cx.toFixed(1) + "," + cy.toFixed(1) + ")", "aria-hidden": "true" }, [
    svgEl("circle", { cx: "0", cy: "0", r: (rad * 0.88).toFixed(1), class: "tm-compass__ring" }),
    svgEl("circle", { cx: "0", cy: "0", r: (rad * 0.68).toFixed(1), class: "tm-compass__ring-in" }),
    // Diagonal points
    svgEl("polygon", {
      class: "tm-compass__diag",
      points:
        (-d).toFixed(1) + "," + (-d).toFixed(1) + " 0," + (-inner).toFixed(1) + " " +
        d.toFixed(1) + "," + (-d).toFixed(1) + " " + inner.toFixed(1) + ",0 " +
        d.toFixed(1) + "," + d.toFixed(1) + " 0," + inner.toFixed(1) + " " +
        (-d).toFixed(1) + "," + d.toFixed(1) + " " + (-inner).toFixed(1) + ",0"
    }),
    // Cardinal N/S/E/W
    svgEl("polygon", { class: "tm-compass__north", points: "0," + (-rad).toFixed(1) + " " + (inner * 1.1).toFixed(1) + ",0 0," + (-inner * 0.5).toFixed(1) + " " + (-inner * 1.1).toFixed(1) + ",0" }),
    svgEl("polygon", { class: "tm-compass__south", points: "0," + rad.toFixed(1) + " " + (inner * 1.1).toFixed(1) + ",0 0," + (inner * 0.5).toFixed(1) + " " + (-inner * 1.1).toFixed(1) + ",0" }),
    svgEl("polygon", { class: "tm-compass__south", points: (-rad).toFixed(1) + ",0 0," + (inner * 0.9).toFixed(1) + " " + (-inner * 0.4).toFixed(1) + ",0 0," + (-inner * 0.9).toFixed(1) }),
    svgEl("polygon", { class: "tm-compass__south", points: rad.toFixed(1) + ",0 0," + (inner * 0.9).toFixed(1) + " " + (inner * 0.4).toFixed(1) + ",0 0," + (-inner * 0.9).toFixed(1) }),
    svgEl("circle", { cx: "0", cy: "0", r: "2.4", class: "tm-compass__center" })
  ]);
}

/** Alternating surveyor scale bar (pure graphic, zero sub-13px lettering). */
function buildScaleBar(x, y, totalW) {
  var segW = totalW / 4;
  var kids = [
    svgEl("rect", { class: "tm-scale__frame", x: x.toFixed(1), y: y.toFixed(1), width: totalW.toFixed(1), height: "6", rx: "1" })
  ];
  for (var i = 0; i < 4; i++) {
    kids.push(
      svgEl("rect", {
        class: i % 2 === 0 ? "tm-scale__dark" : "tm-scale__light",
        x: (x + i * segW).toFixed(1),
        y: y.toFixed(1),
        width: segW.toFixed(1),
        height: "6"
      })
    );
  }
  return svgEl("g", { class: "tm-scale", "aria-hidden": "true" }, kids);
}

/** Hand-torn / wavy organic deckle lower edge so the map bleeds into the page parchment. */
function buildDeckleEdgePath(w, h) {
  var base = h - 22;
  var steps = Math.max(12, Math.round(w / 72));
  var stepW = w / steps;
  var pts = [];
  for (var i = 0; i <= steps; i++) {
    var px = i * stepW;
    var wave =
      Math.sin(i * 1.15 + 0.4) * 7.5 +
      Math.cos(i * 2.35 - 0.8) * 4.2 +
      Math.sin(i * 0.45) * 3.0;
    pts.push({ x: px, y: base + wave });
  }
  var topEdge = makeSmoothCurvePath(pts);
  return {
    line: topEdge,
    fill: topEdge + " L " + w.toFixed(1) + " " + (h + 4).toFixed(1) + " L 0 " + (h + 4).toFixed(1) + " Z"
  };
}

/** Full-bleed hand-coloured hypsometric washes, misregistered print fills, parcels, woods & contours. */
function buildTerrainLandscapeLayer(w, h, layout, mode) {
  var g = svgEl("g", { class: "tm-landscape", "aria-hidden": "true" });

  // Warm lantern-lit atmospheric base wash
  g.appendChild(svgEl("rect", { x: "0", y: "0", width: String(w), height: String(h), fill: "url(#tm-atmo-light)" }));

  // 4 misregistered hypsometric land-mass washes (offset fills vs contour ink lines)
  var washes = svgEl("g", { class: "tm-washes", filter: "url(#tm-sketch)" });

  if (mode !== "phone") {
    // 1. Valley sage/moss lowland wash across the whole lower basin
    var valleyPts = [
      { x: -20, y: h * 0.48 },
      { x: w * 0.22, y: h * 0.44 },
      { x: w * 0.48, y: h * 0.56 },
      { x: w * 0.72, y: h * 0.52 },
      { x: w + 20, y: h * 0.62 },
      { x: w + 20, y: h + 10 },
      { x: -20, y: h + 10 }
    ];
    washes.appendChild(svgEl("path", { class: "tm-wash tm-wash--sage", d: makeSmoothCurvePath(valleyPts) + " Z" }));

    // 2. Warm sand mid-slope land mass (slightly misregistered offset +3,+2)
    var midBlob = makeBlobContourPath(w * 0.34, h * 0.44, w * 0.32, h * 0.34, 1.4, 18);
    washes.appendChild(svgEl("path", { class: "tm-wash tm-wash--sand", d: midBlob, transform: "translate(4, 3)" }));
    washes.appendChild(svgEl("path", { class: "tm-wash-line", d: midBlob }));

    // 3. Ochre / terracotta foothills ridge supporting the upper trail & eastern mountains
    var ridgeBlob = makeBlobContourPath(w * 0.72, h * 0.34, w * 0.34, h * 0.36, 2.9, 18);
    washes.appendChild(svgEl("path", { class: "tm-wash tm-wash--ochre", d: ridgeBlob, transform: "translate(3, 2)" }));
    washes.appendChild(svgEl("path", { class: "tm-wash-line", d: ridgeBlob }));

    // 4. Warm clay upper flank + pale snow-sand summit crest around Production peak
    var clayBlob = makeBlobContourPath(w * 0.64, h * 0.26, w * 0.17, h * 0.21, 4.1, 16);
    washes.appendChild(svgEl("path", { class: "tm-wash tm-wash--clay", d: clayBlob, transform: "translate(3, 2)" }));

    var crestBlob = makeBlobContourPath(layout.summit.x, layout.summit.y + 8, w * 0.1, h * 0.12, 5.2, 14);
    washes.appendChild(svgEl("path", { class: "tm-wash tm-wash--summit", d: crestBlob }));

    // Beacon hillock sand-ochre knoll
    var knollBlob = makeBlobContourPath(layout.beacon.cx, layout.beacon.cy + 14, Math.min(148, w * 0.12), Math.min(106, h * 0.16), 1.9, 16);
    washes.appendChild(svgEl("path", { class: "tm-wash tm-wash--knoll", d: knollBlob, transform: "translate(3, 2)" }));
  } else {
    // Phone vertical expedition washes
    washes.appendChild(
      svgEl("path", { class: "tm-wash tm-wash--knoll", d: makeBlobContourPath(layout.beacon.cx + 42, layout.beacon.cy + 6, w * 0.44, 72, 1.5, 14) }),
      svgEl("path", { class: "tm-wash tm-wash--sage", d: makeBlobContourPath(w * 0.5, layout.rivers.y + 72, w * 0.56, 110, 2.2, 16) }),
      svgEl("path", { class: "tm-wash tm-wash--sand", d: makeBlobContourPath(w * 0.48, layout.release.y + 150, w * 0.48, 130, 3.3, 16), transform: "translate(3,2)" }),
      svgEl("path", { class: "tm-wash tm-wash--ochre", d: makeBlobContourPath(layout.summit.x - 10, layout.summit.y + 24, w * 0.34, 68, 4.1, 14) }),
      svgEl("path", { class: "tm-wash tm-wash--clay", d: makeBlobContourPath(w * 0.52, layout.cap.y + 92, w * 0.52, 95, 5.0, 16) })
    );
  }
  g.appendChild(washes);

  // Soft topographic contour rings layered cleanly over hills
  var contourGroup = svgEl("g", { class: "tm-contours__rings", filter: "url(#tm-sketch)" });
  var hills = mode === "phone"
    ? [
        { cx: layout.beacon.cx + 12, cy: layout.beacon.cy, rx: 92, ry: 56, seed: 1.2, rings: 3 },
        { cx: layout.summit.x - 14, cy: layout.summit.y + 16, rx: 118, ry: 74, seed: 3.1, rings: 4 },
        { cx: w * 0.28, cy: layout.release.y + 210, rx: 100, ry: 66, seed: 4.7, rings: 3 }
      ]
    : [
        { cx: layout.beacon.cx, cy: layout.beacon.cy + 6, rx: Math.min(156, w * 0.13), ry: Math.min(110, h * 0.17), seed: 1.3, rings: 4 },
        { cx: layout.summit.x, cy: layout.summit.y + 12, rx: Math.min(198, w * 0.16), ry: Math.min(134, h * 0.21), seed: 3.1, rings: 5 },
        { cx: w * 0.34, cy: h * 0.50, rx: Math.min(170, w * 0.15), ry: Math.min(104, h * 0.16), seed: 5.2, rings: 3 },
        { cx: w * 0.86, cy: h * 0.48, rx: Math.min(180, w * 0.15), ry: Math.min(190, h * 0.28), seed: 2.3, rings: 3 }
      ];

  for (var i = 0; i < hills.length; i++) {
    var hill = hills[i];
    for (var r = 1; r <= hill.rings; r++) {
      var sc = 0.32 + (r / hill.rings) * 0.72;
      contourGroup.appendChild(
        svgEl("path", {
          class: r % 2 === 0 ? "tm-contour-ring tm-contour-ring--index" : "tm-contour-ring",
          d: makeBlobContourPath(hill.cx, hill.cy, hill.rx * sc, hill.ry * sc, hill.seed + r * 0.22, 16)
        })
      );
    }
  }
  g.appendChild(contourGroup);

  // Delta Lake / Tarn where Sessions Rivers empty
  var lake = layout.lake;
  g.appendChild(
    svgEl("g", { class: "tm-lake-group", filter: "url(#tm-sketch)" }, [
      svgEl("path", { class: "tm-lake", d: makeBlobContourPath(lake.cx, lake.cy, lake.rx, lake.ry, 2.6, 16) }),
      svgEl("path", { class: "tm-lake__shore", d: makeBlobContourPath(lake.cx, lake.cy, lake.rx * 0.72, lake.ry * 0.68, 2.6, 14) })
    ])
  );

  // Hand-drawn decorative vignettes in open space (never under text!)
  if (mode === "wide") {
    g.appendChild(buildParcelsPatchwork(w * 0.26, h * 0.56, 1.05));
    g.appendChild(buildPineCluster(w * 0.055, h * 0.52, 1.0));
    g.appendChild(buildPineCluster(w * 0.42, h * 0.21, 0.92));
    g.appendChild(buildPineCluster(w * 0.54, h * 0.48, 0.96));
    g.appendChild(buildPineCluster(w * 0.69, h * 0.41, 0.88));
    g.appendChild(buildCompassRose(w * 0.695, h * 0.625, 21));
    g.appendChild(buildScaleBar(w * 0.035, h - 42, 84));
  } else if (mode === "tablet") {
    g.appendChild(buildParcelsPatchwork(w * 0.24, h * 0.56, 0.85));
    g.appendChild(buildPineCluster(w * 0.44, h * 0.20, 0.85));
    g.appendChild(buildPineCluster(w * 0.56, h * 0.46, 0.85));
    g.appendChild(buildCompassRose(w * 0.68, h * 0.62, 18));
    g.appendChild(buildScaleBar(24, h - 40, 72));
  } else {
    g.appendChild(buildParcelsPatchwork(w * 0.56, layout.release.y + 178, 0.72));
    g.appendChild(buildPineCluster(w * 0.14, layout.release.y + 114, 0.82));
    g.appendChild(buildPineCluster(w * 0.84, layout.release.y + 150, 0.8));
    g.appendChild(buildCompassRose(w - 36, layout.beacon.cy + 14, 15));
  }

  return g;
}

/** Beacon on its own hill: 180px warm glow, big numeral + person icon, zero caption words at rest. */
function buildTerrainBeacon(pos, needs, heldCount, mode) {
  var count = needs.cards.length;
  var isLit = needs.reported && count > 0;
  var isPhone = mode === "phone";
  var cx = pos.cx;
  var cy = pos.cy;

  var jump = function () { scrollToTarget(document.getElementById("needs-section")); };
  var jumpToNeed = function (idx) {
    return function () {
      var row = document.getElementById("need-row-" + idx);
      if (row) scrollToTarget(row);
      else jump();
    };
  };

  var zone = svgEl("g", {
    id: "inst-needs",
    class: "tm-zone tm-zone--beacon" + (isLit ? " tm-beacon--lit" : needs.reported ? " tm-beacon--clear" : " tm-beacon--unknown")
  });

  // Prominent 180px radiant beacon glow (loudest object on the page)
  if (isLit) {
    zone.appendChild(
      svgEl("circle", {
        class: "tm-beacon__glow",
        cx: cx.toFixed(1),
        cy: (cy - 6).toFixed(1),
        r: isPhone ? "64" : "92",
        fill: "url(#tm-beacon-glow)",
        "aria-hidden": "true"
      })
    );
    zone.appendChild(
      svgEl("circle", {
        class: "tm-beacon__pulse",
        cx: cx.toFixed(1),
        cy: (cy - 8).toFixed(1),
        r: isPhone ? "36" : "48",
        "aria-hidden": "true"
      })
    );
    // Warm radiating lantern rays (strengthens presence in both light theme & phone)
    var rayGroup = svgEl("g", { class: "tm-beacon__sunrays", "aria-hidden": "true" });
    var nRays = 8;
    var rIn = isPhone ? 24 : 30;
    var rOut = isPhone ? 52 : 76;
    for (var ri = 0; ri < nRays; ri++) {
      var rAng = ((ri * 360) / nRays + 22.5) * (Math.PI / 180);
      rayGroup.appendChild(
        svgEl("line", {
          class: ri % 2 === 0 ? "tm-beacon__sunray tm-beacon__sunray--long" : "tm-beacon__sunray",
          x1: (cx + Math.cos(rAng) * rIn).toFixed(1),
          y1: (cy - 6 + Math.sin(rAng) * rIn).toFixed(1),
          x2: (cx + Math.cos(rAng) * (ri % 2 === 0 ? rOut : rOut * 0.78)).toFixed(1),
          y2: (cy - 6 + Math.sin(rAng) * (ri % 2 === 0 ? rOut : rOut * 0.78)).toFixed(1)
        })
      );
    }
    zone.appendChild(rayGroup);
  }

  var lanternScale = isPhone ? 1.05 : mode === "tablet" ? 1.2 : 1.35;
  var lantern = svgEl(
    "g",
    {
      class: "tm-lantern",
      transform: "translate(" + cx.toFixed(1) + "," + cy.toFixed(1) + ") scale(" + lanternScale.toFixed(2) + ")",
      "aria-hidden": "true"
    },
    [
      svgEl("path", { class: "tm-lantern__base", d: "M -15 26 L -10 7 L 10 7 L 15 26 Z" }),
      svgEl("line", { class: "tm-lantern__rail", x1: "-15", y1: "7", x2: "15", y2: "7" }),
      svgEl("rect", { class: "tm-lantern__glass", x: "-9.5", y: "-15", width: "19", height: "22", rx: "3" }),
      svgEl("path", { class: "tm-lantern__cap", d: "M -13.5 -15 Q 0 -30 13.5 -15 Z" }),
      svgEl("line", { class: "tm-lantern__finial", x1: "0", y1: "-26", x2: "0", y2: "-32" })
    ]
  );

  if (isLit) {
    lantern.appendChild(svgEl("circle", { class: "tm-lantern__flame-outer", cx: "0", cy: "-4", r: "7.2" }));
    lantern.appendChild(svgEl("circle", { class: "tm-lantern__flame-core", cx: "0", cy: "-4", r: "3.6" }));
  } else if (needs.reported) {
    lantern.appendChild(svgEl("polyline", { class: "tm-lantern__check", points: "-4.5,-3.5 -1,-0.2 5,-7.5" }));
  } else {
    lantern.appendChild(svgEl("path", { class: "tm-lantern__q", d: "M -2.5 -8 A 3 3 0 1 1 0.2 -4" }));
    lantern.appendChild(svgEl("circle", { class: "tm-lantern__q-dot", cx: "0", cy: "0.4", r: "1.2" }));
  }

  var numText = !needs.reported ? "—" : String(count);
  var statusIcon = !needs.reported ? "ob-ic-unknown" : count === 0 ? "ob-ic-done" : "ob-ic-waiting-you";
  var statusKey = !needs.reported ? "unknown" : count === 0 ? "done" : "waiting-you";

  var numX = isPhone ? cx + 48 : cx + 10;
  var numY = isPhone ? cy + 12 : cy + 78;
  var iconX = isPhone ? cx + 26 : cx - 32;
  var iconY = isPhone ? cy - 6 : cy + 50;

  var ariaSummary = !needs.reported
    ? "Needs you: not reported"
    : count === 0
      ? "Needs you: 0, all clear" + (heldCount > 0 ? ", " + heldCount + " on hold" : "")
      : "Needs you: " + count + (count === 1 ? " decision waiting" : " decisions waiting") + (heldCount > 0 ? ", " + heldCount + " on hold" : "");

  var mainBtn = svgEl(
    "g",
    {
      class: "tm-seg tm-beacon__btn",
      role: "button",
      tabindex: "0",
      "data-seg": "true",
      "data-focus-key": "tm-beacon",
      "aria-label": ariaSummary + ". Jump to Needs you"
    },
    [
      svgEl("rect", {
        class: "tm-hit",
        x: (isPhone ? cx - 32 : cx - 64).toFixed(1),
        y: (cy - 44).toFixed(1),
        width: isPhone ? "148" : "128",
        height: isPhone ? "92" : "136",
        rx: "16"
      }),
      lantern,
      makeInlineUse(statusIcon, iconX, iconY, isPhone ? 20 : 22, "tm-ic tm-ic--" + statusKey),
      svgEl("text", {
        class: "tm-num tm-halo tm-beacon__num",
        x: numX.toFixed(1),
        y: numY.toFixed(1),
        "text-anchor": isPhone ? "start" : "middle",
        "font-size": isPhone ? "36" : mode === "tablet" ? "42" : "48",
        text: numText
      })
    ]
  );

  attachTip(mainBtn, function () {
    if (!needs.reported) {
      return {
        title: "Needs you",
        status: { word: "Not reported", status: "unknown", icon: "ob-ic-unknown" },
        lines: ["The needs-you queue was not reported."],
        hint: tapWord() + " to open the section"
      };
    }
    if (count === 0) {
      return {
        title: "Nothing needs you",
        status: { word: "All clear", status: "done", icon: "ob-ic-done" },
        lines: ["No decision, approval or answer is waiting on you right now."],
        hint: tapWord() + " to open the section"
      };
    }
    var first = needs.cards[0];
    var rows = [];
    if (first && first.unblocks) rows.push(["Unblocks", first.unblocks]);
    if (first && first.lane) rows.push(["Lane", first.lane]);
    var names = needs.cards.slice(0, 6).map(function (c) { return c.question; });
    if (needs.cards.length > 6) names.push("+" + (needs.cards.length - 6) + " more");
    return {
      title: count + (count === 1 ? " decision waits on you" : " decisions wait on you"),
      status: { word: "Needs you", status: "waiting-you", icon: "ob-ic-waiting-you" },
      rows: rows,
      list: names,
      hint: tapWord() + " to scroll to the Needs you notes"
    };
  }, jump);

  zone.appendChild(mainBtn);

  // Interactive radiating beacon pips (cap 12 then +N)
  if (isLit) {
    var pipCount = Math.min(12, count);
    for (var i = 0; i < pipCount; i++) {
      (function (idx) {
        var c = needs.cards[idx];
        var px;
        var py;
        var rayInnerX;
        var rayInnerY;
        if (isPhone) {
          var row = Math.floor(idx / 6);
          var col = idx % 6;
          px = cx + 124 + col * 24;
          py = cy - 6 + row * 26;
        } else {
          var arcSpan = Math.min(176, Math.max(52, (pipCount - 1) * 20));
          var deg = pipCount === 1 ? -90 : -90 - arcSpan / 2 + (idx / (pipCount - 1)) * arcSpan;
          var rad = (deg * Math.PI) / 180;
          var dist = mode === "tablet" ? 56 : 64;
          px = cx + Math.cos(rad) * dist;
          py = cy - 8 + Math.sin(rad) * dist;
          rayInnerX = cx + Math.cos(rad) * (dist - 22);
          rayInnerY = cy - 8 + Math.sin(rad) * (dist - 22);
        }

        var pipKids = [svgEl("circle", { class: "tm-hit", cx: px.toFixed(1), cy: py.toFixed(1), r: isPhone ? "18" : "15" })];
        if (!isPhone) {
          pipKids.push(
            svgEl("line", {
              class: "tm-beacon__ray",
              x1: rayInnerX.toFixed(1),
              y1: rayInnerY.toFixed(1),
              x2: px.toFixed(1),
              y2: py.toFixed(1)
            })
          );
        }
        pipKids.push(svgEl("circle", { class: "tm-beacon__pip", cx: px.toFixed(1), cy: py.toFixed(1), r: "6" }));

        var pipG = svgEl(
          "g",
          {
            class: "tm-seg tm-beacon__pip-seg",
            role: "button",
            tabindex: "0",
            "data-seg": "true",
            "data-focus-key": "pip-need-" + idx,
            "aria-label": "Decision " + (idx + 1) + " of " + count + ": " + c.question + ". Jump to it"
          },
          pipKids
        );
        attachTip(pipG, function () { return needTipSpec(c, idx, count); }, jumpToNeed(idx));
        zone.appendChild(pipG);
      })(i);
    }

    if (count > 12) {
      var moreX = isPhone ? cx + 148 : cx + 74;
      var moreY = isPhone ? cy + 32 : cy + 32;
      var moreG = svgEl(
        "g",
        {
          class: "tm-seg tm-beacon__more",
          role: "button",
          tabindex: "0",
          "data-seg": "true",
          "data-focus-key": "pip-need-more",
          "aria-label": "Plus " + (count - 12) + " more decisions. Open the queue"
        },
        [
          svgEl("rect", { class: "tm-beacon__more-pill", x: (moreX - 20).toFixed(1), y: (moreY - 12).toFixed(1), width: "40", height: "24", rx: "12" }),
          svgEl("text", { class: "tm-beacon__more-text", x: moreX.toFixed(1), y: (moreY + 4.5).toFixed(1), "text-anchor": "middle", "font-size": "13", text: "+" + (count - 12) })
        ]
      );
      attachTip(moreG, function () {
        return {
          title: (count - 12) + " more decisions",
          status: { word: "Needs you", status: "waiting-you", icon: "ob-ic-waiting-you" },
          list: needs.cards.slice(12, 18).map(function (c) { return c.question; }),
          hint: tapWord() + " to open the queue"
        };
      }, jump);
      zone.appendChild(moreG);
    }
  }

  // Pause icon + count only (zero "held" word at rest; full phrase in tooltip)
  if (heldCount > 0) {
    var hx = isPhone ? cx + 78 : cx;
    var hy = isPhone ? cy + 36 : cy + 104;
    var heldG = svgEl(
      "g",
      {
        class: "tm-seg tm-beacon__held",
        role: "button",
        tabindex: "0",
        "data-seg": "true",
        "data-focus-key": "tm-beacon-held",
        "aria-label": heldCount + (heldCount === 1 ? " session on hold" : " sessions on hold") + ". Open held sessions"
      },
      [
        svgEl("rect", { class: "tm-held-pill", x: (hx - 27).toFixed(1), y: (hy - 13).toFixed(1), width: "54", height: "26", rx: "13" }),
        makeInlineUse("ob-ic-parked", hx - 18, hy - 8, 16, "tm-ic tm-ic--parked"),
        svgEl("text", {
          class: "tm-held-num",
          x: (hx + 4).toFixed(1),
          y: (hy + 5).toFixed(1),
          "font-size": "14",
          text: String(heldCount)
        })
      ]
    );
    attachTip(heldG, function () {
      return {
        title: heldCount + (heldCount === 1 ? " session on hold" : " sessions on hold"),
        status: { word: "Held", status: "parked", icon: "ob-ic-parked" },
        lines: ["Held sessions stay out of your queue until you restore them."],
        hint: tapWord() + " to manage held sessions"
      };
    }, function () { openDrawer("held", null, "tm-beacon-held"); });
    zone.appendChild(heldG);
  }

  return zone;
}

/** Drawn shaded summit peak with state-reactive Production flag and paper-haloed label. */
function buildSummitPeakAndFlag(x, y, relStatusKey, isPhone) {
  var g = svgEl("g", {
    class: "tm-summit tm-summit--" + relStatusKey,
    transform: "translate(" + x.toFixed(1) + "," + y.toFixed(1) + ")",
    "aria-hidden": "true"
  });

  if (relStatusKey === "ready") {
    g.appendChild(svgEl("circle", { class: "tm-summit__glow", cx: "8", cy: "-36", r: "48", fill: "url(#tm-summit-glow)" }));
  }

  // Drawn two-faced mountain peak (sunlit left face + shaded right face)
  var pw = isPhone ? 46 : 64;
  var ph = isPhone ? 34 : 46;
  g.appendChild(
    svgEl("path", {
      class: "tm-peak-lit",
      d: "M " + (-pw).toFixed(1) + " " + ph.toFixed(1) + " Q " + (-pw * 0.45).toFixed(1) + " " + (ph * 0.3).toFixed(1) + " 0 -6 L " + (-pw * 0.08).toFixed(1) + " " + ph.toFixed(1) + " Z"
    }),
    svgEl("path", {
      class: "tm-peak-shade",
      d: "M 0 -6 Q " + (pw * 0.42).toFixed(1) + " " + (ph * 0.35).toFixed(1) + " " + pw.toFixed(1) + " " + ph.toFixed(1) + " L " + (-pw * 0.08).toFixed(1) + " " + ph.toFixed(1) + " Z"
    }),
    svgEl("path", {
      class: "tm-peak-rim",
      d: "M " + (-pw).toFixed(1) + " " + ph.toFixed(1) + " Q " + (-pw * 0.45).toFixed(1) + " " + (ph * 0.3).toFixed(1) + " 0 -6"
    }),
    svgEl("path", {
      class: "tm-peak-outline",
      d: "M " + (-pw).toFixed(1) + " " + ph.toFixed(1) + " Q " + (-pw * 0.45).toFixed(1) + " " + (ph * 0.3).toFixed(1) + " 0 -6 Q " + (pw * 0.42).toFixed(1) + " " + (ph * 0.35).toFixed(1) + " " + pw.toFixed(1) + " " + ph.toFixed(1)
    })
  );

  // Flagpole planted cleanly at apex (0, -6)
  g.appendChild(svgEl("line", { class: "tm-summit__pole", x1: "0", y1: "-6", x2: "0", y2: "-48" }));

  if (relStatusKey === "blocked") {
    g.appendChild(svgEl("path", { class: "tm-summit__flag tm-summit__flag--blocked", d: "M 0 -46 Q 14 -42 26 -29 Q 12 -30 0 -31 Z" }));
    g.appendChild(svgEl("line", { class: "tm-summit__x", x1: "6", y1: "-22", x2: "16", y2: "-12" }));
    g.appendChild(svgEl("line", { class: "tm-summit__x", x1: "16", y1: "-22", x2: "6", y2: "-12" }));
  } else if (relStatusKey === "ready") {
    g.appendChild(svgEl("path", { class: "tm-summit__flag tm-summit__flag--ready", d: "M 0 -48 Q 16 -54 32 -43 Q 16 -36 0 -30 Z" }));
    g.appendChild(svgEl("circle", { class: "tm-summit__beacon-dot", cx: "0", cy: "-49", r: "3.5" }));
  } else if (relStatusKey === "shipping") {
    g.appendChild(svgEl("path", { class: "tm-summit__flag tm-summit__flag--shipping", d: "M 0 -48 Q 16 -53 30 -42 Q 16 -35 0 -30 Z" }));
    g.appendChild(svgEl("path", { class: "tm-summit__spark", d: "M 34 -52 L 36.5 -46 L 42.5 -43.5 L 36.5 -41 L 34 -35 L 31.5 -41 L 25.5 -43.5 L 31.5 -46 Z" }));
  } else if (relStatusKey === "preparing") {
    g.appendChild(svgEl("path", { class: "tm-summit__flag tm-summit__flag--preparing", d: "M 0 -47 Q 14 -51 28 -41 Q 14 -35 0 -30 Z" }));
  } else {
    g.appendChild(svgEl("path", { class: "tm-summit__flag tm-summit__flag--unknown", d: "M 0 -47 L 28 -39 L 0 -30 Z" }));
  }

  // Paper-haloed "Production" label (never crossed by contours)
  g.appendChild(
    svgEl("text", {
      class: "tm-summit__label tm-halo",
      x: isPhone ? "-6" : "0",
      y: (ph + 18).toFixed(1),
      "text-anchor": isPhone ? "end" : "middle",
      "font-size": "15",
      text: "Production"
    })
  );

  return g;
}

/** Dominant Hero Release Trail: sweeping S-curve, 32-36px waypoints, 76px Fraunces ratio + 1 status word. */
function buildTerrainRelease(layout, rel, steps, now, relStatusKey, relMeta, mode, shouldAnimate) {
  var isPhone = mode === "phone";
  var doneCount = 0;
  var firstNotDoneIdx = -1;
  for (var i = 0; i < steps.length; i++) {
    if (steps[i].status === "done") doneCount++;
    else if (firstNotDoneIdx === -1) firstNotDoneIdx = i;
  }

  // Strictly ONE status word at rest!
  var oneWord =
    relStatusKey === "ready"
      ? "Ready"
      : relStatusKey === "blocked"
        ? "Blocked"
        : relStatusKey === "preparing"
          ? "Preparing"
          : relStatusKey === "shipping"
            ? "Shipping"
            : "Unknown";

  var currentId = now ? cleanStr(now.stepId) : null;
  var zone = svgEl("g", { id: "inst-release", class: "tm-zone tm-zone--release", "data-status": relMeta.status });

  var pts = layout.trailPts;
  var trailD = makeSmoothCurvePath(pts);
  var startPt = pts[0];
  var endPt = layout.summit;

  var guidePath = svgEl("path", { class: "tm-trail-guide", d: trailD });
  var haloPath = svgEl("path", { class: "tm-trail-halo", d: trailD });
  var aheadPath = svgEl("path", { class: "tm-trail-ahead", d: trailD });
  var donePath = svgEl("path", { class: "tm-trail-done", d: trailD });

  zone.appendChild(guidePath);
  zone.appendChild(haloPath);
  zone.appendChild(aheadPath);
  zone.appendChild(donePath);

  // Trailhead cairn
  zone.appendChild(svgEl("circle", { class: "tm-trailhead", cx: startPt.x.toFixed(1), cy: startPt.y.toFixed(1), r: "6", "aria-hidden": "true" }));

  // Drawn shaded summit peak + flag
  zone.appendChild(buildSummitPeakAndFlag(endPt.x, endPt.y, relStatusKey, isPhone));

  // Large 68-82px Fraunces ratio numeral near the trailhead + status icon + ONE word
  var rPos = layout.ratioPos;
  var ratioText = steps.length === 0 ? "—" : doneCount + "/" + steps.length;
  var releaseJump = function () { scrollToTarget(document.getElementById("release-section")); };

  var readoutG = svgEl(
    "g",
    {
      class: "tm-seg tm-release-readout",
      role: "button",
      tabindex: "0",
      "data-seg": "true",
      "data-focus-key": "inst-release",
      "aria-label": steps.length === 0
        ? "Next release: not reported. Jump to release section"
        : "Next release: " + doneCount + " of " + steps.length + " steps done, " + oneWord + ". Jump to release section"
    },
    [
      svgEl("rect", {
        class: "tm-hit",
        x: (rPos.x - 10).toFixed(1),
        y: (rPos.y - (isPhone ? 46 : 72)).toFixed(1),
        width: isPhone ? "134" : "180",
        height: isPhone ? "76" : "104",
        rx: "14"
      }),
      svgEl("text", {
        class: "tm-num tm-halo tm-release-num",
        x: rPos.x.toFixed(1),
        y: rPos.y.toFixed(1),
        "font-size": isPhone ? "48" : mode === "tablet" ? "62" : "76",
        text: ratioText
      }),
      makeInlineUse(relMeta.icon, rPos.x + 2, rPos.y + 10, 18, "tm-ic tm-ic--" + relMeta.status),
      svgEl("text", {
        class: "tm-status-word tm-halo tm-status-word--" + relMeta.status,
        x: (rPos.x + 26).toFixed(1),
        y: (rPos.y + 24).toFixed(1),
        "font-size": "15",
        text: oneWord
      })
    ]
  );

  attachTip(readoutG, function () {
    return releaseNowTipSpec(now, rel, steps, doneCount, oneWord);
  }, releaseJump);
  zone.appendChild(readoutG);

  var wpHost = svgEl("g", { class: "tm-waypoints" });
  zone.appendChild(wpHost);

  function mountWaypoints() {
    var totalLen = 0;
    try {
      if (typeof guidePath.getTotalLength === "function") totalLen = guidePath.getTotalLength();
    } catch (_) {
      totalLen = 0;
    }

    var n = steps.length;
    var doneFrac = 0;
    if (n === 0) {
      donePath.setAttribute("opacity", "0");
      return;
    }

    var fracs = [];
    for (var s = 0; s < n; s++) {
      var f = n === 1 ? 0.5 : 0.06 + (s / (n - 1)) * 0.80;
      fracs.push(f);
    }

    if (firstNotDoneIdx === -1) doneFrac = 1;
    else if (firstNotDoneIdx === 0) doneFrac = fracs[0] * 0.65;
    else doneFrac = (fracs[firstNotDoneIdx - 1] + fracs[firstNotDoneIdx]) * 0.5;

    if (totalLen > 0) {
      var doneLen = totalLen * doneFrac;
      donePath.setAttribute("stroke-dasharray", doneLen.toFixed(1) + " " + (totalLen + 10).toFixed(1));
      if (shouldAnimate && !isReducedMotion() && doneLen > 0) {
        donePath.setAttribute("stroke-dashoffset", doneLen.toFixed(1));
        if (typeof requestAnimationFrame === "function") {
          requestAnimationFrame(function () {
            requestAnimationFrame(function () { donePath.setAttribute("stroke-dashoffset", "0"); });
          });
        } else {
          donePath.setAttribute("stroke-dashoffset", "0");
        }
      }
    } else if (doneFrac <= 0) {
      donePath.setAttribute("opacity", "0");
    }

    // Large 32-36px waypoint markers on desktop, 28-32px on phone
    var glyphScale = isPhone ? 1.18 : mode === "tablet" ? 1.3 : 1.48;

    for (var idx = 0; idx < n; idx++) {
      (function (stepObj, sIdx) {
        var frac = fracs[sIdx];
        var pt = (totalLen > 0 && typeof guidePath.getPointAtLength === "function")
          ? guidePath.getPointAtLength(totalLen * frac)
          : evalSmoothCurve(pts, frac);
        var status = typeof stepObj.status === "string" ? stepObj.status : "unknown";
        var meta = getFlowStatusMeta(status);
        var stepLabel = cleanStr(stepObj.label) || "Release step";
        var stepId = cleanStr(stepObj.id) || "step-" + sIdx;
        var ownerWord = cleanStr(stepObj.owner);
        var isCurrent = Boolean(currentId && stepId === currentId) || (!currentId && sIdx === firstNotDoneIdx);

        var wpKids = [
          svgEl("circle", { class: "tm-hit", cx: "0", cy: "0", r: "22" })
        ].concat(buildWaypointGlyph(status, isCurrent, glyphScale));

        var wpG = svgEl(
          "g",
          {
            class: "tm-seg tm-wp tm-wp--" + meta.status + (isCurrent ? " tm-wp--current" : ""),
            transform: "translate(" + pt.x.toFixed(1) + "," + pt.y.toFixed(1) + ")",
            role: "button",
            tabindex: "0",
            "data-seg": "true",
            "data-focus-key": "seg-release-" + stepId,
            "aria-label": "Step " + (sIdx + 1) + " of " + n + ": " + stepLabel + ", " + meta.label + (ownerWord ? ", owner " + ownerWord : "") + ". Open step details"
          },
          wpKids
        );

        attachTip(wpG, function () { return releaseStepSpec(stepObj, sIdx, n, rel); }, function () {
          openDrawer("step", stepId, "seg-release-" + stepId);
        });
        wpHost.appendChild(wpG);
      })(steps[idx], idx);
    }
  }

  return { group: zone, mount: mountWaypoints };
}

/** Organic meandering rivers from a single spring splitting into tributaries ending at the delta lake. */
function buildTerrainRivers(layout, s, mode, shouldAnimate) {
  var isPhone = mode === "phone";
  var filter = appState.sessionFilter;
  var box = layout.rivers;
  var lake = layout.lake;
  var zone = svgEl("g", { id: "inst-sessions", class: "tm-zone tm-zone--rivers" });

  var categories = SESSION_CATEGORIES.map(function (c) {
    return { key: c.key, label: c.label, count: s[c.count], status: c.status, icon: c.icon, cat: c };
  });
  var activeCats = categories.filter(function (c) { return c.count > 0; });
  var ariaParts = activeCats.map(function (c) { return c.count + " " + c.label.toLowerCase(); });

  var springX = box.x + (isPhone ? 24 : 36);
  var springY = box.y + (isPhone ? 52 : box.h * 0.56);
  var splitX = springX + (isPhone ? 36 : 74);
  var splitY = springY + (isPhone ? -6 : -8);

  var riverAria = !s.reported
    ? "Sessions: not reported"
    : s.total === 0
      ? "Sessions: 0 active"
      : "Sessions: " + s.total + " total, " + ariaParts.join(", ");

  // Bubbling spring source (icon + working count only; zero "Sessions" word at rest)
  var headBtn = svgEl(
    "g",
    {
      class: "tm-seg tm-river-head",
      role: "button",
      tabindex: "0",
      "data-seg": "true",
      "data-focus-key": "inst-sessions",
      "aria-label": riverAria + ". Show all sessions"
    },
    [
      svgEl("circle", { class: "tm-hit", cx: springX.toFixed(1), cy: springY.toFixed(1), r: "28" }),
      svgEl("circle", { class: "tm-river-spring-outer", cx: springX.toFixed(1), cy: springY.toFixed(1), r: "22" }),
      svgEl("circle", { class: "tm-river-spring", cx: springX.toFixed(1), cy: springY.toFixed(1), r: "16" }),
      svgEl("text", {
        class: "tm-num tm-river-head__num",
        x: springX.toFixed(1),
        y: (springY + 6).toFixed(1),
        "text-anchor": "middle",
        "font-size": "18",
        text: s.reported ? String(s.working) : "—"
      })
    ]
  );

  attachTip(headBtn, function () {
    return {
      title: s.reported ? "Sessions · " + s.working + " working of " + s.total : "Sessions",
      status: s.reported
        ? (s.working > 0 ? { word: s.working + " working", status: "working", icon: "ob-ic-working" } : { word: "Quiet", status: "parked", icon: "ob-ic-parked" })
        : { word: "Not reported", status: "unknown", icon: "ob-ic-unknown" },
      list: ariaParts,
      hint: tapWord() + " to view all sessions"
    };
  }, function () { setSessionFilter(null, true); });

  zone.appendChild(headBtn);

  if (!s.reported || s.total === 0 || activeCats.length === 0) {
    var dryPts = [
      { x: springX + 16, y: springY },
      { x: springX + box.w * 0.35, y: springY - 18 },
      { x: springX + box.w * 0.68, y: springY + 14 },
      { x: lake.cx - lake.rx * 0.5, y: lake.cy }
    ];
    zone.appendChild(svgEl("path", { class: "tm-river-dry", d: makeSmoothCurvePath(dryPts) }));
    return zone;
  }

  // Order tributaries cleanly: Working (top) -> On you (if any) -> On peer -> Held -> Idle
  var orderedKeys = ["working", "waitingYou", "waitingSession", "held", "other"];
  var catByKey = Object.create(null);
  for (var ck = 0; ck < activeCats.length; ck++) catByKey[activeCats[ck].key] = activeCats[ck];
  var orderedCats = [];
  for (var ok = 0; ok < orderedKeys.length; ok++) {
    if (catByKey[orderedKeys[ok]]) orderedCats.push(catByKey[orderedKeys[ok]]);
  }
  activeCats = orderedCats;

  // Main trunk from spring to confluence split (organic S-bend)
  var trunkD =
    "M " + (springX + 14).toFixed(1) + " " + springY.toFixed(1) +
    " C " + (springX + (splitX - springX) * 0.4).toFixed(1) + " " + (springY - 16).toFixed(1) + ", " +
    (springX + (splitX - springX) * 0.7).toFixed(1) + " " + (splitY + 10).toFixed(1) + ", " +
    splitX.toFixed(1) + " " + splitY.toFixed(1);
  zone.appendChild(svgEl("path", { class: "tm-river-trunk", d: trunkD, "aria-hidden": "true" }));

  var nCats = activeCats.length;
  var endX = isPhone ? box.x + box.w - 28 : lake.cx - lake.rx * 0.54;
  var reduced = isReducedMotion();
  var dx = endX - splitX;

  // Compute proportional river widths first so non-crossing spacing accounts for exact ribbon widths
  var widths = activeCats.map(function (c) {
    return Math.max(4, Math.min(isPhone ? 15 : 22, 3.4 + (c.count / s.total) * (isPhone ? 16 : 23)));
  });

  // Graceful sinuous non-crossing delta meanders (shared valley wave + downstream-growing per-channel phase)
  var spread = isPhone ? 80 : Math.min(134, box.h * 0.88);
  var baseCenterY = isPhone ? box.y + 54 : lake.cy;
  var segSteps = 6;
  var gridY = [];
  for (var gi = 0; gi < nCats; gi++) {
    var u = nCats === 1 ? 0.5 : gi / (nCats - 1);
    var startY = splitY + (u - 0.5) * Math.min(14, spread * 0.18);
    var targetEndY = baseCenterY + (u - 0.5) * spread;
    var row = [];
    for (var ks = 0; ks <= segSteps; ks++) {
      var t = ks / segSteps;
      var ease = t * t * (3 - 2 * t);
      var growth = 0.22 + 0.78 * t;
      // Shared flowing S-meander across the valley + individual phase-shifted ripple growing downstream
      var valleyWave = Math.sin(t * Math.PI * 2.15 + 0.35) * (isPhone ? 8.5 : 16.5) * growth;
      var indivWave = Math.sin(t * Math.PI * 2.55 + gi * 0.85 + 0.5) * (isPhone ? 4.5 : 9.5) * growth;
      row.push(startY + (targetEndY - startY) * ease + valleyWave + indivWave);
    }
    gridY.push(row);
  }

  // Strictly enforce top-to-bottom non-crossing order at every sample point along the delta
  for (var ks2 = 1; ks2 <= segSteps; ks2++) {
    var fracT = ks2 / segSteps;
    for (var gi2 = 1; gi2 < nCats; gi2++) {
      var minSep = (widths[gi2 - 1] + widths[gi2]) * 0.5 + (isPhone ? 4.5 : 6.5) * fracT + 3;
      if (gridY[gi2][ks2] < gridY[gi2 - 1][ks2] + minSep) {
        gridY[gi2][ks2] = gridY[gi2 - 1][ks2] + minSep;
      }
    }
    // Re-center the fan smoothly around its natural valley wave center so it lands squarely at the lake
    if (nCats > 1) {
      var midCur = (gridY[0][ks2] + gridY[nCats - 1][ks2]) * 0.5;
      var targetMid = splitY + (baseCenterY - splitY) * (fracT * fracT * (3 - 2 * fracT)) +
        Math.sin(fracT * Math.PI * 2.15 + 0.35) * (isPhone ? 8.5 : 16.5) * (0.22 + 0.78 * fracT);
      var shift = targetMid - midCur;
      for (var gi3 = 0; gi3 < nCats; gi3++) {
        gridY[gi3][ks2] += shift;
      }
    }
  }

  for (var i = 0; i < nCats; i++) {
    (function (cat, idx) {
      var rPts = [];
      for (var kp = 0; kp <= segSteps; kp++) {
        rPts.push({ x: splitX + (kp / segSteps) * dx, y: gridY[idx][kp] });
      }
      var endY = gridY[idx][segSteps];
      var pathD = makeSmoothCurvePath(rPts);

      var strokeW = widths[idx];
      var isSelected = filter === cat.key;

      var riverKids = [
        svgEl("path", { class: "tm-hit-stroke", d: pathD, "stroke-width": String(Math.max(30, strokeW + 14)) })
      ];

      if (isSelected) {
        riverKids.push(svgEl("path", { class: "tm-river-sel-halo", d: pathD, "stroke-width": (strokeW + 8).toFixed(1) }));
      }

      if (cat.key === "other") {
        riverKids.push(
          svgEl("path", { class: "tm-river-bank tm-river-bank--other", d: pathD, "stroke-width": strokeW.toFixed(1) }),
          svgEl("path", { class: "tm-river-core-hollow", d: pathD, "stroke-width": Math.max(2, strokeW - 3.6).toFixed(1) }),
          svgEl("path", { class: "tm-river-dash-other", d: pathD })
        );
      } else {
        var mainRibbon = svgEl("path", {
          class: "tm-river-ribbon tm-river-ribbon--" + cat.status,
          d: pathD,
          "stroke-width": strokeW.toFixed(1)
        });
        if (shouldAnimate && !reduced) animateSvgStroke(mainRibbon, dx * 1.25, true);
        riverKids.push(mainRibbon);
        riverKids.push(svgEl("path", { class: "tm-river-shimmer", d: pathD, "stroke-width": Math.max(1.5, strokeW * 0.24).toFixed(1) }));
      }

      // Boats / session markers riding the meandering river
      var markerCount = Math.min(cat.count, isPhone ? 3 : 5);
      for (var m = 0; m < markerCount; m++) {
        var mt = (m + 1) / (markerCount + 1);
        var mp = evalSmoothCurve(rPts, mt);
        if (cat.key === "working") {
          var boat = svgEl("path", { class: "tm-river-boat tm-river-boat--working", d: "M -6 0 L 0 -3.4 L 6.5 0 L 0 3.4 Z" });
          if (!reduced) {
            boat.style.setProperty("offset-path", "path('" + pathD + "')");
            boat.style.setProperty("animation-delay", (-m * 1.85).toFixed(2) + "s");
          } else {
            boat.setAttribute("transform", "translate(" + mp.x.toFixed(1) + "," + mp.y.toFixed(1) + ")");
          }
          riverKids.push(boat);
        } else if (cat.key === "waitingYou") {
          riverKids.push(svgEl("path", { class: "tm-river-pin tm-river-pin--you", d: "M 0 -5.5 L 5.5 0 L 0 5.5 L -5.5 0 Z", transform: "translate(" + mp.x.toFixed(1) + "," + mp.y.toFixed(1) + ")" }));
        } else if (cat.key === "held") {
          riverKids.push(svgEl("line", { class: "tm-river-dam", x1: mp.x.toFixed(1), y1: (mp.y - Math.max(4, strokeW * 0.45)).toFixed(1), x2: mp.x.toFixed(1), y2: (mp.y + Math.max(4, strokeW * 0.45)).toFixed(1) }));
        } else {
          riverKids.push(svgEl("circle", { class: "tm-river-pin tm-river-pin--" + cat.status, cx: mp.x.toFixed(1), cy: mp.y.toFixed(1), r: "3.6" }));
        }
      }

      var riverSeg = svgEl(
        "g",
        {
          class: "tm-seg tm-river-seg" + (isSelected ? " tm-seg--selected" : ""),
          role: "button",
          tabindex: "0",
          "aria-pressed": isSelected ? "true" : "false",
          "data-seg": "true",
          "data-focus-key": "seg-sessions-" + cat.key,
          "aria-label": cat.label + ": " + cat.count + (cat.count === 1 ? " session" : " sessions") + ". Filter sessions"
        },
        riverKids
      );
      attachTip(riverSeg, function () { return sessionTipSpec(cat.cat, s); }, function () { setSessionFilter(cat.key, true); });
      zone.appendChild(riverSeg);

      // Mouth badge: ONLY icon + numeral at rest (all category words live in tooltip & aria-label!)
      var bw = isPhone ? 62 : 56;
      var bh = isPhone ? 36 : 26;
      var bx;
      var by;
      if (isPhone) {
        var totalRowW = nCats * bw + (nCats - 1) * 8;
        var rowStart = Math.max(12, box.x + (box.w - totalRowW) / 2);
        bx = rowStart + idx * (bw + 8);
        by = box.y + 108;
      } else {
        bx = endX + 6 + (idx % 2 === 0 ? 0 : 14);
        by = endY - bh / 2;
      }

      var badgeG = svgEl(
        "g",
        {
          class: "tm-seg tm-river-badge tm-river-badge--" + cat.status + (isSelected ? " tm-seg--selected" : ""),
          role: "button",
          tabindex: "0",
          "aria-pressed": isSelected ? "true" : "false",
          "data-seg": "true",
          "data-focus-key": "legend-sessions-" + cat.key,
          "aria-label": cat.label + ": " + cat.count + ". Filter sessions"
        },
        [
          svgEl("rect", { class: "tm-river-badge__bg", x: bx.toFixed(1), y: by.toFixed(1), width: String(bw), height: String(bh), rx: String(bh / 2) }),
          makeInlineUse(cat.icon, bx + 9, by + (bh - 15) / 2, 15, "tm-ic tm-ic--" + cat.status),
          svgEl("text", {
            class: "tm-river-badge__count",
            x: (bx + 30).toFixed(1),
            y: (by + bh / 2 + 5).toFixed(1),
            "font-size": "14",
            text: String(cat.count)
          })
        ]
      );
      attachTip(badgeG, function () { return sessionTipSpec(cat.cat, s); }, function () { setSessionFilter(cat.key, true); });
      zone.appendChild(badgeG);
    })(activeCats[i], i);
  }

  return zone;
}

/** Draw an organic multi-shoulder Bezier mountain ridge silhouette (shaded faces, contours, rim light, optional snow cap). */
function buildMountainPeakParts(x, baseY, width, peakH, seed) {
  var hMain = peakH;
  var hWest = peakH * (0.46 + 0.08 * Math.sin(seed * 1.9));
  var hEast = peakH * (0.64 + 0.08 * Math.cos(seed * 1.3));
  var hSpur = peakH * (0.28 + 0.06 * Math.sin(seed * 2.7));

  var p0 = { x: x, y: baseY };
  var p1 = { x: x + width * 0.16, y: baseY - hWest };
  var p2 = { x: x + width * 0.30, y: baseY - hMain * 0.56 };
  var pMain = { x: x + width * (0.47 + 0.05 * Math.sin(seed)), y: baseY - hMain };
  var pSad = { x: x + width * 0.62, y: baseY - hEast * 0.72 };
  var pEast = { x: x + width * (0.74 + 0.04 * Math.cos(seed)), y: baseY - hEast };
  var pSpur = { x: x + width * 0.88, y: baseY - hSpur };
  var pEnd = { x: x + width, y: baseY };

  var ridgePts = [p0, p1, p2, pMain, pSad, pEast, pSpur, pEnd];
  var outline = makeSmoothCurvePath(ridgePts);
  var closedBody = outline + " L " + pEnd.x.toFixed(1) + " " + baseY.toFixed(1) + " L " + p0.x.toFixed(1) + " " + baseY.toFixed(1) + " Z";

  // Shaded right-side face washes dropping from main summit & eastern shoulder
  var shadeMain =
    makeSmoothCurvePath([pMain, pSad, pEast, pSpur, pEnd]) +
    " L " + (pMain.x + width * 0.04).toFixed(1) + " " + baseY.toFixed(1) +
    " Q " + (pMain.x + width * 0.01).toFixed(1) + " " + (baseY - hMain * 0.45).toFixed(1) +
    " " + pMain.x.toFixed(1) + " " + pMain.y.toFixed(1) + " Z";

  // Moonlit/sunlit left crest rim highlight
  var rimPath = makeSmoothCurvePath([p0, p1, p2, pMain]);

  // Smooth inner elevation contour curves following the ridge slope
  var c1Pts = [
    { x: x + width * 0.14, y: baseY - hMain * 0.24 },
    { x: pMain.x - width * 0.04, y: baseY - hMain * 0.36 },
    { x: pEast.x, y: baseY - hEast * 0.36 },
    { x: x + width * 0.90, y: baseY - hSpur * 0.4 }
  ];
  var c2Pts = [
    { x: x + width * 0.28, y: baseY - hMain * 0.50 },
    { x: pMain.x, y: baseY - hMain * 0.66 },
    { x: pEast.x - width * 0.04, y: baseY - hEast * 0.62 }
  ];

  // Delicate snow cap near main summit for tall ridges
  var snowW = Math.min(26, width * 0.14);
  var snowH = Math.min(18, hMain * 0.32);
  var snowCap =
    "M " + pMain.x.toFixed(1) + " " + pMain.y.toFixed(1) +
    " L " + (pMain.x - snowW * 0.9).toFixed(1) + " " + (pMain.y + snowH).toFixed(1) +
    " Q " + (pMain.x - snowW * 0.25).toFixed(1) + " " + (pMain.y + snowH * 0.72).toFixed(1) +
    " " + (pMain.x + snowW * 0.15).toFixed(1) + " " + (pMain.y + snowH * 1.05).toFixed(1) +
    " Q " + (pMain.x + snowW * 0.55).toFixed(1) + " " + (pMain.y + snowH * 0.76).toFixed(1) +
    " " + (pMain.x + snowW * 0.95).toFixed(1) + " " + (pMain.y + snowH * 0.95).toFixed(1) + " Z";

  return {
    outline: outline,
    litFace: closedBody,
    shadeFace: shadeMain,
    rim: rimPath,
    terrace1: makeSmoothCurvePath(c1Pts),
    terrace2: makeSmoothCurvePath(c2Pts),
    snowCap: snowCap,
    apexX: pMain.x,
    apexY: pMain.y
  };
}

/** Capacity as an integrated eastern mountain range (NO panel box, NO "Capacity" word at rest). */
function buildTerrainCapacity(box, mode) {
  var u = appState.usage;
  var summaries = computeProviderCapacitySummaries();
  var zone = svgEl("g", { id: "inst-capacity", class: "tm-zone tm-zone--capacity" });

  // Quiet focusable icon-only capacity trigger (tooltip says "Provider capacity")
  var capIconX = box.x + box.w - 30;
  var capIconY = box.y - 2;
  var hdrG = svgEl(
    "g",
    {
      class: "tm-seg tm-cap-icon-btn",
      role: "button",
      tabindex: "0",
      "data-seg": "true",
      "data-focus-key": "inst-capacity",
      "aria-label": "Provider capacity. Open full capacity details"
    },
    [
      svgEl("circle", { class: "tm-cap-icon-pill", cx: (capIconX + 9).toFixed(1), cy: (capIconY + 9).toFixed(1), r: "16" }),
      makeInlineUse("ob-ic-fold-capacity", capIconX + 1, capIconY + 1, 16, "tm-ic tm-ic--muted")
    ]
  );
  attachTip(hdrG, function () {
    return {
      title: "Provider capacity",
      status: { word: "Elevation", status: "done", icon: "ob-ic-fold-capacity" },
      lines: ["Mountain peak height shows each provider's lowest remaining window (25% contour bands)."],
      hint: tapWord() + " to open all capacity details"
    };
  }, function () { openCapacitySection(); });
  zone.appendChild(hdrG);

  var bodyTop = box.y + 22;
  var bodyH = Math.max(110, box.h - 26);
  var innerX = box.x + 6;
  var innerW = Math.max(150, box.w - 14);

  if ((!appState.served && !u.data) || (u.error && !u.data)) {
    var errBaseY = bodyTop + Math.min(110, bodyH * 0.65);
    var errPeak = buildMountainPeakParts(innerX, errBaseY, innerW, 52, 2.2);
    zone.appendChild(svgEl("path", { class: "tm-cap-ridge__hollow", d: errPeak.outline }));
    zone.appendChild(makeInlineUse("ob-ic-unknown", errPeak.apexX - 8, errBaseY - 26, 18, "tm-ic tm-ic--unknown"));
    return zone;
  }

  if (u.inflight && !u.data) {
    var skelGroup = svgEl("g", { class: "tm-cap-skel", "aria-busy": "true", "aria-label": "Capacity loading" });
    var skelStep = Math.floor(bodyH / 3);
    for (var sk = 0; sk < 3; sk++) {
      var sBaseY = bodyTop + sk * skelStep + skelStep - 12;
      var sPeak = buildMountainPeakParts(innerX, sBaseY, innerW, Math.max(26, skelStep - 32), 1.2 + sk * 1.7);
      skelGroup.appendChild(svgEl("path", { class: "tm-cap-skel__ridge", d: sPeak.litFace }));
      skelGroup.appendChild(svgEl("path", { class: "tm-cap-skel__ridge", d: sPeak.shadeFace }));
    }
    zone.appendChild(skelGroup);
    return zone;
  }

  if (!summaries || summaries.length === 0) {
    var emptyBaseY = bodyTop + Math.min(110, bodyH * 0.65);
    var emptyPeak = buildMountainPeakParts(innerX, emptyBaseY, innerW, 48, 1.5);
    zone.appendChild(svgEl("path", { class: "tm-cap-ridge__hollow", d: emptyPeak.outline }));
    zone.appendChild(makeInlineUse("ob-ic-unknown", emptyPeak.apexX - 8, emptyBaseY - 24, 18, "tm-ic tm-ic--unknown"));
    return zone;
  }

  var nProv = summaries.length;
  var slotGap = mode === "phone" ? 10 : 14;
  var slotH = Math.max(76, Math.floor((bodyH - slotGap * (nProv - 1)) / nProv));

  for (var i = 0; i < nProv; i++) {
    (function (item, idx) {
      var sy = bodyTop + idx * (slotH + slotGap);
      var plotTop = sy + 24;
      var plotBase = sy + slotH - 6;
      var plotH = Math.max(40, plotBase - plotTop);

      var meterKids = [
        svgEl("rect", { class: "tm-hit", x: (innerX - 4).toFixed(1), y: (sy - 2).toFixed(1), width: (innerW + 8).toFixed(1), height: (slotH + 4).toFixed(1), rx: "10" })
      ];

      // 25%, 50%, 75% elevation contour scale lines
      var ticks = [25, 50, 75];
      for (var t = 0; t < ticks.length; t++) {
        var ty = plotBase - (ticks[t] / 100) * plotH;
        meterKids.push(svgEl("line", { class: "tm-cap-contour", x1: innerX.toFixed(1), y1: ty.toFixed(1), x2: (innerX + innerW).toFixed(1), y2: ty.toFixed(1) }));
      }
      if (idx === 0 && innerW >= 165) {
        meterKids.push(
          svgEl("text", {
            class: "tm-cap-tick-lbl tm-halo",
            x: (innerX + innerW - 2).toFixed(1),
            y: (plotBase - 0.5 * plotH - 3).toFixed(1),
            "text-anchor": "end",
            "font-size": "13",
            text: "50%"
          })
        );
      }

      meterKids.push(svgEl("line", { class: "tm-cap-base", x1: innerX.toFixed(1), y1: plotBase.toFixed(1), x2: (innerX + innerW).toFixed(1), y2: plotBase.toFixed(1) }));

      if (item.pct === null) {
        var hollowPeak = buildMountainPeakParts(innerX, plotBase, innerW, plotH * 0.66, 1.4 + idx * 1.9);
        meterKids.push(
          svgEl("path", { class: "tm-cap-ridge__hollow", d: hollowPeak.outline }),
          makeInlineUse("ob-ic-unknown", hollowPeak.apexX - 8, plotBase - plotH * 0.42, 17, "tm-ic tm-ic--" + item.status)
        );
      } else {
        var clamped = Math.max(0, Math.min(100, item.pct));
        var peakH = Math.max(12, (clamped / 100) * plotH);
        var peak = buildMountainPeakParts(innerX, plotBase, innerW, peakH, 1.1 + idx * 1.7);
        meterKids.push(
          svgEl("path", { class: "tm-cap-peak-lit tm-cap-peak-lit--" + item.status, d: peak.litFace }),
          svgEl("path", { class: "tm-cap-peak-shade tm-cap-peak-shade--" + item.status, d: peak.shadeFace })
        );
        if (peakH >= 20) {
          meterKids.push(svgEl("path", { class: "tm-cap-ridge__terrace", d: peak.terrace1 }));
        }
        if (peakH >= 38) {
          meterKids.push(svgEl("path", { class: "tm-cap-ridge__terrace tm-cap-ridge__terrace--hi", d: peak.terrace2 }));
        }
        if (clamped >= 55 && peakH >= 32) {
          meterKids.push(svgEl("path", { class: "tm-cap-snow", d: peak.snowCap }));
        }
        meterKids.push(
          svgEl("path", { class: "tm-cap-ridge__crest tm-cap-ridge__crest--" + item.status, d: peak.outline }),
          svgEl("path", { class: "tm-cap-ridge__rim", d: peak.rim })
        );
      }

      // Consistent small paper tag above the ridge's left foot (provider name + percent, zero line collision!)
      var valStr = item.pct !== null ? item.pct + "%" : "?";
      var warn = item.status === "stale" || item.status === "blocked";
      var tagLabel = item.name + "  " + valStr;
      var tagW = Math.min(innerW, Math.max(106, tagLabel.length * 8.2 + (warn ? 34 : 18)));
      var tagH = 24;
      var tagX = innerX;
      var tagY = sy;

      meterKids.push(
        svgEl("rect", { class: "tm-cap-tag-bg", x: tagX.toFixed(1), y: tagY.toFixed(1), width: tagW.toFixed(1), height: String(tagH), rx: "6" }),
        svgEl("text", {
          class: "tm-cap-name",
          x: (tagX + 8).toFixed(1),
          y: (tagY + 16.5).toFixed(1),
          "font-size": "14",
          text: item.name
        }),
        svgEl("text", {
          class: "tm-num tm-cap-pct tm-cap-pct--" + item.status,
          x: (tagX + tagW - (warn ? 26 : 8)).toFixed(1),
          y: (tagY + 17).toFixed(1),
          "text-anchor": "end",
          "font-size": "15",
          text: valStr
        })
      );

      if (warn) {
        meterKids.push(makeInlineUse(item.badgeIcon, tagX + tagW - 21, tagY + 4.5, 15, "tm-ic tm-ic--" + item.status));
      }

      var meterAttrs = {
        class: "tm-seg tm-cap-slot",
        role: "meter",
        tabindex: "0",
        "data-seg": "true",
        "data-focus-key": "cap-bar-" + idx,
        "aria-label": item.name + " capacity, " + item.valText + ", " + item.badgeText + (item.accountsNote ? ", " + item.accountsNote : ""),
        "aria-valuemin": "0",
        "aria-valuemax": "100",
        "aria-valuetext": item.pct !== null ? item.valText : item.badgeText
      };
      if (item.pct !== null) meterAttrs["aria-valuenow"] = String(item.pct);

      var slotG = svgEl("g", meterAttrs, meterKids);
      attachTip(slotG, function () { return capProviderSpec(item); }, function () { openCapacitySection(); });
      zone.appendChild(slotG);
    })(summaries[i], i);
  }

  return zone;
}

function renderTerrainMap(fromResize) {
  var host = document.getElementById("instruments");
  if (!host) return;

  var measured = host.clientWidth || (typeof window !== "undefined" ? window.innerWidth : 1440);
  var w = Math.max(320, Math.round(measured));
  appState.gauges.terrainWidth = w;

  var mode = w >= 1020 ? "wide" : w >= 620 ? "tablet" : "phone";
  var vh = typeof window !== "undefined" && window.innerHeight ? window.innerHeight : 900;

  var needs = getNeedsCards();
  var heldCount = getHeld().length;
  var flow = appState.flow;
  var rel = flow && isPlainObject(flow.release) ? flow.release : null;
  var steps = rel && Array.isArray(rel.steps) ? rel.steps.filter(isPlainObject) : [];
  var relStatusKey = rel && typeof rel.status === "string" ? rel.status : "unknown";
  var relMeta = getReleaseStatusMeta(relStatusKey);
  var now = rel ? (rel.now === undefined ? deriveReleaseNow(steps) : isPlainObject(rel.now) ? rel.now : null) : null;
  var sess = computeSessionsBreakdown();
  var capSummaries = computeProviderCapacitySummaries();
  var provCount = capSummaries && capSummaries.length > 0 ? capSummaries.length : 3;

  var relSig = [relStatusKey].concat(steps.map(function (st) { return st.status || "unknown"; })).join(",");
  var sessSig = [sess.reported, sess.working, sess.waitingYou, sess.waitingSession, sess.held, sess.other].join(",");
  var shouldAnimRelease = !fromResize && appState.gauges.releaseSig !== relSig;
  var shouldAnimRivers = !fromResize && appState.gauges.sessionsSig !== sessSig;
  appState.gauges.releaseSig = relSig;
  appState.gauges.sessionsSig = sessSig;

  var h;
  var layout;
  if (mode === "wide") {
    // Full-bleed first screen: min 580px, max 760px (at 1440x900 -> 760px + torn bleed pushes Needs-you below 900px)
    h = Math.min(760, Math.max(580, Math.round(vh - 54)));
    var capW = Math.round(Math.min(310, Math.max(230, w * 0.215)));
    var capX = w - capW - Math.max(24, Math.round(w * 0.025));
    var summit = { x: Math.round(capX - Math.max(96, w * 0.085)), y: Math.round(h * 0.21) };
    var trailStart = { x: Math.round(w * 0.17), y: Math.round(h * 0.65) };
    var trailPts = [
      trailStart,
      { x: Math.round(w * 0.30), y: Math.round(h * 0.59) },
      { x: Math.round(w * 0.40), y: Math.round(h * 0.41) },
      { x: Math.round(w * 0.52), y: Math.round(h * 0.36) },
      summit
    ];
    layout = {
      beacon: { cx: Math.round(Math.max(132, w * 0.14)), cy: Math.round(h * 0.34) },
      summit: summit,
      trailPts: trailPts,
      ratioPos: { x: Math.round(Math.max(46, w * 0.055)), y: Math.round(h * 0.68) },
      rivers: { x: Math.round(Math.max(24, w * 0.03)), y: Math.round(h * 0.74), w: Math.round(capX - w * 0.05), h: Math.round(h * 0.20) },
      lake: { cx: Math.round(capX - Math.max(88, w * 0.085)), cy: Math.round(h * 0.84), rx: Math.round(Math.min(106, w * 0.075)), ry: Math.round(Math.min(46, h * 0.068)) },
      cap: { x: capX, y: Math.round(h * 0.09), w: capW, h: Math.round(h * 0.80) }
    };
  } else if (mode === "tablet") {
    h = 640;
    var tCapW = Math.round(Math.min(248, Math.max(198, w * 0.27)));
    var tCapX = w - tCapW - 18;
    var tSummit = { x: Math.round(tCapX - 74), y: Math.round(h * 0.22) };
    var tStart = { x: Math.round(w * 0.19), y: Math.round(h * 0.64) };
    layout = {
      beacon: { cx: Math.round(w * 0.16), cy: Math.round(h * 0.34) },
      summit: tSummit,
      trailPts: [
        tStart,
        { x: Math.round(w * 0.33), y: Math.round(h * 0.56) },
        { x: Math.round(w * 0.44), y: Math.round(h * 0.39) },
        tSummit
      ],
      ratioPos: { x: 26, y: Math.round(h * 0.66) },
      rivers: { x: 18, y: Math.round(h * 0.72), w: Math.round(tCapX - 28), h: Math.round(h * 0.21) },
      lake: { cx: Math.round(tCapX - 66), cy: Math.round(h * 0.83), rx: 64, ry: 34 },
      cap: { x: tCapX, y: Math.round(h * 0.10), w: tCapW, h: Math.round(h * 0.78) }
    };
  } else {
    // Phone (390px): Beacon + Vertical Serpentine Release Trail fill the first screen
    var pCapH = Math.max(180, provCount * 88 + 34);
    var pRelTop = 196;
    var pRelH = 304;
    var pSummit = { x: w - 64, y: pRelTop + 62 };
    layout = {
      beacon: { cx: 66, cy: 126 },
      release: { x: 14, y: pRelTop, w: w - 28, h: pRelH },
      summit: pSummit,
      trailPts: [
        { x: 54, y: pRelTop + pRelH - 26 },
        { x: w - 52, y: pRelTop + pRelH - 66 },
        { x: 48, y: pRelTop + pRelH * 0.54 },
        { x: w - 64, y: pRelTop + pRelH * 0.36 },
        pSummit
      ],
      ratioPos: { x: 22, y: pRelTop + 56 },
      rivers: { x: 14, y: pRelTop + pRelH + 14, w: w - 28, h: 158 },
      lake: { cx: w - 42, cy: pRelTop + pRelH + 66, rx: 38, ry: 26 },
      cap: { x: 14, y: pRelTop + pRelH + 186, w: w - 28, h: pCapH }
    };
    h = layout.cap.y + layout.cap.h + 44;
  }

  var active = document.activeElement;
  var prevFocusKey = active && host.contains(active) && active.getAttribute ? active.getAttribute("data-focus-key") : null;
  if (tipState.target && host.contains(tipState.target)) hideTip();

  var relBuilt = buildTerrainRelease(layout, rel, steps, now, relStatusKey, relMeta, mode, shouldAnimRelease);
  var deckle = buildDeckleEdgePath(w, h);

  var svgAria =
    "Terrain overview map: " +
    (needs.reported ? needs.cards.length + " needing you" : "needs unknown") + ", " +
    (steps.length > 0 ? "release " + relStatusKey : "release unknown") + ", " +
    (sess.reported ? sess.working + " of " + sess.total + " sessions working" : "sessions unknown");

  var svg = svgEl(
    "svg",
    {
      class: "tm-svg tm-svg--" + mode,
      viewBox: "0 0 " + w + " " + h,
      width: String(w),
      height: String(h),
      role: "img",
      "aria-label": svgAria,
      "data-tip-root": "true"
    },
    [
      svgEl("title", { text: svgAria }),
      buildTerrainDefs(),
      buildTerrainLandscapeLayer(w, h, layout, mode),
      buildTerrainBeacon(layout.beacon, needs, heldCount, mode),
      relBuilt.group,
      buildTerrainRivers(layout, sess, mode, shouldAnimRivers),
      buildTerrainCapacity(layout.cap, mode),
      svgEl("path", { class: "tm-deckle-shadow", d: deckle.line, "aria-hidden": "true" }),
      svgEl("path", { class: "tm-deckle-edge", d: deckle.fill, "aria-hidden": "true" })
    ]
  );

  clearNode(host);
  host.appendChild(svg);
  relBuilt.mount();

  if (prevFocusKey) {
    var again = findByFocusKey(prevFocusKey);
    if (again && typeof again.focus === "function") again.focus({ preventScroll: true });
  }
}

function renderInstruments() {
  renderTerrainMap(false);
}

function renderCapacityInstrument() {
  renderTerrainMap(true);
}

function initTerrainResizeObserver() {
  var host = document.getElementById("instruments");
  if (!host || typeof ResizeObserver !== "function") return;
  var ro = new ResizeObserver(function (entries) {
    var nextW = 0;
    for (var i = 0; i < entries.length; i++) {
      if (entries[i].contentRect) nextW = Math.round(entries[i].contentRect.width);
    }
    if (!nextW || Math.abs(nextW - appState.gauges.terrainWidth) < 8) return;
    if (appState.gauges.resizeTimer) clearTimeout(appState.gauges.resizeTimer);
    appState.gauges.resizeTimer = setTimeout(function () {
      appState.gauges.resizeTimer = null;
      if (appState.flow !== null) {
        renderTerrainMap(true);
        var relHost = document.getElementById("release-ledger-host");
        if (relHost && typeof relHost._mountLedger === "function") {
          relHost._mountLedger(true);
        }
      }
    }, 120);
  });
  ro.observe(host);
}

/* --------------------------------------------------------------------------
   Section: Needs You (flow.needsYou + merged activeAsks)
   -------------------------------------------------------------------------- */

function renderNeeds() {
  var section = document.getElementById("needs-section");
  var countSlot = document.getElementById("needs-count");
  var linksSlot = document.getElementById("needs-links");
  var body = document.getElementById("needs-body");
  if (!countSlot || !linksSlot || !body) return;
  clearNode(countSlot);
  clearNode(linksSlot);
  clearNode(body);

  var heldCount = getHeld().length;
  var B = getBoard();
  var queuedCount = B && Array.isArray(B.asks)
    ? B.asks.filter(function (a) { return isPlainObject(a) && a.group !== "yours"; }).length
    : 0;

  var moreItems = [];
  if (heldCount > 0) {
    moreItems.push(
      el("button", {
        type: "button",
        className: "flow-more__item",
        "data-focus-key": "needs-open-held",
        title: "Open held sessions to restore",
        text: heldCount === 1 ? "1 session on hold" : heldCount + " sessions on hold",
        onClick: function () { openDrawer("held", null, "needs-open-held"); }
      })
    );
  }
  if (queuedCount > 0) {
    moreItems.push(
      el("button", {
        type: "button",
        className: "flow-more__item",
        "data-focus-key": "needs-open-asks",
        title: "Open queued lane decisions",
        text: queuedCount === 1
          ? "1 question that sessions settle among themselves"
          : queuedCount + " questions that sessions settle among themselves",
        onClick: function () { openDrawer("asks", null, "needs-open-asks"); }
      })
    );
  }
  if (moreItems.length > 0) {
    linksSlot.appendChild(
      el("details", { className: "flow-more", "data-details-id": "needs-more" }, [
        el("summary", { className: "flow-more__summary", "data-focus-key": "needs-more" }, [
          svgIcon("ob-ic-chevron", "ob-icon--sm flow-more__chev"),
          el("span", { text: "More" })
        ]),
        el("div", { className: "flow-more__menu" }, moreItems)
      ])
    );
  }

  var needs = getNeedsCards();
  if (!needs.reported) {
    if (section) section.setAttribute("data-active", "false");
    countSlot.textContent = "Not reported";
    body.appendChild(makeUnreported("Needs-you queue not reported."));
    return;
  }

  var cards = needs.cards;
  if (section) section.setAttribute("data-active", cards.length > 0 ? "true" : "false");

  if (cards.length === 0) {
    countSlot.textContent = "All clear";
    body.appendChild(makeCalmNote("ob-ic-done", "Nothing needs you right now.", "done"));
    return;
  }

  countSlot.textContent = cards.length + " waiting";

  var list = el("ul", { className: "syn-needs-list" });

  for (var c = 0; c < cards.length; c++) {
    var card = cards[c];

    var titleRow = [
      svgIcon("ob-ic-waiting-you", "ob-icon--sm syn-need-row__icon"),
      el("h3", { className: "syn-need-row__q", text: card.question })
    ];
    if (card.more > 0) {
      titleRow.push(el("span", { className: "ob-chip", text: "+" + card.more + " more" }));
    }

    var detailParts = [];
    if (card.unblocks) {
      detailParts.push(
        el("span", { className: "syn-need-row__unblocks" }, [
          svgIcon("ob-ic-arrow-right", "ob-icon--sm syn-need-row__unblocks-ic"),
          el("span", null, [
            el("span", { className: "syn-need-row__unblocks-label", text: "Unblocks: " }),
            card.unblocks
          ])
        ])
      );
    }
    if (card.lane) {
      detailParts.push(
        el("span", {
          className: card.lane.indexOf("›") !== -1 ? "ob-lane flow-lane--session" : "ob-lane",
          text: card.lane,
          title: card.lane
        })
      );
    }

    var actionButtons = [];
    if (card.answerUrl) {
      actionButtons.push(
        el("a", {
          className: "ob-btn ob-btn--primary ob-btn--sm flow-need__btn",
          href: card.answerUrl,
          target: "_blank",
          rel: "noopener noreferrer",
          text: (card.action && card.action.label) || "Approve on GitHub"
        })
      );
    } else if (card.paneId !== null) {
      actionButtons.push(
        makeJumpButton(
          card.paneId,
          card.lane,
          "jump-need-" + card.id,
          true,
          card.fromLive ? "Answer in Tern" : "Jump to tab"
        )
      );
    }

    if (actionButtons.length === 0 && card.action && card.action.label) {
      actionButtons.push(el("span", { className: "cp-act__plain", text: card.action.label + " (in the orchestrator session)" }));
    }

    if (card.openUrl && card.openUrl !== card.answerUrl) {
      var isRun = card.openUrl.indexOf("/actions/runs/") !== -1;
      actionButtons.push(
        el("a", {
          className: "ob-btn ob-btn--secondary ob-btn--sm flow-need__btn",
          href: card.openUrl,
          target: "_blank",
          rel: "noopener noreferrer",
          text: isRun ? "Workflow run" : "View ticket"
        })
      );
    }
    if (card.changelog) {
      actionButtons.push(
        el("a", {
          className: "ob-btn ob-btn--secondary ob-btn--sm flow-need__btn",
          href: card.changelog,
          target: "_blank",
          rel: "noopener noreferrer",
          text: "Changelog"
        })
      );
    }
    if (card.sessionKey) {
      actionButtons.push(makeHoldButton(card.sessionKey, card.lane, "hold-need-" + card.id));
    }

    var timeNode = makeTimeEl(card.askedAt, {
      align: "end",
      staleAfterMs: 2 * 3600000
    });

    var sideParts = [];
    if (timeNode) {
      sideParts.push(
        el("span", { className: "flow-need__age" }, [
          svgIcon("ob-ic-clock", "ob-icon--sm"),
          el("span", { className: "ob-sr-only", text: "waiting " }),
          timeNode
        ])
      );
    }
    if (actionButtons.length > 0) {
      sideParts.push(el("div", { className: "flow-need__actions" }, actionButtons));
    }

    list.appendChild(
      el(
        "li",
        {
          className: "syn-need-row",
          id: "need-row-" + c,
          tabindex: "-1",
          "data-status": "waiting-you",
          "data-need-lane": card.lane ? card.lane.toLowerCase() : null
        },
        [
          el("div", { className: "syn-need-row__main" }, [
            el("div", { className: "syn-need-row__top" }, titleRow),
            detailParts.length > 0 ? el("div", { className: "syn-need-row__meta" }, detailParts) : null
          ]),
          sideParts.length > 0 ? el("div", { className: "syn-need-row__side" }, sideParts) : null
        ]
      )
    );
  }

  body.appendChild(list);
}

/* --------------------------------------------------------------------------
   Shared Metro Line Renderer (Next Release & Active Goals)
   -------------------------------------------------------------------------- */

/** Distill a step or stage label to a crisp 1–3 word cartographic caption (full text stays in tooltip & drawer). */
function shortStepLabel(raw, maxWords) {
  var text = cleanTokens(cleanStr(raw) || "");
  if (!text) return "Step";
  var prMatch = /^(#\d+)\b/.exec(text);
  if (prMatch) {
    if (/full-green/i.test(text)) return prMatch[1] + " green";
    if (/merge/i.test(text)) return prMatch[1] + " merged";
    return prMatch[1];
  }
  if (/^production\s+approval$/i.test(text)) return "Prod approval";
  if (/^production\s+deploy$/i.test(text)) return "Prod deploy";
  if (/^release\s+note\s+merged$/i.test(text)) return "Release note";
  if (/^full-green\s+reaches\s+main$/i.test(text)) return "Full-green";
  if (/^main\s+qualification$/i.test(text)) return "Main qual";
  var limit = maxWords || 3;
  var words = text.split(/\s+/).filter(Boolean);
  if (words.length <= limit) return text;
  return words.slice(0, limit).join(" ").replace(/[,:;–—-]+$/, "") + "…";
}

/** Fit an SVG text label cleanly inside maxPx, measuring with getComputedTextLength when available. */
function fitSvgTextToWidth(textEl, str, maxPx, fontSize) {
  var s = String(str || "");
  textEl.textContent = s;
  function measure(t) {
    textEl.textContent = t;
    if (typeof textEl.getComputedTextLength === "function") {
      try {
        var len = textEl.getComputedTextLength();
        if (len > 0) return len;
      } catch (_e) {}
    }
    return t.length * fontSize * 0.56;
  }
  var w = measure(s);
  if (w <= maxPx) return w;
  var lo = 1;
  var hi = s.length;
  var best = s.slice(0, 1) + "…";
  while (lo <= hi) {
    var mid = Math.floor((lo + hi) / 2);
    var cand = s.slice(0, mid).replace(/[\s,:;–—-]+$/, "") + "…";
    if (measure(cand) <= maxPx) {
      best = cand;
      lo = mid + 1;
    } else {
      hi = mid - 1;
    }
  }
  return measure(best);
}

/**
 * Pure width-driven Open-Paper Release Trail-Ledger:
 * - ONE continuous hand-drawn cubic-Bezier path (seamlessly split into solid done + dashed ahead)
 * - Waypoint markers centred directly ON the path via getPointAtLength
 * - Labels alternating above/below with measured clearance (>= 8px from markers & neighbours, >= 13px font)
 * - Callout ("Waits on ..." + real "Approve on GitHub") anchored to the active/blocked waypoint in a dedicated
 *   non-overlapping band and clamped strictly inside the container width so it can never clip or collide.
 * - Vertical winding path on phone (< 620px).
 */
function renderLine(stations, opts) {
  var options = opts || {};
  var rawList = Array.isArray(stations) ? stations.filter(isPlainObject) : [];
  var count = rawList.length;
  var kind = options.kind === "goal" ? "goal" : "release";
  var rel = appState.flow && isPlainObject(appState.flow.release) ? appState.flow.release : null;
  var calloutEl = options.calloutEl || null;
  var calloutIdx = typeof options.calloutIdx === "number" ? options.calloutIdx : -1;
  var calloutHasAction = Boolean(options.calloutHasAction);

  var firstNotDoneIdx = -1;
  for (var f = 0; f < count; f++) {
    if (rawList[f].status !== "done") {
      firstNotDoneIdx = f;
      break;
    }
  }

  var lineStatus = firstNotDoneIdx === -1
    ? "done"
    : getFlowStatusMeta(rawList[firstNotDoneIdx].status).status;

  var wrap = el("div", {
    id: kind === "release" ? "release-ledger-host" : null,
    className: "tr-ledger",
    "data-line-status": lineStatus,
    "data-tip-root": "true",
    role: "group",
    "aria-label": options.lineLabel ? options.lineLabel + " trail" : "Trail"
  });

  function mountLedger(fromResize) {
    var active = document.activeElement;
    var prevFk = fromResize && active && wrap.contains(active) && active.getAttribute ? active.getAttribute("data-focus-key") : null;
    if (tipState.target && wrap.contains(tipState.target)) hideTip();

    var measured = wrap.clientWidth || (wrap.parentElement && wrap.parentElement.clientWidth) || (typeof window !== "undefined" ? Math.min(1172, window.innerWidth - 48) : 1172);
    var w = Math.max(300, Math.round(measured));
    var isPhone = w < 620;
    clearNode(wrap);
    wrap.classList.toggle("tr-ledger--phone", isPhone);

    if (count === 0) return;

    if (!isPhone) {
      // ---- DESKTOP / TABLET: ONE continuous horizontal wavy path ----
      var padX = Math.max(42, Math.min(62, Math.round(w * 0.05)));
      var midY = 98;
      var amp = Math.min(16, Math.max(10, Math.round(w * 0.013)));
      var svgH = 196;

      var ctrlN = Math.max(5, Math.min(9, count));
      var ctrlPts = [];
      for (var c = 0; c < ctrlN; c++) {
        var cf = ctrlN === 1 ? 0.5 : c / (ctrlN - 1);
        var cx = padX + cf * (w - 2 * padX);
        var cy = midY + Math.sin(cf * Math.PI * 2.6 - 0.45) * amp;
        ctrlPts.push({ x: cx, y: cy });
      }
      var pathD = makeSmoothCurvePath(ctrlPts);

      var guidePath = svgEl("path", { class: "tr-ledger__guide", d: pathD, "aria-hidden": "true" });
      var trackHalo = svgEl("path", { class: "tr-ledger__track-halo", d: pathD, "aria-hidden": "true" });
      var trackAhead = svgEl("path", { class: "tr-ledger__track-ahead", d: pathD, "aria-hidden": "true" });
      var trackDone = svgEl("path", { class: "tr-ledger__track-done", d: pathD, "aria-hidden": "true" });
      var stemGroup = svgEl("g", { class: "tr-ledger__stems", "aria-hidden": "true" });
      var labelGroup = svgEl("g", { class: "tr-ledger__labels" });
      var wpGroup = svgEl("g", { class: "tr-ledger__wps" });

      var svg = svgEl(
        "svg",
        {
          class: "tr-ledger__svg",
          viewBox: "0 0 " + w + " " + svgH,
          width: String(w),
          height: String(svgH),
          role: "img",
          "aria-label": options.lineLabel ? options.lineLabel + " trail" : "Release trail"
        },
        [guidePath, trackHalo, trackAhead, trackDone, stemGroup, wpGroup, labelGroup]
      );

      // Dedicated unobstructed dock band ABOVE (when active step label is below) or BELOW (when active step label is above)
      var calloutDock = null;
      var calloutOnTop = Boolean(calloutEl && calloutIdx >= 0 && calloutIdx % 2 === 1);
      if (calloutEl && calloutIdx >= 0) {
        calloutEl.style.marginLeft = "0px";
        calloutEl.classList.remove("tr-ledger__callout--above", "tr-ledger__callout--below", "tr-ledger__callout--phone");
        calloutEl.classList.add(calloutOnTop ? "tr-ledger__callout--above" : "tr-ledger__callout--below");
        calloutDock = el("div", { className: "tr-ledger__dock " + (calloutOnTop ? "tr-ledger__dock--top" : "tr-ledger__dock--bottom") }, [calloutEl]);
      }

      if (calloutDock && calloutOnTop) wrap.appendChild(calloutDock);
      wrap.appendChild(svg);
      if (calloutDock && !calloutOnTop) wrap.appendChild(calloutDock);

      var totalLen = 0;
      if (typeof guidePath.getTotalLength === "function") {
        try { totalLen = guidePath.getTotalLength(); } catch (_e) { totalLen = 0; }
      }

      var pts = [];
      var fracs = [];
      for (var si = 0; si < count; si++) {
        var frac = count === 1 ? 0.5 : si / (count - 1);
        fracs.push(frac);
        var pt = (totalLen > 0 && typeof guidePath.getPointAtLength === "function")
          ? guidePath.getPointAtLength(totalLen * frac)
          : evalSmoothCurve(ctrlPts, frac);
        pts.push({ x: pt.x, y: pt.y });
      }

      // Seamless split of the EXACT same path for completed vs upcoming segments
      if (firstNotDoneIdx === 0) {
        trackDone.setAttribute("stroke-opacity", "0");
      } else if (totalLen > 0) {
        var doneFrac = firstNotDoneIdx === -1 ? 1 : fracs[firstNotDoneIdx];
        var doneLen = totalLen * doneFrac;
        trackDone.setAttribute("stroke-dasharray", doneLen.toFixed(1) + " " + (totalLen + 40).toFixed(1));
      } else if (firstNotDoneIdx > 0) {
        var subDone = [];
        var endF = fracs[firstNotDoneIdx];
        for (var sk = 0; sk <= 16; sk++) subDone.push(evalSmoothCurve(ctrlPts, (sk / 16) * endF));
        trackDone.setAttribute("d", makeSmoothCurvePath(subDone));
      }

      var glyphScale = count >= 10 && w < 940 ? 1.0 : 1.14;
      var markerR = Math.round(16 * glyphScale);
      var pairSpacing = count > 2 ? ((w - 2 * padX) / (count - 1)) * 2 : (w - 2 * padX);
      var fontSize = count >= 10 && w < 960 ? 13 : 14;
      var maxPillW = Math.max(82, Math.floor(pairSpacing - 14));
      var lastRightAbove = 2;
      var lastRightBelow = 2;

      for (var i = 0; i < count; i++) {
        (function (step, idx) {
          var rawStatus = typeof step.status === "string" ? step.status : "unknown";
          var meta = getFlowStatusMeta(rawStatus);
          var fullLabel = cleanStr(step.label) || "Not reported";
          if (kind === "goal" && count > 1 && idx === count - 1 && fullLabel === cleanStr(options.lineLabel)) fullLabel = "Goal reached";
          var compactLabel = shortStepLabel(fullLabel, 3);
          var owner = cleanStr(step.owner);
          var isCurrent = idx === firstNotDoneIdx || idx === calloutIdx;
          var labelAbove = idx % 2 === 0;
          var p = pts[idx];

          var stepId = kind === "release"
            ? (cleanStr(step.id) || "step-" + idx)
            : (options.goalId || "goal") + "::" + idx;
          var focusKey = kind === "release"
            ? "step-" + stepId
            : "stage-" + (options.goalId || "goal") + "-" + idx;

          var ariaParts = [fullLabel, meta.label];
          if (owner) ariaParts.push("owner " + owner);

          var wpKids = [
            svgEl("circle", { class: "tm-hit", cx: "0", cy: "0", r: "22" })
          ].concat(buildWaypointGlyph(rawStatus, isCurrent, glyphScale));

          var wpG = svgEl(
            "g",
            {
              class: "tm-seg tm-wp tm-wp--" + meta.status + (isCurrent ? " tm-wp--current" : ""),
              transform: "translate(" + p.x.toFixed(1) + "," + p.y.toFixed(1) + ")",
              role: "button",
              tabindex: "0",
              "data-seg": "true",
              "data-focus-key": focusKey,
              "aria-label": ariaParts.join(", ")
            },
            wpKids
          );

          attachTip(wpG, function () {
            if (kind === "release") return releaseStepSpec(step, idx, count, rel);
            var rows = [["Stage", (idx + 1) + " of " + count]];
            if (owner) rows.push(["Owner", owner]);
            var sMs = parseIsoMs(step.since);
            if (sMs !== null) rows.push(["Since", tipWhen(sMs)]);
            return {
              title: fullLabel,
              status: { word: meta.label, status: meta.status, icon: meta.icon },
              rows: rows,
              hint: tapWord() + " to open stage details"
            };
          }, function () {
            openDrawer(kind === "release" ? "step" : "stage", stepId, focusKey);
          });
          wpGroup.appendChild(wpG);

          // Measured paper-pill label alternating above/below with >= 10px clearance from marker & neighbours
          var pillH = 24;
          var pillY = labelAbove
            ? Math.max(4, Math.round(p.y - markerR - 14 - pillH))
            : Math.min(svgH - pillH - 4, Math.round(p.y + markerR + 14));

          var pillRect = svgEl("rect", {
            class: "tr-ledger__pill-bg" + (rawStatus === "done" ? " tr-ledger__pill-bg--done" : ""),
            x: "0",
            y: String(pillY),
            width: "60",
            height: String(pillH),
            rx: "7"
          });
          var lblText = svgEl("text", {
            class: "tr-ledger__svg-label" + (rawStatus === "done" ? " tr-ledger__svg-label--done" : ""),
            x: "0",
            y: String(pillY + 16.5),
            "text-anchor": "middle",
            "font-size": String(fontSize)
          });
          var lblG = svgEl("g", { class: "tr-ledger__lbl-g", "aria-hidden": "true" }, [pillRect, lblText]);
          labelGroup.appendChild(lblG);

          var minLeft = labelAbove ? lastRightAbove + 8 : lastRightBelow + 8;
          var maxRight = w - 4;
          var availW = Math.min(maxPillW, Math.max(48, maxRight - minLeft));
          var textW = fitSvgTextToWidth(lblText, compactLabel, Math.max(30, availW - 14), fontSize);
          var pillW = Math.min(availW, Math.ceil(textW + 14));
          var pillX = Math.round(p.x - pillW / 2);
          if (pillX + pillW > maxRight) pillX = maxRight - pillW;
          if (pillX < minLeft) pillX = minLeft;
          if (labelAbove) lastRightAbove = pillX + pillW;
          else lastRightBelow = pillX + pillW;

          pillRect.setAttribute("x", String(pillX));
          pillRect.setAttribute("width", String(pillW));
          lblText.setAttribute("x", (pillX + pillW / 2).toFixed(1));

          // Delicate 8px leader tick connecting label pill cleanly to waypoint edge
          var stemY1 = labelAbove ? pillY + pillH : pillY;
          var stemY2 = labelAbove ? p.y - markerR - 3 : p.y + markerR + 3;
          stemGroup.appendChild(svgEl("line", {
            class: "tr-ledger__tick",
            x1: p.x.toFixed(1),
            y1: stemY1.toFixed(1),
            x2: p.x.toFixed(1),
            y2: stemY2.toFixed(1)
          }));
        })(rawList[i], i);
      }

      // Draw callout leader stem from active/blocked waypoint straight to the unobstructed dock band & clamp callout inside [0 .. w]
      if (calloutEl && calloutIdx >= 0 && calloutIdx < pts.length) {
        var ap = pts[calloutIdx];
        var stemStart = calloutOnTop ? ap.y - markerR - 4 : ap.y + markerR + 4;
        var stemEnd = calloutOnTop ? 2 : svgH - 2;
        stemGroup.appendChild(
          svgEl("line", {
            class: "tr-ledger__callout-stem",
            "data-status": calloutEl.getAttribute("data-status") || "working",
            x1: ap.x.toFixed(1),
            y1: stemStart.toFixed(1),
            x2: ap.x.toFixed(1),
            y2: stemEnd.toFixed(1)
          }),
          svgEl("circle", {
            class: "tr-ledger__callout-dot",
            "data-status": calloutEl.getAttribute("data-status") || "working",
            cx: ap.x.toFixed(1),
            cy: stemEnd.toFixed(1),
            r: "3.5"
          })
        );

        var estW = calloutHasAction ? 330 : 185;
        var measuredW = calloutEl.offsetWidth || estW;
        var clampedW = Math.min(w, measuredW);
        var leftPx = Math.max(0, Math.min(w - clampedW, Math.round(ap.x - clampedW / 2)));
        calloutEl.style.marginLeft = leftPx + "px";
      }
    } else {
      // ---- PHONE (< 620px): ONE continuous vertical winding serpentine path ----
      var rowStep = 56;
      var pocketExtra = calloutEl ? (calloutHasAction ? 104 : 62) : 0;
      var topPad = 28;
      var yCursor = topPad;
      var ctrlPtsP = [];
      for (var pi = 0; pi < count; pi++) {
        var px = 38 + (pi % 2 === 0 ? -8 : 10);
        ctrlPtsP.push({ x: px, y: yCursor });
        yCursor += rowStep + (pi === calloutIdx ? pocketExtra : 0);
      }
      var svgHp = yCursor - rowStep + 34;
      var pathDp = count === 1
        ? "M " + ctrlPtsP[0].x + " " + (ctrlPtsP[0].y - 10) + " L " + ctrlPtsP[0].x + " " + (ctrlPtsP[0].y + 10)
        : makeSmoothCurvePath(ctrlPtsP);

      var guideP = svgEl("path", { class: "tr-ledger__guide", d: pathDp, "aria-hidden": "true" });
      var haloP = svgEl("path", { class: "tr-ledger__track-halo", d: pathDp, "aria-hidden": "true" });
      var aheadP = svgEl("path", { class: "tr-ledger__track-ahead", d: pathDp, "aria-hidden": "true" });
      var doneP = svgEl("path", { class: "tr-ledger__track-done", d: pathDp, "aria-hidden": "true" });
      var wpGroupP = svgEl("g", { class: "tr-ledger__wps" });
      var lblGroupP = svgEl("g", { class: "tr-ledger__labels" });

      var svgP = svgEl(
        "svg",
        {
          class: "tr-ledger__svg tr-ledger__svg--phone",
          viewBox: "0 0 " + w + " " + svgHp,
          width: String(w),
          height: String(svgHp),
          role: "img",
          "aria-label": options.lineLabel ? options.lineLabel + " trail" : "Release trail"
        },
        [guideP, haloP, aheadP, doneP, wpGroupP, lblGroupP]
      );

      wrap.appendChild(svgP);

      var totalLenP = 0;
      if (typeof guideP.getTotalLength === "function") {
        try { totalLenP = guideP.getTotalLength(); } catch (_e) { totalLenP = 0; }
      }
      if (firstNotDoneIdx === 0) {
        doneP.setAttribute("stroke-opacity", "0");
      } else if (firstNotDoneIdx > 0 && count > 1) {
        var endFracP = firstNotDoneIdx / (count - 1);
        var doneSamplesP = [];
        for (var sp = 0; sp <= 28; sp++) {
          doneSamplesP.push(evalSmoothCurve(ctrlPtsP, (sp / 28) * endFracP));
        }
        doneP.setAttribute("d", "M " + doneSamplesP.map(function (ptp) { return ptp.x.toFixed(1) + " " + ptp.y.toFixed(1); }).join(" L "));
      }

      var lblX = 78;
      var maxLblWp = Math.max(120, w - lblX - 8);
      for (var j = 0; j < count; j++) {
        (function (step, idx) {
          var rawStatus = typeof step.status === "string" ? step.status : "unknown";
          var meta = getFlowStatusMeta(rawStatus);
          var fullLabel = cleanStr(step.label) || "Not reported";
          var compactLabel = shortStepLabel(fullLabel, 4);
          var owner = cleanStr(step.owner);
          var isCurrent = idx === firstNotDoneIdx || idx === calloutIdx;
          var p = ctrlPtsP[idx];

          var stepId = kind === "release"
            ? (cleanStr(step.id) || "step-" + idx)
            : (options.goalId || "goal") + "::" + idx;
          var focusKey = kind === "release"
            ? "step-" + stepId
            : "stage-" + (options.goalId || "goal") + "-" + idx;

          var wpG = svgEl(
            "g",
            {
              class: "tm-seg tm-wp tm-wp--" + meta.status + (isCurrent ? " tm-wp--current" : ""),
              transform: "translate(" + p.x.toFixed(1) + "," + p.y.toFixed(1) + ")",
              role: "button",
              tabindex: "0",
              "data-seg": "true",
              "data-focus-key": focusKey,
              "aria-label": fullLabel + ", " + meta.label + (owner ? ", owner " + owner : "")
            },
            [svgEl("circle", { class: "tm-hit", cx: "0", cy: "0", r: "22" })].concat(buildWaypointGlyph(rawStatus, isCurrent, 1.05))
          );
          attachTip(wpG, function () { return releaseStepSpec(step, idx, count, rel); }, function () {
            openDrawer("step", stepId, focusKey);
          });
          wpGroupP.appendChild(wpG);

          var tEl = svgEl("text", {
            class: "tr-ledger__svg-label tr-ledger__svg-label--phone" + (rawStatus === "done" ? " tr-ledger__svg-label--done" : ""),
            x: String(lblX),
            y: (p.y + 5).toFixed(1),
            "font-size": "14"
          });
          lblGroupP.appendChild(tEl);
          fitSvgTextToWidth(tEl, compactLabel, maxLblWp, 14);
        })(rawList[j], j);
      }

      if (calloutEl && calloutIdx >= 0 && calloutIdx < ctrlPtsP.length) {
        var apP = ctrlPtsP[calloutIdx];
        calloutEl.style.marginLeft = "0px";
        calloutEl.classList.remove("tr-ledger__callout--above", "tr-ledger__callout--below");
        calloutEl.classList.add("tr-ledger__callout--phone");
        calloutEl.style.top = Math.round(apP.y + 18) + "px";
        wrap.appendChild(calloutEl);
      }
    }

    if (prevFk) {
      var again = findByFocusKey(prevFk);
      if (again && typeof again.focus === "function") again.focus({ preventScroll: true });
    }
  }

  wrap._mountLedger = mountLedger;
  return wrap;
}

/* --------------------------------------------------------------------------
   Section: Next Release
   -------------------------------------------------------------------------- */

function getReleaseRunActionLinks() {
  var S = getLegacy();
  var B = getBoard();
  var run = S && isPlainObject(S.releaseRun) ? S.releaseRun : null;
  if (!run) return [];
  var r = B && isPlainObject(B.release) ? B.release : null;
  var isCurrent = r && r.currentRunId != null && run.id === r.currentRunId;
  var links = [];
  var runUrl = safeHttpUrl(run.url);
  var clUrl = safeHttpUrl(run.changelog);
  if (isCurrent && run.status === "waiting" && runUrl) {
    links.push({ label: "Approve on GitHub", url: runUrl, primary: true });
  }
  if (runUrl) links.push({ label: "Workflow run", url: runUrl, primary: false });
  if (clUrl) links.push({ label: "Changelog", url: clUrl, primary: false });
  return links;
}

function renderRelease() {
  var flow = appState.flow;
  var section = document.getElementById("release-section");
  if (!section) return;
  clearNode(section);

  if (!flow || !isPlainObject(flow.release)) {
    section.appendChild(
      el("div", { className: "flow-sec-head" }, [
        el("div", { className: "flow-sec-head__left" }, [
          el("h2", { className: "flow-sec-title", id: "release-heading" }, [
            svgIcon("ob-ic-sec-release", "flow-sec-title__icon"),
            el("span", { text: "Next release" })
          ]),
          el("span", { className: "syn-sec-summary", text: "Not reported" })
        ])
      ])
    );
    section.appendChild(makeUnreported("Release status not reported."));
    return;
  }

  var rel = flow.release;
  var relMeta = getReleaseStatusMeta(rel.status);
  var hasSteps = Array.isArray(rel.steps);
  var steps = hasSteps ? rel.steps.filter(isPlainObject) : [];
  var doneCount = 0;
  var firstNotDoneIdx = -1;
  for (var i = 0; i < steps.length; i++) {
    if (steps[i].status === "done") doneCount++;
    else if (firstNotDoneIdx === -1) firstNotDoneIdx = i;
  }

  var progressPhrase = hasSteps
    ? steps.length === 0
      ? "0"
      : doneCount + "/" + steps.length
    : "—";

  var headRow = el("div", { className: "flow-sec-head" }, [
    el("div", { className: "flow-sec-head__left" }, [
      el("h2", { className: "flow-sec-title", id: "release-heading" }, [
        svgIcon("ob-ic-sec-release", "flow-sec-title__icon"),
        el("span", { text: "Next release" })
      ]),
      makePill(relMeta, false),
      el("span", { className: "syn-sec-summary tr-release-ratio", text: progressPhrase })
    ])
  ]);

  section.appendChild(headRow);

  // Build hand-lettered "Waits on ..." callout tag attached directly to the active/blocked waypoint
  var relNow = rel.now === undefined ? deriveReleaseNow(steps) : isPlainObject(rel.now) ? rel.now : null;
  var approvedViaNow = false;
  var calloutEl = null;
  var calloutIdx = -1;

  if (steps.length > 0) {
    var lineWho = relNow ? cleanStr(relNow.who) : null;
    var shortLineText;
    var lineMeta;
    if (!relNow) {
      shortLineText = "All steps done";
      lineMeta = { status: "done", icon: "ob-ic-done", label: "Done" };
    } else if (relNow.waitingOn === "you") {
      shortLineText = "Waits on you";
      lineMeta = { status: "waiting-you", icon: "ob-ic-waiting-you", label: "Needs you" };
    } else if (relNow.waitingOn === "stuck") {
      shortLineText = lineWho ? "Blocked · " + lineWho : "Release blocked";
      lineMeta = { status: "blocked", icon: "ob-ic-blocked", label: "Blocked" };
    } else {
      shortLineText = lineWho ? "Waits on " + lineWho : "In progress";
      lineMeta = { status: "working", icon: "ob-ic-working", label: "In progress" };
    }

    // Locate the target waypoint for the pinned callout tag
    if (relNow && cleanStr(relNow.stepId)) {
      var targetStepId = cleanStr(relNow.stepId);
      for (var si = 0; si < steps.length; si++) {
        if (cleanStr(steps[si].id) === targetStepId) {
          calloutIdx = si;
          break;
        }
      }
    }
    if (calloutIdx === -1) {
      calloutIdx = firstNotDoneIdx >= 0 ? firstNotDoneIdx : steps.length - 1;
    }

    var lineStatusBtn = el("button", {
      type: "button",
      className: "terrain-release-line__pill",
      "data-status": lineMeta.status,
      "data-seg": "true",
      "data-focus-key": "release-now-line",
      "aria-label": shortLineText + (relNow && relNow.step ? ": " + relNow.step : "") + ". Open step details"
    }, [
      svgIcon(lineMeta.icon, "ob-icon--sm"),
      el("span", { className: "terrain-release-line__text", text: shortLineText })
    ]);

    attachTip(lineStatusBtn, function () {
      return releaseNowTipSpec(relNow, rel, steps, doneCount, relMeta.label);
    }, function () {
      if (relNow && cleanStr(relNow.stepId)) {
        openDrawer("step", cleanStr(relNow.stepId), "release-now-line");
      } else {
        openDrawer("release", null, "release-now-line");
      }
    });

    var calloutKids = [lineStatusBtn];
    if (relNow && relNow.waitingOn === "you") {
      var nowAct = isPlainObject(relNow.action) ? relNow.action : null;
      var nowUrl = nowAct ? safeHttpUrl(nowAct.url) : null;
      if (nowUrl) {
        approvedViaNow = true;
        calloutKids.push(
          el("a", {
            className: "ob-btn ob-btn--primary ob-btn--sm terrain-release-line__act",
            href: nowUrl,
            target: "_blank",
            rel: "noopener noreferrer",
            "data-focus-key": "release-now-action"
          }, [
            el("span", { text: (nowAct && cleanStr(nowAct.label)) || "Approve on GitHub" }),
            svgIcon("ob-ic-link", "ob-icon--sm")
          ])
        );
      }
    }

    calloutEl = el(
      "div",
      {
        className: "tr-ledger__callout terrain-release-line",
        "data-who": relNow ? relNow.waitingOn : "done",
        "data-status": lineMeta.status
      },
      calloutKids
    );
  }

  var bodyContent;
  if (!hasSteps) {
    bodyContent = makeUnreported("Release steps unavailable");
  } else if (steps.length === 0) {
    bodyContent = makeEmpty("No release steps");
  } else {
    bodyContent = renderLine(steps, {
      kind: "release",
      hideDoneAge: true,
      lineLabel: "Next release",
      calloutEl: calloutEl,
      calloutIdx: calloutIdx,
      calloutHasAction: approvedViaNow
    });
  }
  section.appendChild(bodyContent);
  if (bodyContent && typeof bodyContent._mountLedger === "function") {
    bodyContent._mountLedger(false);
  }

  // Small hand-cut paper end tags at trailhead (left) and summit (right)
  var leftTags = [buildLastShippedFooter(rel.lastShipped)];
  var rightTags = [buildEtaFooter(rel.eta)];
  var runLinks = getReleaseRunActionLinks().filter(function (l) {
    return !(approvedViaNow && l.primary);
  });
  for (var rl = 0; rl < runLinks.length; rl++) {
    var rLink = runLinks[rl];
    rightTags.push(
      el("a", {
        className: rLink.primary ? "ob-btn ob-btn--primary ob-btn--sm" : "tr-end-tag tr-end-tag--link",
        href: rLink.url,
        target: "_blank",
        rel: "noopener noreferrer",
        text: rLink.label
      })
    );
  }
  rightTags.push(
    el("button", {
      type: "button",
      className: "tr-end-tag tr-end-tag--btn",
      "data-focus-key": "release-details-btn",
      onClick: function () { openDrawer("release", null, "release-details-btn"); }
    }, [
      el("span", { text: "Release details" }),
      svgIcon("ob-ic-chevron", "ob-icon--sm")
    ])
  );

  section.appendChild(
    el("footer", { className: "flow-release__foot tr-release-ends" }, [
      el("div", { className: "tr-release-ends__group" }, leftTags),
      el("div", { className: "tr-release-ends__group tr-release-ends__group--right" }, rightTags)
    ])
  );
}

function buildLastShippedFooter(ls) {
  if (!isPlainObject(ls)) {
    return el("span", { className: "flow-release__foot-item tr-end-tag" }, [
      "Last shipped: ",
      makeInlineUnreported()
    ]);
  }
  var atMs = parseIsoMs(ls.at);
  var dateStr = atMs !== null ? fmtParisDate(atMs) : null;
  var pin = cleanStr(ls.pin);
  var pinShort = pin ? pin.slice(0, 8) : null;
  var url = safeHttpUrl(ls.url);
  var ageEl = makeTimeEl(ls.at, { align: "start", suffix: " ago" });

  var parts = [];
  if (dateStr) parts.push(dateStr);
  if (pinShort) {
    if (parts.length > 0) parts.push(" · ");
    if (url) {
      parts.push(
        el("a", {
          className: "ob-chip ob-chip--link",
          href: url,
          target: "_blank",
          rel: "noopener noreferrer",
          text: pinShort
        })
      );
    } else {
      parts.push(el("code", { text: pinShort }));
    }
  }
  if (ageEl) {
    if (parts.length > 0) parts.push(" · ");
    parts.push(ageEl);
  }

  if (parts.length === 0) {
    return el("span", { className: "flow-release__foot-item tr-end-tag" }, [
      "Last shipped: ",
      makeInlineUnreported()
    ]);
  }

  return el("span", { className: "flow-release__foot-item tr-end-tag" }, ["Last shipped ", parts]);
}

function buildEtaFooter(eta) {
  var text = cleanStr(eta);
  return el("span", { className: "flow-release__foot-item tr-end-tag" }, [
    "ETA: ",
    text ? text : makeInlineUnreported()
  ]);
}

/* --------------------------------------------------------------------------
   Section: Active Goals (icon-only dot + title + mini progress when collapsed)
   -------------------------------------------------------------------------- */

function buildDependencyRow(dep) {
  var fromUrl = itemGithubUrl(dep.fromNumber);
  var toUrl = itemGithubUrl(dep.toNumber);

  var children = [];
  if (dep.fromNumber != null) {
    var fromNumText = "#" + dep.fromNumber;
    children.push(
      fromUrl
        ? el("a", { className: "ob-chip ob-chip--link", href: fromUrl, target: "_blank", rel: "noopener noreferrer", text: fromNumText })
        : el("span", { className: "ob-chip ob-chip--mono", text: fromNumText })
    );
    if (dep.fromLane) children.push(el("span", { className: "ob-lane", text: dep.fromLane }));
  } else if (dep.fromRaw) {
    children.push(el("span", { className: "ob-chip ob-chip--mono", text: dep.fromRaw }));
  }

  children.push(el("span", { text: "waits on" }));

  if (dep.toNumber != null) {
    var toNumText = "#" + dep.toNumber;
    children.push(
      toUrl
        ? el("a", { className: "ob-chip ob-chip--link", href: toUrl, target: "_blank", rel: "noopener noreferrer", text: toNumText })
        : el("span", { className: "ob-chip ob-chip--mono", text: toNumText })
    );
    if (dep.toLane) children.push(el("span", { className: "ob-lane", text: dep.toLane }));
  } else if (dep.toLane) {
    children.push(el("span", { className: "ob-lane", text: dep.toLane }));
  } else if (dep.toRaw) {
    children.push(el("span", { className: "ob-chip ob-chip--mono", text: dep.toRaw }));
  }

  if (dep.reason) {
    children.push(el("span", { className: "flow-muted", text: "· " + cleanTokens(dep.reason) }));
  }
  if (dep.source === "inferred") {
    children.push(el("span", { className: "ob-chip", text: "inferred" }));
  }
  return el("li", { className: "flow-deps-row" }, children);
}

function getSafeLinks(rawLinks) {
  if (!Array.isArray(rawLinks)) return [];
  var out = [];
  for (var i = 0; i < rawLinks.length; i++) {
    var l = rawLinks[i];
    if (!isPlainObject(l)) continue;
    var url = safeHttpUrl(l.url);
    if (!url) continue;
    out.push({ label: cleanStr(l.label) || url, url: url });
  }
  return out;
}

function findLaneIdByOwner(owner) {
  var key = cleanStr(owner);
  if (!key) return null;
  var low = key.toLowerCase();
  var lists = [getFlowLanes(), getRawLanes(), getBoardLanes()];
  for (var li = 0; li < lists.length; li++) {
    var list = lists[li];
    for (var i = 0; i < list.length; i++) {
      var l = list[i];
      if (!l) continue;
      var id = cleanStr(l.id);
      var name = cleanStr(l.name);
      if ((id && id.toLowerCase() === low) || (name && name.toLowerCase() === low)) {
        return id || name;
      }
    }
  }
  return null;
}

/** Hand-drawn terraced hillside field + draining stone reservoir with sluice gate & water ripples. */
function buildBacklogReservoirSvg(done, total, pct, known, daysText) {
  var w = 480;
  var h = 114;
  var drainedFrac = known && total > 0 ? Math.max(0, Math.min(1, done / total)) : 0;
  var leftFrac = 1 - drainedFrac;
  // Reservoir basin walls: top y=24, floor y=94
  var waterY = 26 + drainedFrac * 66;
  var clipId = "tr-basin-clip";

  var basinWallD =
    "M 64 24 C 76 48, 86 72, 98 94 Q 198 97 298 94 C 310 72, 320 48, 330 24 Z";

  var kids = [
    svgEl("title", { text: known ? "Backlog drain terraced reservoir: " + done + " of " + total + " done (" + pct + "% drained)" : "Backlog drain reservoir: count unavailable" }),
    svgEl("defs", null, [
      svgEl("clipPath", { id: clipId }, [svgEl("path", { d: basinWallD })])
    ]),
    // Background 5 stepped hillside terraces climbing up both flanks behind the reservoir
    svgEl("path", { class: "tr-basin__tier tr-basin__tier--1", d: "M 4 28 Q 42 22 72 26 L 326 24 Q 388 12 476 16 L 476 108 Q 240 112 4 108 Z" }),
    svgEl("path", { class: "tr-basin__tier tr-basin__tier--2", d: "M 4 44 Q 46 39 78 42 L 320 40 Q 394 29 476 34 L 476 108 Q 240 112 4 108 Z" }),
    svgEl("path", { class: "tr-basin__tier tr-basin__tier--3", d: "M 4 61 Q 48 56 84 60 L 314 58 Q 396 47 476 52 L 476 108 Q 240 112 4 108 Z" }),
    svgEl("path", { class: "tr-basin__tier tr-basin__tier--4", d: "M 4 78 Q 52 74 90 77 L 306 76 Q 398 67 476 72 L 476 108 Q 240 112 4 108 Z" }),
    svgEl("path", { class: "tr-basin__tier tr-basin__tier--5", d: "M 4 95 Q 112 91 198 96 Q 340 99 476 91 L 476 108 Q 240 112 4 108 Z" }),
    // Hand-drawn wobbly stone terrace rims
    svgEl("path", { class: "tr-basin__rim", d: "M 6 28 Q 42 22 68 26 M 332 24 Q 394 12 474 16" }),
    svgEl("path", { class: "tr-basin__rim", d: "M 6 44 Q 46 39 76 42 M 322 40 Q 396 29 474 34" }),
    svgEl("path", { class: "tr-basin__rim", d: "M 6 61 Q 48 56 84 60 M 314 58 Q 398 47 474 52" }),
    svgEl("path", { class: "tr-basin__rim", d: "M 6 78 Q 52 74 90 77 M 306 76 Q 398 67 474 72" }),
    // Tiny cultivated grass/reed tufts along the terraces
    svgEl("path", { class: "tr-basin__reed", d: "M 24 25 Q 22 17 19 14 M 27 25 Q 29 18 32 15 M 406 16 Q 405 9 402 6 M 410 16 Q 412 10 415 7 M 446 32 Q 445 25 442 23 M 450 32 Q 453 26 455 24 M 36 59 Q 34 52 31 50 M 39 59 Q 41 53 44 51" }),
    // Carved stone basin interior (drained earthen bed)
    svgEl("path", { class: "tr-basin__bed", d: basinWallD }),
    // Subtle high-water mark lines inside drained upper basin
    svgEl("path", { class: "tr-basin__step", d: "M 74 42 Q 198 40 322 42" }),
    svgEl("path", { class: "tr-basin__step", d: "M 82 60 Q 198 58 314 60" }),
    svgEl("path", { class: "tr-basin__step", d: "M 90 78 Q 198 76 306 78" })
  ];

  // Remaining water inside the clipped basin (water level falls as items drain)
  if (known && leftFrac > 0.01) {
    var waterBodyD =
      "M 56 " + waterY.toFixed(1) +
      " Q 112 " + (waterY - 3.5).toFixed(1) + " 168 " + waterY.toFixed(1) +
      " T 280 " + waterY.toFixed(1) +
      " T 340 " + waterY.toFixed(1) +
      " L 340 102 L 56 102 Z";
    var crestD =
      "M 60 " + waterY.toFixed(1) +
      " Q 112 " + (waterY - 3.5).toFixed(1) + " 168 " + waterY.toFixed(1) +
      " T 280 " + waterY.toFixed(1) +
      " T 336 " + waterY.toFixed(1);

    var waterGroupKids = [
      svgEl("path", { class: "tr-basin__water", d: waterBodyD }),
      svgEl("path", { class: "tr-basin__crest", d: crestD })
    ];
    // Gentle ripples inside the water column
    if (94 - waterY > 14) {
      var r1Y = waterY + (94 - waterY) * 0.34;
      waterGroupKids.push(svgEl("path", { class: "tr-basin__ripple", d: "M 118 " + r1Y.toFixed(1) + " Q 146 " + (r1Y - 2).toFixed(1) + " 174 " + r1Y.toFixed(1) + " M 212 " + (r1Y + 2).toFixed(1) + " Q 238 " + r1Y.toFixed(1) + " 266 " + (r1Y + 2).toFixed(1) }));
    }
    if (94 - waterY > 28) {
      var r2Y = waterY + (94 - waterY) * 0.68;
      waterGroupKids.push(svgEl("path", { class: "tr-basin__ripple", d: "M 142 " + r2Y.toFixed(1) + " Q 186 " + (r2Y - 2).toFixed(1) + " 230 " + r2Y.toFixed(1) }));
    }
    kids.push(svgEl("g", { "clip-path": "url(#" + clipId + ")" }, waterGroupKids));
  } else if (!known) {
    kids.push(svgEl("line", { class: "tr-basin__unknown", x1: "84", y1: "58", x2: "312", y2: "58" }));
  }

  // Stone reservoir coping outline
  kids.push(svgEl("path", { class: "tr-basin__wall", d: basinWallD }));

  // Tiny sluice gate & outflow channel on the right embankment
  var sluiceY = Math.min(82, Math.max(36, Math.round(waterY + 4)));
  var sluiceKids = [
    svgEl("rect", { class: "tr-basin__sluice-frame", x: "316", y: String(sluiceY - 12), width: "16", height: "20", rx: "2" }),
    svgEl("line", { class: "tr-basin__sluice-bar", x1: "324", y1: String(sluiceY - 18), x2: "324", y2: String(sluiceY + 4) }),
    svgEl("circle", { class: "tr-basin__sluice-wheel", cx: "324", cy: String(sluiceY - 18), r: "4" })
  ];
  if (known && done > 0) {
    sluiceKids.push(
      svgEl("path", {
        class: "tr-basin__outflow",
        d: "M 332 " + (sluiceY + 2) + " C 352 " + (sluiceY + 2) + ", 364 " + (sluiceY + 12) + ", 392 " + Math.min(98, sluiceY + 14) + " T 456 " + Math.min(100, sluiceY + 18)
      })
    );
  }
  kids.push(svgEl("g", { class: "tr-basin__sluice", "aria-hidden": "true" }, sluiceKids));

  var attrs = {
    class: "tr-basin__svg",
    viewBox: "0 0 " + w + " " + h,
    role: "progressbar",
    tabindex: "0",
    "data-seg": "true",
    "data-focus-key": "backlog-reservoir",
    "aria-label": known
      ? "Backlog drain reservoir: " + done + " of " + total + " done, " + (total - done) + " left" + (daysText ? ", " + daysText : "")
      : "Backlog drain reservoir: count unavailable",
    "aria-valuemin": "0",
    "aria-valuemax": known ? String(total) : "100"
  };
  if (known) {
    attrs["aria-valuenow"] = String(done);
    attrs["aria-valuetext"] = done + " of " + total + " done (" + pct + "%)";
  }

  var svg = svgEl("svg", attrs, kids);
  attachTip(svg, function () {
    var rows = [];
    if (known) {
      rows.push(["Drained", done + " of " + total + " (" + pct + "%)"]);
      rows.push(["Remaining", String(total - done)]);
    }
    if (daysText) rows.push(["Window", daysText]);
    return {
      title: "Backlog drain",
      status: { word: known ? pct + "% drained" : "Temporary", status: "working", icon: "ob-ic-working" },
      rows: rows,
      lines: ["Temporary drain goal through 22 Dec. The water level falls through the sluice as items close."]
    };
  }, null);
  return svg;
}

/** The temporary "Backlog drain" goal card: hand-drawn terraced reservoir, count left, days to 22 Dec, tracker link. */
function buildBacklogGoalCard() {
  var b = appState.flow && isPlainObject(appState.flow.backlog) ? appState.flow.backlog : null;
  if (!b) return null;
  var url = safeHttpUrl(b.url);
  var known = typeof b.done === "number" && typeof b.total === "number" && b.total >= 0;
  var pct = known && b.total > 0 ? Math.round((b.done / b.total) * 100) : 0;
  var endMs = parseIsoMs(b.endsAt);
  var daysText = "";
  var shortWindow = "";
  if (endMs !== null) {
    var leftMs = endMs - getClockNowMs();
    if (leftMs <= 0) {
      daysText = "past the deadline (" + fmtParisShortAbs(endMs - 60000) + " Paris)";
      shortWindow = "past deadline";
    } else {
      var dd = Math.floor(leftMs / 86400000);
      var hh = Math.floor((leftMs % 86400000) / 3600000);
      var mm = Math.floor((leftMs % 3600000) / 60000);
      var span = dd > 0 ? dd + (dd === 1 ? " day " : " days ") + hh + " h" : hh > 0 ? hh + " h " + mm + " min" : mm + " min";
      daysText = span + " left, until " + fmtParisShortAbs(endMs - 60000) + " Paris";
      shortWindow = dd > 0 ? dd + "d left" : span + " left";
    }
  }
  var number = typeof b.number === "number" ? b.number : null;
  var facts = [];
  if (known) facts.push((b.total - b.done) + " left");
  if (shortWindow) facts.push(shortWindow);

  var kids = [
    el("div", { className: "syn-goal__head" }, [
      el("div", { className: "terrain-goal__title-wrap" }, [
        el("h3", { className: "syn-goal__title", text: "Backlog drain" }),
        el("span", { className: "cp-backlog__facts", text: facts.length > 0 ? facts.join(" · ") : "Tracker count unavailable" })
      ]),
      el("span", { className: "terrain-goal__ratio", text: known ? b.done + "/" + b.total : "—" })
    ]),
    el("div", { className: "tr-basin", "data-tip-root": "true" }, [
      buildBacklogReservoirSvg(known ? b.done : 0, known ? b.total : 0, pct, known, daysText)
    ])
  ];
  if (url) {
    kids.push(
      el("div", { className: "flow-drawer__actions" }, [
        el("a", {
          className: "ob-btn ob-btn--secondary ob-btn--sm",
          href: url,
          target: "_blank",
          rel: "noopener noreferrer",
          "data-focus-key": "backlog-tracker"
        }, [el("span", { text: number !== null ? "Tracker #" + number : "Open tracker" }), svgIcon("ob-ic-link", "ob-icon--sm")])
      ])
    );
  }
  return el("article", { className: "syn-goal terrain-goal cp-backlog", id: "goal-card-backlog", tabindex: "-1", "data-status": "working" }, kids);
}

/** Miniature hand-cut watercolour landscape + winding inline SVG trail per Goal card (irregular clipped outline & undulating ground). */
function buildGoalMiniTrailSvg(stages, gid, goalTitle, seedIdx, goalStatus) {
  var seed = seedIdx || 0;
  var w = 360;
  var h = seed % 3 === 0 ? 118 : seed % 3 === 1 ? 96 : 108;
  var n = stages.length;
  var stKey = goalStatus || "working";
  var safeClipId = "tr-gclip-" + String(gid || seed).replace(/[^a-zA-Z0-9_-]/g, "") + "-" + seed;
  var firstNotDoneIdx = -1;
  for (var f = 0; f < n; f++) {
    if (stages[f].status !== "done") {
      firstNotDoneIdx = f;
      break;
    }
  }

  var flip = seed % 2 === 1;
  // Irregular hand-cut map vignette silhouette with undulating lower ground edge (never a hard rectangle)
  var topY1 = 8 + (seed % 3);
  var topY2 = 6 + ((seed + 1) % 3);
  var botBase = h - 10;
  var b1 = botBase + (flip ? 4 : -4);
  var b2 = botBase + (flip ? -5 : 5);
  var b3 = botBase + (flip ? 3 : -3);
  var frameD =
    "M 18 " + topY1 +
    " C 96 " + (topY2 - 3) + ", 192 " + (topY1 + 4) + ", 274 " + topY2 +
    " C 316 " + (topY2 - 1) + ", 346 " + (topY1 + 2) + ", 352 18" +
    " C 357 " + Math.round(h * 0.44) + ", 354 " + Math.round(h * 0.72) + ", 346 " + (botBase - 4) +
    " C 318 " + b3 + ", 256 " + b2 + ", 188 " + b1 +
    " C 118 " + b2 + ", 54 " + b3 + ", 14 " + (botBase - 3) +
    " C 5 " + Math.round(h * 0.68) + ", 4 " + Math.round(h * 0.36) + ", 10 18" +
    " C 12 12, 14 " + topY1 + ", 18 " + topY1 + " Z";

  var yHi = Math.round(h * 0.30);
  var yLo = Math.round(h * 0.67);
  var pts = flip
    ? [{ x: 34, y: yHi + 6 }, { x: 128, y: yLo }, { x: 232, y: yHi }, { x: 326, y: yLo - 8 }]
    : [{ x: 34, y: yLo - 4 }, { x: 124, y: yHi }, { x: 236, y: yLo + 2 }, { x: 326, y: yHi + 6 }];
  var pathD = makeSmoothCurvePath(pts);

  // Two overlapping organic watercolour hill washes + soft ground tint clipped inside the irregular silhouette
  var hill1D = flip
    ? "M -12 " + (h + 10) + " L -12 " + Math.round(h * 0.56) + " C 62 " + Math.round(h * 0.14) + ", 148 " + Math.round(h * 0.22) + ", 218 " + Math.round(h * 0.48) + " C 276 " + Math.round(h * 0.68) + ", 324 " + Math.round(h * 0.32) + ", 372 " + Math.round(h * 0.42) + " L 372 " + (h + 10) + " Z"
    : "M -12 " + (h + 10) + " L -12 " + Math.round(h * 0.46) + " C 58 " + Math.round(h * 0.62) + ", 138 " + Math.round(h * 0.16) + ", 228 " + Math.round(h * 0.24) + " C 288 " + Math.round(h * 0.30) + ", 330 " + Math.round(h * 0.56) + ", 372 " + Math.round(h * 0.46) + " L 372 " + (h + 10) + " Z";
  var hill2D = flip
    ? "M -12 " + (h + 10) + " L -12 " + Math.round(h * 0.72) + " C 78 " + Math.round(h * 0.50) + ", 164 " + Math.round(h * 0.74) + ", 248 " + Math.round(h * 0.40) + " C 304 " + Math.round(h * 0.18) + ", 340 " + Math.round(h * 0.34) + ", 372 " + Math.round(h * 0.52) + " L 372 " + (h + 10) + " Z"
    : "M -12 " + (h + 10) + " L -12 " + Math.round(h * 0.66) + " C 64 " + Math.round(h * 0.34) + ", 150 " + Math.round(h * 0.60) + ", 238 " + Math.round(h * 0.68) + " C 296 " + Math.round(h * 0.74) + ", 334 " + Math.round(h * 0.40) + ", 372 " + Math.round(h * 0.60) + " L 372 " + (h + 10) + " Z";

  var pineX = flip ? 72 : 288;
  var pineY = flip ? Math.round(h * 0.28) : Math.round(h * 0.25);
  var pineTuft = svgEl("g", { class: "tr-goal-wc__pines", "aria-hidden": "true" }, [
    svgEl("polygon", { points: pineX + "," + (pineY - 9) + " " + (pineX - 4) + "," + (pineY + 1) + " " + (pineX + 4) + "," + (pineY + 1) }),
    svgEl("polygon", { points: (pineX + 7) + "," + (pineY - 6) + " " + (pineX + 4) + "," + (pineY + 2) + " " + (pineX + 10) + "," + (pineY + 2) })
  ]);

  var landscapeGroup = svgEl("g", { "clip-path": "url(#" + safeClipId + ")", "aria-hidden": "true" }, [
    svgEl("rect", { class: "tr-goal-wc__paper", x: "0", y: "0", width: String(w), height: String(h) }),
    svgEl("path", { class: "tr-goal-wc__wash1", d: hill1D }),
    svgEl("path", { class: "tr-goal-wc__wash2", d: hill2D, transform: "translate(3, 2)" }),
    svgEl("path", { class: "tr-goal-wc__contour", d: makeBlobContourPath(flip ? 118 : 232, Math.round(h * 0.56), 92, Math.round(h * 0.28), 1.4 + seed * 0.7, 14) }),
    svgEl("path", { class: "tr-goal-wc__contour tr-goal-wc__contour--inner", d: makeBlobContourPath(flip ? 118 : 232, Math.round(h * 0.56), 52, Math.round(h * 0.16), 1.8 + seed * 0.7, 12) }),
    svgEl("path", { class: "tr-goal-wc__contour", d: makeBlobContourPath(flip ? 272 : 88, Math.round(h * 0.44), 66, Math.round(h * 0.22), 3.1 + seed * 0.5, 12) }),
    pineTuft
  ]);

  var kids = [
    svgEl("title", { text: goalTitle + " trail: " + n + (n === 1 ? " stage" : " stages") }),
    svgEl("defs", null, [
      svgEl("clipPath", { id: safeClipId }, [svgEl("path", { d: frameD })])
    ]),
    landscapeGroup,
    svgEl("path", { class: "tr-goal-wc__frame", d: frameD, "aria-hidden": "true" }),
    svgEl("path", { class: "tm-trail-ahead tm-trail-ahead--mini", d: pathD })
  ];

  // Sample exact points ON makeSmoothCurvePath(pts) so the trail passes dead-center through every stage marker
  var segSamples = [];
  for (var s = 0; s < n; s++) {
    var frac = n === 1 ? 0.5 : 0.04 + (s / (n - 1)) * 0.92;
    segSamples.push({ frac: frac, pt: evalSmoothCurve(pts, frac) });
  }

  var doneEndIdx = firstNotDoneIdx === -1 ? n - 1 : firstNotDoneIdx - 1;
  if (doneEndIdx >= 0) {
    var endFrac = firstNotDoneIdx === -1 ? 1 : segSamples[Math.min(n - 1, doneEndIdx + 1)].frac;
    var doneSamples = [];
    for (var k = 0; k <= 24; k++) {
      doneSamples.push(evalSmoothCurve(pts, (k / 24) * endFrac));
    }
    var donePoly = "M " + doneSamples.map(function (dp) { return dp.x.toFixed(1) + " " + dp.y.toFixed(1); }).join(" L ");
    kids.push(svgEl("path", { class: "tm-trail-done tm-trail-done--mini", d: donePoly }));
  }

  for (var i = 0; i < n; i++) {
    (function (st, idx) {
      var status = typeof st.status === "string" ? st.status : "unknown";
      var meta = getFlowStatusMeta(status);
      var label = cleanStr(st.label) || "Stage";
      if (n > 1 && idx === n - 1 && label === cleanStr(goalTitle)) label = "Goal reached";
      var owner = cleanStr(st.owner);
      var pt = segSamples[idx].pt;
      var stageKey = gid + "::" + idx;
      var focusKey = "goal-wp-" + gid + "-" + idx;
      var isCurrent = idx === firstNotDoneIdx;

      var wpKids = [
        svgEl("circle", { class: "tm-hit", cx: "0", cy: "0", r: "20" })
      ].concat(buildWaypointGlyph(status, isCurrent, 1.05));

      var wpG = svgEl(
        "g",
        {
          class: "tm-seg tm-wp tm-wp--" + meta.status,
          transform: "translate(" + pt.x.toFixed(1) + "," + pt.y.toFixed(1) + ")",
          role: "button",
          tabindex: "0",
          "data-seg": "true",
          "data-focus-key": focusKey,
          "aria-label": "Stage " + (idx + 1) + " of " + n + ": " + label + ", " + meta.label + (owner ? ", owner " + owner : "") + ". Open stage details"
        },
        wpKids
      );

      attachTip(wpG, function () {
        var rows = [["Stage", (idx + 1) + " of " + n]];
        if (owner) rows.push(["Owner", owner]);
        var sMs = parseIsoMs(st.since);
        if (sMs !== null) rows.push(["Since", tipWhen(sMs)]);
        return {
          title: label,
          status: { word: meta.label, status: meta.status, icon: meta.icon },
          rows: rows,
          hint: tapWord() + " to open stage details"
        };
      }, function () { openDrawer("stage", stageKey, focusKey); });

      kids.push(wpG);
    })(stages[i], i);
  }

  return svgEl("svg", { class: "terrain-goal__trail-svg tr-goal-wc", "data-status": stKey, viewBox: "0 0 " + w + " " + h, role: "img", "aria-label": goalTitle + " trail" }, kids);
}

/** Staggered hand-cut Goal map-cards: mini winding trail + Fraunces ratio + 2-line title + current stage (1-3 words). */
function renderGoals() {
  var flow = appState.flow;
  var countSlot = document.getElementById("goals-count");
  var body = document.getElementById("goals-body");
  if (!countSlot || !body) return;
  clearNode(countSlot);
  clearNode(body);

  appState.goalTitlesById = Object.create(null);

  if (!flow || !Array.isArray(flow.goals)) {
    countSlot.textContent = "Not reported";
    body.appendChild(makeUnreported("Goals not reported."));
    return;
  }

  var backlogCard = buildBacklogGoalCard();
  var backlogRef = backlogCard && typeof flow.backlog.number === "number" ? "#" + flow.backlog.number : null;
  var goals = flow.goals.filter(function (g) {
    return isPlainObject(g) && !(backlogRef && (cleanStr(g.title) || "").indexOf(backlogRef) !== -1);
  });
  var goalTotal = goals.length + (backlogCard ? 1 : 0);
  countSlot.textContent = String(goalTotal);

  if (goals.length === 0 && !backlogCard) {
    body.appendChild(makeEmpty("No active goals."));
    return;
  }
  if (backlogCard) body.appendChild(backlogCard);

  var allDeps = getFlowDependencies();

  for (var j = 0; j < goals.length; j++) {
    (function (g, idx) {
      var gid = cleanStr(g.id) || "goal-" + idx;
      var title = cleanStr(g.title) || "Not reported";
      appState.goalTitlesById[gid] = title;

      var meta = getFlowStatusMeta(g.status);
      var stages = Array.isArray(g.stages) ? g.stages.filter(isPlainObject) : [];
      var doneStages = 0;
      var curStageIdx = -1;
      for (var sIdx = 0; sIdx < stages.length; sIdx++) {
        if (stages[sIdx].status === "done") doneStages++;
        else if (curStageIdx === -1) curStageIdx = sIdx;
      }

      var ratioNum = stages.length > 0 ? doneStages + "/" + stages.length : "—";
      var goalDeps = allDeps.filter(function (d) { return d.goalId === gid; });
      var lanes = Array.isArray(g.lanes) ? g.lanes.filter(function (ln) { return Boolean(cleanStr(ln)); }) : [];
      var firstStageKey = gid + "::" + (curStageIdx >= 0 ? curStageIdx : 0);

      // Status icon with tooltip (not a heavy word pill)
      var stIconWrap = el("span", {
        className: "terrain-goal__st-ic",
        "data-status": meta.status,
        role: "img",
        "aria-label": meta.label,
        title: meta.label
      }, [svgIcon(meta.icon, "ob-icon--sm")]);

      var titleEl = el("h3", { className: "syn-goal__title terrain-goal__title-clamp", text: title, title: title });

      var cardChildren = [
        el("div", { className: "syn-goal__head" }, [
          el("div", { className: "terrain-goal__title-row" }, [stIconWrap, titleEl]),
          el("span", {
            className: "terrain-goal__ratio",
            "aria-label": stages.length > 0 ? doneStages + " of " + stages.length + " stages done" : "No stages",
            text: ratioNum
          })
        ])
      ];

      if (stages.length > 0) {
        cardChildren.push(
          el("div", { className: "terrain-goal__trail-wrap", "data-tip-root": "true" }, [
            buildGoalMiniTrailSvg(stages, gid, title, idx, meta.status)
          ])
        );
      } else {
        cardChildren.push(el("p", { className: "syn-goal__empty", text: "No stages" }));
      }

      // Compact footer: ONLY current stage as 1-3 words + quiet waits/lanes icon cue (full details in tooltip & drawer)
      var footKids = [];
      if (curStageIdx >= 0) {
        var curSt = stages[curStageIdx];
        var curMeta = getFlowStatusMeta(curSt.status);
        var curFull = cleanStr(curSt.label) || "Stage";
        var curShort = shortStepLabel(curFull, 3);
        var curFk = "stage-" + gid + "-" + curStageIdx;
        var curBtn = el("button", {
          type: "button",
          className: "terrain-goal__now-btn",
          "data-status": curMeta.status,
          "data-seg": "true",
          "data-focus-key": curFk,
          "aria-label": curFull + ", " + curMeta.label + ". Open stage details"
        }, [
          svgIcon(curMeta.icon, "ob-icon--sm"),
          el("span", { text: curShort })
        ]);
        attachTip(curBtn, function () {
          var rows = [["Stage", (curStageIdx + 1) + " of " + stages.length]];
          if (cleanStr(curSt.owner)) rows.push(["Owner", cleanStr(curSt.owner)]);
          var gSince = parseIsoMs(g.since);
          if (gSince !== null) rows.push(["Started", tipWhen(gSince)]);
          return {
            title: curFull,
            status: { word: curMeta.label, status: curMeta.status, icon: curMeta.icon },
            rows: rows,
            hint: tapWord() + " to open stage details"
          };
        }, function () { openDrawer("stage", firstStageKey, curFk); });
        footKids.push(curBtn);
      } else if (stages.length > 0) {
        footKids.push(el("span", { className: "terrain-goal__done-note" }, [svgIcon("ob-ic-done", "ob-icon--sm"), el("span", { text: "Complete" })]));
      }

      // Quiet waits/lanes info trigger (tooltip shows waits + lanes; click opens first lane drawer)
      if (goalDeps.length > 0 || lanes.length > 0) {
        var firstLaneId = null;
        for (var li = 0; li < lanes.length && !firstLaneId; li++) firstLaneId = findLaneIdByOwner(lanes[li]);
        var cueFk = "goal-cue-" + gid;
        var cueCount = goalDeps.length > 0 ? goalDeps.length : lanes.length;
        var cueIcon = goalDeps.length > 0 ? "ob-ic-waits" : "ob-ic-owner";
        var cueBtn = el("button", {
          type: "button",
          className: "terrain-goal__cue",
          "data-seg": "true",
          "data-focus-key": cueFk,
          "aria-label": (goalDeps.length > 0 ? goalDeps.length + " waits" : lanes.join(", ")) + ". View details"
        }, [
          svgIcon(cueIcon, "ob-icon--sm"),
          el("span", { text: String(cueCount) })
        ]);
        attachTip(cueBtn, function () {
          var list = goalDeps.map(function (d) {
            return (d.fromLane || ("#" + d.fromNumber)) + " waits on " + (d.toLane || ("#" + d.toNumber) || "dependency");
          });
          var rows = [];
          if (lanes.length > 0) rows.push(["Lanes", lanes.join(", ")]);
          var gMs = parseIsoMs(g.since);
          if (gMs !== null) rows.push(["Since", tipWhen(gMs)]);
          return {
            title: title,
            status: { word: meta.label, status: meta.status, icon: meta.icon },
            rows: rows,
            list: list,
            hint: firstLaneId ? tapWord() + " to open lane details" : tapWord() + " to open stage details"
          };
        }, function () {
          if (firstLaneId) openDrawer("lane", firstLaneId, cueFk);
          else if (stages.length > 0) openDrawer("stage", firstStageKey, cueFk);
        });
        footKids.push(cueBtn);
      }

      if (footKids.length > 0) {
        cardChildren.push(el("div", { className: "terrain-goal__foot", "data-tip-root": "true" }, footKids));
      }

      // Varied hand-cut shape + staggered size rhythm
      var variant = idx % 3 === 0 ? "terrain-goal--wide" : idx % 3 === 1 ? "terrain-goal--mid" : "terrain-goal--compact";
      body.appendChild(
        el(
          "article",
          {
            className: "syn-goal terrain-goal " + variant,
            id: "goal-card-" + gid,
            tabindex: "-1",
            "data-status": meta.status
          },
          cardChildren
        )
      );
    })(goals[j], j);
  }
}

/* --------------------------------------------------------------------------
   Section: Sessions (River-Bank Rows: Lane | State | River Strand | Now | Icons)
   -------------------------------------------------------------------------- */

function buildLaneRiverStrandSvg(status, seed) {
  var w = 96;
  var h = 28;
  // Distinct organic riverbank wiggle per row so consecutive strands never look stamped
  var variants = [
    { d: "M 4 15 C 24 5, 48 23, 70 11 C 78 7, 86 12, 92 14", mx: 48, my: 14 },
    { d: "M 4 11 C 22 22, 46 6, 68 18 C 78 22, 86 14, 92 12", mx: 46, my: 14 },
    { d: "M 4 17 C 28 19, 44 5, 66 13 C 77 17, 85 9, 92 11", mx: 50, my: 12 },
    { d: "M 4 12 C 20 6, 40 19, 60 15 C 74 12, 84 20, 92 16", mx: 45, my: 14 },
    { d: "M 4 14 C 26 23, 52 17, 70 8 C 80 4, 87 10, 92 13", mx: 52, my: 14 }
  ];
  var v = variants[(seed || 0) % variants.length];
  var d = v.d;
  var mx = v.mx;
  var my = v.my;
  var reduced = isReducedMotion();
  var kids = [];
  if (status === "parked" || status === "unknown") {
    kids.push(svgEl("path", { class: "tr-strand__line tr-strand__line--hollow", d: d }));
  } else {
    kids.push(svgEl("path", { class: "tr-strand__line tr-strand__line--" + status, d: d }));
  }
  if (status === "working") {
    var boat = svgEl("path", { class: "tr-strand__boat", d: "M -4.5 0 L 0 -2.6 L 5 0 L 0 2.6 Z" });
    if (!reduced) {
      boat.style.setProperty("offset-path", "path('" + d + "')");
      boat.style.setProperty("animation-delay", (-((seed || 0) % 5) * 1.1).toFixed(1) + "s");
    } else {
      boat.setAttribute("transform", "translate(" + mx + "," + my + ")");
    }
    kids.push(boat);
  } else if (status === "waiting-you") {
    kids.push(svgEl("path", { class: "tr-strand__pin tr-strand__pin--you", d: "M " + mx + " " + (my - 5) + " L " + (mx + 5) + " " + my + " L " + mx + " " + (my + 5) + " L " + (mx - 5) + " " + my + " Z" }));
  } else if (status === "held") {
    kids.push(svgEl("line", { class: "tr-strand__dam", x1: String(mx), y1: String(my - 7), x2: String(mx), y2: String(my + 7) }));
  } else {
    kids.push(svgEl("circle", { class: "tr-strand__pin tr-strand__pin--" + status, cx: String(mx), cy: String(my), r: "3.2" }));
  }
  return svgEl("svg", { class: "tr-strand", viewBox: "0 0 " + w + " " + h, "aria-hidden": "true" }, kids);
}

function computeLaneWaits(lanes) {
  var laneByKey = Object.create(null);
  var waitTargetsByLane = Object.create(null);
  var waitersByLane = Object.create(null);

  for (var i = 0; i < lanes.length; i++) {
    var l = lanes[i];
    var id = cleanStr(l.id);
    var name = cleanStr(l.name) || id;
    if (!id) continue;
    var info = { id: id, name: name || id.toUpperCase() };
    laneByKey[id.toLowerCase()] = info;
    if (name) laneByKey[name.toLowerCase()] = info;
  }

  function addEdge(fromId, toId) {
    if (!fromId || !toId || fromId === toId) return;
    var dst = laneByKey[toId.toLowerCase()];
    var src = laneByKey[fromId.toLowerCase()];
    if (!src || !dst) return;
    if (!waitTargetsByLane[src.id]) waitTargetsByLane[src.id] = [];
    var exists = false;
    for (var k = 0; k < waitTargetsByLane[src.id].length; k++) {
      if (waitTargetsByLane[src.id][k].id === dst.id) { exists = true; break; }
    }
    if (!exists) waitTargetsByLane[src.id].push(dst);
    if (!waitersByLane[dst.id]) waitersByLane[dst.id] = new Set();
    waitersByLane[dst.id].add(src.id);
  }

  var deps = getFlowDependencies();
  for (var d = 0; d < deps.length; d++) {
    if (deps[d].fromLane && deps[d].toLane) {
      addEdge(deps[d].fromLane, deps[d].toLane);
    }
  }

  var B = getBoard();
  var edges = B && Array.isArray(B.edges) ? B.edges : [];
  for (var e = 0; e < edges.length; e++) {
    if (isPlainObject(edges[e]) && edges[e].from && edges[e].to && edges[e].count > 0) {
      addEdge(edges[e].from, edges[e].to);
    }
  }

  for (var j = 0; j < lanes.length; j++) {
    var lane = lanes[j];
    var srcId = cleanStr(lane.id);
    var waitText = cleanStr(lane.waitingOn);
    if (!srcId || !waitText || waitText.toLowerCase() === "you") continue;
    for (var m = 0; m < lanes.length; m++) {
      if (j === m) continue;
      var other = lanes[m];
      var otherId = cleanStr(other.id);
      var otherName = cleanStr(other.name);
      if (!otherId || !otherName) continue;
      var re = new RegExp("(^|[^A-Za-z0-9_])" + escapeRegex(otherName) + "($|[^A-Za-z0-9_])", "i");
      if (re.test(waitText)) {
        addEdge(srcId, otherId);
      }
    }
  }

  var waitersCountByLane = Object.create(null);
  var wKeys = Object.keys(waitersByLane);
  for (var w = 0; w < wKeys.length; w++) {
    waitersCountByLane[wKeys[w]] = waitersByLane[wKeys[w]].size;
  }

  return {
    waitTargetsByLane: waitTargetsByLane,
    waitersCountByLane: waitersCountByLane
  };
}

function renderSessions() {
  var flow = appState.flow;
  var summarySlot = document.getElementById("sessions-summary");
  var body = document.getElementById("sessions-body");
  if (!summarySlot || !body) return;
  clearNode(body);

  var hasFlowLanes = Boolean(flow && Array.isArray(flow.lanes));
  var managed = hasFlowLanes ? getFlowLanes() : [];

  if (!hasFlowLanes) {
    summarySlot.textContent = "Not reported";
    body.appendChild(makeUnreported("Sessions not reported."));
    return;
  }

  if (managed.length === 0) {
    summarySlot.textContent = "0";
    body.appendChild(makeEmpty("No active sessions."));
    return;
  }

  var order = HEALTH_ORDER.concat(["unknown"]);
  var grouped = Object.create(null);
  for (var i = 0; i < managed.length; i++) {
    var rawH = typeof managed[i].health === "string" ? managed[i].health : "unknown";
    var hKey = Object.prototype.hasOwnProperty.call(HEALTH_META, rawH) ? rawH : "unknown";
    if (!grouped[hKey]) grouped[hKey] = [];
    grouped[hKey].push(managed[i]);
  }
  var orderedLanes = [];
  for (var o = 0; o < order.length; o++) {
    var bucket = grouped[order[o]];
    if (bucket) {
      for (var b = 0; b < bucket.length; b++) orderedLanes.push(bucket[b]);
    }
  }

  var goalsById = Object.create(null);
  var flowGoals = Array.isArray(flow.goals) ? flow.goals.filter(isPlainObject) : [];
  for (var gi = 0; gi < flowGoals.length; gi++) {
    var gId = cleanStr(flowGoals[gi].id) || "goal-" + gi;
    goalsById[gId] = flowGoals[gi];
  }

  var askIdx = getAskIndex();
  var sessBreakdown = computeSessionsBreakdown();
  var waitsGraph = computeLaneWaits(orderedLanes);

  var workingCount = 0;
  for (var c = 0; c < orderedLanes.length; c++) {
    var cl = orderedLanes[c];
    var cHeld = isSessionHeld(extractItemSessionKey(cl), cl.held);
    if (!cHeld && !sessionHasAsk(cl, askIdx, true) && (cl.working === true || cl.health === "working" || (Array.isArray(cl.flags) && cl.flags.indexOf("working") !== -1))) {
      workingCount++;
    }
  }
  summarySlot.textContent = workingCount + "/" + orderedLanes.length + " working";

  var shownLanes = orderedLanes;
  var activeCat = appState.sessionFilter ? findSessionCategory(appState.sessionFilter) : null;
  if (activeCat) {
    var catMembers = sessBreakdown.members[activeCat.key] || [];
    var catLaneIds = Object.create(null);
    var catOthers = 0;
    for (var cm = 0; cm < catMembers.length; cm++) {
      if (catMembers[cm].kind === "lane" && catMembers[cm].id) catLaneIds[catMembers[cm].id] = true;
      else catOthers++;
    }
    shownLanes = orderedLanes.filter(function (ln, li) {
      return catLaneIds[cleanStr(ln.id) || "lane-" + li];
    });
    var chipText = "Filter: " + activeCat.label + " · " + shownLanes.length + (shownLanes.length === 1 ? " lane" : " lanes") +
      (catOthers > 0 ? " + " + catOthers + " other" : "");
    body.appendChild(
      el("div", { className: "cp-sess-filter", role: "status", "data-status": activeCat.status }, [
        svgIcon(activeCat.icon, "ob-icon--sm"),
        el("span", { text: chipText }),
        el("button", {
          type: "button",
          className: "ob-btn ob-btn--secondary ob-btn--sm",
          "data-focus-key": "sessions-filter-clear",
          text: "Show all",
          onClick: function () { setSessionFilter(null, false); }
        })
      ])
    );
  } else if (appState.sessionFilter) {
    appState.sessionFilter = null;
  }

  var LANE_LIMIT = 6;
  var hasOverflow = shownLanes.length > LANE_LIMIT;
  var visibleCount = hasOverflow && !appState.lanesExpanded ? LANE_LIMIT : shownLanes.length;

  var list = el("div", { className: "tr-river-list", "data-tip-root": "true" });

  for (var idx = 0; idx < visibleCount; idx++) {
    (function (lane, laneIdx) {
      var laneId = cleanStr(lane.id) || "lane-" + laneIdx;
      var laneName = cleanStr(lane.name) || laneId.toUpperCase();
      var held = isSessionHeld(extractItemSessionKey(lane), lane.held);
      var waitingOn = cleanStr(lane.waitingOn);
      var isWaitingYou = Boolean(!held && sessionHasAsk(lane, askIdx, true));
      var isClaim = isUnconfirmedOperatorClaim(lane, held, isWaitingYou);
      var tabMeta = getLaneStatusMeta(lane, held, isWaitingYou, isClaim);
      var laneStatus = tabMeta.status;
      var focusKey = "lane-" + laneId;

      var nowRaw = cleanStr(lane.now);
      var nowDisplay = nowRaw ? cleanTokens(nowRaw) : "No active task";
      var goalId = cleanStr(lane.goalId);
      var goalTitle = goalId === "release"
        ? "Next release"
        : goalId && goalsById[goalId]
          ? cleanStr(goalsById[goalId].title)
          : goalId
            ? appState.goalTitlesById[goalId] || goalId
            : null;

      // Lane name button (1 word, opens full Lane drawer)
      var nameBtn = el("button", {
        type: "button",
        className: "syn-lane__name-btn tr-river-row__name",
        "data-focus-key": focusKey,
        title: "Open " + laneName + " lane details",
        onClick: function () { openDrawer("lane", laneId, focusKey); }
      }, [el("span", { text: laneName })]);

      // Status icon (accessible name + tooltip carrying exact state & wait)
      var stateIcon = el("span", {
        className: "tr-river-row__state flow-lane-dot",
        "data-status": laneStatus,
        "data-seg": "true",
        tabindex: "0",
        role: "img",
        "data-focus-key": "lane-state-" + laneId,
        "aria-label": laneName + ": " + tabMeta.label
      }, [svgIcon(tabMeta.icon, "ob-icon--sm")]);

      attachTip(stateIcon, function () {
        var rows = [];
        if (waitingOn) rows.push(["Waits on", cleanTokens(waitingOn)]);
        if (goalTitle) rows.push(["Goal", goalTitle]);
        if (lane.quietMs != null && !held) rows.push(["Quiet", fmtAge(lane.quietMs)]);
        var waiters = waitsGraph.waitersCountByLane[laneId] || 0;
        if (waiters > 0) rows.push(["Blocking", waiters + (waiters === 1 ? " lane" : " lanes")]);
        return {
          title: laneName,
          status: { word: tabMeta.label, status: laneStatus, icon: tabMeta.icon },
          rows: rows,
          lines: [nowDisplay],
          hint: tapWord() + " to open lane details"
        };
      }, function () { openDrawer("lane", laneId, "lane-state-" + laneId); });

      // Mini river strand SVG
      var strand = buildLaneRiverStrandSvg(laneStatus, laneIdx);

      // One-line clamped "now" button (opens Lane drawer; tooltip carries full details)
      var nowBtn = el("button", {
        type: "button",
        className: "tr-river-row__now",
        "data-seg": "true",
        "data-focus-key": "lane-now-" + laneId,
        "aria-label": laneName + ": " + nowDisplay + ". Open details"
      }, [
        el("span", { className: nowRaw ? "tr-river-row__now-text" : "tr-river-row__now-empty", text: nowDisplay })
      ]);
      attachTip(nowBtn, function () {
        var rows = [];
        if (waitingOn) rows.push(["Waits on", cleanTokens(waitingOn)]);
        if (goalTitle) rows.push(["Goal", goalTitle]);
        return {
          title: laneName + " · " + tabMeta.label,
          status: { word: tabMeta.label, status: laneStatus, icon: tabMeta.icon },
          rows: rows,
          lines: [nowDisplay],
          hint: tapWord() + " to open full lane drawer"
        };
      }, function () { openDrawer("lane", laneId, "lane-now-" + laneId); });

      // Icon-only 36x36 action buttons (Jump to tab + Hold/Resume) with tooltips & aria-label
      var actBtns = [];
      if (isValidPaneId(lane.paneId)) {
        var jBtn = makeJumpButton(lane.paneId, laneName, "lane-jump-" + laneId, false, "Jump to tab", { iconOnly: true });
        attachTip(jBtn, function () {
          return {
            title: "Jump to " + laneName + " tab",
            status: { word: "Focus tab", status: "working", icon: "ob-ic-arrow-right" },
            lines: ["Brings the live terminal tab for " + laneName + " to the front."]
          };
        }, null);
        actBtns.push(jBtn);
      }
      if (cleanStr(lane.sessionKey)) {
        var hBtn = makeHoldButton(lane.sessionKey, laneName, "lane-hold-" + laneId, {
          held: held,
          iconOnly: true,
          resumeLabel: "Resume"
        });
        attachTip(hBtn, function () {
          return {
            title: held ? "Resume " + laneName : "Hold " + laneName,
            status: { word: held ? "On hold" : "Active", status: held ? "held" : "working", icon: held ? "ob-ic-restore" : "ob-ic-parked" },
            lines: [held ? "Restore this session to your Needs-you queue." : "Put this session on hold to keep it out of your queue."]
          };
        }, null);
        actBtns.push(hBtn);
      }

      list.appendChild(
        el(
          "article",
          {
            className: "tr-river-row",
            id: "lane-card-" + laneId,
            "data-lane-id": laneId,
            "data-status": laneStatus
          },
          [
            nameBtn,
            stateIcon,
            strand,
            nowBtn,
            el("div", { className: "tr-river-row__acts" }, actBtns)
          ]
        )
      );
    })(shownLanes[idx], idx);
  }

  body.appendChild(list);

  if (hasOverflow) {
    body.appendChild(
      el("div", { className: "syn-lanes-more" }, [
        el("button", {
          type: "button",
          className: "ob-btn ob-btn--secondary ob-btn--sm",
          "data-focus-key": "lanes-show-more",
          "aria-expanded": appState.lanesExpanded ? "true" : "false",
          text: appState.lanesExpanded
            ? "Show fewer"
            : "Show " + (shownLanes.length - LANE_LIMIT) + " more",
          onClick: function () {
            appState.lanesExpanded = !appState.lanesExpanded;
            renderSessions();
            var btn = findByFocusKey("lanes-show-more");
            if (btn && typeof btn.focus === "function") btn.focus({ preventScroll: true });
          }
        })
      ])
    );
  }
}

/* --------------------------------------------------------------------------
   Folded Sections: Sessions, Open PRs, Today, Capacity, Data Gaps & Sync
   -------------------------------------------------------------------------- */

/** Distill verbose fold summary text down to a single crisp numeral or percentage at rest. */
function compactFoldNumeral(metaText) {
  var s = cleanStr(metaText);
  if (!s) return "";
  var pctMatch = s.match(/(\d+\s*%)/);
  if (pctMatch) return pctMatch[1].replace(/\s+/g, "");
  if (/^(none|all clear|no\b|0\b)/i.test(s)) return "0";
  if (/loading/i.test(s)) return "…";
  if (/unavailable|stale/i.test(s)) return "!";
  if (/not reported|offline/i.test(s)) return "—";
  var numMatch = s.match(/(\d+)/);
  if (numMatch) return numMatch[1];
  return "—";
}

function buildFoldShell(id, title, metaText, bodyChildren, opts) {
  var options = opts || {};
  var isAttention = Boolean(options.attention);
  var detailsAttrs = {
    className: isAttention ? "fold fold--attention" : "fold",
    "data-details-id": id
  };
  if (options.domId) detailsAttrs.id = options.domId;

  var fullMeta = cleanStr(metaText) || "";
  var compactText = options.compactMeta !== undefined ? String(options.compactMeta) : compactFoldNumeral(fullMeta);

  var metaEl;
  if (isAttention && compactText) {
    metaEl = el("span", {
      className: "fold__meta fold__meta--attention",
      id: options.metaId || null,
      "data-full-meta": fullMeta || null
    }, [
      svgIcon("ob-ic-stale", "ob-icon--sm"),
      el("span", { text: compactText })
    ]);
  } else {
    metaEl = el("span", {
      className: "fold__meta",
      id: options.metaId || null,
      "data-full-meta": fullMeta || null,
      text: compactText
    });
    if (!compactText) metaEl.hidden = true;
  }

  var summaryChildren = [
    options.icon ? svgIcon(options.icon, "ob-icon--sm fold__icon") : null,
    el("span", { className: "fold__title", text: title }),
    metaEl,
    svgIcon("ob-ic-chevron", "ob-icon--sm fold__chev")
  ];

  var summaryEl = el("summary", {
    className: "fold__summary",
    "data-focus-key": id,
    "aria-label": fullMeta ? title + ": " + fullMeta : title
  }, summaryChildren);

  // Full summary text lives in the hover/focus tooltip (and inside the opened fold) rather than cluttering the rest row
  attachTip(summaryEl, function () {
    var liveFull = (metaEl && metaEl.getAttribute("data-full-meta")) || fullMeta;
    return {
      title: title,
      lines: liveFull ? [liveFull] : ["Expand to inspect details."],
      hint: tapWord() + " to expand or collapse"
    };
  }, null);

  var resolvedBody = Array.isArray(bodyChildren) ? bodyChildren.slice() : [bodyChildren];
  if (fullMeta && fullMeta !== compactText && id !== "fold-capacity") {
    resolvedBody.unshift(el("p", { className: "fold__subline", text: fullMeta }));
  }

  var details = el("details", detailsAttrs, [
    summaryEl,
    el(
      "div",
      { className: options.flush ? "fold__body fold__body--flush" : "fold__body", id: options.bodyId || null },
      resolvedBody
    )
  ]);
  if (typeof options.onToggle === "function") {
    details.addEventListener("toggle", function () { options.onToggle(details); });
  }
  return details;
}

function renderFolds() {
  var body = document.getElementById("folds-body");
  var summaryEl = document.getElementById("folds-summary");
  if (!body) return;
  clearNode(body);

  var folds = [];
  var otherFold = buildOtherSessionsFold();
  if (otherFold) folds.push(otherFold);
  folds.push(buildOpenPrsFold());
  folds.push(buildDependenciesFold());
  folds.push(buildTodayFold());
  folds.push(buildCapacityFold());
  folds.push(buildGapsFold());

  for (var i = 0; i < folds.length; i++) {
    body.appendChild(folds[i]);
  }
  if (summaryEl) {
    summaryEl.textContent = folds.length + " sections";
  }
}

function buildOtherSessionsFold() {
  var otherSessions = getOtherSessions();
  if (otherSessions.length === 0) return null;

  var askIdx = getAskIndex();
  var rows = [];
  var workingCount = 0;
  var waitingYouCount = 0;
  var heldCount = 0;
  var idleCount = 0;
  for (var i = 0; i < otherSessions.length; i++) {
    (function (o) {
      var held = isSessionHeld(extractItemSessionKey(o), o.held);
      var waiting = !held && sessionHasAsk(o, askIdx, false);
      var isClaim = isUnconfirmedOperatorClaim(o, held, waiting);
      var hMeta = held
        ? { status: "held", icon: "ob-ic-parked", label: "Held" }
        : waiting
          ? { status: "waiting-you", icon: "ob-ic-waiting-you", label: "Waiting on you" }
          : o.health === "waiting" && isClaim
            ? { status: "unknown", icon: "ob-ic-unknown", label: "Waiting · unconfirmed", pillClass: "ob-pill--unconfirmed" }
            : o.health
              ? getHealthMeta(o.health)
              : o.working
                ? HEALTH_META.working
                : HEALTH_META.idle;

      if (held) heldCount++;
      else if (waiting) waitingYouCount++;
      else if (hMeta.status === "working") workingCount++;
      else idleCount++;

      var subText = isClaim
        ? "Says it waits on you · nothing asked"
        : o.reason || (o.waitingOn ? "Waiting on " + o.waitingOn : o.quietMs != null ? "Quiet for " + fmtAge(o.quietMs) : null);
      var actions = [];
      if (o.paneId !== null) {
        actions.push(makeJumpButton(o.paneId, o.name, "other-jump-" + o.id, false));
      }
      if (o.sessionKey) {
        actions.push(makeHoldButton(o.sessionKey, o.name, "other-hold-" + o.id, { held: o.held }));
      }

      rows.push(
        el("div", { className: "flow-other-row" }, [
          el("div", { className: "flow-other-row__info" }, [
            el("button", {
              type: "button",
              className: "ob-chip ob-chip--link flow-lane--session",
              "data-focus-key": "other-open-" + o.id,
              text: o.name,
              title: o.name,
              onClick: function () { openDrawer("session", o.id, "other-open-" + o.id); }
            }),
            makePill(hMeta, true),
            subText ? el("span", { className: "flow-muted", text: subText }) : null
          ]),
          actions.length > 0 ? el("div", { className: "flow-other-row__actions" }, actions) : null
        ])
      );
    })(otherSessions[i]);
  }

  var otherParts = [];
  if (workingCount > 0) otherParts.push(workingCount + " working");
  if (waitingYouCount > 0) otherParts.push(waitingYouCount + " waiting on you");
  if (heldCount > 0) otherParts.push(heldCount + " held");
  if (idleCount > 0) otherParts.push(idleCount + " idle");
  var summaryText = otherParts.length > 0
    ? otherParts.join(" · ")
    : otherSessions.length + (otherSessions.length === 1 ? " session" : " sessions");

  return buildFoldShell(
    "fold-other-sessions",
    "Other sessions",
    summaryText,
    rows,
    { flush: true, icon: "ob-ic-fold-sessions", compactMeta: String(otherSessions.length) }
  );
}

function buildDependenciesFold() {
  var B = getBoard();
  var edges = B && Array.isArray(B.edges)
    ? B.edges.filter(function (e) { return isPlainObject(e) && e.from && e.to && e.from !== e.to && e.count > 0; })
    : [];
  var itemDeps = getFlowDependencies();

  var metaParts = [];
  if (edges.length > 0) metaParts.push(edges.length + " cross-lane");
  if (itemDeps.length > 0) {
    metaParts.push(itemDeps.length + (itemDeps.length === 1 ? " open wait" : " open waits"));
  }
  var summaryText = metaParts.length > 0 ? metaParts.join(" · ") : "No blockers";

  var bodyNodes = [];
  if (edges.length === 0) {
    bodyNodes.push(el("p", { className: "flow-muted", text: "No cross-lane blockers" }));
  } else {
    var listItems = [];
    for (var i = 0; i < edges.length; i++) {
      var e = edges[i];
      listItems.push(
        el("li", { className: "flow-deps-row" }, [
          el("button", {
            type: "button",
            className: "ob-chip ob-chip--link",
            "data-focus-key": "dep-from-" + i,
            text: getLaneName(e.from),
            onClick: (function (id, fk) {
              return function () { openDrawer("lane", id, fk); };
            })(e.from, "dep-from-" + i)
          }),
          el("span", { text: "waits on" }),
          el("button", {
            type: "button",
            className: "ob-chip ob-chip--link",
            "data-focus-key": "dep-to-" + i,
            text: getLaneName(e.to),
            onClick: (function (id, fk) {
              return function () { openDrawer("lane", id, fk); };
            })(e.to, "dep-to-" + i)
          }),
          el("span", {
            className: "flow-muted",
            text: "· " + e.count + (e.count === 1 ? " item" : " items")
          })
        ])
      );
    }

    bodyNodes.push(
      el("div", { className: "flow-deps-layout flow-deps-layout--graph" }, [
        buildDepsSvg(edges),
        el("ul", { className: "flow-deps-list", "aria-label": "Cross-lane dependencies" }, listItems)
      ])
    );
  }

  if (itemDeps.length > 0) {
    bodyNodes.push(
      el("div", { className: "ob-stack ob-stack--xs" }, [
        el("h4", { className: "ob-h ob-h--eyebrow", text: "Open waits" }),
        el("ul", { className: "flow-deps-list" }, itemDeps.map(buildDependencyRow))
      ])
    );
  }

  return buildFoldShell(
    "fold-deps",
    "Dependency map",
    summaryText,
    [el("div", { className: "ob-stack ob-stack--sm" }, bodyNodes)],
    { icon: "ob-ic-fold-deps" }
  );
}

function buildDepsSvg(edges) {
  var laneSet = new Set();
  for (var i = 0; i < edges.length; i++) {
    laneSet.add(edges[i].from);
    laneSet.add(edges[i].to);
  }
  var laneIds = Array.from(laneSet);
  var W = 380;
  var H = 260;
  var cx = W / 2;
  var cy = H / 2;
  var rx = 132;
  var ry = 88;
  var nodeW = 94;
  var nodeH = 34;

  var pos = new Map();
  for (var k = 0; k < laneIds.length; k++) {
    var angle = -Math.PI / 2 + (2 * Math.PI * k) / laneIds.length;
    pos.set(laneIds[k], [cx + rx * Math.cos(angle), cy + ry * Math.sin(angle)]);
  }

  var svg = svgEl("svg", {
    class: "flow-deps-svg",
    viewBox: "0 0 " + W + " " + H,
    role: "img",
    "aria-label": "Cross-lane dependency diagram"
  });

  function borderPt(fromPt, center, gap) {
    var dx = center[0] - fromPt[0];
    var dy = center[1] - fromPt[1];
    var kk = Math.min((nodeW / 2 + gap) / Math.abs(dx || 1e-6), (nodeH / 2 + gap) / Math.abs(dy || 1e-6));
    return [center[0] - dx * kk, center[1] - dy * kk];
  }

  var edgeGroups = [];
  for (var eIdx = 0; eIdx < edges.length; eIdx++) {
    var e = edges[eIdx];
    var pFrom = pos.get(e.from);
    var pTo = pos.get(e.to);
    if (!pFrom || !pTo) continue;
    var mx = (pFrom[0] + pTo[0]) / 2;
    var my = (pFrom[1] + pTo[1]) / 2;
    var dx = pTo[0] - pFrom[0];
    var dy = pTo[1] - pFrom[1];
    var dist = Math.hypot(dx, dy) || 1;
    var ctrlX = mx + (-dy / dist) * 18;
    var ctrlY = my + (dx / dist) * 18;

    var start = borderPt([ctrlX, ctrlY], pFrom, 2);
    var end = borderPt([ctrlX, ctrlY], pTo, 7);
    var tx = end[0] - ctrlX;
    var ty = end[1] - ctrlY;
    var tlen = Math.hypot(tx, ty) || 1;
    var ux = tx / tlen;
    var uy = ty / tlen;
    var tip = [
      (end[0] + 4 * ux).toFixed(1) + "," + (end[1] + 4 * uy).toFixed(1),
      (end[0] - 5 * ux - 3.5 * uy).toFixed(1) + "," + (end[1] - 5 * uy + 3.5 * ux).toFixed(1),
      (end[0] - 5 * ux + 3.5 * uy).toFixed(1) + "," + (end[1] - 5 * uy - 3.5 * ux).toFixed(1)
    ].join(" ");

    var bx = 0.25 * start[0] + 0.5 * ctrlX + 0.25 * end[0];
    var by = 0.25 * start[1] + 0.5 * ctrlY + 0.25 * end[1];
    var dPath = "M" + start[0].toFixed(1) + "," + start[1].toFixed(1) + " Q" + ctrlX.toFixed(1) + "," + ctrlY.toFixed(1) + " " + end[0].toFixed(1) + "," + end[1].toFixed(1);

    var gEdge = svgEl(
      "g",
      { class: "flow-dep-edge", "data-from": e.from, "data-to": e.to },
      [
        svgEl("title", { text: getLaneName(e.from) + " waits on " + getLaneName(e.to) + " (" + e.count + ")" }),
        svgEl("path", { d: dPath }),
        svgEl("polygon", { points: tip }),
        svgEl("circle", { cx: bx.toFixed(1), cy: by.toFixed(1), r: "13" }),
        svgEl("text", { x: bx.toFixed(1), y: by.toFixed(1), text: String(e.count) })
      ]
    );
    edgeGroups.push(gEdge);
    svg.appendChild(gEdge);
  }

  var nodeGroups = [];
  function highlight(activeId) {
    if (!activeId) {
      svg.classList.remove("is-highlighting");
      for (var a = 0; a < nodeGroups.length; a++) nodeGroups[a].classList.remove("is-active", "is-neighbor");
      for (var b = 0; b < edgeGroups.length; b++) edgeGroups[b].classList.remove("is-edge-active");
      return;
    }
    var neighbors = new Set([activeId]);
    for (var m = 0; m < edges.length; m++) {
      if (edges[m].from === activeId) neighbors.add(edges[m].to);
      if (edges[m].to === activeId) neighbors.add(edges[m].from);
    }
    svg.classList.add("is-highlighting");
    for (var n = 0; n < nodeGroups.length; n++) {
      var nid = nodeGroups[n].getAttribute("data-lane-id");
      nodeGroups[n].classList.toggle("is-active", nid === activeId);
      nodeGroups[n].classList.toggle("is-neighbor", nid !== activeId && neighbors.has(nid));
    }
    for (var q = 0; q < edgeGroups.length; q++) {
      var isAct =
        edgeGroups[q].getAttribute("data-from") === activeId ||
        edgeGroups[q].getAttribute("data-to") === activeId;
      edgeGroups[q].classList.toggle("is-edge-active", isAct);
    }
  }

  for (var idx = 0; idx < laneIds.length; idx++) {
    (function (lid) {
      var pt = pos.get(lid);
      var name = getLaneName(lid);
      var gNode = svgEl(
        "g",
        {
          class: "flow-dep-node",
          tabindex: "0",
          role: "button",
          "aria-label": "Open " + name + " lane details",
          "data-lane-id": lid,
          "data-focus-key": "dep-node-" + lid
        },
        [
          svgEl("rect", {
            x: (pt[0] - nodeW / 2).toFixed(1),
            y: (pt[1] - nodeH / 2).toFixed(1),
            width: String(nodeW),
            height: String(nodeH)
          }),
          svgEl("text", { x: pt[0].toFixed(1), y: pt[1].toFixed(1), text: name.slice(0, 8) })
        ]
      );
      gNode.addEventListener("pointerenter", function () { highlight(lid); });
      gNode.addEventListener("pointerleave", function () { highlight(null); });
      gNode.addEventListener("focus", function () { highlight(lid); });
      gNode.addEventListener("blur", function () { highlight(null); });
      gNode.addEventListener("click", function () { openDrawer("lane", lid, "dep-node-" + lid); });
      gNode.addEventListener("keydown", function (ev) {
        if (ev.key === "Enter" || ev.key === " ") {
          ev.preventDefault();
          openDrawer("lane", lid, "dep-node-" + lid);
        }
      });
      nodeGroups.push(gNode);
      svg.appendChild(gNode);
    })(laneIds[idx]);
  }

  return svg;
}

/* ---- Fold 2: Open Pull Requests (E23/E24/E53) ---- */

function buildOpenPrsFold() {
  var S = getLegacy();
  if (!S || !Array.isArray(S.items)) {
    return buildFoldShell("fold-open-prs", "Open pull requests", "Not reported", [
      makeUnreported("Pull request list unavailable")
    ], { icon: "ob-ic-fold-prs" });
  }

  var prs = openPrsSummary();
  var bodyContainer = el("div", { id: "open-prs-content" });
  renderOpenPrsContent(bodyContainer, prs);

  var prParts = [prs.all.length + " open"];
  if (prs.review.length > 0) prParts.push(prs.review.length + " ready");
  if (prs.draft.length > 0) prParts.push(prs.draft.length + (prs.draft.length === 1 ? " draft" : " drafts"));
  if (prs.blocked.length > 0) prParts.push(prs.blocked.length + " blocked");

  return buildFoldShell("fold-open-prs", "Open pull requests", prParts.join(" · "), [bodyContainer], {
    icon: "ob-ic-fold-prs"
  });
}

function renderOpenPrsContent(container, prs) {
  clearNode(container);
  var summary = prs || openPrsSummary();

  // Breakdown inside the fold
  container.appendChild(
    el("p", {
      className: "flow-fold-breakdown flow-fold-breakdown--inline",
      text:
        summary.review.length + " ready for review · " +
        summary.draft.length + (summary.draft.length === 1 ? " draft" : " drafts") + " · " +
        summary.blocked.length + " blocked"
    })
  );

  var status = appState.prFilter.status;
  var byStatus = status === "all" ? summary.all : summary[status] || summary.all;

  var laneCounts = new Map();
  for (var i = 0; i < byStatus.length; i++) {
    var lid = byStatus[i].lane || "unlabelled";
    laneCounts.set(lid, (laneCounts.get(lid) || 0) + 1);
  }
  if (appState.prFilter.lane !== "all" && !laneCounts.has(appState.prFilter.lane)) {
    appState.prFilter.lane = "all";
  }

  var filtered = appState.prFilter.lane === "all"
    ? byStatus
    : byStatus.filter(function (it) { return (it.lane || "unlabelled") === appState.prFilter.lane; });

  var statusDefs = [
    ["all", "All", summary.all.length],
    ["review", "Ready for review", summary.review.length],
    ["draft", "Draft", summary.draft.length],
    ["blocked", "Blocked", summary.blocked.length]
  ];

  var tablist = el("div", {
    className: "flow-tabs",
    role: "tablist",
    "aria-label": "Filter pull requests by status"
  });

  for (var t = 0; t < statusDefs.length; t++) {
    (function (idx, key, lbl, count) {
      var selected = appState.prFilter.status === key;
      var tab = el("button", {
        type: "button",
        className: "flow-tab",
        role: "tab",
        "aria-selected": selected ? "true" : "false",
        tabindex: selected ? "0" : "-1",
        "data-focus-key": "pr-tab-" + key,
        text: lbl + " (" + count + ")",
        onClick: function () {
          appState.prFilter.status = key;
          renderOpenPrsContent(container);
          var nextTab = findByFocusKey("pr-tab-" + key);
          if (nextTab) nextTab.focus({ preventScroll: true });
        }
      });
      tab.addEventListener("keydown", function (ev) {
        var nextIdx = -1;
        if (ev.key === "ArrowRight") nextIdx = (idx + 1) % statusDefs.length;
        else if (ev.key === "ArrowLeft") nextIdx = (idx - 1 + statusDefs.length) % statusDefs.length;
        else if (ev.key === "Home") nextIdx = 0;
        else if (ev.key === "End") nextIdx = statusDefs.length - 1;
        if (nextIdx >= 0) {
          ev.preventDefault();
          var nextKey = statusDefs[nextIdx][0];
          appState.prFilter.status = nextKey;
          renderOpenPrsContent(container);
          var nextEl = findByFocusKey("pr-tab-" + nextKey);
          if (nextEl) nextEl.focus({ preventScroll: true });
        }
      });
      tablist.appendChild(tab);
    })(t, statusDefs[t][0], statusDefs[t][1], statusDefs[t][2]);
  }

  var filterChildren = [tablist];
  var laneEntries = Array.from(laneCounts.entries()).sort(function (a, b) { return b[1] - a[1]; });
  if (laneEntries.length > 1) {
    var laneBar = el("div", { className: "flow-tabs", role: "group", "aria-label": "Filter pull requests by lane" });
    laneBar.appendChild(
      el("button", {
        type: "button",
        className: "flow-tab",
        "aria-pressed": appState.prFilter.lane === "all" ? "true" : "false",
        "data-focus-key": "pr-lane-all",
        text: "All lanes",
        onClick: function () {
          appState.prFilter.lane = "all";
          renderOpenPrsContent(container);
        }
      })
    );
    for (var l = 0; l < laneEntries.length; l++) {
      (function (lid, cnt) {
        laneBar.appendChild(
          el("button", {
            type: "button",
            className: "flow-tab",
            "aria-pressed": appState.prFilter.lane === lid ? "true" : "false",
            "data-focus-key": "pr-lane-" + lid,
            text: getLaneName(lid) + " (" + cnt + ")",
            onClick: function () {
              appState.prFilter.lane = lid;
              renderOpenPrsContent(container);
            }
          })
        );
      })(laneEntries[l][0], laneEntries[l][1]);
    }
    filterChildren.push(laneBar);
  }

  container.appendChild(el("div", { className: "flow-filter-bar" }, filterChildren));

  if (filtered.length === 0) {
    container.appendChild(
      el("div", { className: "ob-cluster" }, [
        el("span", { className: "flow-muted", text: "No pull requests match this filter." }),
        el("button", {
          type: "button",
          className: "flow-text-link",
          text: "Reset filters",
          onClick: function () {
            appState.prFilter = { status: "all", lane: "all" };
            renderOpenPrsContent(container);
          }
        })
      ])
    );
    return;
  }

  var list = el("div", { className: "flow-pr-list" });
  for (var r = 0; r < filtered.length; r++) {
    list.appendChild(buildPrRow(filtered[r], true));
  }
  container.appendChild(list);
}

function buildPrRow(it, showLane) {
  var url = safeHttpUrl(it.url);
  var statusMeta;
  if (Array.isArray(it.heldBy) && it.heldBy.length > 0 && it.state !== "blocked") {
    statusMeta = { label: "Frozen", status: "stale", icon: "ob-ic-stale" };
  } else if (it.blockerKind === "ci-capacity" && it.state !== "blocked") {
    statusMeta = { label: "CI slot wait", status: "stale", icon: "ob-ic-clock" };
  } else {
    statusMeta = PR_STATE_META[it.state] || { label: cap(it.state || "open"), status: "parked", icon: "ob-ic-clock" };
  }

  var metaChildren = [];
  if (showLane && cleanStr(it.lane)) {
    metaChildren.push(el("span", { className: "ob-lane", text: getLaneName(it.lane) }));
  }
  metaChildren.push(makePill(statusMeta, true));
  if (it.ci === "red") {
    metaChildren.push(makePill({ label: "CI red", status: "blocked", icon: "ob-ic-blocked" }, true));
  } else if (it.ci === "running") {
    metaChildren.push(makePill({ label: "CI running", status: "working", icon: "ob-ic-working" }, true));
  }
  metaChildren.push(el("span", { className: "ob-chip ob-chip--mono", text: "#" + it.number }));
  var ageEl = makeTimeEl(it.updatedAt, { focusable: false, suffix: " ago" });
  if (ageEl) {
    metaChildren.push(ageEl);
  } else if (typeof it.ageHours === "number" && Number.isFinite(it.ageHours)) {
    metaChildren.push(el("span", { className: "flow-muted", text: fmtAgePhrase(it.ageHours * 3600000, "", " ago") }));
  }

  var noteEl = null;
  if (cleanStr(it.blocker)) {
    noteEl = el("span", { className: "flow-pr-row__note", text: "Blocked: " + cleanTokens(it.blocker) });
  } else if (Array.isArray(it.heldBy) && it.heldBy.length > 0) {
    noteEl = el("span", { className: "flow-pr-row__note", text: "Held by landing freeze" });
  } else if (cleanStr(it.next)) {
    noteEl = el("span", { className: "flow-pr-row__note flow-pr-row__note--next", text: "Next: " + cleanTokens(it.next) });
  }

  var rowChildren = [
    el("div", { className: "flow-pr-row__top" }, [
      el("span", { className: "flow-pr-row__title", text: cleanTokens(it.title || "#" + it.number) }),
      url ? svgIcon("ob-ic-external", "ob-icon--sm flow-session__chev") : null
    ]),
    el("div", { className: "flow-pr-row__meta" }, metaChildren),
    noteEl
  ];

  if (url) {
    return el("a", { className: "flow-pr-row", href: url, target: "_blank", rel: "noopener noreferrer" }, rowChildren);
  }
  return el("div", { className: "flow-pr-row" }, rowChildren);
}

/* ---- Fold 3: Today (+ Lazy Chunked Merged Today from flow.merged[]) ---- */

function normalizeEventEntry(raw) {
  if (!isPlainObject(raw)) return null;
  if (raw.type === "group" && isPlainObject(raw.group)) return { kind: "group", data: raw.group };
  if (raw.type === "event" && isPlainObject(raw.event)) return { kind: "event", data: raw.event };
  if (Array.isArray(raw.events)) return { kind: "group", data: raw };
  if (raw.title !== undefined || raw.at !== undefined || raw.id !== undefined) return { kind: "event", data: raw };
  return null;
}

function formatDayHeading(ms, refMs) {
  if (ms === null) return "Undated";
  var dateStr = fmtParisDate(ms);
  if (!dateStr) return "Undated";
  var dayIso = fmtParisIsoDay(ms);
  var refIso = refMs !== null ? fmtParisIsoDay(refMs) : null;
  if (dayIso && refIso && dayIso === refIso) return "Today · " + dateStr;
  if (refMs !== null) {
    var yestIso = fmtParisIsoDay(refMs - 86400000);
    if (dayIso && yestIso && dayIso === yestIso) return "Yesterday · " + dateStr;
  }
  return dateStr;
}

function getEventKindMeta(kind) {
  var k = typeof kind === "string" ? kind : "other";
  return Object.prototype.hasOwnProperty.call(EVENT_KIND_META, k) ? EVENT_KIND_META[k] : EVENT_KIND_META.other;
}

function buildTodayFold() {
  var flow = appState.flow;
  var hasEvents = flow && Array.isArray(flow.events);
  var mergedBundle = getMergedTodayEntries();
  var mergedCount = getMergedTodayCount(mergedBundle);

  if (!hasEvents && mergedCount === 0) {
    return buildFoldShell("fold-today", "Today", "Not reported", [
      makeUnreported("Events unavailable")
    ], { icon: "ob-ic-fold-today" });
  }

  var entries = [];
  if (hasEvents) {
    for (var i = 0; i < flow.events.length; i++) {
      var norm = normalizeEventEntry(flow.events[i]);
      if (norm) entries.push(norm);
    }
  }

  var todayParts = [];
  if (hasEvents) todayParts.push(entries.length + (entries.length === 1 ? " event" : " events"));
  if (mergedCount > 0) todayParts.push(mergedCount + (mergedCount === 1 ? " merge" : " merges"));
  var summaryText = todayParts.join(" · ") || "0 events";

  var bodyNodes = [];
  if (!hasEvents) {
    bodyNodes.push(makeUnreported("Events unavailable"));
  } else if (entries.length === 0) {
    bodyNodes.push(makeEmpty("No events today"));
  } else {
    var refMs = getClockNowMs();
    var dayBuckets = [];
    var bucketByKey = Object.create(null);
    for (var j = 0; j < entries.length; j++) {
      var entry = entries[j];
      var atMs = parseIsoMs(entry.data.at);
      var dayKey = atMs !== null ? fmtParisIsoDay(atMs) || "undated" : "undated";
      if (!bucketByKey[dayKey]) {
        bucketByKey[dayKey] = { heading: formatDayHeading(atMs, refMs), items: [] };
        dayBuckets.push(bucketByKey[dayKey]);
      }
      bucketByKey[dayKey].items.push(entry);
    }

    var timelines = [];
    for (var b = 0; b < dayBuckets.length; b++) {
      var bucket = dayBuckets[b];
      var rowEls = [];
      for (var k = 0; k < bucket.items.length; k++) {
        var item = bucket.items[k];
        rowEls.push(item.kind === "group" ? buildEventGroupRow(item.data, b + "-" + k) : buildEventRow(item.data, false));
      }
      timelines.push(
        el("div", { className: "ob-timeline" }, [
          el("h3", { className: "ob-event-day", text: bucket.heading }),
          el("ol", { className: "ob-events" }, rowEls)
        ])
      );
    }
    bodyNodes.push(el("div", { className: "ob-stack ob-stack--md" }, timelines));
  }

  if (mergedCount > 0) {
    bodyNodes.push(buildMergedTodaySubfold(mergedBundle, mergedCount));
  }

  return buildFoldShell("fold-today", "Today", summaryText, [
    el("div", { className: "ob-stack ob-stack--md" }, bodyNodes)
  ], { icon: "ob-ic-fold-today" });
}

function buildMergedTodaySubfold(mergedBundle, mergedCount) {
  var bodyEl = el("div", { className: "flow-subfold__body ob-stack ob-stack--md" });

  function populateMerged() {
    clearNode(bodyEl);
    var items = mergedBundle.items;
    var feats = [];
    var rest = [];

    if (mergedBundle.source === "flow") {
      for (var i = 0; i < items.length; i++) {
        if (FEAT_RE.test(items[i].title)) feats.push(items[i]);
        else rest.push(items[i]);
      }
    } else {
      var B = getBoard();
      var highlights = new Set(B && isPlainObject(B.shipped) && Array.isArray(B.shipped.highlights) ? B.shipped.highlights : []);
      for (var j = 0; j < items.length; j++) {
        if (highlights.has(items[j].number) || FEAT_RE.test(items[j].title)) feats.push(items[j]);
        else rest.push(items[j]);
      }
    }

    if (feats.length > 0) bodyEl.appendChild(buildChunkedMergedGroup("Features", feats, "feat", populateMerged));
    if (rest.length > 0) bodyEl.appendChild(buildChunkedMergedGroup("Fixes & other", rest, "rest", populateMerged));
    if (feats.length === 0 && rest.length === 0) {
      bodyEl.appendChild(el("p", { className: "flow-muted", text: "Nothing has merged today." }));
    }
  }

  var details = el(
    "details",
    { className: "flow-subfold", "data-details-id": "fold-merged-today" },
    [
      el("summary", { className: "flow-subfold__summary", "data-focus-key": "fold-merged-today" }, [
        svgIcon("ob-ic-chevron", "ob-icon--sm flow-subfold__chev"),
        svgIcon("ob-ic-done", "ob-icon--sm"),
        el("span", { text: "Merged today" }),
        el("span", {
          className: "flow-subfold__meta",
          text: mergedCount + (mergedCount === 1 ? " pull request" : " pull requests")
        })
      ]),
      bodyEl
    ]
  );

  if (appState.mergedTodayLoaded) populateMerged();
  details.addEventListener("toggle", function () {
    if (details.open && !appState.mergedTodayLoaded) {
      appState.mergedTodayLoaded = true;
      populateMerged();
    }
  });
  return details;
}

function buildChunkedMergedGroup(heading, items, limitKey, onExpand) {
  var limit = appState.mergedLimits[limitKey] || MERGED_CHUNK_SIZE;
  var visible = items.slice(0, limit);
  var remaining = items.length - visible.length;

  var list = el("div", { className: "flow-pr-list" });
  for (var i = 0; i < visible.length; i++) {
    var it = visible[i];
    var url = safeHttpUrl(it.url);
    var atMs = parseIsoMs(it.at);
    var hhmm = atMs !== null ? fmtParisHHMM(atMs) : null;
    var rowChildren = [
      el("div", { className: "flow-pr-row__top" }, [
        el("span", { className: "flow-pr-row__title", text: cleanTokens(it.title || "#" + it.number) }),
        url ? svgIcon("ob-ic-external", "ob-icon--sm flow-session__chev") : null
      ]),
      el("div", { className: "flow-pr-row__meta" }, [
        cleanStr(it.lane) ? el("span", { className: "ob-lane", text: it.lane }) : null,
        el("span", { className: "ob-chip ob-chip--mono", text: "#" + it.number }),
        hhmm ? el("span", { className: "flow-muted", text: hhmm + " Paris" }) : null
      ])
    ];
    list.appendChild(
      url
        ? el("a", { className: "flow-pr-row", href: url, target: "_blank", rel: "noopener noreferrer" }, rowChildren)
        : el("div", { className: "flow-pr-row" }, rowChildren)
    );
  }

  var children = [
    el("h4", { className: "ob-h ob-h--eyebrow", text: heading + " · " + items.length }),
    list
  ];

  if (remaining > 0) {
    var step = Math.min(MERGED_CHUNK_SIZE, remaining);
    children.push(
      el("button", {
        type: "button",
        className: "flow-text-link",
        text: "Show " + step + " more (" + remaining + " remaining)",
        onClick: function () {
          appState.mergedLimits[limitKey] = limit + MERGED_CHUNK_SIZE;
          onExpand();
        }
      })
    );
  }

  return el("div", { className: "ob-stack ob-stack--xs" }, children);
}

function buildEventRow(ev, insideGroup) {
  var kindMeta = getEventKindMeta(ev.kind);
  var atMs = parseIsoMs(ev.at);
  var hhmm = atMs !== null ? fmtParisHHMM(atMs) : "—";
  var abs = atMs !== null ? fmtParisAbs(atMs) : null;
  var lane = cleanStr(ev.lane);
  var title = cleanStr(ev.title) || "Not reported";
  var link = safeHttpUrl(ev.link);
  var num = ev.number !== null && ev.number !== undefined && ev.number !== "" ? String(ev.number) : null;

  var bodyParts = [el("span", { text: cleanTokens(title) })];
  if (num !== null) {
    if (link) {
      bodyParts.push(
        el("a", {
          className: "ob-chip ob-chip--link",
          href: link,
          target: "_blank",
          rel: "noopener noreferrer",
          text: "#" + num
        })
      );
    } else {
      bodyParts.push(el("span", { className: "ob-chip ob-chip--mono", text: "#" + num }));
    }
  } else if (link) {
    bodyParts.push(
      el("a", {
        className: "ob-chip ob-chip--link",
        href: link,
        target: "_blank",
        rel: "noopener noreferrer",
        text: "Link"
      })
    );
  }

  var classes = lane ? "ob-event" : "ob-event ob-event--nolane";
  var children = [
    el("time", { className: "ob-event__ts", datetime: cleanStr(ev.at), title: abs, text: hhmm })
  ];
  if (!insideGroup) {
    children.push(
      el("span", { className: "ob-event__rail", "aria-hidden": "true" }, [
        el("span", { className: "ob-event__glyph" }, [svgIcon(kindMeta.icon, "ob-icon--sm")])
      ])
    );
  }
  if (lane) children.push(el("span", { className: "ob-lane", text: lane }));
  children.push(el("span", { className: "ob-event__body" }, bodyParts));
  return el("li", { className: classes, "data-status": kindMeta.status }, children);
}

function buildEventGroupRow(grp, fallbackIdx) {
  var kindMeta = getEventKindMeta(grp.kind);
  var atMs = parseIsoMs(grp.at);
  var fromMs = parseIsoMs(grp.from);
  var hhmm = atMs !== null ? fmtParisHHMM(atMs) : "—";
  var fromHHMM = fromMs !== null ? fmtParisHHMM(fromMs) : null;
  var rangeText = fromHHMM && hhmm !== "—" && fromHHMM !== hhmm ? fromHHMM + "–" + hhmm : hhmm;
  var title = cleanStr(grp.title) || "Event group";
  var grpId = cleanStr(grp.id) || "grp-" + fallbackIdx;

  var subEvents = Array.isArray(grp.events) ? grp.events : [];
  var subEls = [];
  for (var i = 0; i < subEvents.length; i++) {
    if (isPlainObject(subEvents[i])) subEls.push(buildEventRow(subEvents[i], true));
  }

  var details = el(
    "details",
    { className: "flow-event-group", "data-details-id": "evgrp-" + grpId },
    [
      el("summary", { className: "flow-event-group__summary", "data-focus-key": "evgrp-" + grpId }, [
        svgIcon("ob-ic-chevron", "ob-icon--sm flow-event-group__chev"),
        el("span", { text: title }),
        rangeText !== "—" ? el("span", { className: "flow-event-group__range", text: rangeText }) : null
      ]),
      subEls.length > 0
        ? el("ol", { className: "ob-events flow-event-group__list" }, subEls)
        : el("p", { className: "flow-muted", text: "not reported" })
    ]
  );

  return el("li", { className: "ob-event flow-event--group", "data-status": kindMeta.status }, [
    el("time", {
      className: "ob-event__ts",
      datetime: cleanStr(grp.at),
      title: atMs !== null ? fmtParisAbs(atMs) : null,
      text: hhmm
    }),
    el("span", { className: "ob-event__rail", "aria-hidden": "true" }, [
      el("span", { className: "ob-event__glyph" }, [svgIcon(kindMeta.icon, "ob-icon--sm")])
    ]),
    el("div", { className: "ob-event__body" }, [details])
  ]);
}

/* ---- Fold 4: Remaining Capacity (E48-E50, lazy GET /usage, no count until loaded) ---- */

function capacitySummaryText() {
  var u = appState.usage;
  var summaries = computeProviderCapacitySummaries();
  if (summaries) {
    var minPct = null;
    var minProvider = null;
    var totalLimited = 0;
    var anyStale = false;
    for (var i = 0; i < summaries.length; i++) {
      var item = summaries[i];
      if (item.status === "stale") anyStale = true;
      totalLimited += item.limitedCount || 0;
      if (item.pct !== null && (minPct === null || item.pct < minPct)) {
        minPct = item.pct;
        minProvider = item.name;
      }
    }
    if (minPct !== null) {
      return (
        "lowest " +
        minPct +
        "% left" +
        (minProvider ? " (" + minProvider + ")" : "") +
        (totalLimited > 0
          ? " · " + totalLimited + (totalLimited === 1 ? " account limited" : " accounts limited")
          : "")
      );
    }
    if (anyStale) return "Stale";
    var n = summaries.length;
    return n + (n === 1 ? " provider" : " providers");
  }
  if (u.inflight) return "Loading…";
  if (u.error) return "Unavailable";
  return appState.served ? "" : "Offline";
}

function buildCapacityFold() {
  var bodyEl = el("div", { id: "capacity-content" });
  renderCapacityContent(bodyEl);

  return buildFoldShell("fold-capacity", "Remaining capacity", capacitySummaryText(), [bodyEl], {
    domId: "capacity",
    metaId: "capacity-meta",
    icon: "ob-ic-fold-capacity",
    onToggle: function (details) {
      if (details.open) {
        var age = Date.now() - appState.usage.lastAttempt;
        if (!appState.usage.data || age >= USAGE_REOPEN_TTL_MS) {
          fetchUsage(false);
        }
      }
    }
  });
}

function isUsageStale(isoStr) {
  var ms = parseIsoMs(isoStr);
  return ms !== null && Date.now() - ms > USAGE_STALE_MS;
}

function usageWindowInfo(win, accountTime, unavailable) {
  var stale = isUsageStale(accountTime) || win.status === "stale";
  var unknown = win.status === "unknown";
  var known =
    !unavailable &&
    !stale &&
    !unknown &&
    typeof win.remaining === "number" &&
    Number.isFinite(win.remaining) &&
    win.remaining >= 0 &&
    win.remaining <= 1;
  var pct = known ? Math.round(win.remaining * 100) : null;
  var text = stale ? "Stale" : pct === null ? "Unknown" : pct + "%";
  var status =
    pct === null ? (stale ? "stale" : "unknown") : pct <= 10 ? "blocked" : pct <= 25 ? "stale" : "done";
  return { pct: pct, text: text, status: status, stale: stale };
}

function renderCapacityContent(container) {
  var host = container || document.getElementById("capacity-content");
  var metaEl = document.getElementById("capacity-meta");
  if (metaEl) {
    var metaTxt = capacitySummaryText();
    var compactCap = compactFoldNumeral(metaTxt);
    metaEl.textContent = compactCap;
    metaEl.setAttribute("data-full-meta", metaTxt || "");
    metaEl.hidden = !compactCap;
    var capSummary = metaEl.parentElement;
    if (capSummary && capSummary.tagName === "SUMMARY") {
      capSummary.setAttribute("aria-label", metaTxt ? "Remaining capacity: " + metaTxt : "Remaining capacity");
    }
  }
  if (!container) {
    renderCapacityInstrument();
  }
  if (!host) return;
  clearNode(host);

  var u = appState.usage;
  var headLeft = [el("span", { className: "flow-muted", text: "Europe/Paris" })];
  if (u.data && cleanStr(u.data.asOf)) {
    var asOfMs = parseIsoMs(u.data.asOf);
    if (asOfMs !== null) {
      headLeft.push(
        el("span", {
          className: isUsageStale(u.data.asOf) ? "ob-time ob-time--stale" : "flow-muted",
          text: "· " + fmtParisShortAbs(asOfMs) + " Paris"
        })
      );
    }
  }

  var refreshBtn = appState.served
    ? el("button", {
        type: "button",
        className: "ob-btn ob-btn--secondary ob-btn--sm",
        "data-focus-key": "capacity-refresh",
        "aria-busy": u.inflight ? "true" : null,
        disabled: Boolean(u.inflight),
        text: u.inflight ? "Loading…" : "Refresh",
        onClick: function () { fetchUsage(true); }
      })
    : null;

  host.appendChild(
    el("div", { className: "flow-cap-head" }, [
      el("div", { className: "ob-cluster ob-cluster--xs" }, headLeft),
      refreshBtn
    ])
  );

  var notice = !appState.served && !u.data
    ? "Usage unavailable in offline static export."
    : u.error
      ? u.data
        ? "Refresh failed — showing cached snapshot."
        : "Usage unavailable."
      : u.inflight && !u.data
        ? "Loading usage…"
        : null;

  if (notice) host.appendChild(el("p", { className: "flow-muted", role: "status", text: notice }));
  if (!u.data) return;

  var providers = Array.isArray(u.data.providers) ? u.data.providers.filter(isPlainObject) : [];
  if (providers.length === 0) {
    host.appendChild(el("p", { className: "flow-muted", text: "No providers reported" }));
    return;
  }

  var grid = el("div", { className: "flow-cap-grid" });
  for (var p = 0; p < providers.length; p++) {
    var prov = providers[p];
    var pName = cleanStr(prov.name) || "Provider";
    var accounts = Array.isArray(prov.accounts) ? prov.accounts.filter(isPlainObject) : [];
    var accEls = [];

    for (var a = 0; a < accounts.length; a++) {
      var acc = accounts[a];
      var accTime = cleanStr(acc.asOf) || cleanStr(u.data.asOf);
      var accTimeMs = parseIsoMs(accTime);
      var accStale = isUsageStale(accTime);
      var wins = Array.isArray(acc.windows) ? acc.windows.filter(isPlainObject) : [];
      var winEls = [];

      for (var w = 0; w < wins.length; w++) {
        var win = wins[w];
        var info = usageWindowInfo(win, accTime, Boolean(prov.unavailable));
        var wLabel = cleanStr(win.label) || "Window";
        var resetMs = parseIsoMs(win.reset);
        var resetStr = resetMs !== null ? fmtParisShortAbs(resetMs) : "Unknown";
        var statusWord = cleanStr(win.status);

        var meterAttrs = {
          className: info.pct === null ? "flow-meter flow-meter--unknown" : "flow-meter",
          "data-status": info.status
        };
        if (info.pct !== null) {
          meterAttrs.role = "meter";
          meterAttrs["aria-label"] = wLabel + " remaining";
          meterAttrs["aria-valuemin"] = "0";
          meterAttrs["aria-valuemax"] = "100";
          meterAttrs["aria-valuenow"] = String(info.pct);
        }

        var capWinNode = el("div", {
          className: "flow-cap-win",
          "data-status": info.status,
          role: "group",
          "aria-label": pName + " " + (cleanStr(acc.label) || "Account") + ", " + wLabel + ": " + (info.pct !== null ? info.pct + "% remaining" : info.text) + (resetMs !== null ? ", resets " + resetStr + " Paris" : "")
        }, [
            el("div", { className: "flow-cap-win__top" }, [
              el("span", { text: wLabel }),
              el("span", { className: "ob-cluster ob-cluster--xs" }, [
                statusWord === "limited"
                  ? el("span", { className: "ob-chip", "data-status": "blocked", text: "limited" })
                  : null,
                el("span", {
                  className: "flow-muted",
                  title: resetMs !== null ? fmtParisAbs(resetMs) : "Reset time unknown",
                  text: "resets " + resetStr
                }),
                el("span", {
                  className: "flow-cap-win__pct",
                  text: info.pct !== null ? info.text + " remaining" : info.text
                })
              ])
            ]),
            el(
              "div",
              meterAttrs,
              info.pct !== null
                ? [el("div", { className: "flow-meter__fill", style: { width: info.pct + "%" } })]
                : null
            )
        ]);
        (function (node, accLabel, label, inf, rMs) {
          attachTip(node, function () {
            return capWindowSpec(pName, accLabel, { label: label, pct: inf.pct, text: inf.text, status: inf.status, resetMs: rMs });
          }, null);
        })(capWinNode, cleanStr(acc.label) || "Account", wLabel, info, resetMs);
        winEls.push(capWinNode);
      }

      if (winEls.length === 0) {
        winEls.push(el("p", { className: "flow-muted", text: "No window data reported" }));
      }

      accEls.push(
        el("div", { className: "flow-cap-account" }, [
          el("div", { className: "flow-cap-account__head" }, [
            el("span", { className: "ob-h ob-h--sm", text: cleanStr(acc.label) || "Account" }),
            el("span", { className: "ob-cluster ob-cluster--xs" }, [
              accStale ? makePill({ label: "Stale", status: "stale", icon: "ob-ic-stale" }, true) : null,
              accTimeMs !== null
                ? el("span", {
                    className: "flow-muted",
                    title: fmtParisAbs(accTimeMs),
                    text: "Snapshot " + fmtParisShortAbs(accTimeMs)
                  })
                : null
            ])
          ]),
          el("div", { className: "ob-stack ob-stack--sm" }, winEls)
        ])
      );
    }

    if (accEls.length === 0) {
      accEls.push(
        el("p", {
          className: "flow-muted",
          text: prov.unavailable ? "Usage unavailable" : "No accounts reported"
        })
      );
    }

    grid.appendChild(
      el("section", { className: "flow-cap-provider", "aria-label": pName }, [
        el("div", { className: "flow-cap-provider__head" }, [
          el("h3", { className: "ob-h ob-h--sm", text: pName }),
          prov.unavailable
            ? makePill({ label: "Unavailable", status: "unknown", icon: "ob-ic-unknown" }, true)
            : null
        ]),
        el("div", { className: "ob-stack ob-stack--sm" }, accEls)
      ])
    );
  }
  host.appendChild(grid);
}

function fetchUsage(force) {
  if (appState.isFixture && appState.fixtureUsage) {
    // A fixture page never reads the live capacity.
    appState.usage.data = appState.fixtureUsage;
    appState.usage.error = false;
    appState.usage.lastAttempt = Date.now();
    renderCapacityContent();
    return;
  }
  if (!appState.served || appState.usage.inflight) return;
  if (!force && appState.usage.lastAttempt > 0 && Date.now() - appState.usage.lastAttempt < USAGE_REOPEN_TTL_MS && appState.usage.data) {
    return;
  }
  appState.usage.lastAttempt = Date.now();
  var req = fetch("/usage", { cache: "no-store", headers: { Accept: "application/json" } })
    .then(function (res) {
      if (!res.ok) throw new Error("HTTP " + res.status);
      return res.json();
    })
    .then(function (result) {
      appState.usage.data = result;
      appState.usage.error = false;
    })
    .catch(function () {
      appState.usage.error = true;
    })
    .finally(function () {
      appState.usage.inflight = null;
      renderCapacityContent();
    });
  appState.usage.inflight = req;
  renderCapacityContent();
}

function openCapacitySection() {
  var capFold = document.getElementById("capacity");
  if (!capFold) return;
  capFold.open = true;
  fetchUsage(false);
  scrollToTarget(capFold, "summary");
}

/* ---- Fold 5: Data Gaps & Sync (E51/E60) ---- */

function buildGapsFold() {
  var flow = appState.flow;
  var S = getLegacy();
  var hasGaps = flow && Array.isArray(flow.dataGaps);
  var hasStale = S && Array.isArray(S.stale);

  var gaps = [];
  if (hasGaps) {
    for (var i = 0; i < flow.dataGaps.length; i++) {
      var s = cleanStr(flow.dataGaps[i]);
      if (s) gaps.push(s);
    }
  }
  var claimGaps = getUnconfirmedOperatorClaims(getAskIndex());
  var totalGaps = gaps.length + claimGaps.length;
  var hasDataGapSection = hasGaps || claimGaps.length > 0;
  var staleList = hasStale ? S.stale.filter(isPlainObject) : [];

  var gapParts = [];
  if (totalGaps > 0) {
    gapParts.push(totalGaps + (totalGaps === 1 ? " gap" : " gaps"));
  }
  if (hasStale && staleList.length > 0) {
    gapParts.push(staleList.length + (staleList.length === 1 ? " sync check" : " sync checks"));
  }
  var summaryText = !hasDataGapSection && !hasStale
    ? "Not reported"
    : gapParts.length > 0
      ? gapParts.join(" · ")
      : "All in sync";
  var hasAttention = totalGaps > 0 || staleList.length > 0;

  var bodyNodes = [];
  if (!hasDataGapSection && !hasStale) {
    bodyNodes.push(makeUnreported("Data gap report unavailable"));
  } else {
    if (hasDataGapSection) {
      if (totalGaps === 0) {
        bodyNodes.push(makeEmpty("No gaps reported"));
      } else {
        var gapItems = gaps.map(function (g) { return el("li", { text: g }); });
        for (var cg = 0; cg < claimGaps.length; cg++) {
          gapItems.push(
            el("li", { className: "flow-gap-claim" }, [
              el("span", { className: "ob-lane flow-gap-lane", text: claimGaps[cg].name }),
              el("span", { text: "says it waits on you, but nothing is asked" })
            ])
          );
        }
        bodyNodes.push(
          el("div", { className: "ob-stack ob-stack--xs" }, [
            el("h3", { className: "ob-h ob-h--eyebrow", text: "Data gaps · " + totalGaps }),
            el("ul", { className: "flow-gaps" }, gapItems)
          ])
        );
      }
    }
    if (hasStale) {
      if (staleList.length === 0) {
        bodyNodes.push(
          el("div", { className: "ob-stack ob-stack--xs" }, [
            el("h3", { className: "ob-h ob-h--eyebrow", text: "Sync & stale checks" }),
            el("p", { className: "flow-muted", text: "Everything is in sync." })
          ])
        );
      } else {
        var rows = staleList.map(function (x) {
          return el("li", { className: "flow-sync-row" }, [
            cleanStr(x.lane) ? el("span", { className: "ob-lane", text: getLaneName(x.lane) }) : null,
            el("span", { text: cleanTokens(x.reason || x.item || "Sync mismatch") })
          ]);
        });
        bodyNodes.push(
          el("div", { className: "ob-stack ob-stack--xs" }, [
            el("h3", {
              className: "ob-h ob-h--eyebrow",
              text: "Sync & stale checks · " + staleList.length + (staleList.length === 1 ? " sync check" : " sync checks")
            }),
            el("ul", { className: "flow-sync-list" }, rows)
          ])
        );
      }
    }
  }

  return buildFoldShell("fold-gaps", "Data gaps & sync", summaryText, [
    el("div", { className: "ob-stack ob-stack--md" }, bodyNodes)
  ], { icon: "ob-ic-fold-gaps", attention: hasAttention });
}

/* --------------------------------------------------------------------------
   Safe DOM-only Markdown Subset Renderer (for Release Notes)
   -------------------------------------------------------------------------- */

function renderMarkdownInline(text) {
  var S = getLegacy();
  var sha = S && isPlainObject(S.releaseRun) ? cleanStr(S.releaseRun.sha) : null;
  var repo = S ? cleanStr(S.repo) : null;
  var re = /!\[[^\]]*\]\([^)]*\)|\{\{\s*ticket\s*:\s*(\d+)\s*\}\}|\[([^\]]+)\]\(([^)]+)\)|\*\*([^*]+)\*\*|\*([^*]+)\*|`([^`]+)`/gi;
  var nodes = [];
  var last = 0;
  var m;
  while ((m = re.exec(text)) !== null) {
    if (m.index > last) {
      nodes.push(document.createTextNode(cleanTokens(text.slice(last, m.index))));
    }
    if (m[1]) {
      nodes.push(el("span", { className: "ob-chip ob-chip--mono", text: "ticket #" + m[1] }));
    } else if (m[2] && m[3]) {
      var href = safeHttpUrl(m[3]);
      if (!href && sha && repo && /^(?:\/|[^:]+$)/.test(m[3]) && !/(?:^|\/)media\//i.test(m[3])) {
        href = safeHttpUrl("https://github.com/" + repo + "/blob/" + sha + "/release-notes/" + m[3].replace(/^\/+/, ""));
      }
      if (href) {
        nodes.push(el("a", { href: href, target: "_blank", rel: "noopener noreferrer", text: cleanTokens(m[2]) }));
      } else {
        nodes.push(document.createTextNode(cleanTokens(m[2])));
      }
    } else if (m[4]) {
      nodes.push(el("strong", { text: cleanTokens(m[4]) }));
    } else if (m[5]) {
      nodes.push(el("em", { text: cleanTokens(m[5]) }));
    } else if (m[6]) {
      nodes.push(el("code", { text: m[6] }));
    }
    last = m.index + m[0].length;
  }
  if (last < text.length) nodes.push(document.createTextNode(cleanTokens(text.slice(last))));
  return nodes;
}

function renderMarkdownDom(text) {
  var wrap = el("div", { className: "flow-md" });
  var lines = String(text || "").split("\n");
  var ul = null;
  for (var i = 0; i < lines.length; i++) {
    var line = lines[i];
    var h = /^(#{1,4})\s+(.+)$/.exec(line);
    var b = /^\s*[-*]\s+(.+)$/.exec(line);
    if (!b) ul = null;
    if (h) {
      var level = Math.min(6, h[1].length + 2);
      wrap.appendChild(el("h" + level, null, renderMarkdownInline(h[2])));
    } else if (b) {
      if (!ul) {
        ul = el("ul");
        wrap.appendChild(ul);
      }
      ul.appendChild(el("li", null, renderMarkdownInline(b[1])));
    } else if (line.trim() && !/^\s*!\[/.test(line)) {
      wrap.appendChild(el("p", null, renderMarkdownInline(line)));
    }
  }
  return wrap;
}

/* --------------------------------------------------------------------------
   Single Drawer with Multi-View Router & Back Stack
   -------------------------------------------------------------------------- */

function makeDlRow(term, content) {
  return el("div", { className: "flow-dl__row" }, [
    el("dt", { text: term }),
    el("dd", null, [content])
  ]);
}

function makeDrawerSection(title, children, count) {
  return el("section", { className: "flow-drawer__section" }, [
    el("h3", { className: "ob-h ob-h--eyebrow", text: count != null ? title + " · " + count : title }),
    children
  ]);
}

function buildStepView(stepId) {
  var flow = appState.flow;
  if (!flow || !isPlainObject(flow.release) || !Array.isArray(flow.release.steps)) return null;
  var step = null;
  for (var i = 0; i < flow.release.steps.length; i++) {
    var s = flow.release.steps[i];
    if (isPlainObject(s) && (cleanStr(s.id) === stepId || "step-" + i === stepId)) {
      step = s;
      break;
    }
  }
  if (!step) return null;

  var meta = getFlowStatusMeta(step.status);
  var title = cleanStr(step.label) || "Release step";
  var owner = cleanStr(step.owner);
  var detail = cleanStr(step.detail);
  var links = getSafeLinks(step.links);
  var sinceEl = makeTimeEl(step.since, { align: "start", suffix: " ago" });

  var badges = [makePill(meta, true)];
  if (owner) badges.push(el("span", { className: "ob-lane", text: owner }));

  var rows = [];
  if (detail) rows.push(makeDlRow("Detail", detail));
  rows.push(makeDlRow("Owner", owner || makeInlineUnreported()));
  rows.push(makeDlRow("Since", sinceEl || makeInlineUnreported()));

  var body = [el("dl", { className: "flow-dl" }, rows)];
  if (step.status === "needs-you") {
    var stepAct = links.length > 0 ? links[0].url : null;
    body.unshift(
      el("div", { className: "flow-drawer__actions" }, [
        stepAct
          ? el("a", {
              className: "ob-btn ob-btn--primary ob-btn--sm",
              href: stepAct,
              target: "_blank",
              rel: "noopener noreferrer",
              text: cleanStr(step.id) === "approval" ? "Approve on GitHub" : "Open on GitHub"
            })
          : el("p", { className: "cp-act__plain", text: "This step waits for you. No link was found; do it yourself: " + title })
      ])
    );
  }
  var ownerLaneId = findLaneIdByOwner(owner);
  if (ownerLaneId) {
    body.push(
      el("div", { className: "flow-drawer__actions" }, [
        el("button", {
          type: "button",
          className: "ob-btn ob-btn--secondary ob-btn--sm",
          text: "Open " + owner + " lane",
          onClick: function () { openDrawer("lane", ownerLaneId, null, { pushBack: true }); }
        })
      ])
    );
  }
  if (links.length > 0) {
    body.push(
      makeDrawerSection(
        "Links",
        el(
          "div",
          { className: "ob-cluster" },
          links.map(function (l) {
            return el(
              "a",
              { className: "ob-chip ob-chip--link", href: l.url, target: "_blank", rel: "noopener noreferrer" },
              [svgIcon("ob-ic-link", "ob-icon--sm"), el("span", { text: l.label })]
            );
          })
        )
      )
    );
  }
  return { title: title, sub: null, badges: badges, body: body };
}

function buildStageView(stageKey) {
  var flow = appState.flow;
  if (!flow || !Array.isArray(flow.goals) || typeof stageKey !== "string") return null;
  var sep = stageKey.lastIndexOf("::");
  if (sep <= 0) return null;
  var goalId = stageKey.slice(0, sep);
  var idx = Number(stageKey.slice(sep + 2));
  if (!Number.isInteger(idx) || idx < 0) return null;

  var goal = null;
  for (var i = 0; i < flow.goals.length; i++) {
    var candidate = flow.goals[i];
    if (!isPlainObject(candidate)) continue;
    var cid = cleanStr(candidate.id) || "goal-" + i;
    if (cid === goalId) {
      goal = candidate;
      break;
    }
  }
  if (!goal || !Array.isArray(goal.stages)) return null;
  var stages = goal.stages.filter(isPlainObject);
  var st = stages[idx];
  if (!st) return null;

  var goalTitle = cleanStr(goal.title) || "Goal";
  var meta = getFlowStatusMeta(st.status);
  var title = cleanStr(st.label) || "Goal stage";
  var owner = cleanStr(st.owner);
  var detail = cleanStr(st.detail);
  var links = getSafeLinks(st.links);
  var sinceEl = makeTimeEl(st.since, { align: "start", suffix: " ago" });

  var badges = [makePill(meta, true)];
  if (owner) badges.push(el("span", { className: "ob-lane", text: owner }));

  var rows = [
    makeDlRow("Goal", goalTitle),
    makeDlRow("Stage", (idx + 1) + " of " + stages.length)
  ];
  if (detail) rows.push(makeDlRow("Detail", detail));
  rows.push(makeDlRow("Owner", owner || makeInlineUnreported()));
  rows.push(makeDlRow("Since", sinceEl || makeInlineUnreported()));

  var body = [el("dl", { className: "flow-dl" }, rows)];

  var laneIdsToOpen = [];
  var seenLaneIds = new Set();
  var ownerLaneId = findLaneIdByOwner(owner);
  if (ownerLaneId) {
    seenLaneIds.add(ownerLaneId);
    laneIdsToOpen.push({ id: ownerLaneId, label: "Open " + owner + " lane" });
  }
  if (Array.isArray(goal.lanes)) {
    for (var k = 0; k < goal.lanes.length; k++) {
      var gl = cleanStr(goal.lanes[k]);
      var lid = findLaneIdByOwner(gl);
      if (lid && !seenLaneIds.has(lid)) {
        seenLaneIds.add(lid);
        laneIdsToOpen.push({ id: lid, label: "Open " + gl.toUpperCase() + " lane" });
      }
    }
  }
  if (laneIdsToOpen.length > 0) {
    body.push(
      el(
        "div",
        { className: "flow-drawer__actions" },
        laneIdsToOpen.map(function (entry) {
          return el("button", {
            type: "button",
            className: "ob-btn ob-btn--secondary ob-btn--sm",
            text: entry.label,
            onClick: function () { openDrawer("lane", entry.id, null, { pushBack: true }); }
          });
        })
      )
    );
  }

  var goalDeps = getFlowDependencies().filter(function (d) { return d.goalId === goalId; });
  if (goalDeps.length > 0) {
    body.push(
      makeDrawerSection(
        "Goal waits",
        el("ul", { className: "flow-deps-list" }, goalDeps.map(buildDependencyRow)),
        goalDeps.length
      )
    );
  }

  if (links.length > 0) {
    body.push(
      makeDrawerSection(
        "Links",
        el(
          "div",
          { className: "ob-cluster" },
          links.map(function (l) {
            return el(
              "a",
              { className: "ob-chip ob-chip--link", href: l.url, target: "_blank", rel: "noopener noreferrer" },
              [svgIcon("ob-ic-link", "ob-icon--sm"), el("span", { text: l.label })]
            );
          })
        )
      )
    );
  }

  return { title: title, sub: goalTitle, badges: badges, body: body };
}

function buildLaneView(laneId) {
  var fl = findFlowLane(laneId);
  var rl = findRawLane(laneId);
  var bl = findBoardLane(laneId);
  if (!fl && !rl && !bl) return null;

  var name = (fl && cleanStr(fl.name)) || (bl && cleanStr(bl.name)) || (rl && cleanStr(rl.name)) || laneId;
  var tab = (rl && isPlainObject(rl.session) && cleanStr(rl.session.tab)) || (bl && cleanStr(bl.tab)) || null;

  var paneId =
    (fl && isValidPaneId(fl.paneId) ? fl.paneId : null) ||
    (rl && isPlainObject(rl.session) && isValidPaneId(rl.session.paneId) ? rl.session.paneId : null) ||
    (bl && isValidPaneId(bl.paneId) ? bl.paneId : null);

  // Prefer lane.sessionKey & lane.held from final FlowView contract
  var sessionKey =
    (fl && cleanStr(fl.sessionKey)) ||
    (rl && isPlainObject(rl.session) && cleanStr(rl.session.sessionKey)) ||
    sessionKeyForPane(paneId);
  var heldFallback = fl && typeof fl.held === "boolean" ? fl.held : undefined;
  var held = isSessionHeld(sessionKey, heldFallback);

  var nowText = (fl && cleanStr(fl.now)) || (bl && cleanStr(bl.now)) || (rl && cleanStr(rl.now));
  var bMeta = bl && isPlainObject(bl.board) ? bl.board : null;
  var forText = bMeta && bMeta.reported !== false ? cleanStr(bMeta.for) : null;
  var waitingOn = (fl && cleanStr(fl.waitingOn)) || (bMeta && bMeta.reported !== false ? cleanStr(bMeta.waitingOn) : null);

  var askIdx = getAskIndex();
  var candidate = fl || rl || { id: laneId, name: name, sessionKey: sessionKey, paneId: paneId, waitingOn: waitingOn };
  var hasAsk = !held && sessionHasAsk(candidate, askIdx, true);
  var isClaim = isUnconfirmedOperatorClaim({ waitingOn: waitingOn }, held, hasAsk);
  var hMeta = getLaneStatusMeta(
    fl || { health: bl && bl.state === "working" ? "working" : "idle" },
    held,
    hasAsk,
    isClaim
  );

  var badges = [makePill(hMeta, true)];

  // Secondary health flags from flow.lanes[].flags as small chips
  if (fl && Array.isArray(fl.flags)) {
    for (var fi = 0; fi < fl.flags.length; fi++) {
      var flagKey = cleanStr(fl.flags[fi]);
      if (!flagKey || flagKey === fl.health) continue;
      var fMeta = getHealthMeta(flagKey);
      badges.push(el("span", { className: "ob-chip", "data-status": fMeta.status, text: fMeta.label }));
    }
  }

  if (tab && tab.toLowerCase() !== name.toLowerCase()) {
    badges.push(el("span", { className: "ob-chip", text: tab }));
  }

  var manIso = (rl && cleanStr(rl.manifestUpdatedAt)) || (bl && cleanStr(bl.manifestUpdatedAt));
  var manMs = parseIsoMs(manIso);
  if (manMs !== null) {
    badges.push(
      el("span", {
        className: "ob-chip",
        title: "Notes updated " + fmtParisAbs(manMs),
        text: "Notes " + fmtAge(Math.max(0, getClockNowMs() - manMs)) + " old"
      })
    );
  } else if (rl && typeof rl.manifestAgeHours === "number") {
    badges.push(el("span", { className: "ob-chip", text: "Notes " + fmtAge(rl.manifestAgeHours * 3600000) + " old" }));
  }

  var body = [];

  var actionEls = [];
  if (paneId !== null) actionEls.push(makeJumpButton(paneId, name, "drawer-jump-" + laneId, true));
  if (sessionKey) actionEls.push(makeHoldButton(sessionKey, name, "drawer-hold-" + laneId, { held: heldFallback }));
  if (actionEls.length > 0) body.push(el("div", { className: "flow-drawer__actions" }, actionEls));

  var owns = rl && cleanStr(rl.owns);
  var notTheirs = rl && cleanStr(rl.doesNotOwn);
  if (owns || notTheirs) {
    body.push(
      makeDrawerSection(
        "Mission",
        el("div", { className: "ob-stack ob-stack--xs" }, [
          owns ? el("p", { className: "flow-prose", text: cleanTokens(owns) }) : null,
          notTheirs ? el("p", { className: "flow-muted", text: "Out of scope: " + cleanTokens(notTheirs) }) : null
        ])
      )
    );
  }

  var sinceIso = (fl && cleanStr(fl.since)) || (bMeta && bMeta.reported !== false ? cleanStr(bMeta.since) : null);
  var reason = fl && cleanStr(fl.reason);
  var goalId = fl && cleanStr(fl.goalId);
  var goalTitle = goalId === "release" ? "Next release" : goalId ? appState.goalTitlesById[goalId] || goalId : null;

  var dlRows = [];
  if (nowText) dlRows.push(makeDlRow("Now", cleanTokens(nowText)));
  if (forText) dlRows.push(makeDlRow("For", cleanTokens(forText)));
  if (waitingOn) {
    dlRows.push(
      makeDlRow(
        "Waiting on",
        isClaim
          ? "Says it waits on you · nothing asked" + (isBareOperatorText(waitingOn) ? "" : " (" + cleanTokens(waitingOn) + ")")
          : cleanTokens(waitingOn)
      )
    );
  }
  if (sinceIso) {
    var sEl = makeTimeEl(sinceIso, { align: "start", suffix: " ago" });
    if (sEl) dlRows.push(makeDlRow("Since", sEl));
  }
  if (reason) dlRows.push(makeDlRow("Status note", cleanTokens(reason)));
  if (goalTitle) dlRows.push(makeDlRow("Goal", goalTitle));

  if (dlRows.length > 0) {
    var nowChildren = [el("dl", { className: "flow-dl" }, dlRows)];
    if (bl && Array.isArray(bl.waitingOn) && bl.waitingOn.length > 0) {
      var waitChips = [];
      for (var w = 0; w < bl.waitingOn.length; w++) {
        var wo = bl.waitingOn[w];
        if (!isPlainObject(wo)) continue;
        waitChips.push(
          el("button", {
            type: "button",
            className: "ob-chip ob-chip--link",
            text: (wo.lane ? "Waiting on " : "") + cleanTokens(wo.label) + " · " + wo.count,
            onClick: (function (item) {
              return function () { openDrawer(item.lane ? "lane" : "stuck", item.on, null, { pushBack: true }); };
            })(wo)
          })
        );
      }
      if (waitChips.length > 0) nowChildren.push(el("div", { className: "ob-cluster ob-cluster--xs" }, waitChips));
    }
    body.push(makeDrawerSection("Current work", el("div", { className: "ob-stack ob-stack--sm" }, nowChildren)));
  }

  var laneAsks = computeActiveAsks().filter(function (a) {
    return (
      a.lane === laneId ||
      (sessionKey && a.sessionKey === sessionKey) ||
      (paneId !== null && a.paneId === paneId)
    );
  });
  var queuedStrings = bl && Array.isArray(bl.queued) ? bl.queued.map(cleanStr).filter(Boolean) : [];
  if (laneAsks.length > 0 || queuedStrings.length > 0) {
    var qNodes = [];
    for (var qa = 0; qa < laneAsks.length; qa++) qNodes.push(buildAskListRow(laneAsks[qa]));
    for (var qs = 0; qs < queuedStrings.length; qs++) qNodes.push(el("p", { className: "flow-prose", text: cleanTokens(queuedStrings[qs]) }));
    body.push(makeDrawerSection("Queue", el("div", { className: "ob-stack ob-stack--xs" }, qNodes), laneAsks.length + queuedStrings.length));
  }

  var allItems = getItems();
  var prs = [];
  var issues = [];
  for (var itIdx = 0; itIdx < allItems.length; itIdx++) {
    var it = allItems[itIdx];
    if (it.lane !== laneId) continue;
    if (isOpenPR(it)) prs.push(it);
    else if (it.kind === "issue" && it.state !== "closed" && it.state !== "merged") issues.push(it);
  }

  if (prs.length > 0) body.push(buildExpandableWorkSection("Open pull requests", prs, "prs:" + laneId));
  if (issues.length > 0) body.push(buildExpandableWorkSection("Issue inventory", issues, "issues:" + laneId));

  // Landed today (up to 8): prefer flow.merged filtered by lane name, fallback to legacy items
  var mergedBundle = getMergedTodayEntries();
  var laneLanded = mergedBundle.items.filter(function (m) {
    return (m.lane && m.lane.toUpperCase() === name.toUpperCase()) || m.laneId === laneId;
  });
  if (laneLanded.length > 0) {
    var landedList = el("div", { className: "flow-pr-list" });
    var lim = Math.min(8, laneLanded.length);
    for (var m = 0; m < lim; m++) {
      var lm = laneLanded[m];
      var lUrl = safeHttpUrl(lm.url);
      var lAtMs = parseIsoMs(lm.at);
      var lChildren = [
        el("div", { className: "flow-pr-row__top" }, [
          el("span", { className: "flow-pr-row__title", text: cleanTokens(lm.title || "#" + lm.number) }),
          lUrl ? svgIcon("ob-ic-external", "ob-icon--sm flow-session__chev") : null
        ]),
        el("div", { className: "flow-pr-row__meta" }, [
          el("span", { className: "ob-chip ob-chip--mono", text: "#" + lm.number }),
          lAtMs !== null ? el("span", { className: "flow-muted", text: fmtParisHHMM(lAtMs) + " Paris" }) : null
        ])
      ];
      landedList.appendChild(
        lUrl
          ? el("a", { className: "flow-pr-row", href: lUrl, target: "_blank", rel: "noopener noreferrer" }, lChildren)
          : el("div", { className: "flow-pr-row" }, lChildren)
      );
    }
    body.push(makeDrawerSection("Landed today", landedList, laneLanded.length));
  }

  return { title: name, sub: null, badges: badges, body: body };
}

function buildOtherSessionView(sessionKey) {
  var s = findOtherSession(sessionKey);
  if (!s) return null;
  var askIdx = getAskIndex();
  var held = isSessionHeld(extractItemSessionKey(s), s.held);
  var hasAsk = !held && sessionHasAsk(s, askIdx, false);
  var isClaim = isUnconfirmedOperatorClaim(s, held, hasAsk);
  var hMeta = held
    ? { status: "held", icon: "ob-ic-parked", label: "Held" }
    : hasAsk
      ? { status: "waiting-you", icon: "ob-ic-waiting-you", label: "Waiting on you" }
      : s.health === "waiting" && isClaim
        ? { status: "unknown", icon: "ob-ic-unknown", label: "Waiting · unconfirmed", pillClass: "ob-pill--unconfirmed" }
        : s.health
          ? getHealthMeta(s.health)
          : s.working
            ? HEALTH_META.working
            : HEALTH_META.idle;

  var badges = [makePill(hMeta, true)];
  if (s.session) badges.push(el("span", { className: "ob-chip", text: s.session }));

  var body = [];
  var actions = [];
  if (s.paneId !== null) actions.push(makeJumpButton(s.paneId, s.name, "session-drawer-jump-" + s.id, true));
  if (s.sessionKey) actions.push(makeHoldButton(s.sessionKey, s.name, "session-drawer-hold-" + s.id, { held: s.held }));
  if (actions.length > 0) body.push(el("div", { className: "flow-drawer__actions" }, actions));

  var rows = [];
  if (s.reason) rows.push(makeDlRow("Status", s.reason));
  if (s.waitingOn) {
    rows.push(
      makeDlRow(
        "Waiting on",
        isClaim
          ? "Says it waits on you · nothing asked" + (isBareOperatorText(s.waitingOn) ? "" : " (" + cleanTokens(s.waitingOn) + ")")
          : s.waitingOn
      )
    );
  }
  if (s.quietMs != null) rows.push(makeDlRow("Quiet", fmtAgePhrase(s.quietMs, "", " ago")));
  rows.push(makeDlRow("Managed", "Not managed"));
  body.push(el("dl", { className: "flow-dl" }, rows));

  return { title: s.tab || s.name, sub: s.session || null, badges: badges, body: body };
}

function buildExpandableWorkSection(title, items, expandKey) {
  var expanded = appState.laneWorkExpanded.has(expandKey);
  var visible = expanded || items.length <= 8 ? items : items.slice(0, 8);
  var list = el("div", { className: "flow-pr-list" });
  for (var i = 0; i < visible.length; i++) list.appendChild(buildPrRow(visible[i], false));
  var children = [list];
  if (items.length > 8) {
    children.push(
      el("button", {
        type: "button",
        className: "flow-text-link",
        "aria-expanded": expanded ? "true" : "false",
        text: expanded ? "Show fewer" : "Show all " + items.length,
        onClick: function () {
          if (appState.laneWorkExpanded.has(expandKey)) appState.laneWorkExpanded.delete(expandKey);
          else appState.laneWorkExpanded.add(expandKey);
          rerenderCurrentDrawer();
        }
      })
    );
  }
  return makeDrawerSection(title, el("div", { className: "ob-stack ob-stack--xs" }, children), items.length);
}

function buildRelayView() {
  var relay = computeRelayReport();
  var body = [el("p", { className: "flow-prose", role: "status", text: relay.summary })];

  if (relay.groups) {
    var ul = el("ul", { className: "flow-receipt-list" });
    for (var r = 0; r < RECEIPT_ORDER.length; r++) {
      var key = RECEIPT_ORDER[r][0];
      var label = RECEIPT_ORDER[r][1];
      var list = relay.groups[key];
      if (!list || list.length === 0) continue;

      var chips = [];
      for (var i = 0; i < list.length; i++) {
        (function (entry) {
          chips.push(
            el("button", {
              type: "button",
              className: "ob-chip ob-chip--link",
              text: entry.name + (entry.duplicate ? " (duplicate counted once)" : ""),
              onClick: function () { openDrawer("lane", entry.id, null, { pushBack: true }); }
            })
          );
        })(list[i]);
      }

      ul.appendChild(
        el("li", { className: "flow-receipt-group" }, [
          el("span", { className: "flow-receipt-group__label", text: label + " · " + list.length }),
          el("div", { className: "ob-cluster ob-cluster--xs" }, chips)
        ])
      );
    }
    body.push(ul);

    if (relay.groups.paused && relay.groups.paused.length > 0) {
      body.push(
        el("p", {
          className: "flow-muted",
          text: "Open forms stay open. To defer one, message that session in Tern instead of submitting."
        })
      );
    }
  }

  return {
    title: "Presence relay",
    sub: relay.saved,
    badges: relay.healthy
      ? [makePill({ label: "Confirmed", status: "done", icon: "ob-ic-done" }, true)]
      : [makePill({ label: relay.shortAlert, status: "stale", icon: "ob-ic-stale" }, true)],
    body: body
  };
}

function buildAwayView() {
  var S = getLegacy();
  if (!S || !isPlainObject(S.presence) || S.presence.mode !== "away") {
    return {
      title: "Review activity",
      sub: "You are currently available.",
      badges: [],
      body: [el("p", { className: "flow-muted", text: "Activity summary is shown while in Away mode." })]
    };
  }

  var body = [];
  var asks = computeActiveAsks();
  var held = getHeld();
  var rightNowBtns = [];
  if (asks.length > 0) {
    rightNowBtns.push(
      el("button", {
        type: "button",
        className: "ob-btn ob-btn--secondary ob-btn--sm",
        text: "Questions waiting (" + asks.length + ")",
        onClick: function () { openDrawer("asks", null, null, { pushBack: true }); }
      })
    );
  }
  if (held.length > 0) {
    rightNowBtns.push(
      el("button", {
        type: "button",
        className: "ob-btn ob-btn--secondary ob-btn--sm",
        text: "Held sessions (" + held.length + ")",
        onClick: function () { openDrawer("held", null, null, { pushBack: true }); }
      })
    );
  }
  if (rightNowBtns.length > 0) {
    body.push(makeDrawerSection("Right now", el("div", { className: "flow-drawer__actions" }, rightNowBtns)));
  }

  var sinceMs = parseIsoMs(S.presence.since);
  var nowMs = getClockNowMs();
  if (sinceMs === null || sinceMs > nowMs) {
    return { title: "Review activity", sub: "Away start time unavailable", badges: [], body: body };
  }

  var today = fmtParisIsoDay(nowMs);
  var partial = fmtParisIsoDay(sinceMs) !== today;
  var open = [];
  var merged = [];
  var rank = { blocked: 0, review: 1, draft: 2 };
  var items = getItems();

  for (var i = 0; i < items.length; i++) {
    var it = items[i];
    if (it.kind !== "pr") continue;
    var at = parseIsoMs(it.updatedAt);
    if (at === null || !(sinceMs < at && at <= nowMs)) continue;
    if (it.state !== "merged") open.push({ item: it, at: at, rank: rank[prBucket(it)] });
    else if (fmtParisIsoDay(at) === today) merged.push({ item: it, at: at });
  }
  open.sort(function (a, b) { return a.rank - b.rank || b.at - a.at; });
  merged.sort(function (a, b) { return b.at - a.at; });

  if (open.length > 0) {
    var openList = el("div", { className: "flow-pr-list" });
    for (var o = 0; o < open.length; o++) openList.appendChild(buildPrRow(open[o].item, true));
    body.push(makeDrawerSection("Open PRs updated while away · current status", openList, open.length));
  }
  if (merged.length > 0) {
    var mList = el("div", { className: "flow-pr-list" });
    for (var m = 0; m < merged.length; m++) mList.appendChild(buildPrRow(merged[m].item, true));
    body.push(makeDrawerSection(partial ? "Merged today" : "Merged while away", mList, merged.length));
  }
  if (open.length === 0 && merged.length === 0) {
    body.push(el("p", { className: "flow-muted", text: "No matching PR activity in this snapshot." }));
  }

  var startStr = partial ? fmtParisShortAbs(sinceMs) : fmtParisHHMM(sinceMs);
  var sub = "Away since " + startStr + " Paris time" + (partial ? " · Merge history covers today only" : "");
  return { title: "Review activity", sub: sub, badges: [], body: body };
}

function buildHeldView() {
  var held = getHeld();
  var liveAsks = getLiveAsks();
  var body = [];

  if (held.length === 0) {
    body.push(el("p", { className: "flow-muted", text: "No sessions are currently on hold." }));
  } else {
    var stack = el("div", { className: "ob-stack ob-stack--sm" });
    for (var i = 0; i < held.length; i++) {
      var h = held[i];
      var count = 0;
      for (var j = 0; j < liveAsks.length; j++) {
        if (liveAsks[j].sessionKey === h.sessionKey) count++;
      }
      var heldMs = parseIsoMs(h.heldAt);
      var meta =
        count + (count === 1 ? " open question" : " open questions") +
        (heldMs !== null ? " · held since " + fmtParisHHMM(heldMs) : "");

      stack.appendChild(
        el("div", { className: "flow-held-row" }, [
          el("div", { className: "flow-held-row__info" }, [
            el("span", { className: "flow-held-row__label", text: cleanStr(h.label) || h.sessionKey }),
            el("span", { className: "flow-muted", text: meta })
          ]),
          makeHoldButton(h.sessionKey, h.label, "held-restore-" + i, { held: true })
        ])
      );
    }
    body.push(stack);
  }

  return {
    title: "Sessions on hold",
    sub: "Hidden from Needs you until restored. Work continues.",
    badges: [],
    body: body
  };
}

function buildAskListRow(a) {
  var laneName = a.laneLabel || (a.lane ? getLaneName(a.lane) : "Session");
  var ageStr = parseIsoMs(a.since) !== null
    ? fmtAgePhrase(Math.max(0, getClockNowMs() - parseIsoMs(a.since)), "", " ago")
    : typeof a.ageHours === "number" && Number.isFinite(a.ageHours)
      ? fmtAgePhrase(a.ageHours * 3600000, "", " ago")
      : null;

  return el(
    "button",
    {
      type: "button",
      className: "flow-pr-row",
      onClick: function () { openDrawer("ask", a.id, null, { pushBack: true }); }
    },
    [
      el("div", { className: "flow-pr-row__top" }, [
        el("span", { className: "flow-pr-row__title", text: cleanTokens(a.label || a.question) }),
        svgIcon("ob-ic-chevron", "ob-icon--sm flow-session__chev")
      ]),
      el("div", { className: "flow-pr-row__meta" }, [
        el("span", { className: "ob-lane", text: laneName }),
        a.unblocks > 1 ? el("span", { className: "ob-chip", text: "Unblocks " + a.unblocks }) : null,
        ageStr ? el("span", { className: "flow-muted", text: ageStr }) : null,
        a.answer
          ? el("span", { className: "flow-muted", text: a.answer.where === "github" ? "Approve on GitHub" : "Answer in Tern" })
          : null
      ])
    ]
  );
}

function buildAsksView() {
  var all = getAllBoardAsks();
  var yours = all.filter(function (a) { return a.group === "yours"; });
  var laneYours = yours.filter(function (a) { return !a.laneLabel; });
  var otherYours = yours.filter(function (a) { return Boolean(a.laneLabel); });
  var agents = all.filter(function (a) { return a.group === "agents"; });
  var later = all.filter(function (a) { return a.group === "later"; });
  var heldCount = getHeld().length;

  var body = [];
  if (heldCount > 0) {
    body.push(
      el("div", { className: "flow-drawer__actions" }, [
        el("button", {
          type: "button",
          className: "ob-btn ob-btn--secondary ob-btn--sm",
          text: "Restore held sessions (" + heldCount + ")",
          onClick: function () { openDrawer("held", null, null, { pushBack: true }); }
        })
      ])
    );
  }

  function addGroup(title, list) {
    if (list.length === 0) return;
    body.push(makeDrawerSection(title, el("div", { className: "flow-pr-list" }, list.map(buildAskListRow)), list.length));
  }

  addGroup("Waiting on you", laneYours);
  addGroup("Other sessions", otherYours);
  addGroup("Queued — not asked yet", agents);
  addGroup("Not due or delegated", later);

  if (yours.length === 0 && agents.length === 0 && later.length === 0) {
    body.push(el("p", { className: "flow-muted", text: "No open operator decisions." }));
  }

  var sub =
    yours.length + " active · " + agents.length + " queued by lanes" +
    (heldCount > 0 ? " · " + heldCount + " on hold" : "");

  return { title: "Decision queue", sub: sub, badges: [], body: body };
}

function buildSingleAskView(askId) {
  var all = getAllBoardAsks();
  var a = null;
  for (var i = 0; i < all.length; i++) {
    if (all[i].id === askId) { a = all[i]; break; }
  }
  if (!a) return null;

  var laneName = a.laneLabel || (a.lane ? getLaneName(a.lane) : "Session");
  var ageText = parseIsoMs(a.since) !== null
    ? fmtAge(Math.max(0, getClockNowMs() - parseIsoMs(a.since)))
    : typeof a.ageHours === "number" && Number.isFinite(a.ageHours)
      ? fmtAge(a.ageHours * 3600000)
      : null;

  var statusFn = ASK_STATUS_TEXT[a.status];
  var statusLine = a.group === "yours"
    ? (ageText ? "waiting " + ageText : "Waiting on you")
    : (statusFn ? statusFn({ ageText: ageText }) : String(a.status || ""));

  var sub = laneName + (statusLine ? " · " + statusLine : "") + (a.more > 0 ? " · +" + a.more + " more" : "");
  var body = [];

  var actions = [];
  if (a.answer && a.answer.where === "github" && safeHttpUrl(a.answer.url)) {
    actions.push(
      el("a", {
        className: "ob-btn ob-btn--primary ob-btn--sm",
        href: safeHttpUrl(a.answer.url),
        target: "_blank",
        rel: "noopener noreferrer",
        text: "Approve on GitHub"
      })
    );
  } else if (a.answer && isValidPaneId(a.answer.paneId)) {
    actions.push(makeJumpButton(a.answer.paneId, laneName, "ask-jump-" + a.id, true, "Answer in Tern"));
  }
  var openUrl = safeHttpUrl(a.openUrl);
  if (openUrl && (!a.answer || openUrl !== a.answer.url)) {
    actions.push(
      el("a", {
        className: "ob-btn ob-btn--secondary ob-btn--sm",
        href: openUrl,
        target: "_blank",
        rel: "noopener noreferrer",
        text: openUrl.indexOf("/actions/runs/") !== -1 ? "Workflow run" : "View ticket"
      })
    );
  }
  if (safeHttpUrl(a.changelog)) {
    actions.push(
      el("a", {
        className: "ob-btn ob-btn--secondary ob-btn--sm",
        href: safeHttpUrl(a.changelog),
        target: "_blank",
        rel: "noopener noreferrer",
        text: "Changelog"
      })
    );
  }
  if (cleanStr(a.sessionKey)) {
    actions.push(makeHoldButton(a.sessionKey, laneName, "ask-hold-" + a.id));
  }
  if (actions.length > 0) body.push(el("div", { className: "flow-drawer__actions" }, actions));

  var refs = Array.isArray(a.refs) ? a.refs.filter(isPlainObject) : [];
  if (refs.length > 0) {
    var refEls = [];
    for (var r = 0; r < refs.length; r++) {
      var refUrl = safeHttpUrl(refs[r].url);
      var refText = cleanStr(refs[r].text) || refUrl;
      if (!refText) continue;
      refEls.push(
        refUrl
          ? el("a", { className: "ob-chip ob-chip--link", href: refUrl, target: "_blank", rel: "noopener noreferrer", text: refText })
          : el("span", { className: "ob-chip", text: refText })
      );
    }
    if (refEls.length > 0) {
      body.push(makeDrawerSection("References", el("div", { className: "ob-cluster ob-cluster--xs" }, refEls)));
    }
  }

  return { title: cleanTokens(a.question || a.label), sub: sub, badges: [], body: body };
}

function buildReleaseDetailsView() {
  var flow = appState.flow;
  var S = getLegacy();
  var B = getBoard();
  var fRel = flow && isPlainObject(flow.release) ? flow.release : null;
  var bRel = B && isPlainObject(B.release) ? B.release : null;
  var rawRel = S && isPlainObject(S.release) ? S.release : null;
  var run = S && isPlainObject(S.releaseRun) ? S.releaseRun : null;

  var relMeta = fRel
    ? getReleaseStatusMeta(fRel.status)
    : bRel
      ? { status: bRel.light === "red" ? "blocked" : bRel.light === "amber" ? "stale" : "done", icon: "ob-ic-working", label: cap(bRel.state || "unknown") }
      : RELEASE_STATUS_META.unknown;

  var prodPin = null;
  var deployedText = null;
  if (run && run.status === "deployed" && cleanStr(run.sha)) {
    prodPin = run.sha.slice(0, 8);
    var depMs = parseIsoMs(run.deployedAt);
    deployedText = "Deployed " + prodPin + (depMs !== null ? " · " + fmtParisShortDate(depMs) : "");
  } else if (fRel && isPlainObject(fRel.lastShipped) && cleanStr(fRel.lastShipped.pin)) {
    prodPin = fRel.lastShipped.pin.slice(0, 8);
    var lsMs = parseIsoMs(fRel.lastShipped.at);
    deployedText = "Last shipped " + prodPin + (lsMs !== null ? " · " + fmtParisDate(lsMs) : "");
  } else if (rawRel && isPlainObject(rawRel.lastShipped) && cleanStr(rawRel.lastShipped.name)) {
    prodPin = rawRel.lastShipped.name;
    var rlsMs = parseIsoMs(rawRel.lastShipped.at);
    deployedText = "Last shipped " + prodPin + (rlsMs !== null ? " · " + fmtParisDate(rlsMs) : "");
  } else if (bRel && cleanStr(bRel.pin)) {
    prodPin = bRel.pin.slice(0, 8);
    deployedText = "Declared pin " + prodPin;
  }

  var rows = [
    makeDlRow("Status", relMeta.label),
    makeDlRow("Production", prodPin ? el("code", { text: prodPin }) : makeInlineUnreported())
  ];

  var fullPin = bRel && cleanStr(bRel.pin);
  if (fullPin) {
    rows.push(
      makeDlRow(
        "Pin",
        el("span", null, [
          el("code", { text: fullPin.slice(0, 12) }),
          bRel.pinNote ? " · " + cleanTokens(bRel.pinNote) : null
        ])
      )
    );
  }
  var eta = (fRel && cleanStr(fRel.eta)) || (bRel && cleanStr(bRel.eta));
  rows.push(makeDlRow("ETA", eta || makeInlineUnreported()));

  if (bRel && isPlainObject(bRel.blocker)) {
    rows.push(makeDlRow("Blocker", cleanTokens(bRel.blocker.detail || bRel.blocker.label || "")));
  }
  if (rawRel && cleanStr(rawRel.freezeUntil)) {
    rows.push(makeDlRow("Freeze until", rawRel.freezeUntil));
  }
  rows.push(makeDlRow("Deployed source", deployedText || makeInlineUnreported()));

  var body = [el("dl", { className: "flow-dl" }, rows)];

  var runLinks = getReleaseRunActionLinks();
  if (runLinks.length > 0) {
    body.push(
      el(
        "div",
        { className: "flow-drawer__actions" },
        runLinks.map(function (l) {
          return el("a", {
            className: l.primary ? "ob-btn ob-btn--primary ob-btn--sm" : "ob-btn ob-btn--secondary ob-btn--sm",
            href: l.url,
            target: "_blank",
            rel: "noopener noreferrer",
            text: l.label
          });
        })
      )
    );
  }

  if (run) {
    var stageLines = [];
    function fmtRunTime(iso) {
      var ms = parseIsoMs(iso);
      return ms !== null ? fmtParisShortAbs(ms) + " Paris" : "";
    }
    if (cleanStr(run.dispatchedAt)) stageLines.push("Dispatched · " + fmtRunTime(run.dispatchedAt));
    if (cleanStr(run.approvedBy)) {
      stageLines.push("Approved · " + run.approvedBy + (cleanStr(run.approvedAt) ? " · " + fmtRunTime(run.approvedAt) : ""));
    }
    if (cleanStr(run.deployedAt)) stageLines.push("Deployed · " + fmtRunTime(run.deployedAt));
    if (cleanStr(run.recordedAt)) stageLines.push("Recorded · " + fmtRunTime(run.recordedAt));

    if (stageLines.length > 0) {
      body.push(
        makeDrawerSection(
          "Release run stages",
          el("ol", { className: "flow-run-stages" }, stageLines.map(function (s) { return el("li", { text: s }); }))
        )
      );
    }

    var notesText = cleanStr(run.notes);
    if (notesText) {
      var parts = notesText.split(/(?=^(?:##\s|\*\*[^*\n]+\*\*\s*$))/m);
      var first = parts.slice(0, parts[0] && parts[0].trim() ? 2 : 1).join("");
      var hasMore = notesText !== first;
      var notesChildren = [renderMarkdownDom(appState.releaseNotesExpanded ? notesText : first)];
      if (hasMore) {
        notesChildren.push(
          el("button", {
            type: "button",
            className: "flow-text-link",
            text: appState.releaseNotesExpanded ? "Show less" : "Show full release notes",
            onClick: function () {
              appState.releaseNotesExpanded = !appState.releaseNotesExpanded;
              rerenderCurrentDrawer();
            }
          })
        );
      }
      body.push(makeDrawerSection("Release notes", el("div", { className: "ob-stack ob-stack--xs" }, notesChildren)));
    }
  }

  var exemptNums = rawRel && Array.isArray(rawRel.exempt) ? rawRel.exempt : [];
  var exemptItems = [];
  for (var e = 0; e < exemptNums.length; e++) {
    var ex = findItem(exemptNums[e]);
    if (ex && ex.state !== "merged") exemptItems.push(ex);
  }
  if (exemptItems.length > 0) {
    body.push(
      makeDrawerSection(
        "Waiting for next pin",
        el("div", { className: "flow-pr-list" }, exemptItems.map(function (it) { return buildPrRow(it, true); })),
        exemptItems.length
      )
    );
  }

  var stuckList = B && Array.isArray(B.stuck) ? B.stuck.filter(isPlainObject) : [];
  var freezeCause = null;
  for (var f = 0; f < stuckList.length; f++) {
    if (stuckList[f].id === "freeze") { freezeCause = stuckList[f]; break; }
  }
  if (freezeCause && Array.isArray(freezeCause.items) && freezeCause.items.length > 0) {
    var frozenItems = freezeCause.items.map(findItem).filter(Boolean);
    if (frozenItems.length > 0) {
      body.push(
        makeDrawerSection(
          "Held by landing freeze",
          el("div", { className: "flow-pr-list" }, frozenItems.map(function (it) { return buildPrRow(it, true); })),
          frozenItems.length
        )
      );
    }
  }

  var focus = B && isPlainObject(B.focus) ? B.focus : null;
  var blockerNodes = [];
  if (focus && typeof focus.number === "number") {
    var focusText = "#" + focus.number + " — last dependency for " + focus.count + (focus.count === 1 ? " item" : " items");
    var focusUrl = itemGithubUrl(focus.number);
    blockerNodes.push(
      focusUrl
        ? el("a", { className: "ob-chip ob-chip--link", href: focusUrl, target: "_blank", rel: "noopener noreferrer", text: focusText })
        : el("span", { className: "ob-chip", text: focusText })
    );
  }
  for (var st = 0; st < stuckList.length; st++) {
    var cause = stuckList[st];
    var cItems = Array.isArray(cause.items) ? cause.items.map(findItem).filter(Boolean) : [];
    if (cItems.length === 0) continue;
    blockerNodes.push(
      el("div", { className: "ob-stack ob-stack--xs" }, [
        el("h4", { className: "ob-h ob-h--sm", text: (cleanStr(cause.label) || "Blocked") + " · " + cItems.length }),
        el("div", { className: "flow-pr-list" }, cItems.map(function (it) { return buildPrRow(it, true); }))
      ])
    );
  }
  if (blockerNodes.length === 0) {
    blockerNodes.push(el("p", { className: "flow-muted", text: "No blocked PRs, freeze holds, or queue stalls." }));
  }
  body.push(makeDrawerSection("Blockers & queues", el("div", { className: "ob-stack ob-stack--sm" }, blockerNodes)));

  return { title: "Release details", sub: null, badges: [makePill(relMeta, true)], body: body };
}

function buildStuckView(causeId) {
  var B = getBoard();
  var stuckList = B && Array.isArray(B.stuck) ? B.stuck.filter(isPlainObject) : [];
  var causes = causeId ? stuckList.filter(function (c) { return c.id === causeId; }) : stuckList;
  var body = [];
  for (var i = 0; i < causes.length; i++) {
    var c = causes[i];
    var items = Array.isArray(c.items) ? c.items.map(findItem).filter(Boolean) : [];
    if (items.length === 0) continue;
    body.push(
      makeDrawerSection(
        cleanStr(c.label) || "Blocked",
        el("div", { className: "flow-pr-list" }, items.map(function (it) { return buildPrRow(it, true); })),
        items.length
      )
    );
  }
  if (body.length === 0) {
    body.push(el("p", { className: "flow-muted", text: "No pull requests are currently blocked or held." }));
  }
  return {
    title: causeId && causes[0] && cleanStr(causes[0].label) ? causes[0].label : "Blockers & queues",
    sub: null,
    badges: [],
    body: body
  };
}

var DRAWER_VIEWS = {
  step: buildStepView,
  stage: buildStageView,
  lane: buildLaneView,
  session: buildOtherSessionView,
  relay: buildRelayView,
  away: buildAwayView,
  held: buildHeldView,
  asks: buildAsksView,
  ask: buildSingleAskView,
  release: buildReleaseDetailsView,
  stuck: buildStuckView
};

function openDrawer(view, arg, openerFocusKey, opts) {
  var options = opts || {};
  var builder = DRAWER_VIEWS[view];
  if (!builder) return;
  var rendered = builder(arg);
  if (!rendered) {
    if (!options.preserveFocus) closeDrawer();
    return;
  }

  var drawer = document.getElementById("drawer");
  var backdrop = document.getElementById("drawer-backdrop");
  var backBtn = document.getElementById("drawer-back");
  var titleEl = document.getElementById("drawer-title");
  var subEl = document.getElementById("drawer-sub");
  var badgesEl = document.getElementById("drawer-badges");
  var bodyEl = document.getElementById("drawer-body");
  if (!drawer || !backdrop || !titleEl || !subEl || !badgesEl || !bodyEl) return;

  if (options.pushBack && appState.drawer) {
    appState.drawerStack.push({ view: appState.drawer.view, arg: appState.drawer.arg });
  } else if (!options.preserveOpener && !options.fromBack) {
    appState.drawerStack = [];
  }

  var openerEl = (options.preserveOpener || options.pushBack || options.fromBack) && appState.drawer
    ? appState.drawer.openerEl
    : document.activeElement;
  var savedOpenerKey = (options.preserveOpener || options.pushBack || options.fromBack) && appState.drawer
    ? appState.drawer.openerFocusKey
    : openerFocusKey || (openerEl && openerEl.getAttribute ? openerEl.getAttribute("data-focus-key") : null);

  appState.drawer = {
    view: view,
    arg: arg,
    openerFocusKey: savedOpenerKey,
    openerEl: openerEl
  };

  if (backBtn) backBtn.hidden = appState.drawerStack.length === 0;
  titleEl.textContent = rendered.title;
  if (rendered.sub) {
    subEl.textContent = rendered.sub;
    subEl.hidden = false;
  } else {
    subEl.textContent = "";
    subEl.hidden = true;
  }
  clearNode(badgesEl);
  appendChildren(badgesEl, rendered.badges || []);
  clearNode(bodyEl);
  appendChildren(bodyEl, rendered.body || []);

  backdrop.hidden = false;
  drawer.hidden = false;

  if (!options.preserveFocus) titleEl.focus();
}

function rerenderCurrentDrawer() {
  if (!appState.drawer) return;
  openDrawer(appState.drawer.view, appState.drawer.arg, appState.drawer.openerFocusKey, {
    preserveOpener: true,
    preserveFocus: true
  });
}

function drawerGoBack() {
  if (appState.drawerStack.length === 0) return;
  var prev = appState.drawerStack.pop();
  openDrawer(prev.view, prev.arg, null, { fromBack: true });
}

function closeDrawer() {
  var drawer = document.getElementById("drawer");
  var backdrop = document.getElementById("drawer-backdrop");
  if (!drawer || drawer.hidden) return;

  var prev = appState.drawer;
  appState.drawer = null;
  appState.drawerStack = [];
  drawer.hidden = true;
  if (backdrop) backdrop.hidden = true;

  if (prev) {
    var target = prev.openerFocusKey ? findByFocusKey(prev.openerFocusKey) : null;
    if (!target && prev.openerEl && prev.openerEl.isConnected && typeof prev.openerEl.focus === "function") {
      target = prev.openerEl;
    }
    if (target) target.focus({ preventScroll: true });
  }
}

function getFocusableIn(container) {
  var list = container.querySelectorAll(
    'a[href], button:not([disabled]), input:not([disabled]), select:not([disabled]), textarea:not([disabled]), summary, [tabindex]:not([tabindex="-1"])'
  );
  var visible = [];
  for (var i = 0; i < list.length; i++) {
    if (!list[i].hidden) visible.push(list[i]);
  }
  return visible;
}

function initDrawerEvents() {
  var closeBtn = document.getElementById("drawer-close");
  var backBtn = document.getElementById("drawer-back");
  var backdrop = document.getElementById("drawer-backdrop");
  if (closeBtn) closeBtn.addEventListener("click", closeDrawer);
  if (backBtn) backBtn.addEventListener("click", drawerGoBack);
  if (backdrop) backdrop.addEventListener("click", closeDrawer);

  document.addEventListener("keydown", function (ev) {
    var drawer = document.getElementById("drawer");
    if (!drawer || drawer.hidden) return;
    if (isAnyNativeDialogOpen()) return;
    if (ev.key === "Escape") {
      ev.preventDefault();
      closeDrawer();
      return;
    }
    if (ev.key === "Tab") {
      var focusables = getFocusableIn(drawer);
      if (focusables.length === 0) {
        ev.preventDefault();
        var title = document.getElementById("drawer-title");
        if (title) title.focus();
        return;
      }
      var first = focusables[0];
      var last = focusables[focusables.length - 1];
      if (ev.shiftKey) {
        if (document.activeElement === first || !drawer.contains(document.activeElement)) {
          ev.preventDefault();
          last.focus();
        }
      } else if (document.activeElement === last || !drawer.contains(document.activeElement)) {
        ev.preventDefault();
        first.focus();
      }
    }
  });
}

function isAnyNativeDialogOpen() {
  var p = document.getElementById("presence-dialog");
  var f = document.getElementById("finder-dialog");
  return Boolean((p && p.open) || (f && f.open));
}

/* --------------------------------------------------------------------------
   Quick Finder (<dialog id="finder-dialog">, Ctrl/Cmd+K and "/")
   -------------------------------------------------------------------------- */

function buildFinderCatalog() {
  var entries = [];
  var seenLanes = new Set();
  var askIdx = getAskIndex();

  var flowLanes = getFlowLanes();
  for (var i = 0; i < flowLanes.length; i++) {
    var fl = flowLanes[i];
    if (!cleanStr(fl.id)) continue;
    seenLanes.add(fl.id);
    var rl = findRawLane(fl.id);
    var tab = rl && isPlainObject(rl.session) && cleanStr(rl.session.tab);
    var fHeld = isSessionHeld(extractItemSessionKey(fl), fl.held);
    var fAsk = !fHeld && sessionHasAsk(fl, askIdx, true);
    var fClaim = isUnconfirmedOperatorClaim(fl, fHeld, fAsk);
    entries.push({
      target: { type: "lane", id: fl.id },
      tag: tab && tab.toLowerCase() !== (fl.name || "").toLowerCase() ? fl.name : "Lane",
      title: tab || fl.name || fl.id,
      statusMeta: getLaneStatusMeta(fl, fHeld, fAsk, fClaim),
      key: fl.id
    });
  }

  var rawLanes = getRawLanes();
  for (var r = 0; r < rawLanes.length; r++) {
    var l = rawLanes[r];
    if (!l.id || l.id === "unlabelled" || seenLanes.has(l.id)) continue;
    seenLanes.add(l.id);
    var ltab = isPlainObject(l.session) && cleanStr(l.session.tab);
    entries.push({
      target: { type: "lane", id: l.id },
      tag: l.name || "Lane",
      title: ltab || l.name || l.id,
      statusMeta: null,
      key: l.id
    });
  }

  var others = getOtherSessions();
  for (var o = 0; o < others.length; o++) {
    var oHeld = isSessionHeld(extractItemSessionKey(others[o]), others[o].held);
    var oAsk = !oHeld && sessionHasAsk(others[o], askIdx, false);
    var oClaim = isUnconfirmedOperatorClaim(others[o], oHeld, oAsk);
    entries.push({
      target: { type: "session", id: others[o].id },
      tag: "Session",
      title: others[o].name,
      statusMeta: oHeld
        ? { status: "held", icon: "ob-ic-parked", label: "Held" }
        : oAsk
          ? { status: "waiting-you", icon: "ob-ic-waiting-you", label: "Waiting on you" }
          : others[o].health === "waiting" && oClaim
            ? { status: "unknown", icon: "ob-ic-unknown", label: "Waiting · unconfirmed", pillClass: "ob-pill--unconfirmed" }
            : others[o].health
              ? getHealthMeta(others[o].health)
              : others[o].working
                ? HEALTH_META.working
                : HEALTH_META.idle,
      key: others[o].id
    });
  }

  var items = getItems();
  for (var itIdx = 0; itIdx < items.length; itIdx++) {
    var it = items[itIdx];
    if (it.kind === "pr" && it.state !== "merged") {
      var pBucket = prBucket(it);
      entries.push({
        target: { type: "item", number: it.number, kind: "pr" },
        tag: "#" + it.number,
        title: cleanTokens(it.title || "PR #" + it.number),
        statusMeta: PR_STATE_META[pBucket] || PR_STATE_META.open,
        key: String(it.number)
      });
    } else if (it.kind === "issue" && it.state !== "closed" && it.state !== "merged") {
      entries.push({
        target: { type: "item", number: it.number, kind: "issue" },
        tag: "Issue #" + it.number,
        title: cleanTokens(it.title || "Issue #" + it.number),
        statusMeta: null,
        key: String(it.number)
      });
    }
  }

  entries.push({
    target: { type: "action", action: "capacity" },
    tag: "Action",
    title: "Remaining capacity",
    key: "capacity"
  });
  var S = getLegacy();
  if (S && isPlainObject(S.presence) && S.presence.mode === "away") {
    entries.push({
      target: { type: "action", action: "away" },
      tag: "Action",
      title: "Review activity",
      key: "review-activity"
    });
  }
  if (getHeld().length > 0) {
    entries.push({
      target: { type: "action", action: "held" },
      tag: "Action",
      title: "Held sessions",
      key: "held-sessions"
    });
  }
  return entries;
}

function renderFinderList(staleMsg) {
  var input = document.getElementById("finder-input");
  var list = document.getElementById("finder-list");
  var status = document.getElementById("finder-status");
  if (!input || !list || !status) return;

  var q = input.value.trim().toLowerCase().replace(/^pr\s*#?\s*(\d+)$/, "#$1");
  var catalog = buildFinderCatalog();
  var ranked = [];

  for (var i = 0; i < catalog.length; i++) {
    var entry = catalog[i];
    var fields = [entry.key, entry.tag, entry.title].map(function (s) { return String(s || "").toLowerCase(); });
    var rank = !q
      ? 0
      : entry.target.type === "item" && (q === fields[0] || q === "#" + fields[0] || q === fields[1])
        ? 0
        : fields.indexOf(q) !== -1
          ? 1
          : fields.some(function (s) { return s.indexOf(q) === 0; })
            ? 2
            : fields.some(function (s) { return s.indexOf(q) !== -1; })
              ? 3
              : -1;
    if (rank >= 0) ranked.push({ target: entry.target, tag: entry.tag, title: entry.title, statusMeta: entry.statusMeta || null, rank: rank });
  }

  ranked.sort(function (a, b) { return a.rank - b.rank; });
  appState.finder.results = ranked;
  clearNode(list);

  for (var j = 0; j < ranked.length; j++) {
    (function (idx, item) {
      var isExternal = item.target.type === "item";
      var opt = el(
        "div",
        {
          className: "flow-finder__opt",
          role: "option",
          id: "finder-opt-" + idx,
          "data-index": String(idx),
          "aria-selected": "false",
          onClick: function () { chooseFinderIndex(idx); }
        },
        [
          el("span", { className: "ob-chip ob-chip--mono", text: item.tag }),
          el("span", { className: "flow-finder__opt-title", text: item.title }),
          item.statusMeta ? makePill(item.statusMeta, true) : null,
          svgIcon(isExternal ? "ob-ic-external" : "ob-ic-arrow-right", "ob-icon--sm flow-finder__opt-ic"),
          isExternal ? el("span", { className: "ob-sr-only", text: "Opens in a new tab" }) : null
        ]
      );
      list.appendChild(opt);
    })(j, ranked[j]);
  }

  list.scrollTop = 0;
  selectFinderIndex(!staleMsg && ranked.length > 0 ? 0 : -1);
  status.textContent = staleMsg
    ? "No longer available. Choose again."
    : ranked.length > 0
      ? ranked.length + " found"
      : "No matches";
}

function selectFinderIndex(index) {
  var input = document.getElementById("finder-input");
  var list = document.getElementById("finder-list");
  if (!input || !list) return;
  if (appState.finder.active >= 0 && list.children[appState.finder.active]) {
    list.children[appState.finder.active].setAttribute("aria-selected", "false");
  }
  appState.finder.active = index;
  var opt = index >= 0 ? list.children[index] : null;
  if (!opt) {
    input.removeAttribute("aria-activedescendant");
    return;
  }
  opt.setAttribute("aria-selected", "true");
  input.setAttribute("aria-activedescendant", opt.id);
  if (typeof opt.scrollIntoView === "function") opt.scrollIntoView({ block: "nearest" });
}

function chooseFinderIndex(index) {
  var entry = appState.finder.results[index];
  var dlg = document.getElementById("finder-dialog");
  if (!entry || !dlg) return;
  var t = entry.target;

  if (t.type === "item") {
    var it = findItem(t.number);
    var isOpen = it && ((t.kind === "pr" && it.state !== "merged") || (t.kind === "issue" && it.state !== "closed" && it.state !== "merged"));
    var url = it ? safeHttpUrl(it.url) : null;
    if (!isOpen || !url) {
      renderFinderList(true);
      return;
    }
    dlg.close();
    window.open(url, "_blank", "noopener,noreferrer");
    return;
  }

  if (t.type === "lane") {
    if (!findFlowLane(t.id) && !findRawLane(t.id) && !findBoardLane(t.id)) {
      renderFinderList(true);
      return;
    }
    appState.finder.skipFocusReturn = true;
    dlg.close();
    openDrawer("lane", t.id, "finder-btn");
    return;
  }

  if (t.type === "session") {
    if (!findOtherSession(t.id)) {
      renderFinderList(true);
      return;
    }
    appState.finder.skipFocusReturn = true;
    dlg.close();
    openDrawer("session", t.id, "finder-btn");
    return;
  }

  if (t.type === "action") {
    appState.finder.skipFocusReturn = true;
    dlg.close();
    if (t.action === "capacity") openCapacitySection();
    else if (t.action === "away") openDrawer("away", null, "finder-btn");
    else if (t.action === "held") openDrawer("held", null, "finder-btn");
  }
}

function openFinder(ev) {
  var dlg = document.getElementById("finder-dialog");
  var input = document.getElementById("finder-input");
  var drawer = document.getElementById("drawer");
  if (!dlg || !input || dlg.open || isAnyNativeDialogOpen()) return;
  if (drawer && !drawer.hidden) return;
  if (ev) ev.preventDefault();
  appState.finder.opener = document.activeElement;
  appState.finder.skipFocusReturn = false;
  input.value = "";
  if (typeof dlg.showModal === "function") dlg.showModal();
  else dlg.setAttribute("open", "");
  renderFinderList(false);
  input.focus();
}

function initFinder() {
  var dlg = document.getElementById("finder-dialog");
  var input = document.getElementById("finder-input");
  var closeBtn = document.getElementById("finder-close");
  var openBtn = document.getElementById("finder-btn");

  if (openBtn) openBtn.addEventListener("click", openFinder);
  if (closeBtn && dlg) closeBtn.addEventListener("click", function () { dlg.close(); });
  if (!dlg || !input) return;

  dlg.addEventListener("close", function () {
    appState.finder.results = [];
    appState.finder.active = -1;
    clearNode(document.getElementById("finder-list"));
    var skip = appState.finder.skipFocusReturn;
    appState.finder.skipFocusReturn = false;
    if (!skip) {
      var opener = appState.finder.opener;
      var target = opener && opener.isConnected && typeof opener.focus === "function" ? opener : openBtn;
      if (target) target.focus({ preventScroll: true });
    }
    appState.finder.opener = null;
  });

  input.addEventListener("input", function () { renderFinderList(false); });
  input.addEventListener("keydown", function (ev) {
    var n = appState.finder.results.length;
    if (!n || ev.isComposing) return;
    if (ev.key === "ArrowDown") {
      ev.preventDefault();
      selectFinderIndex((appState.finder.active + 1) % n);
    } else if (ev.key === "ArrowUp") {
      ev.preventDefault();
      selectFinderIndex(appState.finder.active <= 0 ? n - 1 : appState.finder.active - 1);
    } else if (ev.key === "Home") {
      ev.preventDefault();
      selectFinderIndex(0);
    } else if (ev.key === "End") {
      ev.preventDefault();
      selectFinderIndex(n - 1);
    } else if (ev.key === "Enter" && appState.finder.active >= 0) {
      ev.preventDefault();
      chooseFinderIndex(appState.finder.active);
    }
  });

  document.addEventListener("keydown", function (ev) {
    if (ev.defaultPrevented || ev.isComposing || ev.altKey) return;
    var target = ev.target;
    var isEditable = Boolean(
      target &&
        (target.isContentEditable ||
          (target.closest && target.closest('input, textarea, select, [role="textbox"]')))
    );
    if (isEditable) return;

    if ((ev.ctrlKey || ev.metaKey) && !ev.shiftKey && ev.key.toLowerCase() === "k") {
      openFinder(ev);
    } else if (!ev.ctrlKey && !ev.metaKey && ev.key === "/") {
      openFinder(ev);
    }
  });
}

/* --------------------------------------------------------------------------
   Motion: highlightChanges (ported from motion.js)
   -------------------------------------------------------------------------- */

function stopHighlightAnimations() {
  appState.motion.running.forEach(function (anim) {
    try { anim.cancel(); } catch (_) {}
  });
  appState.motion.running.clear();
}

function isReducedMotion() {
  try {
    return typeof window.matchMedia === "function" && window.matchMedia("(prefers-reduced-motion: reduce)").matches;
  } catch (_) {
    return false;
  }
}

function highlightChanges() {
  var flowLanes = getFlowLanes();
  var activeAskCounts = Object.create(null);
  var asks = computeActiveAsks();
  for (var a = 0; a < asks.length; a++) {
    if (asks[a].lane) activeAskCounts[asks[a].lane] = (activeAskCounts[asks[a].lane] || 0) + 1;
  }

  var next = new Map();
  var changed = new Set();
  for (var i = 0; i < flowLanes.length; i++) {
    var l = flowLanes[i];
    if (!cleanStr(l.id)) continue;
    var key = String(l.id);
    var status = String(l.health || "unknown") + ":" + (activeAskCounts[key] || 0);
    if (appState.motion.prev.has(key) && appState.motion.prev.get(key) !== status) {
      changed.add(key);
    }
    next.set(key, status);
  }
  appState.motion.prev = next;

  if (changed.size === 0 || document.hidden || isReducedMotion()) return;

  var dots = [];
  var rows = document.querySelectorAll("[data-lane-id]");
  for (var r = 0; r < rows.length; r++) {
    var lid = rows[r].getAttribute("data-lane-id");
    if (!changed.has(lid)) continue;
    var dot = rows[r].querySelector(".flow-lane-dot");
    if (!dot || typeof dot.animate !== "function" || typeof dot.getBoundingClientRect !== "function") continue;
    var rect = dot.getBoundingClientRect();
    if (rect.width > 0 && rect.height > 0 && rect.right > 0 && rect.left < window.innerWidth && rect.bottom > 0 && rect.top < window.innerHeight) {
      dots.push(dot);
    }
  }

  for (var d = 0; d < dots.length; d++) {
    var anim = dots[d].animate(
      { transform: ["scale(1)", "scale(1.45)", "scale(1)"], offset: [0, 0.3, 1] },
      { duration: 520, easing: "ease-out" }
    );
    appState.motion.running.add(anim);
    (function (aObj) {
      aObj.onfinish = aObj.oncancel = function () { appState.motion.running.delete(aObj); };
    })(anim);
  }
}

/* --------------------------------------------------------------------------
   State-Preserving Render & Age Tick
   -------------------------------------------------------------------------- */

function findByFocusKey(key) {
  var nodes = document.querySelectorAll("[data-focus-key]");
  for (var i = 0; i < nodes.length; i++) {
    if (nodes[i].getAttribute("data-focus-key") === key) return nodes[i];
  }
  return null;
}

function captureUiState() {
  var openIds = Object.create(null);
  var detailsList = document.querySelectorAll("details[data-details-id]");
  for (var i = 0; i < detailsList.length; i++) {
    if (detailsList[i].open) openIds[detailsList[i].getAttribute("data-details-id")] = true;
  }
  var drawer = document.getElementById("drawer");
  var active = document.activeElement;
  var focusKey = null;
  if (active && (!drawer || drawer.hidden || !drawer.contains(active)) && !isAnyNativeDialogOpen()) {
    focusKey = active.getAttribute ? active.getAttribute("data-focus-key") : null;
  }
  return {
    openIds: openIds,
    scrollX: window.scrollX || 0,
    scrollY: window.scrollY || 0,
    focusKey: focusKey
  };
}

function restoreUiState(saved) {
  var detailsList = document.querySelectorAll("details[data-details-id]");
  for (var i = 0; i < detailsList.length; i++) {
    var id = detailsList[i].getAttribute("data-details-id");
    if (saved.openIds[id]) detailsList[i].open = true;
  }
  if (typeof window.scrollTo === "function") window.scrollTo(saved.scrollX, saved.scrollY);
  if (saved.focusKey) {
    var target = findByFocusKey(saved.focusKey);
    if (target && typeof target.focus === "function") target.focus({ preventScroll: true });
  }
}

function renderAll() {
  var saved = captureUiState();
  appState.displayedDay = fmtParisIsoDay(getClockNowMs());
  renderHeader();
  renderInstruments();
  renderNeeds();
  renderRelease();
  renderGoals();
  renderSessions();
  renderFolds();
  restoreUiState(saved);
  highlightChanges();
  if (appState.drawer) rerenderCurrentDrawer();
}

function refreshAges() {
  var today = fmtParisIsoDay(getClockNowMs());
  if (appState.displayedDay && today !== appState.displayedDay) {
    renderAll();
    return;
  }
  updateFreshness();
  var nowMs = getClockNowMs();
  var nodes = document.querySelectorAll("time[data-age-iso]");
  for (var i = 0; i < nodes.length; i++) {
    var n = nodes[i];
    var ms = parseIsoMs(n.getAttribute("data-age-iso"));
    if (ms === null) continue;
    var deltaMs = Math.max(0, nowMs - ms);
    var prefix = n.getAttribute("data-age-prefix") || "";
    var suffix = n.getAttribute("data-age-suffix") || "";
    n.textContent = fmtAgePhrase(deltaMs, prefix, suffix);
    var staleMs = Number(n.getAttribute("data-age-stale-ms"));
    if (Number.isFinite(staleMs) && staleMs > 0) {
      n.classList.toggle("ob-time--stale", deltaMs >= staleMs);
    }
  }
}

/* --------------------------------------------------------------------------
   Data Loading & Polling
   -------------------------------------------------------------------------- */

function fetchJson(url) {
  return fetch(url, { cache: "no-store" }).then(function (res) {
    if (!res.ok) throw new Error("HTTP " + res.status);
    return res.json();
  });
}

function loadShiftedFixture() {
  if (appState.shiftedFixture) return Promise.resolve(appState.shiftedFixture);
  return fetchJson("./fixture.json").then(function (data) {
    var rawFlow = isPlainObject(data) && isPlainObject(data.flow) ? data.flow : data;
    if (!isPlainObject(rawFlow)) throw new Error("Invalid fixture");
    // `usage` (capacity) and `cases` (named release/needs scenarios, picked with ?case=name) ride along in the fixture.
    var fixtureUsage = isPlainObject(rawFlow.usage) ? rawFlow.usage : null;
    var cases = isPlainObject(rawFlow.cases) ? rawFlow.cases : null;
    var flowOnly = Object.assign({}, rawFlow);
    delete flowOnly.usage;
    delete flowOnly.cases;
    var caseName = null;
    try { caseName = new URLSearchParams(window.location.search).get("case"); } catch (_) {}
    if (caseName && cases && isPlainObject(cases[caseName])) Object.assign(flowOnly, cases[caseName]);
    var baseMs = parseIsoMs(rawFlow.generatedAt);
    var delta = baseMs !== null ? PAGE_LOAD_TIME - baseMs : 0;
    var shifted = baseMs !== null ? shiftIsoStrings(flowOnly, delta) : flowOnly;
    appState.fixtureUsage = fixtureUsage ? shiftIsoStrings(fixtureUsage, delta) : null;
    appState.shiftedFixture = shifted;
    return shifted;
  });
}

function commitData(flowObj, legacyObj, isFixture) {
  var renderKey = JSON.stringify({ f: isFixture, flow: flowObj, legacy: legacyObj });
  appState.offline = false;
  setOfflineBanner(false);

  var genMs =
    (legacyObj && parseIsoMs(legacyObj.generatedAt)) ||
    (flowObj && parseIsoMs(flowObj.generatedAt)) ||
    Date.now();
  appState.lastGoodAtMs = genMs;

  if (renderKey === appState.lastRenderKey) {
    refreshAges();
    return;
  }
  appState.isFixture = isFixture;
  appState.flow = flowObj;
  appState.legacy = legacyObj;
  appState.lastRenderKey = renderKey;
  renderAll();
}

function load() {
  var ver = ++appState.stateVersion;

  if (appState.forceFixture) {
    return Promise.all([
      loadShiftedFixture(),
      fetchJson("/state.json").catch(function () { return null; })
    ])
      .then(function (pair) {
        if (ver !== appState.stateVersion) return;
        var legacy = isPlainObject(pair[1]) ? pair[1] : appState.legacy;
        commitData(pair[0], legacy, true);
      })
      .catch(function () {
        if (ver !== appState.stateVersion) return;
        appState.offline = true;
        if (appState.flow) {
          setOfflineBanner(true, appState.lastGoodAtMs);
          updateFreshness();
        } else {
          setOfflineBanner(true, null);
          appState.flow = {};
          renderAll();
        }
      });
  }

  return fetchJson("/state.json")
    .then(function (state) {
      if (ver !== appState.stateVersion) return;
      var legacy = isPlainObject(state) ? state : null;
      if (legacy && isPlainObject(legacy.flow)) {
        commitData(legacy.flow, legacy, false);
        return;
      }
      if (legacy && !Object.keys(legacy).length) {
        commitData({}, legacy, false);
        return;
      }
      return loadShiftedFixture().then(function (fixtureFlow) {
        if (ver !== appState.stateVersion) return;
        commitData(fixtureFlow, legacy, true);
      });
    })
    .catch(function () {
      if (ver !== appState.stateVersion) return;
      appState.offline = true;
      if (appState.flow) {
        setOfflineBanner(true, appState.lastGoodAtMs);
        updateFreshness();
      } else {
        setOfflineBanner(true, null);
        appState.flow = {};
        renderAll();
      }
    });
}

function startTimers() {
  stopTimers();
  appState.pollTimer = setInterval(function () {
    if (!document.hidden) load();
  }, POLL_MS);
  appState.ageTimer = setInterval(function () {
    if (!document.hidden) refreshAges();
  }, AGE_TICK_MS);
}

function stopTimers() {
  if (appState.pollTimer) {
    clearInterval(appState.pollTimer);
    appState.pollTimer = null;
  }
  if (appState.ageTimer) {
    clearInterval(appState.ageTimer);
    appState.ageTimer = null;
  }
}

function handleHashCapacity() {
  if (typeof location !== "undefined" && location.hash === "#capacity") openCapacitySection();
}

function init() {
  try {
    var params = new URLSearchParams(window.location.search);
    appState.forceFixture = params.get("fixture") === "1";
  } catch (_) {}

  initTheme();
  renderBackdropContours();
  initTerrainResizeObserver();
  initDrawerEvents();
  initPresenceDialog();
  initFinder();

  var relayBtn = document.getElementById("relay-btn");
  if (relayBtn) relayBtn.addEventListener("click", function () { openDrawer("relay", null, "relay-btn"); });
  var reviewBtn = document.getElementById("review-activity-btn");
  if (reviewBtn) reviewBtn.addEventListener("click", function () { openDrawer("away", null, "review-activity-btn"); });
  var refreshBtn = document.getElementById("refresh-btn");
  if (refreshBtn) refreshBtn.addEventListener("click", handleManualRefresh);

  try {
    if (typeof window.matchMedia === "function") {
      window.matchMedia("(prefers-reduced-motion: reduce)").addEventListener("change", stopHighlightAnimations);
    }
  } catch (_) {}

  window.addEventListener("hashchange", handleHashCapacity);
  wireTipGlobals();

  document.addEventListener("visibilitychange", function () {
    stopHighlightAnimations();
    if (document.hidden) {
      stopTimers();
    } else {
      load();
      refreshAges();
      startTimers();
    }
  });

  load().finally(function () {
    handleHashCapacity();
    if ((appState.served || appState.fixtureUsage) && !appState.usage.data && !appState.usage.inflight) {
      fetchUsage(false);
    }
    if (!document.hidden) startTimers();
  });
}

if (typeof document !== "undefined") {
  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", init);
  } else {
    init();
  }
}
