"use strict";

var PARIS_TZ = "Europe/Paris";
var POLL_MS = 15000;
var AGE_TICK_MS = 10000;
var USAGE_REOPEN_TTL_MS = 60000;
var USAGE_STALE_MS = 15 * 60000;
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
  done: { status: "done", icon: "ob-ic-done", label: "Done" },
  active: { status: "working", icon: "ob-ic-working", label: "In progress" },
  blocked: { status: "blocked", icon: "ob-ic-blocked", label: "Blocked" },
  "needs-you": { status: "waiting-you", icon: "ob-ic-waiting-you", label: "Needs you" },
  queued: { status: "queued", icon: "ob-ic-clock", label: "Queued" },
  unknown: { status: "unknown", icon: "ob-ic-unknown", label: "Unknown" }
};

var RELEASE_STATUS_META = {
  blocked: { status: "blocked", icon: "ob-ic-blocked", label: "Blocked" },
  ready: { status: "done", icon: "ob-ic-done", label: "Ready to ship" },
  shipping: { status: "working", icon: "ob-ic-working", label: "Shipping" },
  unknown: { status: "unknown", icon: "ob-ic-unknown", label: "Unknown" }
};

var EVENT_KIND_META = {
  incident: { status: "blocked", icon: "ob-ic-blocked", label: "Incident", cap: "square", rank: 5 },
  decision: { status: "waiting-you", icon: "ob-ic-waiting-you", label: "Decision", cap: "circle", rank: 4 },
  release: { status: "working", icon: "ob-ic-arrow-right", label: "Release", cap: "diamond", rank: 3 },
  merge: { status: "done", icon: "ob-ic-done", label: "Merge", cap: null, rank: 2 },
  window: { status: "queued", icon: "ob-ic-clock", label: "Window", cap: null, rank: 1 },
  other: { status: "parked", icon: "ob-ic-clock", label: "Update", cap: null, rank: 0 }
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
  open: { label: "Open", status: "queued", icon: "ob-ic-clock" },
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

var dtfParisHour = new Intl.DateTimeFormat("en-GB", {
  timeZone: PARIS_TZ,
  hour: "2-digit",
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
  lastRenderKey: null,
  lastGoodAtMs: null,
  isFixture: false,
  forceFixture: false,
  offline: false,
  served: typeof location !== "undefined" && String(location.protocol || "").indexOf("http") === 0,
  themeMode: "auto",
  displayedDay: null,
  selectedHistoryHour: null,
  stateVersion: 0,
  pollTimer: null,
  ageTimer: null,
  toastTimer: null,
  drawer: null,
  drawerStack: [],
  prFilter: { status: "all", lane: "all" },
  releaseNotesExpanded: false,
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
    { class: extraClass ? "sp-icon " + extraClass : "sp-icon", "aria-hidden": "true" },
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

function getParisHour(ms) {
  if (!Number.isFinite(ms)) return null;
  try {
    var raw = dtfParisHour.format(new Date(ms));
    var n = parseInt(raw, 10);
    if (!Number.isFinite(n)) return null;
    return n === 24 ? 0 : n;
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

function fmtSecondsAgo(deltaMs) {
  if (!Number.isFinite(deltaMs)) return "just now";
  var secs = Math.floor(Math.max(0, deltaMs) / 1000);
  if (secs < 5) return "just now";
  if (secs < 60) return secs + "s ago";
  return fmtAgePhrase(deltaMs, "", " ago");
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

function getEventKindMeta(kind) {
  var k = typeof kind === "string" ? kind : "other";
  return Object.prototype.hasOwnProperty.call(EVENT_KIND_META, k) ? EVENT_KIND_META[k] : EVENT_KIND_META.other;
}

function makeStatusBadge(meta, small, solid) {
  var cls = "sp-status";
  if (small) cls += " sp-status--sm";
  if (solid || meta.status === "waiting-you") cls += " sp-status--solid";
  return el("span", { className: cls, "data-status": meta.status }, [
    svgIcon(meta.icon, "sp-icon--sm sp-status__icon"),
    el("span", { text: meta.label })
  ]);
}

function makeRowDot(meta, extraClass) {
  var cls = extraClass ? "sp-row-dot " + extraClass : "sp-row-dot";
  return el(
    "span",
    { className: cls, "data-status": meta.status, "aria-hidden": "true", title: meta.label },
    [svgIcon(meta.icon, "sp-icon--sm")]
  );
}

function makeCountPill(num, label, status) {
  return el("span", { className: "sp-count-pill", "data-status": status || null }, [
    el("span", { text: String(num) + " " + label })
  ]);
}

function makeCalmRow(text) {
  return el("div", { className: "sp-calm-row" }, [
    makeRowDot({ status: "done", icon: "ob-ic-check-calm", label: "All clear" }),
    el("span", { text: text })
  ]);
}

function makeUnreportedRow(hint) {
  return el("div", { className: "sp-unreported-row" }, [
    makeRowDot({ status: "unknown", icon: "ob-ic-unknown", label: "Not reported" }),
    el("span", { text: hint || "Not reported" })
  ]);
}

function makeInlineUnreported() {
  return el("span", { className: "sp-muted", text: "not reported" });
}

/* --------------------------------------------------------------------------
   Flow & Legacy Selectors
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
      answer: safeHttpUrl(dep.url) ? { where: "github", url: safeHttpUrl(dep.url), paneId: null } : null
    });
  }
  return out;
}

function getMergedNeedsList() {
  var flow = appState.flow;
  var hasFlowNeeds = flow && Array.isArray(flow.needsYou);
  var liveAsks = computeActiveAsks();
  var cards = [];
  var represented = new Set();

  if (hasFlowNeeds) {
    for (var i = 0; i < flow.needsYou.length; i++) {
      var n = flow.needsYou[i];
      if (!isPlainObject(n)) continue;
      var qText = cleanStr(n.question) || "Pending decision";
      var paneId = isValidPaneId(n.paneId) ? n.paneId : null;
      if (paneId !== null) represented.add(paneId + "|" + qText.toLowerCase());
      cards.push({
        id: cleanStr(n.id) || "need-" + i,
        question: qText,
        unblocks: cleanStr(n.unblocks),
        askedAt: cleanStr(n.askedAt),
        ms: parseIsoMs(n.askedAt),
        lane: cleanStr(n.lane),
        paneId: paneId,
        sessionKey: sessionKeyForPane(paneId),
        more: 0,
        openUrl: null,
        changelog: null,
        deploy: false,
        answerWhere: paneId !== null ? "tern" : null,
        answerUrl: null,
        fromLive: false,
        idx: cards.length
      });
    }
  }

  for (var j = 0; j < liveAsks.length; j++) {
    var a = liveAsks[j];
    var key = a.paneId !== null ? a.paneId + "|" + a.question.toLowerCase() : null;
    if (key && represented.has(key)) continue;
    cards.push({
      id: a.id,
      question: a.question,
      unblocks: null,
      askedAt: a.since,
      ms: parseIsoMs(a.since),
      lane: a.laneLabel || (a.lane ? getLaneName(a.lane) : null),
      paneId: a.paneId,
      sessionKey: a.sessionKey || sessionKeyForPane(a.paneId),
      more: a.more,
      openUrl: a.openUrl,
      changelog: a.changelog,
      deploy: a.deploy,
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

  return { hasSource: Boolean(hasFlowNeeds || liveAsks.length > 0), cards: cards };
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
    return { saved: saved, summary: saved + " · No agents to notify", shortAlert: "No agents", healthy: true, groups: null, total: 0, confirmed: 0, duplicates: false };
  }
  if (!presence || !cleanStr(presence.since)) {
    return { saved: saved, summary: saved, shortAlert: saved, healthy: false, groups: null, total: agents.size, confirmed: 0, duplicates: false };
  }
  if (!delivery) {
    return { saved: saved, summary: saved + " · No current report", shortAlert: "No report", healthy: false, groups: null, total: agents.size, confirmed: 0, duplicates: false };
  }
  if (delivery.since !== presence.since) {
    return { saved: saved, summary: saved + " · Report for a different revision", shortAlert: "Stale report", healthy: false, groups: null, total: agents.size, confirmed: 0, duplicates: false };
  }
  if (!Array.isArray(delivery.lanes)) {
    return { saved: saved, summary: saved + " · Report unavailable", shortAlert: "Unavailable", healthy: false, groups: null, total: agents.size, confirmed: 0, duplicates: false };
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

function makeJumpButton(paneId, laneName, focusKey, variant, labelText) {
  var cls =
    variant === "danger"
      ? "sp-btn sp-btn--danger sp-btn--sm"
      : variant === true || variant === "primary"
        ? "sp-btn sp-btn--primary sp-btn--sm"
        : "sp-btn sp-btn--secondary sp-btn--sm";
  var btn = el("button", {
    type: "button",
    className: cls,
    "data-focus-key": focusKey,
    disabled: !appState.served,
    text: labelText || "Jump to tab"
  });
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
  var titleText = held
    ? "Resume session (show in Needs you again)"
    : "Hold session (hide from Needs you until resumed)";
  var btn = el("button", {
    type: "button",
    className: options.quiet ? "sp-btn sp-btn--ghost sp-btn--sm" : "sp-btn sp-btn--secondary sp-btn--sm",
    "data-focus-key": focusKey,
    disabled: !appState.served,
    title: titleText,
    text: held ? "Resume" : "Hold"
  });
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
      showToast((holding ? "Held " : "Resumed ") + target);
    })
    .catch(function (err) {
      showToast("Could not " + (holding ? "hold" : "resume") + ": " + (err && err.message ? err.message : "offline"));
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
   Theme Handling (Auto / Light / Dark + ?theme= + localStorage)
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
   Topbar, Overall Status Banner & Freshness
   -------------------------------------------------------------------------- */

function computeOverallBannerState() {
  var flow = appState.flow;
  var S = getLegacy();

  var hasAnyFlowData = Boolean(
    flow &&
    (
      Array.isArray(flow.needsYou) ||
      isPlainObject(flow.release) ||
      Array.isArray(flow.goals) ||
      Array.isArray(flow.lanes) ||
      Array.isArray(flow.events) ||
      cleanStr(flow.headline)
    )
  );

  if (!hasAnyFlowData) {
    return {
      state: "empty",
      icon: "ob-ic-unknown",
      kicker: "No data",
      headline: "No data yet",
      detail: appState.offline
        ? "Server unreachable — waiting for a board snapshot."
        : "Waiting for the first orchestration snapshot.",
      summary: ""
    };
  }

  var needsBundle = getMergedNeedsList();
  var needsCount = needsBundle.cards.length;
  var rel = isPlainObject(flow.release) ? flow.release : null;
  var relStatus = rel && cleanStr(rel.status) ? rel.status : "unknown";
  var steps = rel && Array.isArray(rel.steps) ? rel.steps.filter(isPlainObject) : [];
  var goals = Array.isArray(flow.goals) ? flow.goals.filter(isPlainObject) : [];
  var lanes = getFlowLanes();
  var gaps = Array.isArray(flow.dataGaps) ? flow.dataGaps.filter(cleanStr) : [];

  var stepDone = 0;
  var stepBlocked = 0;
  var stepNeeds = 0;
  var stepActive = 0;
  var stepQueued = 0;
  for (var i = 0; i < steps.length; i++) {
    var st = steps[i].status;
    if (st === "done") stepDone++;
    else if (st === "blocked") stepBlocked++;
    else if (st === "needs-you") stepNeeds++;
    else if (st === "active") stepActive++;
    else if (st === "queued") stepQueued++;
  }

  var goalBlocked = 0;
  var goalNeeds = 0;
  var goalActive = 0;
  for (var g = 0; g < goals.length; g++) {
    if (goals[g].status === "blocked") goalBlocked++;
    else if (goals[g].status === "needs-you") goalNeeds++;
    else if (goals[g].status === "active") goalActive++;
  }

  var lanesWorking = 0;
  var lanesContradictory = 0;
  var lanesStale = 0;
  var lanesWaiting = 0;
  for (var l = 0; l < lanes.length; l++) {
    var h = lanes[l].health;
    var hasWorkingFlag = Array.isArray(lanes[l].flags) && lanes[l].flags.indexOf("working") !== -1;
    if (h === "working" || hasWorkingFlag) lanesWorking++;
    if (h === "contradictory") lanesContradictory++;
    else if (h === "stale" || h === "restless") lanesStale++;
    else if (h === "waiting") lanesWaiting++;
  }

  var summaryParts = [];
  if (steps.length > 0) summaryParts.push(stepDone + "/" + steps.length + " release steps done");
  if (lanes.length > 0) summaryParts.push(lanesWorking + "/" + lanes.length + " lanes working");
  var summary = summaryParts.join(" · ");

  var rawHeadline = cleanStr(flow.headline);

  // Worst-state priority: needs-you > blocked > unknown/data-gap > queued/active > done
  if (needsCount > 0 || stepNeeds > 0 || goalNeeds > 0) {
    var needPhrase = needsCount > 0
      ? (needsCount === 1 ? "1 thing needs you" : needsCount + " things need you")
      : (stepNeeds + goalNeeds === 1 ? "1 step needs you" : (stepNeeds + goalNeeds) + " steps need you");
    var prefix =
      relStatus === "blocked"
        ? "Release blocked"
        : relStatus === "ready"
          ? "Release ready"
          : relStatus === "shipping"
            ? "Release shipping"
            : "Attention needed";
    return {
      state: "needs-you",
      icon: "ob-ic-waiting-you",
      kicker: "Action required",
      headline: prefix + " · " + needPhrase,
      detail: rawHeadline || null,
      summary: summary
    };
  }

  if (relStatus === "blocked" || stepBlocked > 0 || goalBlocked > 0 || lanesContradictory > 0) {
    var blockHeadline;
    if (relStatus === "blocked") {
      blockHeadline = stepBlocked > 0
        ? "Release blocked · " + stepBlocked + " of " + steps.length + (stepBlocked === 1 ? " step blocked" : " steps blocked")
        : "Release blocked";
    } else if (goalBlocked > 0) {
      blockHeadline = goalBlocked === 1 ? "1 goal blocked" : goalBlocked + " goals blocked";
    } else {
      blockHeadline = lanesContradictory === 1 ? "1 session contradictory" : lanesContradictory + " sessions contradictory";
    }
    return {
      state: "blocked",
      icon: "ob-ic-blocked",
      kicker: "Blocked",
      headline: blockHeadline,
      detail: rawHeadline || null,
      summary: summary
    };
  }

  if (relStatus === "unknown" || gaps.length > 0 || lanesStale > 0) {
    var unkHeadline = gaps.length > 0
      ? "Partial data · " + gaps.length + (gaps.length === 1 ? " data gap" : " data gaps")
      : lanesStale > 0
        ? lanesStale + (lanesStale === 1 ? " session stale" : " sessions stale")
        : "Release status unknown";
    return {
      state: "unknown",
      icon: "ob-ic-unknown",
      kicker: "Partial data",
      headline: unkHeadline,
      detail: rawHeadline || null,
      summary: summary
    };
  }

  if (relStatus === "shipping" || stepActive > 0 || goalActive > 0 || lanesWorking > 0) {
    var actHeadline = relStatus === "shipping"
      ? "All systems go · Release shipping"
      : "Systems active · " + (lanesWorking > 0 ? lanesWorking + (lanesWorking === 1 ? " session working" : " sessions working") : "Work in progress");
    return {
      state: "active",
      icon: "ob-ic-working",
      kicker: "In progress",
      headline: actHeadline,
      detail: rawHeadline || null,
      summary: summary
    };
  }

  if (stepQueued > 0 || lanesWaiting > 0) {
    return {
      state: "queued",
      icon: "ob-ic-clock",
      kicker: "Queued",
      headline: "Work queued · Waiting on next step",
      detail: rawHeadline || null,
      summary: summary
    };
  }

  return {
    state: "done",
    icon: "ob-ic-done",
    kicker: "Operational",
    headline: relStatus === "ready" ? "All systems go · Ready to ship" : "All systems operational",
    detail: rawHeadline || null,
    summary: summary
  };
}

function renderHeader() {
  var S = getLegacy();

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

  // Review activity button (hidden unless away)
  var reviewBtn = document.getElementById("review-activity-btn");
  if (reviewBtn) {
    reviewBtn.hidden = !(presence && presence.mode === "away");
  }

  // Relay button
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
        relayBtn.className = "sp-btn sp-btn--ghost sp-btn--sm sp-icon-btn";
        relayText.textContent = "";
        relayText.hidden = true;
      } else {
        relayBtn.className = "sp-btn sp-btn--secondary sp-btn--sm sp-relay-alert";
        relayText.textContent = "Relay: " + relay.shortAlert;
        relayText.hidden = false;
      }
    }
  }

  var refreshBtn = document.getElementById("refresh-btn");
  if (refreshBtn) refreshBtn.hidden = !appState.served;

  renderBanner();
  updateFreshness();
}

function renderBanner() {
  var banner = document.getElementById("status-banner");
  var iconUse = document.getElementById("banner-icon-use");
  var kicker = document.getElementById("banner-kicker");
  var hlNode = document.getElementById("headline");
  var detailNode = document.getElementById("banner-detail");
  var syncSlot = document.getElementById("banner-sync-slot");
  var summarySlot = document.getElementById("banner-summary-slot");
  if (!banner || !kicker || !hlNode) return;

  var info = computeOverallBannerState();
  banner.setAttribute("data-state", info.state);
  if (iconUse) iconUse.setAttribute("href", "#" + info.icon);
  kicker.textContent = info.kicker;
  hlNode.textContent = info.headline;

  if (detailNode) {
    if (info.detail && info.detail.toLowerCase() !== info.headline.toLowerCase()) {
      detailNode.textContent = info.detail;
      detailNode.hidden = false;
    } else {
      detailNode.textContent = "";
      detailNode.hidden = true;
    }
  }

  if (syncSlot) {
    clearNode(syncSlot);
    var flow = appState.flow;
    var S = getLegacy();
    var gaps = flow && Array.isArray(flow.dataGaps) ? flow.dataGaps.filter(cleanStr) : [];
    var staleList = S && Array.isArray(S.stale) ? S.stale.filter(isPlainObject) : [];
    var hasSyncData = Boolean((flow && Array.isArray(flow.dataGaps)) || (S && Array.isArray(S.stale)));
    if (hasSyncData) {
      var parts = [];
      if (gaps.length > 0) parts.push(gaps.length + (gaps.length === 1 ? " data gap" : " data gaps"));
      if (staleList.length > 0) parts.push(staleList.length + (staleList.length === 1 ? " sync check" : " sync checks"));
      var syncText = parts.length > 0 ? parts.join(" · ") : "All sources in sync";
      var syncIcon = parts.length > 0 ? "ob-ic-fold-gaps" : "ob-ic-done";
      syncSlot.appendChild(
        el("button", {
          type: "button",
          className: "sp-banner__sync-btn",
          "data-focus-key": "banner-sync-btn",
          onClick: function () { openFoldById("fold-gaps"); }
        }, [
          svgIcon(syncIcon, "sp-icon--sm"),
          el("span", { text: syncText })
        ])
      );
    }
  }

  if (summarySlot) {
    if (info.summary) {
      summarySlot.textContent = info.summary;
      summarySlot.hidden = false;
    } else {
      summarySlot.textContent = "";
      summarySlot.hidden = true;
    }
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
    slot.appendChild(svgIcon("ob-ic-clock", "sp-icon--sm"));
    slot.appendChild(
      el("span", {
        text: appState.offline ? "Server unreachable" : "Not yet updated"
      })
    );
    return;
  }

  var nowMs = getClockNowMs();
  var deltaMs = Math.max(0, nowMs - ms);
  var isOld = appState.offline || deltaMs > FRESHNESS_STALE_MS;
  var relText = fmtSecondsAgo(deltaMs);
  var absTip = fmtParisAbs(ms) + " · " + relText;
  var label = appState.offline
    ? "Offline · last update " + relText
    : "Updated " + relText;

  slot.appendChild(svgIcon(isOld ? "ob-ic-stale" : "ob-ic-clock", "sp-icon--sm"));
  slot.appendChild(
    el("time", {
      className: "ob-time ob-time--align-start",
      datetime: iso,
      tabindex: "0",
      "data-abs": absTip,
      title: absTip,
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
    ? "Offline: showing the last snapshot from " + hhmm + " Paris"
    : "Offline: could not load board state";
  banner.hidden = false;
}

function openFoldById(detailsId) {
  var target = document.querySelector('details[data-details-id="' + detailsId + '"]');
  if (!target) return;
  target.open = true;
  if (typeof target.scrollIntoView === "function") {
    target.scrollIntoView({ behavior: "smooth", block: "start" });
  }
  var sum = target.querySelector("summary");
  if (sum && typeof sum.focus === "function") sum.focus({ preventScroll: true });
}

/* --------------------------------------------------------------------------
   Presence Confirm Dialog
   -------------------------------------------------------------------------- */

function openPresenceDialog() {
  var S = getLegacy();
  var dlg = document.getElementById("presence-dialog");
  if (!S || !isPlainObject(S.presence) || !dlg || appState.presenceBusy || dlg.open) return;

  var away = S.presence.mode !== "away";
  var agents = getRecipients();
  var active = 0;
  var waiting = 0;
  var bLanes = getBoardLanes();
  for (var i = 0; i < bLanes.length; i++) {
    if (!agents.has(bLanes[i].id)) continue;
    if (bLanes[i].state === "working") active++;
    if (bLanes[i].state === "waiting on you") waiting++;
  }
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
   Group 1: Needs You (Prominent Full-Width Cards)
   -------------------------------------------------------------------------- */

function renderNeeds() {
  var section = document.getElementById("needs-section");
  var countSlot = document.getElementById("needs-count");
  var linksSlot = document.getElementById("needs-links");
  var body = document.getElementById("needs-body");
  if (!section || !countSlot || !linksSlot || !body) return;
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
        className: "sp-more__item",
        "data-focus-key": "needs-open-held",
        text: heldCount === 1 ? "1 session on hold" : heldCount + " sessions on hold",
        onClick: function () { openDrawer("held", null, "needs-open-held"); }
      })
    );
  }
  if (queuedCount > 0) {
    moreItems.push(
      el("button", {
        type: "button",
        className: "sp-more__item",
        "data-focus-key": "needs-open-asks",
        text: queuedCount === 1
          ? "1 question sessions settle themselves"
          : queuedCount + " questions sessions settle themselves",
        onClick: function () { openDrawer("asks", null, "needs-open-asks"); }
      })
    );
  }
  if (moreItems.length > 0) {
    linksSlot.appendChild(
      el("details", { className: "sp-more", "data-details-id": "needs-more" }, [
        el("summary", { className: "sp-more__summary", "data-focus-key": "needs-more" }, [
          svgIcon("ob-ic-chevron", "sp-icon--sm sp-more__chev"),
          el("span", { text: "Queued & held (" + (heldCount + queuedCount) + ")" })
        ]),
        el("div", { className: "sp-more__menu" }, moreItems)
      ])
    );
  }

  var bundle = getMergedNeedsList();
  if (!bundle.hasSource) {
    section.setAttribute("data-has-needs", "false");
    body.appendChild(makeUnreportedRow("Needs-you queue not reported yet."));
    return;
  }

  var cards = bundle.cards;
  if (cards.length === 0) {
    section.setAttribute("data-has-needs", "false");
    countSlot.appendChild(makeStatusBadge({ status: "done", icon: "ob-ic-done", label: "All clear" }, true));
    body.appendChild(makeCalmRow("Nothing needs you right now."));
    return;
  }

  section.setAttribute("data-has-needs", "true");
  countSlot.appendChild(makeCountPill(cards.length, "waiting", "waiting-you"));

  var list = el("div", { className: "sp-needs-list" });
  for (var c = 0; c < cards.length; c++) {
    var card = cards[c];
    var metaEls = [];
    if (card.lane) {
      metaEls.push(
        el("span", {
          className: card.lane.indexOf("›") !== -1 ? "sp-lane sp-lane--session" : "sp-lane",
          text: card.lane,
          title: card.lane
        })
      );
    }
    if (card.more > 0) {
      metaEls.push(el("span", { className: "sp-chip", text: "+" + card.more + " more" }));
    }
    var timeNode = makeTimeEl(card.askedAt, {
      align: "start",
      suffix: " ago",
      staleAfterMs: 2 * 3600000
    });
    if (timeNode) {
      metaEls.push(
        el("span", { className: "sp-need-card__age" }, [
          svgIcon("ob-ic-clock", "sp-icon--sm"),
          el("span", { text: "Asked " }),
          timeNode
        ])
      );
    }

    var actionButtons = [];
    if (card.answerWhere === "github" && card.answerUrl) {
      actionButtons.push(
        el("a", {
          className: "sp-btn sp-btn--danger sp-btn--sm",
          href: card.answerUrl,
          target: "_blank",
          rel: "noopener noreferrer",
          text: "Approve on GitHub"
        })
      );
    } else if (card.paneId !== null) {
      actionButtons.push(
        makeJumpButton(
          card.paneId,
          card.lane,
          "jump-need-" + card.id,
          "danger",
          card.fromLive ? "Answer in Tern" : "Jump to tab"
        )
      );
    }

    if (card.openUrl && card.openUrl !== card.answerUrl) {
      var isRun = card.openUrl.indexOf("/actions/runs/") !== -1;
      actionButtons.push(
        el("a", {
          className: "sp-btn sp-btn--secondary sp-btn--sm",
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
          className: "sp-btn sp-btn--secondary sp-btn--sm",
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

    var contentChildren = [
      el("h3", { className: "sp-need-card__question", text: card.question })
    ];
    if (card.unblocks) {
      contentChildren.push(
        el("p", { className: "sp-need-card__unblocks" }, [
          el("span", { className: "sp-need-card__unblocks-label", text: "Unblocks:" }),
          el("span", { text: card.unblocks })
        ])
      );
    }
    if (metaEls.length > 0) {
      contentChildren.push(el("div", { className: "sp-need-card__meta" }, metaEls));
    }

    list.appendChild(
      el("article", { className: "sp-need-card" }, [
        el("div", { className: "sp-need-card__lead" }, [
          makeRowDot({ status: "waiting-you", icon: "ob-ic-waiting-you", label: "Needs you" }),
          el("div", { className: "sp-need-card__content" }, contentChildren)
        ]),
        actionButtons.length > 0
          ? el("div", { className: "sp-need-card__actions" }, actionButtons)
          : null
      ])
    );
  }

  body.appendChild(list);
}

/* --------------------------------------------------------------------------
   Group 2: Next Release (Segmented Solid Bar + Statuspage Component Rows)
   -------------------------------------------------------------------------- */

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
      el("header", { className: "sp-group__head" }, [
        el("div", { className: "sp-group__title-wrap" }, [
          el("span", { className: "sp-group__icon", "aria-hidden": "true" }, [svgIcon("ob-ic-sec-release", "sp-icon--md")]),
          el("h2", { className: "sp-group__title", id: "release-heading", text: "Next release" })
        ])
      ])
    );
    section.appendChild(makeUnreportedRow("Release pipeline status unavailable."));
    return;
  }

  var rel = flow.release;
  var relMeta = getReleaseStatusMeta(rel.status);
  var hasSteps = Array.isArray(rel.steps);
  var steps = hasSteps ? rel.steps.filter(isPlainObject) : [];

  var counts = { done: 0, active: 0, blocked: 0, "needs-you": 0, queued: 0, unknown: 0 };
  for (var i = 0; i < steps.length; i++) {
    var st = typeof steps[i].status === "string" && Object.prototype.hasOwnProperty.call(counts, steps[i].status)
      ? steps[i].status
      : "unknown";
    counts[st]++;
  }

  var progressPhrase = hasSteps
    ? steps.length === 0
      ? "0 steps"
      : counts.done + " of " + steps.length + " done"
    : "Steps not reported";

  section.appendChild(
    el("header", { className: "sp-group__head" }, [
      el("div", { className: "sp-group__title-wrap" }, [
        el("span", { className: "sp-group__icon", "aria-hidden": "true" }, [svgIcon("ob-ic-sec-release", "sp-icon--md")]),
        el("h2", { className: "sp-group__title", id: "release-heading", text: "Next release" }),
        makeStatusBadge(relMeta, false)
      ]),
      el("div", { className: "sp-group__head-right" }, [
        el("span", { className: "sp-muted", text: progressPhrase }),
        el("button", {
          type: "button",
          className: "sp-btn sp-btn--secondary sp-btn--sm",
          "data-focus-key": "release-details-btn",
          text: "Release details",
          onClick: function () { openDrawer("release", null, "release-details-btn"); }
        })
      ])
    ])
  );

  // Signature Statuspage solid segmented pill bar
  if (hasSteps && steps.length > 0) {
    var segEls = [];
    for (var s = 0; s < steps.length; s++) {
      (function (step, idx) {
        var meta = getFlowStatusMeta(step.status);
        var label = cleanStr(step.label) || "Step " + (idx + 1);
        var stepId = cleanStr(step.id) || "step-" + idx;
        var hasDetail = Boolean(cleanStr(step.detail) || getSafeLinks(step.links).length > 0);
        var tip = label + " — " + meta.label + (cleanStr(step.owner) ? " (" + step.owner + ")" : "");
        if (hasDetail) {
          segEls.push(
            el("button", {
              type: "button",
              className: "sp-seg",
              "data-status": meta.status,
              title: tip,
              "aria-label": tip + ". Open step details",
              "data-focus-key": "rel-seg-" + stepId,
              onClick: function () { openDrawer("step", stepId, "rel-seg-" + stepId); }
            })
          );
        } else {
          segEls.push(
            el("span", {
              className: "sp-seg",
              "data-status": meta.status,
              title: tip,
              "aria-label": tip
            })
          );
        }
      })(steps[s], s);
    }

    var legendDefs = [
      ["done", "Done"],
      ["active", "In progress"],
      ["needs-you", "Needs you"],
      ["blocked", "Blocked"],
      ["queued", "Queued"],
      ["unknown", "Unknown"]
    ];
    var legendItems = [];
    for (var lg = 0; lg < legendDefs.length; lg++) {
      var k = legendDefs[lg][0];
      if (counts[k] > 0) {
        var lMeta = getFlowStatusMeta(k);
        legendItems.push(
          el("span", { className: "sp-legend-item", "data-status": lMeta.status }, [
            el("span", { className: "sp-legend-swatch", "aria-hidden": "true" }),
            el("span", { text: counts[k] + " " + legendDefs[lg][1] })
          ])
        );
      }
    }

    section.appendChild(
      el("div", { className: "sp-bar-band" }, [
        el("div", {
          className: "sp-segbar",
          role: "group",
          "aria-label": "Release steps: " + progressPhrase
        }, segEls),
        el("div", { className: "sp-bar-legend" }, [
          el("div", { className: "sp-legend-items" }, legendItems),
          el("span", { text: steps.length + " pipeline checks" })
        ])
      ])
    );
  }

  // Component rows — one row per release step
  if (!hasSteps) {
    section.appendChild(makeUnreportedRow("Release steps unavailable."));
  } else if (steps.length === 0) {
    section.appendChild(makeCalmRow("No release steps reported."));
  } else {
    var rowsWrap = el("div", { className: "sp-group__rows" });
    for (var r = 0; r < steps.length; r++) {
      (function (step, idx) {
        var meta = getFlowStatusMeta(step.status);
        var label = cleanStr(step.label) || "Not reported";
        var owner = cleanStr(step.owner);
        var detail = cleanStr(step.detail);
        var links = getSafeLinks(step.links);
        var stepId = cleanStr(step.id) || "step-" + idx;
        var focusKey = "step-" + stepId;
        var interactive = Boolean(detail || links.length > 0);
        var sinceEl = makeTimeEl(step.since, { focusable: !interactive, suffix: " ago" });

        var titleLine = [el("span", { className: "sp-comp-row__name", text: label })];
        if (owner) titleLine.push(el("span", { className: "sp-lane", text: owner }));
        if (sinceEl) titleLine.push(sinceEl);

        var mainParts = [el("div", { className: "sp-comp-row__title-line" }, titleLine)];
        if (detail) {
          mainParts.push(el("span", { className: "sp-comp-row__sub", text: cleanTokens(detail) }));
        }

        var rightParts = [makeStatusBadge(meta, true)];
        if (interactive) {
          rightParts.push(svgIcon("ob-ic-chevron", "sp-icon--sm sp-comp-row__chev"));
        }

        var rowChildren = [
          el("div", { className: "sp-comp-row__lead" }, [
            makeRowDot(meta),
            el("div", { className: "sp-comp-row__main" }, mainParts)
          ]),
          el("div", { className: "sp-comp-row__right" }, rightParts)
        ];

        if (interactive) {
          rowsWrap.appendChild(
            el("button", {
              type: "button",
              className: "sp-comp-row",
              "data-status": meta.status,
              "data-focus-key": focusKey,
              onClick: function () { openDrawer("step", stepId, focusKey); }
            }, rowChildren)
          );
        } else {
          rowsWrap.appendChild(
            el("div", { className: "sp-comp-row", "data-status": meta.status }, rowChildren)
          );
        }
      })(steps[r], r);
    }
    section.appendChild(rowsWrap);
  }

  // Footer
  var footItems = [buildLastShippedFooter(rel.lastShipped), buildEtaFooter(rel.eta)];
  var runLinks = getReleaseRunActionLinks();
  if (runLinks.length > 0) {
    footItems.push(
      el("span", { className: "sp-cluster sp-cluster--xs" }, runLinks.map(function (l) {
        return el("a", {
          className: "sp-chip sp-chip--link",
          href: l.url,
          target: "_blank",
          rel: "noopener noreferrer",
          text: l.label
        });
      }))
    );
  }
  section.appendChild(el("footer", { className: "sp-group__foot" }, footItems));
}

function buildLastShippedFooter(ls) {
  if (!isPlainObject(ls)) {
    return el("span", { className: "sp-foot-item" }, ["Last shipped: ", makeInlineUnreported()]);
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
    parts.push(
      url
        ? el("a", { className: "sp-chip sp-chip--link", href: url, target: "_blank", rel: "noopener noreferrer", text: pinShort })
        : el("code", { text: pinShort })
    );
  }
  if (ageEl) {
    if (parts.length > 0) parts.push(" · ");
    parts.push(ageEl);
  }
  if (parts.length === 0) {
    return el("span", { className: "sp-foot-item" }, ["Last shipped: ", makeInlineUnreported()]);
  }
  return el("span", { className: "sp-foot-item" }, ["Last shipped ", parts]);
}

function buildEtaFooter(eta) {
  var text = cleanStr(eta);
  return el("span", { className: "sp-foot-item" }, ["ETA: ", text ? text : makeInlineUnreported()]);
}

/* --------------------------------------------------------------------------
   Group 3: Goals (Component Rows with Compact Solid Stage Chains)
   -------------------------------------------------------------------------- */

function buildDependencyRow(dep) {
  var fromUrl = itemGithubUrl(dep.fromNumber);
  var toUrl = itemGithubUrl(dep.toNumber);
  var children = [];

  if (dep.fromNumber != null) {
    var fromNumText = "#" + dep.fromNumber;
    children.push(
      fromUrl
        ? el("a", { className: "sp-chip sp-chip--link", href: fromUrl, target: "_blank", rel: "noopener noreferrer", text: fromNumText })
        : el("span", { className: "sp-chip sp-chip--mono", text: fromNumText })
    );
    if (dep.fromLane) children.push(el("span", { className: "sp-lane", text: dep.fromLane }));
  } else if (dep.fromRaw) {
    children.push(el("span", { className: "sp-chip sp-chip--mono", text: dep.fromRaw }));
  }

  children.push(el("span", { text: "waits on" }));

  if (dep.toNumber != null) {
    var toNumText = "#" + dep.toNumber;
    children.push(
      toUrl
        ? el("a", { className: "sp-chip sp-chip--link", href: toUrl, target: "_blank", rel: "noopener noreferrer", text: toNumText })
        : el("span", { className: "sp-chip sp-chip--mono", text: toNumText })
    );
    if (dep.toLane) children.push(el("span", { className: "sp-lane", text: dep.toLane }));
  } else if (dep.toLane) {
    children.push(el("span", { className: "sp-lane", text: dep.toLane }));
  } else if (dep.toRaw) {
    children.push(el("span", { className: "sp-chip sp-chip--mono", text: dep.toRaw }));
  }

  if (dep.reason) {
    children.push(el("span", { className: "sp-muted", text: "· " + cleanTokens(dep.reason) }));
  }
  if (dep.source === "inferred") {
    children.push(el("span", { className: "sp-chip", text: "inferred" }));
  }
  return el("li", { className: "sp-deps-row" }, children);
}

function renderGoals() {
  var flow = appState.flow;
  var countSlot = document.getElementById("goals-count");
  var summarySlot = document.getElementById("goals-summary");
  var body = document.getElementById("goals-body");
  if (!countSlot || !body) return;
  clearNode(countSlot);
  if (summarySlot) clearNode(summarySlot);
  clearNode(body);

  appState.goalTitlesById = Object.create(null);

  if (!flow || !Array.isArray(flow.goals)) {
    body.appendChild(makeUnreportedRow("Goals unavailable."));
    return;
  }

  var goals = flow.goals.filter(isPlainObject);
  countSlot.appendChild(makeCountPill(goals.length, goals.length === 1 ? "goal" : "goals"));

  if (goals.length === 0) {
    body.appendChild(makeCalmRow("No active goals right now."));
    return;
  }

  var gCounts = { "needs-you": 0, blocked: 0, active: 0, queued: 0, done: 0, unknown: 0 };
  for (var c = 0; c < goals.length; c++) {
    var st = Object.prototype.hasOwnProperty.call(gCounts, goals[c].status) ? goals[c].status : "unknown";
    gCounts[st]++;
  }
  if (summarySlot) {
    var sParts = [];
    if (gCounts["needs-you"] > 0) sParts.push(gCounts["needs-you"] + " needs you");
    if (gCounts.blocked > 0) sParts.push(gCounts.blocked + " blocked");
    if (gCounts.active > 0) sParts.push(gCounts.active + " in progress");
    if (gCounts.done > 0) sParts.push(gCounts.done + " done");
    if (sParts.length > 0) summarySlot.appendChild(el("span", { className: "sp-muted", text: sParts.join(" · ") }));
  }

  var allDeps = getFlowDependencies();

  for (var j = 0; j < goals.length; j++) {
    var g = goals[j];
    var gid = cleanStr(g.id) || "goal-" + j;
    var title = cleanStr(g.title) || "Not reported";
    appState.goalTitlesById[gid] = title;

    var meta = getFlowStatusMeta(g.status);
    var stages = Array.isArray(g.stages) ? g.stages.filter(isPlainObject) : [];
    var doneStages = 0;
    var activeStageLabel = null;
    for (var stIdx = 0; stIdx < stages.length; stIdx++) {
      if (stages[stIdx].status === "done") doneStages++;
      else if (!activeStageLabel && cleanStr(stages[stIdx].label)) activeStageLabel = stages[stIdx].label;
    }

    var chainEls = [];
    if (stages.length > 0) {
      var segs = stages.map(function (stObj) {
        var sm = getFlowStatusMeta(stObj.status);
        var sl = cleanStr(stObj.label) || "Stage";
        return el("span", {
          className: "sp-seg",
          "data-status": sm.status,
          title: sl + " — " + sm.label
        });
      });
      chainEls.push(
        el("span", {
          className: "sp-segbar sp-segbar--compact",
          role: "img",
          "aria-label": doneStages + " of " + stages.length + " stages done"
        }, segs)
      );
      var chainLabel = doneStages + "/" + stages.length + " stages";
      if (activeStageLabel) chainLabel += " · " + activeStageLabel;
      chainEls.push(el("span", { className: "sp-goal__chain-text", text: chainLabel }));
    }

    var lanes = Array.isArray(g.lanes) ? g.lanes.map(cleanStr).filter(Boolean) : [];
    for (var lnIdx = 0; lnIdx < lanes.length; lnIdx++) {
      chainEls.push(el("span", { className: "sp-lane", text: lanes[lnIdx] }));
    }

    var sinceMs = parseIsoMs(g.since);
    if (sinceMs !== null) {
      var sinceEl = makeTimeEl(g.since, {
        fixedText: "since " + fmtParisHHMM(sinceMs),
        focusable: false
      });
      if (sinceEl) chainEls.push(sinceEl);
    }

    var summary = el("summary", { className: "sp-goal__summary", "data-focus-key": "goal-" + gid }, [
      el("div", { className: "sp-goal__left" }, [
        makeRowDot(meta),
        el("div", { className: "sp-goal__info" }, [
          el("span", { className: "sp-goal__title", text: title }),
          chainEls.length > 0 ? el("div", { className: "sp-goal__chain-row" }, chainEls) : null
        ])
      ]),
      el("div", { className: "sp-goal__right" }, [
        makeStatusBadge(meta, true),
        svgIcon("ob-ic-chevron", "sp-icon--sm sp-goal__chev")
      ])
    ]);

    // Expanded stage breakdown
    var expandedChildren = [];
    if (stages.length > 0) {
      var stageItems = stages.map(function (stObj) {
        var sm = getFlowStatusMeta(stObj.status);
        var stOwner = cleanStr(stObj.owner);
        var stSince = makeTimeEl(stObj.since, { focusable: false, suffix: " ago" });
        return el("li", { className: "sp-stage-item", "data-status": sm.status }, [
          el("div", { className: "sp-stage-item__lead" }, [
            svgIcon(sm.icon, "sp-icon--sm sp-stage-item__icon"),
            el("span", { className: "sp-stage-item__label", text: cleanStr(stObj.label) || "Not reported" }),
            stOwner ? el("span", { className: "sp-lane", text: stOwner }) : null
          ]),
          el("div", { className: "sp-stage-item__meta" }, [
            stSince,
            makeStatusBadge(sm, true)
          ])
        ]);
      });
      expandedChildren.push(el("ol", { className: "sp-stage-list" }, stageItems));
    } else {
      expandedChildren.push(makeUnreportedRow("Goal stages unavailable."));
    }

    var goalDeps = allDeps.filter(function (d) { return d.goalId === gid; });
    if (goalDeps.length > 0) {
      expandedChildren.push(
        el("div", { className: "sp-stack sp-stack--xs" }, [
          el("h4", { className: "sp-eyebrow", text: "Open waits" }),
          el("ul", { className: "sp-deps-list" }, goalDeps.map(buildDependencyRow))
        ])
      );
    }

    body.appendChild(
      el("details", {
        className: "sp-goal",
        "data-details-id": "goal-" + gid,
        "data-status": meta.status
      }, [
        summary,
        el("div", { className: "sp-goal__body" }, expandedChildren)
      ])
    );
  }
}

/* --------------------------------------------------------------------------
   Group 4: Sessions (Charter Lanes + Other Sessions, with Hold/Resume & Jump)
   -------------------------------------------------------------------------- */

function isReasonRedundant(reason, waitingOn) {
  if (!reason || !waitingOn) return false;
  var rLow = reason.toLowerCase();
  var wLow = waitingOn.toLowerCase();
  if (rLow.indexOf("waiting on") === 0) return true;
  if (rLow.indexOf("while waiting on") !== -1) return true;
  if (rLow.indexOf(wLow) !== -1) return true;
  return false;
}

function renderSessions() {
  var section = document.getElementById("sessions-section");
  if (!section) return;
  clearNode(section);

  var flow = appState.flow;
  var hasFlowLanes = flow && Array.isArray(flow.lanes);
  var managed = hasFlowLanes ? getFlowLanes() : [];
  var otherSessions = getOtherSessions();

  if (!hasFlowLanes && otherSessions.length === 0 && getRawLanes().length === 0) {
    section.appendChild(
      el("header", { className: "sp-group__head" }, [
        el("div", { className: "sp-group__title-wrap" }, [
          el("span", { className: "sp-group__icon", "aria-hidden": "true" }, [svgIcon("ob-ic-fold-sessions", "sp-icon--md")]),
          el("h2", { className: "sp-group__title", id: "sessions-heading", text: "Sessions" })
        ])
      ])
    );
    section.appendChild(makeUnreportedRow("Session list unavailable."));
    return;
  }

  var fallbackPrCounts = Object.create(null);
  var openPrs = openPrsSummary().all;
  for (var p = 0; p < openPrs.length; p++) {
    var ln = openPrs[p].lane;
    if (ln) fallbackPrCounts[ln] = (fallbackPrCounts[ln] || 0) + 1;
  }
  var activeAskCounts = Object.create(null);
  var activeAsks = computeActiveAsks();
  for (var a = 0; a < activeAsks.length; a++) {
    if (activeAsks[a].lane) activeAskCounts[activeAsks[a].lane] = (activeAskCounts[activeAsks[a].lane] || 0) + 1;
  }

  // Sort lanes by severity order
  var orderMap = Object.create(null);
  for (var o = 0; o < HEALTH_ORDER.length; o++) orderMap[HEALTH_ORDER[o]] = o;
  var sortedLanes = managed.slice().sort(function (x, y) {
    var rx = Object.prototype.hasOwnProperty.call(orderMap, x.health) ? orderMap[x.health] : 99;
    var ry = Object.prototype.hasOwnProperty.call(orderMap, y.health) ? orderMap[y.health] : 99;
    return rx - ry;
  });

  var healthCounts = Object.create(null);
  for (var i = 0; i < sortedLanes.length; i++) {
    var hk = Object.prototype.hasOwnProperty.call(HEALTH_META, sortedLanes[i].health) ? sortedLanes[i].health : "unknown";
    healthCounts[hk] = (healthCounts[hk] || 0) + 1;
  }

  var summaryParts = [];
  var summaryOrder = ["contradictory", "restless", "stale", "waiting", "working", "parked", "idle", "unknown"];
  for (var s = 0; s < summaryOrder.length; s++) {
    var key = summaryOrder[s];
    if (healthCounts[key]) summaryParts.push(healthCounts[key] + " " + HEALTH_META[key].word);
  }

  var totalCount = sortedLanes.length + otherSessions.length;

  section.appendChild(
    el("header", { className: "sp-group__head" }, [
      el("div", { className: "sp-group__title-wrap" }, [
        el("span", { className: "sp-group__icon", "aria-hidden": "true" }, [svgIcon("ob-ic-fold-sessions", "sp-icon--md")]),
        el("h2", { className: "sp-group__title", id: "sessions-heading", text: "Sessions" }),
        makeCountPill(totalCount, totalCount === 1 ? "session" : "sessions")
      ]),
      el("div", { className: "sp-group__head-right" }, [
        summaryParts.length > 0
          ? el("span", { className: "sp-muted", text: summaryParts.join(" · ") })
          : null
      ])
    ])
  );

  // Solid segmented fleet bar for charter lanes
  if (sortedLanes.length > 0) {
    var segButtons = sortedLanes.map(function (lane, idx) {
      var hMeta = getHealthMeta(lane.health);
      var lid = cleanStr(lane.id) || "lane-" + idx;
      var lname = cleanStr(lane.name) || lid.toUpperCase();
      return el("button", {
        type: "button",
        className: "sp-seg",
        "data-status": hMeta.status,
        title: lname + " — " + hMeta.label,
        "aria-label": lname + " — " + hMeta.label + ". Open lane details",
        "data-focus-key": "lane-seg-" + lid,
        onClick: function () { openDrawer("lane", lid, "lane-seg-" + lid); }
      });
    });

    section.appendChild(
      el("div", { className: "sp-bar-band" }, [
        el("div", {
          className: "sp-segbar",
          role: "group",
          "aria-label": "Charter lane health overview"
        }, segButtons),
        el("div", { className: "sp-bar-legend" }, [
          el("div", { className: "sp-legend-items" }, summaryOrder.filter(function (k) { return healthCounts[k] > 0; }).map(function (k) {
            var hm = HEALTH_META[k];
            return el("span", { className: "sp-legend-item", "data-status": hm.status }, [
              el("span", { className: "sp-legend-swatch", "aria-hidden": "true" }),
              el("span", { text: healthCounts[k] + " " + hm.label })
            ]);
          })),
          el("span", { text: sortedLanes.length + " charter lanes" })
        ])
      ])
    );
  }

  // Charter lane rows
  if (sortedLanes.length === 0 && otherSessions.length === 0) {
    section.appendChild(makeCalmRow("No active sessions."));
    return;
  }

  var rowsWrap = el("div", { className: "sp-group__rows" });
  for (var r = 0; r < sortedLanes.length; r++) {
    var lane = sortedLanes[r];
    var hMeta = getHealthMeta(lane.health);
    var prCount = isPlainObject(lane.counts) && typeof lane.counts.openPrs === "number"
      ? lane.counts.openPrs
      : (fallbackPrCounts[lane.id] || 0);
    rowsWrap.appendChild(buildCharterSessionRow(lane, hMeta, r, prCount, activeAskCounts[lane.id] || 0));
  }
  section.appendChild(rowsWrap);

  // Other (non-charter) sessions: inline if <= 3, folded accordion if numerous
  if (otherSessions.length > 0) {
    var otherRows = otherSessions.map(buildOtherSessionRow);
    if (otherSessions.length <= 3) {
      section.appendChild(
        el("div", { className: "sp-subfold" }, [
          el("div", { className: "sp-subfold__summary" }, [
            el("span", { text: "Other sessions" }),
            el("span", { className: "sp-subfold__meta", text: otherSessions.length + (otherSessions.length === 1 ? " session" : " sessions") })
          ]),
          el("div", { className: "sp-subfold__body" }, otherRows)
        ])
      );
    } else {
      var heldOther = otherSessions.filter(function (s) { return isSessionHeld(s.sessionKey, s.held); }).length;
      var metaLabel = otherSessions.length + " sessions" + (heldOther > 0 ? " · " + heldOther + " held" : "");
      section.appendChild(
        el("details", { className: "sp-subfold", "data-details-id": "fold-other-sessions" }, [
          el("summary", { className: "sp-subfold__summary", "data-focus-key": "fold-other-sessions" }, [
            svgIcon("ob-ic-chevron", "sp-icon--sm sp-subfold__chev"),
            el("span", { text: "Other sessions (non-charter)" }),
            el("span", { className: "sp-subfold__meta", text: metaLabel })
          ]),
          el("div", { className: "sp-subfold__body" }, otherRows)
        ])
      );
    }
  }
}

function buildCharterSessionRow(lane, hMeta, fallbackIdx, openPrCount, askCount) {
  var laneId = cleanStr(lane.id) || "lane-" + fallbackIdx;
  var name = cleanStr(lane.name) || "Session";
  var nowText = cleanStr(lane.now);
  var waitingOn = cleanStr(lane.waitingOn);
  var reason = cleanStr(lane.reason);
  var focusKey = "lane-" + laneId;

  var paneId = isValidPaneId(lane.paneId) ? lane.paneId : null;
  var sessionKey = cleanStr(lane.sessionKey) || sessionKeyForPane(paneId);

  var topTags = [el("span", { className: "sp-lane", text: name })];
  if (askCount > 0) {
    topTags.push(makeStatusBadge({ status: "waiting-you", icon: "ob-ic-waiting-you", label: "Needs you" }, true, true));
  }
  if (openPrCount > 0) {
    topTags.push(
      el("span", {
        className: "sp-chip sp-chip--mono",
        text: openPrCount + (openPrCount === 1 ? " PR" : " PRs")
      })
    );
  }

  var mainChildren = [el("div", { className: "sp-session-row__top" }, topTags)];
  if (nowText) {
    mainChildren.push(el("span", { className: "sp-session-row__doing", text: cleanTokens(nowText) }));
  }
  if (waitingOn) {
    var waitParts = ["Waiting on " + cleanTokens(waitingOn)];
    var waitAge = makeTimeEl(lane.since, { focusable: false, suffix: " ago" });
    if (waitAge) {
      waitParts.push(" · ");
      waitParts.push(waitAge);
    }
    mainChildren.push(
      el("span", {
        className: hMeta.status === "blocked" ? "sp-session-row__note sp-session-row__note--alert" : "sp-session-row__note"
      }, waitParts)
    );
  }
  if (reason && !isReasonRedundant(reason, waitingOn)) {
    mainChildren.push(
      el("span", {
        className: nowText || waitingOn ? "sp-session-row__note" : "sp-session-row__doing",
        text: cleanTokens(reason)
      })
    );
  }
  if (!nowText && !waitingOn && !reason) {
    mainChildren.push(el("span", { className: "sp-muted", text: "No activity reported" }));
  }

  var actions = [];
  if (paneId !== null) {
    actions.push(makeJumpButton(paneId, name, "lane-jump-" + laneId, false, "Jump"));
  }
  if (sessionKey) {
    actions.push(makeHoldButton(sessionKey, name, "lane-hold-" + laneId, { held: lane.held }));
  }

  return el("div", {
    className: "sp-session-row",
    "data-status": hMeta.status,
    "data-lane-id": laneId
  }, [
    el("button", {
      type: "button",
      className: "sp-session-row__trigger",
      "data-focus-key": focusKey,
      onClick: function () { openDrawer("lane", laneId, focusKey); }
    }, [
      makeRowDot(hMeta, "flow-lane-dot"),
      el("div", { className: "sp-session-row__main" }, mainChildren)
    ]),
    el("div", { className: "sp-session-row__right" }, [
      makeStatusBadge(hMeta, true),
      actions.length > 0 ? el("div", { className: "sp-session-row__actions" }, actions) : null
    ])
  ]);
}

function buildOtherSessionRow(o) {
  var liveAsks = getLiveAsks();
  var held = isSessionHeld(o.sessionKey, o.held);
  var waiting = !held && o.sessionKey && liveAsks.some(function (a) { return a.sessionKey === o.sessionKey; });
  var hMeta = held
    ? { status: "parked", icon: "ob-ic-parked", label: "Held" }
    : waiting
      ? { status: "waiting-you", icon: "ob-ic-waiting-you", label: "Needs you" }
      : o.health
        ? getHealthMeta(o.health)
        : o.working
          ? HEALTH_META.working
          : HEALTH_META.idle;

  var subText = o.reason || (o.waitingOn ? "Waiting on " + o.waitingOn : o.quietMs != null ? "Quiet for " + fmtAge(o.quietMs) : "Non-charter session");

  var actions = [];
  if (o.paneId !== null) {
    actions.push(makeJumpButton(o.paneId, o.name, "other-jump-" + o.id, false, "Jump"));
  }
  if (o.sessionKey) {
    actions.push(makeHoldButton(o.sessionKey, o.name, "other-hold-" + o.id, { held: o.held }));
  }

  return el("div", { className: "sp-session-row", "data-status": hMeta.status }, [
    el("button", {
      type: "button",
      className: "sp-session-row__trigger",
      "data-focus-key": "other-open-" + o.id,
      onClick: function () { openDrawer("session", o.id, "other-open-" + o.id); }
    }, [
      makeRowDot(hMeta),
      el("div", { className: "sp-session-row__main" }, [
        el("span", { className: "sp-session-row__doing", text: o.name }),
        el("span", { className: "sp-session-row__note", text: subText })
      ])
    ]),
    el("div", { className: "sp-session-row__right" }, [
      makeStatusBadge(hMeta, true),
      actions.length > 0 ? el("div", { className: "sp-session-row__actions" }, actions) : null
    ])
  ]);
}

/* --------------------------------------------------------------------------
   Group 5: 24-Hour History Strip (Paris Day, 00–23 Columns + Inspector)
   -------------------------------------------------------------------------- */

function normalizeEventEntry(raw) {
  if (!isPlainObject(raw)) return null;
  if (raw.type === "group" && isPlainObject(raw.group)) return { kind: "group", data: raw.group };
  if (raw.type === "event" && isPlainObject(raw.event)) return { kind: "event", data: raw.event };
  if (Array.isArray(raw.events)) return { kind: "group", data: raw };
  if (raw.title !== undefined || raw.at !== undefined || raw.id !== undefined) return { kind: "event", data: raw };
  return null;
}

function renderHistory() {
  var section = document.getElementById("history-section");
  if (!section) return;
  clearNode(section);

  var flow = appState.flow;
  var hasEvents = flow && Array.isArray(flow.events);
  var nowMs = getClockNowMs();
  var nowHour = getParisHour(nowMs);
  var todayDate = fmtParisDate(nowMs) || "Today";

  var entries = [];
  if (hasEvents) {
    for (var i = 0; i < flow.events.length; i++) {
      var norm = normalizeEventEntry(flow.events[i]);
      if (norm) entries.push(norm);
    }
  }

  section.appendChild(
    el("header", { className: "sp-group__head" }, [
      el("div", { className: "sp-group__title-wrap" }, [
        el("span", { className: "sp-group__icon", "aria-hidden": "true" }, [svgIcon("sp-ic-history", "sp-icon--md")]),
        el("h2", { className: "sp-group__title", id: "history-heading", text: "Today's activity" }),
        hasEvents ? makeCountPill(entries.length, entries.length === 1 ? "event" : "events") : null
      ]),
      el("div", { className: "sp-group__head-right" }, [
        el("span", { className: "sp-muted", text: todayDate + " · Europe/Paris (00–23h)" })
      ])
    ])
  );

  if (!hasEvents) {
    section.appendChild(makeUnreportedRow("Today's event stream unavailable."));
    return;
  }

  // Bucket events into 24 Paris hours (0..23)
  var buckets = [];
  for (var h = 0; h < 24; h++) {
    buckets.push({ hour: h, items: [], worstKind: null, worstRank: -1 });
  }

  var latestActiveHour = null;
  for (var e = 0; e < entries.length; e++) {
    var entry = entries[e];
    var atMs = parseIsoMs(entry.data.at);
    var hr = atMs !== null ? getParisHour(atMs) : null;
    if (hr === null || hr < 0 || hr > 23) continue;
    var kindKey = typeof entry.data.kind === "string" && Object.prototype.hasOwnProperty.call(EVENT_KIND_META, entry.data.kind)
      ? entry.data.kind
      : "other";
    var kMeta = getEventKindMeta(kindKey);
    var b = buckets[hr];
    b.items.push({
      at: entry.data.at,
      atMs: atMs,
      kind: kindKey,
      title: cleanStr(entry.data.title) || "Event",
      lane: cleanStr(entry.data.lane),
      link: safeHttpUrl(entry.data.link),
      isGroup: entry.kind === "group"
    });
    if (kMeta.rank > b.worstRank) {
      b.worstRank = kMeta.rank;
      b.worstKind = kindKey;
    }
    if (latestActiveHour === null || hr > latestActiveHour) latestActiveHour = hr;
  }

  var activeHour = appState.selectedHistoryHour;
  if (activeHour === null || activeHour < 0 || activeHour > 23 || buckets[activeHour].items.length === 0) {
    activeHour = latestActiveHour !== null ? latestActiveHour : (nowHour !== null ? nowHour : 0);
  }
  appState.selectedHistoryHour = activeHour;

  var inspectorEl = el("div", { className: "sp-history-inspector", "aria-live": "polite" });
  var colEls = [];

  function populateInspector(hr) {
    appState.selectedHistoryHour = hr;
    for (var c = 0; c < colEls.length; c++) {
      colEls[c].classList.toggle("is-selected", c === hr);
    }
    clearNode(inspectorEl);
    var bucket = buckets[hr];
    var hh = (hr < 10 ? "0" : "") + hr;
    var isCurrent = nowHour === hr;

    inspectorEl.appendChild(
      el("div", { className: "sp-history-inspector__head" }, [
        el("span", { text: hh + ":00–" + hh + ":59 Paris" + (isCurrent ? " (current hour)" : "") }),
        el("span", {
          className: "sp-muted",
          text: bucket.items.length === 0
            ? "No events recorded"
            : bucket.items.length + (bucket.items.length === 1 ? " event" : " events")
        })
      ])
    );

    if (bucket.items.length === 0) {
      inspectorEl.appendChild(
        el("p", {
          className: "sp-muted",
          style: { margin: "0" },
          text: "Hover, focus, or click any highlighted hour bar above to inspect its events."
        })
      );
      return;
    }

    var shown = bucket.items.slice(0, 5);
    var listEl = el("ul", { className: "sp-history-inspector__list" });
    for (var k = 0; k < shown.length; k++) {
      var item = shown[k];
      var km = getEventKindMeta(item.kind);
      var ts = item.atMs !== null ? fmtParisHHMM(item.atMs) : hh + ":--";
      listEl.appendChild(
        el("li", { className: "sp-history-inspector__item" }, [
          el("span", { className: "sp-history-inspector__ts", text: ts }),
          makeStatusBadge({ status: km.status, icon: km.icon, label: km.label }, true),
          item.lane ? el("span", { className: "sp-lane", text: item.lane }) : null,
          el("span", { text: cleanTokens(item.title) })
        ])
      );
    }
    inspectorEl.appendChild(listEl);
    if (bucket.items.length > shown.length) {
      inspectorEl.appendChild(
        el("button", {
          type: "button",
          className: "sp-text-link",
          text: "+" + (bucket.items.length - shown.length) + " more in this hour — view full stream",
          onClick: function () { openFoldById("fold-today"); }
        })
      );
    }
  }

  var stripEl = el("div", {
    className: "sp-history-strip",
    role: "group",
    "aria-label": "24-hour Paris event history strip"
  });

  for (var idx = 0; idx < 24; idx++) {
    (function (b) {
      var hh = (b.hour < 10 ? "0" : "") + b.hour;
      var isNow = nowHour === b.hour;
      var hasItems = b.items.length > 0;
      var km = hasItems ? getEventKindMeta(b.worstKind) : null;

      var colClasses = ["sp-hour-col"];
      if (isNow) colClasses.push("is-now");
      if (b.hour === activeHour) colClasses.push("is-selected");

      var children = [];
      if (hasItems && km.cap) {
        children.push(el("span", { className: "sp-hour-cap sp-hour-cap--" + km.cap, "aria-hidden": "true" }));
      }
      children.push(
        el("span", {
          className: hasItems ? "sp-hour-bar sp-hour-bar--" + b.worstKind : "sp-hour-bar sp-hour-bar--empty",
          "aria-hidden": "true"
        })
      );

      var ariaDesc = hh + ":00 Paris" + (isNow ? " (now)" : "") + ": " +
        (hasItems
          ? b.items.length + (b.items.length === 1 ? " event, " : " events, ") + km.label + " — " + b.items[0].title
          : "no events");

      var colNode;
      if (hasItems || isNow) {
        colNode = el("button", {
          type: "button",
          className: colClasses.join(" "),
          "data-status": km ? km.status : null,
          title: ariaDesc,
          "aria-label": ariaDesc,
          onClick: function () { populateInspector(b.hour); }
        }, children);
        colNode.addEventListener("pointerenter", function () { populateInspector(b.hour); });
        colNode.addEventListener("focus", function () { populateInspector(b.hour); });
      } else {
        colNode = el("div", {
          className: colClasses.join(" "),
          title: ariaDesc,
          "aria-hidden": "true"
        }, children);
      }

      colEls.push(colNode);
      stripEl.appendChild(colNode);
    })(buckets[idx]);
  }

  var axisEl = el("div", { className: "sp-history-axis", "aria-hidden": "true" }, [
    el("span", { text: "00h" }),
    el("span", { text: "06h" }),
    el("span", { text: "12h" }),
    el("span", { text: "18h" }),
    el("span", { text: "23h" })
  ]);

  // Legend showing colour + shape cue + current Paris hour marker
  var legendDefs = [
    ["incident", "Incident · square"],
    ["decision", "Decision · dot"],
    ["release", "Release · diamond"],
    ["merge", "Merge"],
    ["window", "Window"],
    ["other", "Update"]
  ];
  var legendNodes = legendDefs.map(function (pair) {
    var m = getEventKindMeta(pair[0]);
    return el("span", { className: "sp-legend-item", "data-status": m.status }, [
      el("span", { className: "sp-legend-swatch", "aria-hidden": "true" }),
      el("span", { text: pair[1] })
    ]);
  });
  if (nowHour !== null) {
    legendNodes.push(
      el("span", { className: "sp-history-now-pill" }, [
        el("span", { className: "sp-history-now-swatch", "aria-hidden": "true" }),
        el("span", { text: "Current hour (" + (nowHour < 10 ? "0" : "") + nowHour + "h)" })
      ])
    );
  }
  var legendEl = el("div", { className: "sp-legend-items" }, legendNodes);

  populateInspector(activeHour);

  var bodyChildren = [stripEl, axisEl, legendEl, inspectorEl];

  // Readable short list of the latest 4 events
  if (entries.length > 0) {
    var latestRows = [];
    var lim = Math.min(4, entries.length);
    for (var m = 0; m < lim; m++) {
      var evItem = entries[m];
      latestRows.push(
        evItem.kind === "group"
          ? buildEventGroupRow(evItem.data, "preview-" + m)
          : buildEventRow(evItem.data, false)
      );
    }
    bodyChildren.push(
      el("div", { className: "sp-latest-events" }, [
        el("div", { className: "sp-latest-events__head" }, [
          el("span", { className: "sp-eyebrow", text: "Latest events" }),
          entries.length > 4
            ? el("button", {
                type: "button",
                className: "sp-text-link",
                text: "All " + entries.length + " events",
                onClick: function () { openFoldById("fold-today"); }
              })
            : null
        ]),
        el("ol", { className: "sp-events" }, latestRows)
      ])
    );
  }

  section.appendChild(el("div", { className: "sp-history-body" }, bodyChildren));
}

/* --------------------------------------------------------------------------
   Folded Details Accordions (Native <details> with chevron + icon + count)
   -------------------------------------------------------------------------- */

function buildFoldShell(id, title, metaText, bodyChildren, opts) {
  var options = opts || {};
  var detailsAttrs = { className: "sp-fold", "data-details-id": id };
  if (options.domId) detailsAttrs.id = options.domId;

  var metaEl = el("span", {
    className: "sp-fold__meta",
    id: options.metaId || null,
    text: metaText || ""
  });
  if (!metaText) metaEl.hidden = true;

  var details = el("details", detailsAttrs, [
    el("summary", { className: "sp-fold__summary", "data-focus-key": id }, [
      svgIcon("ob-ic-chevron", "sp-icon--sm sp-fold__chev"),
      options.icon ? svgIcon(options.icon, "sp-icon--sm sp-fold__icon") : null,
      el("span", { className: "sp-fold__title", text: title }),
      metaEl
    ]),
    el("div", { className: "sp-fold__body", id: options.bodyId || null }, bodyChildren)
  ]);

  if (typeof options.onToggle === "function") {
    details.addEventListener("toggle", function () { options.onToggle(details); });
  }
  return details;
}

function renderFolds() {
  var body = document.getElementById("folds-body");
  if (!body) return;
  clearNode(body);

  body.appendChild(buildOpenPrsFold());
  body.appendChild(buildDependenciesFold());
  body.appendChild(buildRecentMergesFold());
  body.appendChild(buildTodayFullFold());
  body.appendChild(buildCapacityFold());
  body.appendChild(buildGapsFold());
}

/* ---- Fold 1: Open Pull Requests ---- */

function buildOpenPrsFold() {
  var S = getLegacy();
  if (!S || !Array.isArray(S.items)) {
    return buildFoldShell("fold-open-prs", "Open pull requests", "Not reported", [
      makeUnreportedRow("Pull request list unavailable.")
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

  container.appendChild(
    el("p", {
      className: "sp-fold-breakdown",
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
    className: "sp-tabs",
    role: "tablist",
    "aria-label": "Filter pull requests by status"
  });

  for (var t = 0; t < statusDefs.length; t++) {
    (function (idx, key, lbl, count) {
      var selected = appState.prFilter.status === key;
      var tab = el("button", {
        type: "button",
        className: "sp-tab",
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
    var laneBar = el("div", { className: "sp-tabs", role: "group", "aria-label": "Filter pull requests by lane" });
    laneBar.appendChild(
      el("button", {
        type: "button",
        className: "sp-tab",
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
            className: "sp-tab",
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

  container.appendChild(el("div", { className: "sp-filter-bar" }, filterChildren));

  if (filtered.length === 0) {
    container.appendChild(
      el("div", { className: "sp-cluster" }, [
        el("span", { className: "sp-muted", text: "No pull requests match this filter." }),
        el("button", {
          type: "button",
          className: "sp-text-link",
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

  var list = el("div", { className: "sp-pr-list" });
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
    statusMeta = { label: "CI slot wait", status: "queued", icon: "ob-ic-clock" };
  } else {
    statusMeta = PR_STATE_META[it.state] || { label: cap(it.state || "open"), status: "parked", icon: "ob-ic-clock" };
  }

  var metaChildren = [];
  if (showLane && cleanStr(it.lane)) {
    metaChildren.push(el("span", { className: "sp-lane", text: getLaneName(it.lane) }));
  }
  metaChildren.push(makeStatusBadge(statusMeta, true));
  if (it.ci === "red") {
    metaChildren.push(makeStatusBadge({ label: "CI red", status: "blocked", icon: "ob-ic-blocked" }, true));
  } else if (it.ci === "running") {
    metaChildren.push(makeStatusBadge({ label: "CI running", status: "working", icon: "ob-ic-working" }, true));
  }
  metaChildren.push(el("span", { className: "sp-chip sp-chip--mono", text: "#" + it.number }));
  var ageEl = makeTimeEl(it.updatedAt, { focusable: false, suffix: " ago" });
  if (ageEl) {
    metaChildren.push(ageEl);
  } else if (typeof it.ageHours === "number" && Number.isFinite(it.ageHours)) {
    metaChildren.push(el("span", { className: "sp-muted", text: fmtAgePhrase(it.ageHours * 3600000, "", " ago") }));
  }

  var noteEl = null;
  if (cleanStr(it.blocker)) {
    noteEl = el("span", { className: "sp-pr-row__note", text: "Blocked: " + cleanTokens(it.blocker) });
  } else if (Array.isArray(it.heldBy) && it.heldBy.length > 0) {
    noteEl = el("span", { className: "sp-pr-row__note", text: "Held by landing freeze" });
  } else if (cleanStr(it.next)) {
    noteEl = el("span", { className: "sp-pr-row__note sp-pr-row__note--next", text: "Next: " + cleanTokens(it.next) });
  }

  var rowChildren = [
    el("div", { className: "sp-pr-row__top" }, [
      el("span", { className: "sp-pr-row__title", text: cleanTokens(it.title || "#" + it.number) }),
      url ? svgIcon("ob-ic-external", "sp-icon--sm sp-comp-row__chev") : null
    ]),
    el("div", { className: "sp-pr-row__meta" }, metaChildren),
    noteEl
  ];

  if (url) {
    return el("a", { className: "sp-pr-row", href: url, target: "_blank", rel: "noopener noreferrer" }, rowChildren);
  }
  return el("div", { className: "sp-pr-row" }, rowChildren);
}

/* ---- Fold 2: Dependency Map ---- */

function buildDependenciesFold() {
  var B = getBoard();
  var edges = B && Array.isArray(B.edges)
    ? B.edges.filter(function (e) { return isPlainObject(e) && e.from && e.to && e.from !== e.to && e.count > 0; })
    : [];
  var itemDeps = getFlowDependencies();

  var metaParts = [];
  if (edges.length > 0) metaParts.push(edges.length + " cross-lane");
  if (itemDeps.length > 0) metaParts.push(itemDeps.length + (itemDeps.length === 1 ? " open wait" : " open waits"));
  var metaText = metaParts.length > 0 ? metaParts.join(" · ") : "0 dependencies";

  var bodyNodes = [];
  if (edges.length > 0) {
    var listItems = edges.map(function (e, i) {
      return el("li", { className: "sp-deps-row" }, [
        el("button", {
          type: "button",
          className: "sp-chip sp-chip--link",
          "data-focus-key": "dep-from-" + i,
          text: getLaneName(e.from),
          onClick: function () { openDrawer("lane", e.from, "dep-from-" + i); }
        }),
        el("span", { text: "waits on" }),
        el("button", {
          type: "button",
          className: "sp-chip sp-chip--link",
          "data-focus-key": "dep-to-" + i,
          text: getLaneName(e.to),
          onClick: function () { openDrawer("lane", e.to, "dep-to-" + i); }
        }),
        el("span", { className: "sp-muted", text: "· " + e.count + (e.count === 1 ? " item" : " items") })
      ]);
    });
    bodyNodes.push(
      el("div", { className: "sp-deps-layout" }, [
        buildDepsSvg(edges),
        el("ul", { className: "sp-deps-list", "aria-label": "Cross-lane dependencies" }, listItems)
      ])
    );
  }

  if (itemDeps.length > 0) {
    bodyNodes.push(
      el("div", { className: "sp-stack sp-stack--xs" }, [
        el("h3", { className: "sp-eyebrow", text: "Open waits · " + itemDeps.length }),
        el("ul", { className: "sp-deps-list" }, itemDeps.map(buildDependencyRow))
      ])
    );
  }

  if (edges.length === 0 && itemDeps.length === 0) {
    bodyNodes.push(makeCalmRow("No cross-lane blockers or open waits."));
  }

  return buildFoldShell("fold-deps", "Dependency map", metaText, [
    el("div", { className: "sp-stack sp-stack--md" }, bodyNodes)
  ], { icon: "sp-ic-deps" });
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
  var nodeW = 88;
  var nodeH = 34;

  var pos = new Map();
  for (var k = 0; k < laneIds.length; k++) {
    var angle = -Math.PI / 2 + (2 * Math.PI * k) / laneIds.length;
    pos.set(laneIds[k], [cx + rx * Math.cos(angle), cy + ry * Math.sin(angle)]);
  }

  var svg = svgEl("svg", {
    class: "sp-deps-svg",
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

    var gEdge = svgEl("g", { class: "sp-dep-edge", "data-from": e.from, "data-to": e.to }, [
      svgEl("title", { text: getLaneName(e.from) + " waits on " + getLaneName(e.to) + " (" + e.count + ")" }),
      svgEl("path", { d: dPath }),
      svgEl("polygon", { points: tip }),
      svgEl("circle", { cx: bx.toFixed(1), cy: by.toFixed(1), r: "13" }),
      svgEl("text", { x: bx.toFixed(1), y: by.toFixed(1), text: String(e.count) })
    ]);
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
      var isAct = edgeGroups[q].getAttribute("data-from") === activeId || edgeGroups[q].getAttribute("data-to") === activeId;
      edgeGroups[q].classList.toggle("is-edge-active", isAct);
    }
  }

  for (var idx = 0; idx < laneIds.length; idx++) {
    (function (lid) {
      var pt = pos.get(lid);
      var name = getLaneName(lid);
      var gNode = svgEl("g", {
        class: "sp-dep-node",
        tabindex: "0",
        role: "button",
        "aria-label": "Open " + name + " lane details",
        "data-lane-id": lid,
        "data-focus-key": "dep-node-" + lid
      }, [
        svgEl("rect", {
          x: (pt[0] - nodeW / 2).toFixed(1),
          y: (pt[1] - nodeH / 2).toFixed(1),
          width: String(nodeW),
          height: String(nodeH)
        }),
        svgEl("text", { x: pt[0].toFixed(1), y: pt[1].toFixed(1), text: name.slice(0, 8) })
      ]);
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

/* ---- Fold 3: Recent Merges (Lazy Chunked) ---- */

function buildRecentMergesFold() {
  var mergedBundle = getMergedTodayEntries();
  var mergedCount = getMergedTodayCount(mergedBundle);
  var bodyEl = el("div", { className: "sp-stack sp-stack--md" });

  function populateMerged() {
    clearNode(bodyEl);
    var items = mergedBundle.items;
    if (items.length === 0) {
      bodyEl.appendChild(makeCalmRow("Nothing has merged today."));
      return;
    }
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
  }

  if (appState.mergedTodayLoaded) populateMerged();

  var metaText = mergedCount === 0
    ? "0 merged today"
    : mergedCount + (mergedCount === 1 ? " pull request today" : " pull requests today");

  return buildFoldShell("fold-merged-today", "Recent merges", metaText, [bodyEl], {
    icon: "sp-ic-merges",
    onToggle: function (details) {
      if (details.open && !appState.mergedTodayLoaded) {
        appState.mergedTodayLoaded = true;
        populateMerged();
      }
    }
  });
}

function buildChunkedMergedGroup(heading, items, limitKey, onExpand) {
  var limit = appState.mergedLimits[limitKey] || MERGED_CHUNK_SIZE;
  var visible = items.slice(0, limit);
  var remaining = items.length - visible.length;

  var list = el("div", { className: "sp-pr-list" });
  for (var i = 0; i < visible.length; i++) {
    var it = visible[i];
    var url = safeHttpUrl(it.url);
    var atMs = parseIsoMs(it.at);
    var hhmm = atMs !== null ? fmtParisHHMM(atMs) : null;
    var rowChildren = [
      el("div", { className: "sp-pr-row__top" }, [
        el("span", { className: "sp-pr-row__title", text: cleanTokens(it.title || "#" + it.number) }),
        url ? svgIcon("ob-ic-external", "sp-icon--sm sp-comp-row__chev") : null
      ]),
      el("div", { className: "sp-pr-row__meta" }, [
        cleanStr(it.lane) ? el("span", { className: "sp-lane", text: it.lane }) : null,
        el("span", { className: "sp-chip sp-chip--mono", text: "#" + it.number }),
        hhmm ? el("span", { className: "sp-muted", text: hhmm + " Paris" }) : null
      ])
    ];
    list.appendChild(
      url
        ? el("a", { className: "sp-pr-row", href: url, target: "_blank", rel: "noopener noreferrer" }, rowChildren)
        : el("div", { className: "sp-pr-row" }, rowChildren)
    );
  }

  var children = [
    el("h4", { className: "sp-eyebrow", text: heading + " · " + items.length }),
    list
  ];

  if (remaining > 0) {
    var step = Math.min(MERGED_CHUNK_SIZE, remaining);
    children.push(
      el("button", {
        type: "button",
        className: "sp-text-link",
        text: "Show " + step + " more (" + remaining + " remaining)",
        onClick: function () {
          appState.mergedLimits[limitKey] = limit + MERGED_CHUNK_SIZE;
          onExpand();
        }
      })
    );
  }
  return el("div", { className: "sp-stack sp-stack--xs" }, children);
}

/* ---- Fold 4: Today's Events (Full List) ---- */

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

function buildTodayFullFold() {
  var flow = appState.flow;
  var hasEvents = flow && Array.isArray(flow.events);

  if (!hasEvents) {
    return buildFoldShell("fold-today", "Today's events (full list)", "Not reported", [
      makeUnreportedRow("Events unavailable.")
    ], { icon: "ob-ic-fold-today" });
  }

  var entries = [];
  for (var i = 0; i < flow.events.length; i++) {
    var norm = normalizeEventEntry(flow.events[i]);
    if (norm) entries.push(norm);
  }

  var summaryText = entries.length + (entries.length === 1 ? " event" : " events");
  var bodyNodes = [];

  if (entries.length === 0) {
    bodyNodes.push(makeCalmRow("No events recorded today."));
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

    for (var b = 0; b < dayBuckets.length; b++) {
      var bucket = dayBuckets[b];
      var rowEls = [];
      for (var k = 0; k < bucket.items.length; k++) {
        var item = bucket.items[k];
        rowEls.push(item.kind === "group" ? buildEventGroupRow(item.data, b + "-" + k) : buildEventRow(item.data, false));
      }
      bodyNodes.push(
        el("div", { className: "sp-timeline" }, [
          el("h3", { className: "sp-event-day", text: bucket.heading }),
          el("ol", { className: "sp-events" }, rowEls)
        ])
      );
    }
  }

  return buildFoldShell("fold-today", "Today's events (full list)", summaryText, [
    el("div", { className: "sp-stack sp-stack--md" }, bodyNodes)
  ], { icon: "ob-ic-fold-today" });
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

  var bodyParts = [];
  if (lane) bodyParts.push(el("span", { className: "sp-lane", text: lane }));
  bodyParts.push(el("span", { text: cleanTokens(title) }));
  if (num !== null) {
    bodyParts.push(
      link
        ? el("a", { className: "sp-chip sp-chip--link", href: link, target: "_blank", rel: "noopener noreferrer", text: "#" + num })
        : el("span", { className: "sp-chip sp-chip--mono", text: "#" + num })
    );
  } else if (link) {
    bodyParts.push(
      el("a", { className: "sp-chip sp-chip--link", href: link, target: "_blank", rel: "noopener noreferrer", text: "Link" })
    );
  }

  var children = [
    el("time", { className: "sp-event__ts", datetime: cleanStr(ev.at), title: abs, text: hhmm })
  ];
  if (!insideGroup) {
    children.push(
      el("span", { className: "sp-event__glyph", "aria-hidden": "true", title: kindMeta.label }, [
        svgIcon(kindMeta.icon, "sp-icon--sm")
      ])
    );
  }
  children.push(el("span", { className: "sp-event__body" }, bodyParts));
  return el("li", { className: "sp-event", "data-status": kindMeta.status }, children);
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

  var details = el("details", { className: "sp-event-group", "data-details-id": "evgrp-" + grpId }, [
    el("summary", { className: "sp-event-group__summary", "data-focus-key": "evgrp-" + grpId }, [
      svgIcon("ob-ic-chevron", "sp-icon--sm sp-event-group__chev"),
      el("span", { text: title }),
      rangeText !== "—" ? el("span", { className: "sp-event-group__range", text: rangeText }) : null
    ]),
    subEls.length > 0
      ? el("ol", { className: "sp-events sp-event-group__list" }, subEls)
      : el("p", { className: "sp-muted", text: "not reported" })
  ]);

  return el("li", { className: "sp-event", "data-status": kindMeta.status }, [
    el("time", {
      className: "sp-event__ts",
      datetime: cleanStr(grp.at),
      title: atMs !== null ? fmtParisAbs(atMs) : null,
      text: hhmm
    }),
    el("span", { className: "sp-event__glyph", "aria-hidden": "true", title: kindMeta.label }, [
      svgIcon(kindMeta.icon, "sp-icon--sm")
    ]),
    el("div", { className: "sp-event__body" }, [details])
  ]);
}

/* ---- Fold 5: Remaining Capacity (GET /usage) ---- */

function isUsageStale(isoStr) {
  var ms = parseIsoMs(isoStr);
  return ms !== null && Date.now() - ms > USAGE_STALE_MS;
}

function usageWindowInfo(win, accountTime, unavailable) {
  var stale = isUsageStale(accountTime) || win.status === "stale";
  var known =
    !unavailable &&
    !stale &&
    typeof win.remaining === "number" &&
    Number.isFinite(win.remaining) &&
    win.remaining >= 0 &&
    win.remaining <= 1;
  var pct = known ? Math.round(win.remaining * 100) : null;
  var text = stale ? "Stale" : pct === null ? "Unknown" : pct + "%";
  var status =
    pct === null ? (stale ? "stale" : "unknown") : pct <= 10 ? "blocked" : pct <= 25 ? "queued" : "done";
  return { pct: pct, text: text, status: status, stale: stale };
}

function capacitySummaryText() {
  var u = appState.usage;
  if (u.data && Array.isArray(u.data.providers)) {
    var providers = u.data.providers.filter(isPlainObject);
    var minPct = null;
    var minProvider = null;
    var anyStale = false;
    for (var p = 0; p < providers.length; p++) {
      var prov = providers[p];
      var pName = cleanStr(prov.name);
      var accounts = Array.isArray(prov.accounts) ? prov.accounts.filter(isPlainObject) : [];
      for (var a = 0; a < accounts.length; a++) {
        var acc = accounts[a];
        var accTime = cleanStr(acc.asOf) || cleanStr(u.data.asOf);
        var wins = Array.isArray(acc.windows) ? acc.windows.filter(isPlainObject) : [];
        for (var w = 0; w < wins.length; w++) {
          var info = usageWindowInfo(wins[w], accTime, Boolean(prov.unavailable));
          if (info.stale) anyStale = true;
          if (info.pct !== null && (minPct === null || info.pct < minPct)) {
            minPct = info.pct;
            minProvider = pName;
          }
        }
      }
    }
    if (minPct !== null) return minPct + "% lowest" + (minProvider ? " (" + minProvider + ")" : "");
    if (anyStale) return "Stale";
    var n = providers.length;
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

function renderCapacityContent(container) {
  var host = container || document.getElementById("capacity-content");
  var metaEl = document.getElementById("capacity-meta");
  if (metaEl) {
    var metaTxt = capacitySummaryText();
    metaEl.textContent = metaTxt;
    metaEl.hidden = !metaTxt;
  }
  if (!host) return;
  clearNode(host);

  var u = appState.usage;
  var headLeft = [el("span", { className: "sp-muted", text: "Europe/Paris" })];
  if (u.data && cleanStr(u.data.asOf)) {
    var asOfMs = parseIsoMs(u.data.asOf);
    if (asOfMs !== null) {
      headLeft.push(
        el("span", {
          className: isUsageStale(u.data.asOf) ? "ob-time ob-time--stale" : "sp-muted",
          text: "· " + fmtParisShortAbs(asOfMs) + " Paris"
        })
      );
    }
  }

  var refreshBtn = appState.served
    ? el("button", {
        type: "button",
        className: "sp-btn sp-btn--secondary sp-btn--sm",
        "data-focus-key": "capacity-refresh",
        "aria-busy": u.inflight ? "true" : null,
        disabled: Boolean(u.inflight),
        text: u.inflight ? "Loading…" : "Refresh",
        onClick: function () { fetchUsage(true); }
      })
    : null;

  host.appendChild(
    el("div", { className: "sp-cap-head" }, [
      el("div", { className: "sp-cluster sp-cluster--xs" }, headLeft),
      refreshBtn
    ])
  );

  var notice = !appState.served
    ? "Usage unavailable in offline static export."
    : u.error
      ? u.data
        ? "Refresh failed — showing cached snapshot."
        : "Usage unavailable."
      : u.inflight && !u.data
        ? "Loading usage…"
        : null;

  if (notice) host.appendChild(el("p", { className: "sp-muted", role: "status", text: notice }));
  if (!u.data) return;

  var providers = Array.isArray(u.data.providers) ? u.data.providers.filter(isPlainObject) : [];
  if (providers.length === 0) {
    host.appendChild(el("p", { className: "sp-muted", text: "No providers reported" }));
    return;
  }

  var grid = el("div", { className: "sp-cap-grid" });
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
          className: info.pct === null ? "sp-meter sp-meter--unknown" : "sp-meter",
          "data-status": info.status
        };
        if (info.pct !== null) {
          meterAttrs.role = "meter";
          meterAttrs["aria-label"] = wLabel + " remaining";
          meterAttrs["aria-valuemin"] = "0";
          meterAttrs["aria-valuemax"] = "100";
          meterAttrs["aria-valuenow"] = String(info.pct);
        }

        winEls.push(
          el("div", { className: "sp-cap-win", "data-status": info.status }, [
            el("div", { className: "sp-cap-win__top" }, [
              el("span", { text: wLabel }),
              el("span", { className: "sp-cluster sp-cluster--xs" }, [
                statusWord === "limited"
                  ? el("span", { className: "sp-chip", "data-status": "blocked", text: "limited" })
                  : null,
                el("span", {
                  className: "sp-muted",
                  title: resetMs !== null ? fmtParisAbs(resetMs) : "Reset time unknown",
                  text: "resets " + resetStr
                }),
                el("span", {
                  className: "sp-cap-win__pct",
                  text: info.pct !== null ? info.text + " remaining" : info.text
                })
              ])
            ]),
            el("div", meterAttrs, info.pct !== null
              ? [el("div", { className: "sp-meter__fill", style: { width: info.pct + "%" } })]
              : null)
          ])
        );
      }

      if (winEls.length === 0) winEls.push(el("p", { className: "sp-muted", text: "No window data reported" }));

      accEls.push(
        el("div", { className: "sp-cap-account" }, [
          el("div", { className: "sp-cap-account__head" }, [
            el("span", { text: cleanStr(acc.label) || "Account" }),
            el("span", { className: "sp-cluster sp-cluster--xs" }, [
              accStale ? makeStatusBadge({ label: "Stale", status: "stale", icon: "ob-ic-stale" }, true) : null,
              accTimeMs !== null
                ? el("span", { className: "sp-muted", title: fmtParisAbs(accTimeMs), text: fmtParisShortAbs(accTimeMs) })
                : null
            ])
          ]),
          el("div", { className: "sp-stack sp-stack--sm" }, winEls)
        ])
      );
    }

    if (accEls.length === 0) {
      accEls.push(el("p", { className: "sp-muted", text: prov.unavailable ? "Usage unavailable" : "No accounts reported" }));
    }

    grid.appendChild(
      el("section", { className: "sp-cap-provider", "aria-label": pName }, [
        el("div", { className: "sp-cap-provider__head" }, [
          el("h3", { className: "sp-cap-provider__title", text: pName }),
          prov.unavailable ? makeStatusBadge({ label: "Unavailable", status: "unknown", icon: "ob-ic-unknown" }, true) : null
        ]),
        el("div", { className: "sp-stack sp-stack--sm" }, accEls)
      ])
    );
  }
  host.appendChild(grid);
}

function fetchUsage(force) {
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
  if (typeof capFold.scrollIntoView === "function") {
    capFold.scrollIntoView({ behavior: "auto", block: "start" });
  }
  var sum = capFold.querySelector("summary");
  if (sum && typeof sum.focus === "function") sum.focus({ preventScroll: true });
}

/* ---- Fold 6: Data Gaps & Sync ---- */

function buildGapsFold() {
  var flow = appState.flow;
  var S = getLegacy();
  var hasGaps = flow && Array.isArray(flow.dataGaps);
  var hasStale = S && Array.isArray(S.stale);

  var gaps = hasGaps ? flow.dataGaps.map(cleanStr).filter(Boolean) : [];
  var staleList = hasStale ? S.stale.filter(isPlainObject) : [];

  var gapParts = [];
  if (gaps.length > 0) gapParts.push(gaps.length + (gaps.length === 1 ? " gap" : " gaps"));
  if (staleList.length > 0) gapParts.push(staleList.length + (staleList.length === 1 ? " sync check" : " sync checks"));

  var summaryText = !hasGaps && !hasStale
    ? "Not reported"
    : gapParts.length > 0
      ? gapParts.join(" · ")
      : "No gaps";

  var bodyNodes = [];
  if (!hasGaps && !hasStale) {
    bodyNodes.push(makeUnreportedRow("Data gap report unavailable."));
  } else {
    if (hasGaps) {
      if (gaps.length === 0) {
        bodyNodes.push(makeCalmRow("No data gaps reported."));
      } else {
        bodyNodes.push(
          el("div", { className: "sp-stack sp-stack--xs" }, [
            el("h3", { className: "sp-eyebrow", text: "Data gaps · " + gaps.length }),
            el("ul", { className: "sp-gaps" }, gaps.map(function (g) { return el("li", { text: g }); }))
          ])
        );
      }
    }
    if (hasStale) {
      if (staleList.length === 0) {
        bodyNodes.push(
          el("div", { className: "sp-stack sp-stack--xs" }, [
            el("h3", { className: "sp-eyebrow", text: "Sync & stale checks" }),
            el("p", { className: "sp-muted", text: "Everything is in sync." })
          ])
        );
      } else {
        var rows = staleList.map(function (x) {
          return el("li", { className: "sp-sync-row" }, [
            cleanStr(x.lane) ? el("span", { className: "sp-lane", text: getLaneName(x.lane) }) : null,
            el("span", { text: cleanTokens(x.reason || x.item || "Sync mismatch") })
          ]);
        });
        bodyNodes.push(
          el("div", { className: "sp-stack sp-stack--xs" }, [
            el("h3", { className: "sp-eyebrow", text: "Sync & stale checks · " + staleList.length }),
            el("ul", { className: "sp-sync-list" }, rows)
          ])
        );
      }
    }
  }

  return buildFoldShell("fold-gaps", "Data gaps & sync", summaryText, [
    el("div", { className: "sp-stack sp-stack--md" }, bodyNodes)
  ], { icon: "ob-ic-fold-gaps" });
}

/* --------------------------------------------------------------------------
   Safe Markdown Subset Renderer (for Release Notes)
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
    if (m.index > last) nodes.push(document.createTextNode(cleanTokens(text.slice(last, m.index))));
    if (m[1]) {
      nodes.push(el("span", { className: "sp-chip sp-chip--mono", text: "ticket #" + m[1] }));
    } else if (m[2] && m[3]) {
      var href = safeHttpUrl(m[3]);
      if (!href && sha && repo && /^(?:\/|[^:]+$)/.test(m[3]) && !/(?:^|\/)media\//i.test(m[3])) {
        href = safeHttpUrl("https://github.com/" + repo + "/blob/" + sha + "/release-notes/" + m[3].replace(/^\/+/, ""));
      }
      if (href) nodes.push(el("a", { href: href, target: "_blank", rel: "noopener noreferrer", text: cleanTokens(m[2]) }));
      else nodes.push(document.createTextNode(cleanTokens(m[2])));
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
  var wrap = el("div", { className: "sp-md" });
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
  return el("div", { className: "sp-dl__row" }, [
    el("dt", { text: term }),
    el("dd", null, [content])
  ]);
}

function makeDrawerSection(title, children, count) {
  return el("section", { className: "sp-drawer__section" }, [
    el("h3", { className: "sp-eyebrow", text: count != null ? title + " · " + count : title }),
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

  var badges = [makeStatusBadge(meta, true)];
  if (owner) badges.push(el("span", { className: "sp-lane", text: owner }));

  var rows = [];
  if (detail) rows.push(makeDlRow("Detail", detail));
  rows.push(makeDlRow("Owner", owner || makeInlineUnreported()));
  rows.push(makeDlRow("Since", sinceEl || makeInlineUnreported()));

  var body = [el("dl", { className: "sp-dl" }, rows)];
  if (links.length > 0) {
    body.push(
      makeDrawerSection(
        "Links",
        el("div", { className: "sp-cluster" }, links.map(function (l) {
          return el("a", {
            className: "sp-chip sp-chip--link",
            href: l.url,
            target: "_blank",
            rel: "noopener noreferrer"
          }, [svgIcon("ob-ic-link", "sp-icon--sm"), el("span", { text: l.label })]);
        }))
      )
    );
  }
  return { title: title, sub: null, badges: badges, body: body };
}

function buildLaneView(laneId) {
  var fl = findFlowLane(laneId);
  var rl = findRawLane(laneId);
  var bl = findBoardLane(laneId);
  if (!fl && !rl && !bl) return null;

  var name = (fl && cleanStr(fl.name)) || (bl && cleanStr(bl.name)) || (rl && cleanStr(rl.name)) || laneId;
  var tab = (rl && isPlainObject(rl.session) && cleanStr(rl.session.tab)) || (bl && cleanStr(bl.tab)) || null;
  var hMeta = fl
    ? getHealthMeta(fl.health)
    : bl && bl.state === "working"
      ? HEALTH_META.working
      : bl && bl.state === "waiting on you"
        ? { status: "waiting-you", icon: "ob-ic-waiting-you", label: "Needs you" }
        : HEALTH_META.idle;

  var paneId =
    (fl && isValidPaneId(fl.paneId) ? fl.paneId : null) ||
    (rl && isPlainObject(rl.session) && isValidPaneId(rl.session.paneId) ? rl.session.paneId : null) ||
    (bl && isValidPaneId(bl.paneId) ? bl.paneId : null);

  var sessionKey =
    (fl && cleanStr(fl.sessionKey)) ||
    (rl && isPlainObject(rl.session) && cleanStr(rl.session.sessionKey)) ||
    sessionKeyForPane(paneId);
  var heldFallback = fl && typeof fl.held === "boolean" ? fl.held : undefined;

  var badges = [makeStatusBadge(hMeta, true)];
  if (fl && Array.isArray(fl.flags)) {
    for (var fi = 0; fi < fl.flags.length; fi++) {
      var flagKey = cleanStr(fl.flags[fi]);
      if (!flagKey || flagKey === fl.health) continue;
      var fMeta = getHealthMeta(flagKey);
      badges.push(el("span", { className: "sp-chip", "data-status": fMeta.status, text: fMeta.label }));
    }
  }
  if (tab && tab.toLowerCase() !== name.toLowerCase()) {
    badges.push(el("span", { className: "sp-chip", text: tab }));
  }

  var manIso = (rl && cleanStr(rl.manifestUpdatedAt)) || (bl && cleanStr(bl.manifestUpdatedAt));
  var manMs = parseIsoMs(manIso);
  if (manMs !== null) {
    badges.push(
      el("span", {
        className: "sp-chip",
        title: "Notes updated " + fmtParisAbs(manMs),
        text: "Notes " + fmtAge(Math.max(0, getClockNowMs() - manMs)) + " old"
      })
    );
  } else if (rl && typeof rl.manifestAgeHours === "number") {
    badges.push(el("span", { className: "sp-chip", text: "Notes " + fmtAge(rl.manifestAgeHours * 3600000) + " old" }));
  }

  var body = [];
  var actionEls = [];
  if (paneId !== null) actionEls.push(makeJumpButton(paneId, name, "drawer-jump-" + laneId, true));
  if (sessionKey) actionEls.push(makeHoldButton(sessionKey, name, "drawer-hold-" + laneId, { held: heldFallback }));
  if (actionEls.length > 0) body.push(el("div", { className: "sp-drawer__actions" }, actionEls));

  var owns = rl && cleanStr(rl.owns);
  var notTheirs = rl && cleanStr(rl.doesNotOwn);
  if (owns || notTheirs) {
    body.push(
      makeDrawerSection("Mission", el("div", { className: "sp-stack sp-stack--xs" }, [
        owns ? el("p", { className: "sp-prose", text: cleanTokens(owns) }) : null,
        notTheirs ? el("p", { className: "sp-muted", text: "Out of scope: " + cleanTokens(notTheirs) }) : null
      ]))
    );
  }

  var nowText = (fl && cleanStr(fl.now)) || (bl && cleanStr(bl.now)) || (rl && cleanStr(rl.now));
  var bMeta = bl && isPlainObject(bl.board) ? bl.board : null;
  var forText = bMeta && bMeta.reported !== false ? cleanStr(bMeta.for) : null;
  var waitingOn = (fl && cleanStr(fl.waitingOn)) || (bMeta && bMeta.reported !== false ? cleanStr(bMeta.waitingOn) : null);
  var sinceIso = (fl && cleanStr(fl.since)) || (bMeta && bMeta.reported !== false ? cleanStr(bMeta.since) : null);
  var reason = fl && cleanStr(fl.reason);
  var goalId = fl && cleanStr(fl.goalId);
  var goalTitle = goalId === "release" ? "Next release" : goalId ? appState.goalTitlesById[goalId] || goalId : null;

  var dlRows = [];
  if (nowText) dlRows.push(makeDlRow("Now", cleanTokens(nowText)));
  if (forText) dlRows.push(makeDlRow("For", cleanTokens(forText)));
  if (waitingOn) dlRows.push(makeDlRow("Waiting on", cleanTokens(waitingOn)));
  if (sinceIso) {
    var sEl = makeTimeEl(sinceIso, { align: "start", suffix: " ago" });
    if (sEl) dlRows.push(makeDlRow("Since", sEl));
  }
  if (reason) dlRows.push(makeDlRow("Status note", cleanTokens(reason)));
  if (goalTitle) dlRows.push(makeDlRow("Goal", goalTitle));

  if (dlRows.length > 0) {
    var nowChildren = [el("dl", { className: "sp-dl" }, dlRows)];
    if (bl && Array.isArray(bl.waitingOn) && bl.waitingOn.length > 0) {
      var waitChips = [];
      for (var w = 0; w < bl.waitingOn.length; w++) {
        var wo = bl.waitingOn[w];
        if (!isPlainObject(wo)) continue;
        waitChips.push(
          el("button", {
            type: "button",
            className: "sp-chip sp-chip--link",
            text: (wo.lane ? "Waiting on " : "") + cleanTokens(wo.label) + " · " + wo.count,
            onClick: (function (item) {
              return function () { openDrawer(item.lane ? "lane" : "stuck", item.on, null, { pushBack: true }); };
            })(wo)
          })
        );
      }
      if (waitChips.length > 0) nowChildren.push(el("div", { className: "sp-cluster sp-cluster--xs" }, waitChips));
    }
    body.push(makeDrawerSection("Current work", el("div", { className: "sp-stack sp-stack--sm" }, nowChildren)));
  }

  var laneAsks = computeActiveAsks().filter(function (a) { return a.lane === laneId; });
  var queuedStrings = bl && Array.isArray(bl.queued) ? bl.queued.map(cleanStr).filter(Boolean) : [];
  if (laneAsks.length > 0 || queuedStrings.length > 0) {
    var qNodes = [];
    for (var qa = 0; qa < laneAsks.length; qa++) qNodes.push(buildAskListRow(laneAsks[qa]));
    for (var qs = 0; qs < queuedStrings.length; qs++) qNodes.push(el("p", { className: "sp-prose", text: cleanTokens(queuedStrings[qs]) }));
    body.push(makeDrawerSection("Queue", el("div", { className: "sp-stack sp-stack--xs" }, qNodes), laneAsks.length + queuedStrings.length));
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

  var mergedBundle = getMergedTodayEntries();
  var laneLanded = mergedBundle.items.filter(function (m) {
    return (m.lane && m.lane.toUpperCase() === name.toUpperCase()) || m.laneId === laneId;
  });
  if (laneLanded.length > 0) {
    var landedList = el("div", { className: "sp-pr-list" });
    var lim = Math.min(8, laneLanded.length);
    for (var m = 0; m < lim; m++) {
      var lm = laneLanded[m];
      var lUrl = safeHttpUrl(lm.url);
      var lAtMs = parseIsoMs(lm.at);
      var lChildren = [
        el("div", { className: "sp-pr-row__top" }, [
          el("span", { className: "sp-pr-row__title", text: cleanTokens(lm.title || "#" + lm.number) }),
          lUrl ? svgIcon("ob-ic-external", "sp-icon--sm sp-comp-row__chev") : null
        ]),
        el("div", { className: "sp-pr-row__meta" }, [
          el("span", { className: "sp-chip sp-chip--mono", text: "#" + lm.number }),
          lAtMs !== null ? el("span", { className: "sp-muted", text: fmtParisHHMM(lAtMs) + " Paris" }) : null
        ])
      ];
      landedList.appendChild(
        lUrl
          ? el("a", { className: "sp-pr-row", href: lUrl, target: "_blank", rel: "noopener noreferrer" }, lChildren)
          : el("div", { className: "sp-pr-row" }, lChildren)
      );
    }
    body.push(makeDrawerSection("Landed today", landedList, laneLanded.length));
  }

  return { title: name, sub: null, badges: badges, body: body };
}

function buildOtherSessionView(sessionKey) {
  var s = findOtherSession(sessionKey);
  if (!s) return null;
  var held = isSessionHeld(s.sessionKey, s.held);
  var hMeta = held
    ? { status: "parked", icon: "ob-ic-parked", label: "Held" }
    : s.health
      ? getHealthMeta(s.health)
      : s.working
        ? HEALTH_META.working
        : HEALTH_META.idle;

  var badges = [makeStatusBadge(hMeta, true)];
  if (s.session) badges.push(el("span", { className: "sp-chip", text: s.session }));

  var body = [];
  var actions = [];
  if (s.paneId !== null) actions.push(makeJumpButton(s.paneId, s.name, "session-drawer-jump-" + s.id, true));
  if (s.sessionKey) actions.push(makeHoldButton(s.sessionKey, s.name, "session-drawer-hold-" + s.id, { held: s.held }));
  if (actions.length > 0) body.push(el("div", { className: "sp-drawer__actions" }, actions));

  var rows = [];
  if (s.reason) rows.push(makeDlRow("Status", s.reason));
  if (s.waitingOn) rows.push(makeDlRow("Waiting on", s.waitingOn));
  if (s.quietMs != null) rows.push(makeDlRow("Quiet", fmtAgePhrase(s.quietMs, "", " ago")));
  rows.push(makeDlRow("Managed", "Non-charter session"));
  body.push(el("dl", { className: "sp-dl" }, rows));

  return { title: s.tab || s.name, sub: s.session || null, badges: badges, body: body };
}

function buildExpandableWorkSection(title, items, expandKey) {
  var expanded = appState.laneWorkExpanded.has(expandKey);
  var visible = expanded || items.length <= 8 ? items : items.slice(0, 8);
  var list = el("div", { className: "sp-pr-list" });
  for (var i = 0; i < visible.length; i++) list.appendChild(buildPrRow(visible[i], false));
  var children = [list];
  if (items.length > 8) {
    children.push(
      el("button", {
        type: "button",
        className: "sp-text-link",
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
  return makeDrawerSection(title, el("div", { className: "sp-stack sp-stack--xs" }, children), items.length);
}

function buildRelayView() {
  var relay = computeRelayReport();
  var body = [el("p", { className: "sp-prose", role: "status", text: relay.summary })];

  if (relay.groups) {
    var ul = el("ul", { className: "sp-receipt-list" });
    for (var r = 0; r < RECEIPT_ORDER.length; r++) {
      var key = RECEIPT_ORDER[r][0];
      var label = RECEIPT_ORDER[r][1];
      var list = relay.groups[key];
      if (!list || list.length === 0) continue;

      var chips = list.map(function (entry) {
        return el("button", {
          type: "button",
          className: "sp-chip sp-chip--link",
          text: entry.name + (entry.duplicate ? " (duplicate counted once)" : ""),
          onClick: function () { openDrawer("lane", entry.id, null, { pushBack: true }); }
        });
      });

      ul.appendChild(
        el("li", { className: "sp-receipt-group" }, [
          el("span", { className: "sp-receipt-group__label", text: label + " · " + list.length }),
          el("div", { className: "sp-cluster sp-cluster--xs" }, chips)
        ])
      );
    }
    body.push(ul);

    if (relay.groups.paused && relay.groups.paused.length > 0) {
      body.push(
        el("p", {
          className: "sp-muted",
          text: "Open forms stay open. To defer one, message that session in Tern instead of submitting."
        })
      );
    }
  }

  return {
    title: "Presence relay",
    sub: relay.saved,
    badges: relay.healthy
      ? [makeStatusBadge({ label: "Confirmed", status: "done", icon: "ob-ic-done" }, true)]
      : [makeStatusBadge({ label: relay.shortAlert, status: "stale", icon: "ob-ic-stale" }, true)],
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
      body: [el("p", { className: "sp-muted", text: "Activity summary is shown while in Away mode." })]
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
        className: "sp-btn sp-btn--secondary sp-btn--sm",
        text: "Questions waiting (" + asks.length + ")",
        onClick: function () { openDrawer("asks", null, null, { pushBack: true }); }
      })
    );
  }
  if (held.length > 0) {
    rightNowBtns.push(
      el("button", {
        type: "button",
        className: "sp-btn sp-btn--secondary sp-btn--sm",
        text: "Held sessions (" + held.length + ")",
        onClick: function () { openDrawer("held", null, null, { pushBack: true }); }
      })
    );
  }
  if (rightNowBtns.length > 0) {
    body.push(makeDrawerSection("Right now", el("div", { className: "sp-drawer__actions" }, rightNowBtns)));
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
    body.push(makeDrawerSection("Open PRs updated while away", el("div", { className: "sp-pr-list" }, open.map(function (o) { return buildPrRow(o.item, true); })), open.length));
  }
  if (merged.length > 0) {
    body.push(makeDrawerSection(partial ? "Merged today" : "Merged while away", el("div", { className: "sp-pr-list" }, merged.map(function (m) { return buildPrRow(m.item, true); })), merged.length));
  }
  if (open.length === 0 && merged.length === 0) {
    body.push(el("p", { className: "sp-muted", text: "No matching PR activity in this snapshot." }));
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
    body.push(el("p", { className: "sp-muted", text: "No sessions are currently on hold." }));
  } else {
    var stack = el("div", { className: "sp-stack sp-stack--sm" });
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
        el("div", { className: "sp-held-row" }, [
          el("div", { className: "sp-held-row__info" }, [
            el("span", { className: "sp-held-row__label", text: cleanStr(h.label) || h.sessionKey }),
            el("span", { className: "sp-muted", text: meta })
          ]),
          makeHoldButton(h.sessionKey, h.label, "held-restore-" + i, { held: true })
        ])
      );
    }
    body.push(stack);
  }

  return {
    title: "Sessions on hold",
    sub: "Hidden from Needs you until resumed. Work continues.",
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

  return el("button", {
    type: "button",
    className: "sp-pr-row",
    onClick: function () { openDrawer("ask", a.id, null, { pushBack: true }); }
  }, [
    el("div", { className: "sp-pr-row__top" }, [
      el("span", { className: "sp-pr-row__title", text: cleanTokens(a.label || a.question) }),
      svgIcon("ob-ic-chevron", "sp-icon--sm sp-comp-row__chev")
    ]),
    el("div", { className: "sp-pr-row__meta" }, [
      el("span", { className: "sp-lane", text: laneName }),
      a.unblocks > 1 ? el("span", { className: "sp-chip", text: "Unblocks " + a.unblocks }) : null,
      ageStr ? el("span", { className: "sp-muted", text: ageStr }) : null,
      a.answer ? el("span", { className: "sp-muted", text: a.answer.where === "github" ? "Approve on GitHub" : "Answer in Tern" }) : null
    ])
  ]);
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
      el("div", { className: "sp-drawer__actions" }, [
        el("button", {
          type: "button",
          className: "sp-btn sp-btn--secondary sp-btn--sm",
          text: "Resume held sessions (" + heldCount + ")",
          onClick: function () { openDrawer("held", null, null, { pushBack: true }); }
        })
      ])
    );
  }

  function addGroup(title, list) {
    if (list.length === 0) return;
    body.push(makeDrawerSection(title, el("div", { className: "sp-pr-list" }, list.map(buildAskListRow)), list.length));
  }

  addGroup("Waiting on you", laneYours);
  addGroup("Other sessions", otherYours);
  addGroup("Queued — not asked yet", agents);
  addGroup("Not due or delegated", later);

  if (yours.length === 0 && agents.length === 0 && later.length === 0) {
    body.push(el("p", { className: "sp-muted", text: "No open operator decisions." }));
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
        className: "sp-btn sp-btn--danger sp-btn--sm",
        href: safeHttpUrl(a.answer.url),
        target: "_blank",
        rel: "noopener noreferrer",
        text: "Approve on GitHub"
      })
    );
  } else if (a.answer && isValidPaneId(a.answer.paneId)) {
    actions.push(makeJumpButton(a.answer.paneId, laneName, "ask-jump-" + a.id, "danger", "Answer in Tern"));
  }
  var openUrl = safeHttpUrl(a.openUrl);
  if (openUrl && (!a.answer || openUrl !== a.answer.url)) {
    actions.push(
      el("a", {
        className: "sp-btn sp-btn--secondary sp-btn--sm",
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
        className: "sp-btn sp-btn--secondary sp-btn--sm",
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
  if (actions.length > 0) body.push(el("div", { className: "sp-drawer__actions" }, actions));

  var refs = Array.isArray(a.refs) ? a.refs.filter(isPlainObject) : [];
  if (refs.length > 0) {
    var refEls = [];
    for (var r = 0; r < refs.length; r++) {
      var refUrl = safeHttpUrl(refs[r].url);
      var refText = cleanStr(refs[r].text) || refUrl;
      if (!refText) continue;
      refEls.push(
        refUrl
          ? el("a", { className: "sp-chip sp-chip--link", href: refUrl, target: "_blank", rel: "noopener noreferrer", text: refText })
          : el("span", { className: "sp-chip", text: refText })
      );
    }
    if (refEls.length > 0) body.push(makeDrawerSection("References", el("div", { className: "sp-cluster sp-cluster--xs" }, refEls)));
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
    rows.push(makeDlRow("Pin", el("span", null, [el("code", { text: fullPin.slice(0, 12) }), bRel.pinNote ? " · " + cleanTokens(bRel.pinNote) : null])));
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

  var body = [el("dl", { className: "sp-dl" }, rows)];

  var runLinks = getReleaseRunActionLinks();
  if (runLinks.length > 0) {
    body.push(
      el("div", { className: "sp-drawer__actions" }, runLinks.map(function (l) {
        return el("a", {
          className: l.primary ? "sp-btn sp-btn--primary sp-btn--sm" : "sp-btn sp-btn--secondary sp-btn--sm",
          href: l.url,
          target: "_blank",
          rel: "noopener noreferrer",
          text: l.label
        });
      }))
    );
  }

  if (run) {
    var stageLines = [];
    function fmtRunTime(iso) {
      var ms = parseIsoMs(iso);
      return ms !== null ? fmtParisShortAbs(ms) + " Paris" : "";
    }
    if (cleanStr(run.dispatchedAt)) stageLines.push("Dispatched · " + fmtRunTime(run.dispatchedAt));
    if (cleanStr(run.approvedBy)) stageLines.push("Approved · " + run.approvedBy + (cleanStr(run.approvedAt) ? " · " + fmtRunTime(run.approvedAt) : ""));
    if (cleanStr(run.deployedAt)) stageLines.push("Deployed · " + fmtRunTime(run.deployedAt));
    if (cleanStr(run.recordedAt)) stageLines.push("Recorded · " + fmtRunTime(run.recordedAt));

    if (stageLines.length > 0) {
      body.push(
        makeDrawerSection("Release run stages", el("ol", { className: "sp-run-stages" }, stageLines.map(function (s) { return el("li", { text: s }); })))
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
            className: "sp-text-link",
            text: appState.releaseNotesExpanded ? "Show less" : "Show full release notes",
            onClick: function () {
              appState.releaseNotesExpanded = !appState.releaseNotesExpanded;
              rerenderCurrentDrawer();
            }
          })
        );
      }
      body.push(makeDrawerSection("Release notes", el("div", { className: "sp-stack sp-stack--xs" }, notesChildren)));
    }
  }

  var exemptNums = rawRel && Array.isArray(rawRel.exempt) ? rawRel.exempt : [];
  var exemptItems = [];
  for (var e = 0; e < exemptNums.length; e++) {
    var ex = findItem(exemptNums[e]);
    if (ex && ex.state !== "merged") exemptItems.push(ex);
  }
  if (exemptItems.length > 0) {
    body.push(makeDrawerSection("Waiting for next pin", el("div", { className: "sp-pr-list" }, exemptItems.map(function (it) { return buildPrRow(it, true); })), exemptItems.length));
  }

  var stuckList = B && Array.isArray(B.stuck) ? B.stuck.filter(isPlainObject) : [];
  var freezeCause = null;
  for (var f = 0; f < stuckList.length; f++) {
    if (stuckList[f].id === "freeze") { freezeCause = stuckList[f]; break; }
  }
  if (freezeCause && Array.isArray(freezeCause.items) && freezeCause.items.length > 0) {
    var frozenItems = freezeCause.items.map(findItem).filter(Boolean);
    if (frozenItems.length > 0) {
      body.push(makeDrawerSection("Held by landing freeze", el("div", { className: "sp-pr-list" }, frozenItems.map(function (it) { return buildPrRow(it, true); })), frozenItems.length));
    }
  }

  var focus = B && isPlainObject(B.focus) ? B.focus : null;
  var blockerNodes = [];
  if (focus && typeof focus.number === "number") {
    var focusText = "#" + focus.number + " — last dependency for " + focus.count + (focus.count === 1 ? " item" : " items");
    var focusUrl = itemGithubUrl(focus.number);
    blockerNodes.push(
      focusUrl
        ? el("a", { className: "sp-chip sp-chip--link", href: focusUrl, target: "_blank", rel: "noopener noreferrer", text: focusText })
        : el("span", { className: "sp-chip", text: focusText })
    );
  }
  for (var st = 0; st < stuckList.length; st++) {
    var cause = stuckList[st];
    var cItems = Array.isArray(cause.items) ? cause.items.map(findItem).filter(Boolean) : [];
    if (cItems.length === 0) continue;
    blockerNodes.push(
      el("div", { className: "sp-stack sp-stack--xs" }, [
        el("h4", { className: "sp-eyebrow", text: (cleanStr(cause.label) || "Blocked") + " · " + cItems.length }),
        el("div", { className: "sp-pr-list" }, cItems.map(function (it) { return buildPrRow(it, true); }))
      ])
    );
  }
  if (blockerNodes.length === 0) {
    blockerNodes.push(el("p", { className: "sp-muted", text: "No blocked PRs, freeze holds, or queue stalls." }));
  }
  body.push(makeDrawerSection("Blockers & queues", el("div", { className: "sp-stack sp-stack--sm" }, blockerNodes)));

  return { title: "Release details", sub: null, badges: [makeStatusBadge(relMeta, true)], body: body };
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
    body.push(makeDrawerSection(cleanStr(c.label) || "Blocked", el("div", { className: "sp-pr-list" }, items.map(function (it) { return buildPrRow(it, true); })), items.length));
  }
  if (body.length === 0) body.push(el("p", { className: "sp-muted", text: "No pull requests are currently blocked or held." }));
  return {
    title: causeId && causes[0] && cleanStr(causes[0].label) ? causes[0].label : "Blockers & queues",
    sub: null,
    badges: [],
    body: body
  };
}

var DRAWER_VIEWS = {
  step: buildStepView,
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

  var flowLanes = getFlowLanes();
  for (var i = 0; i < flowLanes.length; i++) {
    var fl = flowLanes[i];
    if (!cleanStr(fl.id)) continue;
    seenLanes.add(fl.id);
    var rl = findRawLane(fl.id);
    var tab = rl && isPlainObject(rl.session) && cleanStr(rl.session.tab);
    entries.push({
      target: { type: "lane", id: fl.id },
      tag: tab && tab.toLowerCase() !== (fl.name || "").toLowerCase() ? fl.name : "Lane",
      title: tab || fl.name || fl.id,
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
      key: l.id
    });
  }

  var others = getOtherSessions();
  for (var o = 0; o < others.length; o++) {
    entries.push({
      target: { type: "session", id: others[o].id },
      tag: "Session",
      title: others[o].name,
      key: others[o].id
    });
  }

  var items = getItems();
  for (var itIdx = 0; itIdx < items.length; itIdx++) {
    var it = items[itIdx];
    if (it.kind === "pr" && it.state !== "merged") {
      entries.push({
        target: { type: "item", number: it.number, kind: "pr" },
        tag: "#" + it.number,
        title: cleanTokens(it.title || "PR #" + it.number),
        key: String(it.number)
      });
    } else if (it.kind === "issue" && it.state !== "closed" && it.state !== "merged") {
      entries.push({
        target: { type: "item", number: it.number, kind: "issue" },
        tag: "Issue #" + it.number,
        title: cleanTokens(it.title || "Issue #" + it.number),
        key: String(it.number)
      });
    }
  }

  entries.push({ target: { type: "action", action: "capacity" }, tag: "Action", title: "Remaining capacity", key: "capacity" });
  var S = getLegacy();
  if (S && isPlainObject(S.presence) && S.presence.mode === "away") {
    entries.push({ target: { type: "action", action: "away" }, tag: "Action", title: "Review activity", key: "review-activity" });
  }
  if (getHeld().length > 0) {
    entries.push({ target: { type: "action", action: "held" }, tag: "Action", title: "Held sessions", key: "held-sessions" });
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
    if (rank >= 0) ranked.push({ target: entry.target, tag: entry.tag, title: entry.title, rank: rank });
  }

  ranked.sort(function (a, b) { return a.rank - b.rank; });
  appState.finder.results = ranked;
  clearNode(list);

  for (var j = 0; j < ranked.length; j++) {
    (function (idx, item) {
      var isExternal = item.target.type === "item";
      var opt = el("div", {
        className: "sp-finder__opt",
        role: "option",
        id: "finder-opt-" + idx,
        "data-index": String(idx),
        "aria-selected": "false",
        onClick: function () { chooseFinderIndex(idx); }
      }, [
        el("span", { className: "sp-chip sp-chip--mono", text: item.tag }),
        el("span", { className: "sp-finder__opt-title", text: item.title }),
        svgIcon(isExternal ? "ob-ic-external" : "ob-ic-arrow-right", "sp-icon--sm sp-finder__opt-ic"),
        isExternal ? el("span", { className: "sp-sr-only", text: "Opens in a new tab" }) : null
      ]);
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
   Motion: highlightChanges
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
      { transform: ["scale(1)", "scale(1.35)", "scale(1)"], offset: [0, 0.3, 1] },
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
  renderNeeds();
  renderRelease();
  renderGoals();
  renderSessions();
  renderHistory();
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
    var baseMs = parseIsoMs(rawFlow.generatedAt);
    var shifted = baseMs !== null ? shiftIsoStrings(rawFlow, PAGE_LOAD_TIME - baseMs) : rawFlow;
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
    if (appState.served && !appState.usage.data && !appState.usage.inflight) {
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
