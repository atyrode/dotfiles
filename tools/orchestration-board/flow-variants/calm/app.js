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
  active: { status: "working", step: "working", icon: "ob-ic-working", label: "Active" },
  blocked: { status: "blocked", step: "blocked", icon: "ob-ic-blocked", label: "Blocked" },
  "needs-you": { status: "waiting-you", step: "waiting-you", icon: "ob-ic-waiting-you", label: "Needs you" },
  queued: { status: "parked", step: "pending", icon: "ob-ic-clock", label: "Queued" },
  unknown: { status: "unknown", step: "unknown", icon: "ob-ic-unknown", label: "Unknown" }
};

var RELEASE_STATUS_META = {
  blocked: { status: "blocked", icon: "ob-ic-blocked", label: "Blocked" },
  ready: { status: "done", icon: "ob-ic-done", label: "Ready to ship" },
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

var dtfParisLongDate = new Intl.DateTimeFormat("en-GB", {
  timeZone: PARIS_TZ,
  weekday: "long",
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
  themeMode: "light",
  displayedDay: null,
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

function fmtParisLongDate(ms) {
  if (!Number.isFinite(ms)) return null;
  try {
    return dtfParisLongDate.format(new Date(ms));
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
  return el(
    "span",
    {
      className: small ? "ob-pill ob-pill--sm" : "ob-pill",
      "data-status": meta.status
    },
    [
      svgIcon(meta.icon, extraIconClass ? "ob-icon--sm " + extraIconClass : "ob-icon--sm"),
      el("span", { text: meta.label })
    ]
  );
}

function makeDotPill(meta, small) {
  return el(
    "span",
    {
      className: small ? "ob-pill ob-pill--dot ob-pill--sm" : "ob-pill ob-pill--dot",
      "data-status": meta.status,
      title: meta.label
    },
    [
      svgIcon(meta.icon, "ob-icon--sm"),
      el("span", { className: "ob-sr-only", text: meta.label })
    ]
  );
}

function makeCount(num, label, status) {
  return el(
    "span",
    { className: "ob-count", "data-status": status || null },
    [
      el("span", { className: "ob-count__num", text: String(num) }),
      el("span", { className: "ob-count__label", text: label })
    ]
  );
}

function makeEmpty(title, hint) {
  return el("div", { className: "ob-empty" }, [
    el("span", { className: "ob-empty__icon", "aria-hidden": "true" }, [
      svgIcon("ob-ic-check-calm", "ob-icon--lg")
    ]),
    el("div", { className: "ob-empty__body" }, [
      el("p", { className: "ob-empty__title", text: title }),
      hint ? el("p", { className: "ob-empty__hint", text: hint }) : null
    ])
  ]);
}

function makeUnreported(hint) {
  return el("div", { className: "ob-unreported", "data-status": "unknown" }, [
    el("span", { className: "ob-unreported__icon", "aria-hidden": "true" }, [
      svgIcon("ob-ic-unknown", "ob-icon--lg")
    ]),
    el("div", { className: "ob-unreported__body" }, [
      el("p", { className: "ob-unreported__title", text: "Not reported" }),
      hint ? el("p", { className: "ob-unreported__hint", text: hint }) : null
    ])
  ]);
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

function makeJumpButton(paneId, laneName, focusKey, primary, labelText) {
  var cls =
    primary === "calm"
      ? "ob-btn ob-btn--sm calm-need-btn calm-need-btn--primary"
      : primary === "ghost"
        ? "ob-btn ob-btn--ghost ob-btn--sm flow-need__btn"
        : primary
          ? "ob-btn ob-btn--primary ob-btn--sm"
          : "ob-btn ob-btn--secondary ob-btn--sm";
  var children = primary === "calm"
    ? [el("span", { text: labelText || "Jump to tab" }), svgIcon("ob-ic-arrow-right", "ob-icon--sm")]
    : null;
  var attrs = {
    type: "button",
    className: cls,
    "data-focus-key": focusKey,
    disabled: !appState.served
  };
  if (!children) attrs.text = labelText || "Jump to tab";
  var btn = el("button", attrs, children);
  btn.addEventListener("click", function () {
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
  var ariaText = held ? "Restore session" : "Hold session";
  var titleText = held
    ? "Restore session to Needs you"
    : "Hold session (hide from Needs you until restored)";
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
  } else {
    btn = el("button", {
      type: "button",
      className: options.quiet === "calm"
        ? "ob-btn ob-btn--sm calm-need-btn"
        : options.quiet
          ? "ob-btn ob-btn--ghost ob-btn--sm flow-need__btn"
          : "ob-btn ob-btn--secondary ob-btn--sm",
      "data-focus-key": focusKey,
      disabled: !appState.served,
      title: titleText,
      text: held ? "Restore" : "Hold"
    });
  }
  btn.addEventListener("click", function () {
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
  var mode = "light";
  try {
    var p = new URLSearchParams(window.location.search).get("theme");
    if (p === "light" || p === "dark" || p === "auto") {
      mode = p;
    } else {
      var saved = window.localStorage.getItem(THEME_STORAGE_KEY);
      if (saved === "light" || saved === "dark" || saved === "auto") mode = saved;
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
      window.localStorage.setItem(THEME_STORAGE_KEY, mode);
    } catch (_) {}
  }
  var btn = document.getElementById("theme-btn");
  var useEl = document.getElementById("theme-icon-use");
  var tipEl = document.getElementById("theme-tip");
  var label = mode === "light" ? "Light" : mode === "dark" ? "Dark" : "Auto";
  var sym = mode === "light" ? "#ob-ic-theme-light" : mode === "dark" ? "#ob-ic-theme-dark" : "#ob-ic-theme-auto";
  if (useEl) useEl.setAttribute("href", sym);
  if (tipEl) tipEl.textContent = "Theme: " + label;
  if (btn) {
    btn.setAttribute("aria-label", "Theme: " + label);
    btn.setAttribute("title", "Theme: " + label);
  }
}

function cycleTheme() {
  var next =
    appState.themeMode === "light"
      ? "dark"
      : appState.themeMode === "dark"
        ? "auto"
        : "light";
  applyTheme(next, true);
}

/* --------------------------------------------------------------------------
   Header, Freshness & Presence Confirm Dialog
   -------------------------------------------------------------------------- */

function collectNeedsCards() {
  var flow = appState.flow;
  var hasFlowNeeds = Boolean(flow && Array.isArray(flow.needsYou));
  var liveAsks = computeActiveAsks();
  if (!hasFlowNeeds && liveAsks.length === 0) {
    return { reported: false, cards: [] };
  }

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

  return { reported: true, cards: cards };
}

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

  var heroDateEl = document.getElementById("hero-date");
  var heroDotEl = document.getElementById("hero-dot");
  if (heroDateEl) {
    var refIso = (S && cleanStr(S.generatedAt)) || (flow && cleanStr(flow.generatedAt)) || null;
    var refMs = parseIsoMs(refIso) || appState.lastGoodAtMs || getClockNowMs();
    var dateText = fmtParisLongDate(refMs) || "";
    heroDateEl.textContent = dateText;
    if (heroDotEl) heroDotEl.hidden = !dateText;
  }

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
        relayBtn.className = "ob-btn ob-btn--ghost ob-btn--sm calm-icon-btn";
        relayText.textContent = "";
        relayText.hidden = true;
      } else {
        relayBtn.className = "ob-btn ob-btn--secondary ob-btn--sm calm-icon-btn flow-relay-alert";
        relayText.textContent = relay.shortAlert;
        relayText.hidden = false;
      }
    }
  }

  var refreshBtn = document.getElementById("refresh-btn");
  if (refreshBtn) refreshBtn.hidden = !appState.served;

  // Quiet greeting heading derived from data
  var greetingEl = document.getElementById("hero-greeting");
  var hlNode = document.getElementById("headline");
  var needsResult = collectNeedsCards();
  if (greetingEl) {
    if (!needsResult.reported) {
      greetingEl.textContent = "Board status not reported";
    } else if (needsResult.cards.length === 0) {
      greetingEl.textContent = "All quiet";
    } else if (needsResult.cards.length === 1) {
      greetingEl.textContent = "1 thing needs you";
    } else {
      greetingEl.textContent = needsResult.cards.length + " things need you";
    }
  }

  if (hlNode) {
    var lanes = getFlowLanes();
    var workingCount = 0;
    for (var l = 0; l < lanes.length; l++) {
      if (lanes[l].health === "working" || (Array.isArray(lanes[l].flags) && lanes[l].flags.indexOf("working") !== -1)) {
        workingCount++;
      }
    }
    var subParts = [];
    if (workingCount > 0) {
      subParts.push(workingCount + (workingCount === 1 ? " session working" : " sessions working"));
    }
    if (flow && isPlainObject(flow.release) && flow.release.status === "ready") {
      subParts.push("next release ready to ship");
    } else if (flow && isPlainObject(flow.release) && flow.release.status === "shipping") {
      subParts.push("release shipping");
    }
    if (subParts.length > 0) {
      hlNode.textContent = subParts.join(" · ");
      hlNode.hidden = false;
    } else if (needsResult.reported && needsResult.cards.length === 0) {
      hlNode.textContent = "Nothing is waiting on your input.";
      hlNode.hidden = false;
    } else {
      hlNode.textContent = "";
      hlNode.hidden = true;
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

  // Show age inline only when offline or > 5 min old; keep in title/data-abs otherwise
  var label = appState.offline
    ? "Server unreachable · " + relAgo
    : deltaMs > FRESHNESS_SHOW_AGE_MS
      ? "Updated " + hhmm + " · " + relAgo
      : "Updated " + hhmm;

  slot.appendChild(
    el("time", {
      className: isOld ? "ob-time ob-time--align-start ob-time--stale" : "ob-time ob-time--align-start",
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
   Section: Needs You (flow.needsYou + merged activeAsks)
   -------------------------------------------------------------------------- */

function makeProgressRing(done, total, opts) {
  var options = opts || {};
  var size = options.size || 60;
  var stroke = options.stroke || 4.5;
  var r = (size - stroke) / 2;
  var c = size / 2;
  var circ = 2 * Math.PI * r;
  var hasTotal = typeof total === "number" && total > 0;
  var ratio = hasTotal ? Math.max(0, Math.min(1, done / total)) : 0;
  var arcLen = ratio * circ;
  var status = options.status || (hasTotal && done === total ? "done" : "working");

  var children = [
    svgEl("circle", {
      class: "calm-ring__track",
      cx: String(c),
      cy: String(c),
      r: r.toFixed(2),
      "stroke-width": String(stroke)
    })
  ];

  if (hasTotal && arcLen > 0) {
    children.push(
      svgEl("circle", {
        class: "calm-ring__arc",
        cx: String(c),
        cy: String(c),
        r: r.toFixed(2),
        "stroke-width": String(stroke),
        "stroke-dasharray": arcLen.toFixed(2) + " " + circ.toFixed(2),
        transform: "rotate(-90 " + c + " " + c + ")"
      })
    );
  }

  var ringSvg = svgEl(
    "svg",
    {
      class: options.mini ? "calm-ring calm-ring--mini" : "calm-ring",
      width: String(size),
      height: String(size),
      viewBox: "0 0 " + size + " " + size,
      "aria-hidden": "true"
    },
    children
  );

  if (options.mini) {
    return el("span", { className: "calm-mini-ring", "data-status": status, "aria-hidden": "true" }, [ringSvg]);
  }

  var centerText = options.centerText !== undefined
    ? options.centerText
    : hasTotal
      ? done + "/" + total
      : "—";

  return el("div", { className: "calm-ring-wrap", "data-status": status, "aria-hidden": "true" }, [
    ringSvg,
    el("span", { className: "calm-ring__label", text: centerText })
  ]);
}

function makeQuietLine(text, kind) {
  var isUnknown = kind === "unknown";
  return el(
    "p",
    {
      className: isUnknown ? "calm-quiet-line calm-quiet-line--unknown" : "calm-quiet-line calm-quiet-line--ok",
      "data-status": isUnknown ? "unknown" : "done"
    },
    [
      el("span", { className: "calm-icon-chip calm-icon-chip--sm", "data-status": isUnknown ? "unknown" : "done", "aria-hidden": "true" }, [
        svgIcon(isUnknown ? "ob-ic-unknown" : "ob-ic-check-calm", "ob-icon--sm")
      ]),
      el("span", { text: text })
    ]
  );
}

function renderNeeds() {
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

  var quietLinks = [];
  if (heldCount > 0) {
    quietLinks.push(
      el("button", {
        type: "button",
        className: "calm-quiet-link",
        "data-focus-key": "needs-open-held",
        title: "Open held sessions to restore",
        onClick: function () { openDrawer("held", null, "needs-open-held"); }
      }, [
        svgIcon("ob-ic-parked", "ob-icon--sm"),
        el("span", { text: heldCount === 1 ? "1 session on hold" : heldCount + " sessions on hold" })
      ])
    );
  }
  if (queuedCount > 0) {
    quietLinks.push(
      el("button", {
        type: "button",
        className: "calm-quiet-link",
        "data-focus-key": "needs-open-asks",
        title: "Open queued lane decisions",
        onClick: function () { openDrawer("asks", null, "needs-open-asks"); }
      }, [
        svgIcon("ob-ic-queue", "ob-icon--sm"),
        el("span", {
          text: queuedCount === 1 ? "1 queued question" : queuedCount + " queued questions"
        })
      ])
    );
  }
  if (quietLinks.length > 0) {
    appendChildren(linksSlot, quietLinks);
    linksSlot.hidden = false;
  } else {
    linksSlot.hidden = true;
  }

  var needsResult = collectNeedsCards();
  if (!needsResult.reported) {
    body.appendChild(makeQuietLine("Needs-you queue not reported.", "unknown"));
    return;
  }

  var cards = needsResult.cards;
  if (cards.length === 0) {
    body.appendChild(makeQuietLine("Nothing needs you right now.", "ok"));
    return;
  }

  countSlot.appendChild(
    makePill({ status: "waiting-you", icon: "ob-ic-waiting-you", label: cards.length + " waiting" }, true)
  );

  var list = el("div", { className: "calm-needs-list" });

  for (var c = 0; c < cards.length; c++) {
    (function (card) {
      var metaParts = [];
      if (card.unblocks) {
        metaParts.push(
          el("span", { className: "calm-need-card__unblocks" }, [
            el("span", { className: "calm-need-card__meta-label", text: "Unblocks " }),
            card.unblocks
          ])
        );
      }
      if (card.lane) {
        metaParts.push(
          el("span", {
            className: card.lane.indexOf("›") !== -1 ? "ob-lane flow-lane--session" : "ob-lane",
            text: card.lane,
            title: card.lane
          })
        );
      }
      if (card.more > 0) {
        metaParts.push(el("span", { className: "ob-chip", text: "+" + card.more + " more" }));
      }
      var timeNode = makeTimeEl(card.askedAt, {
        align: "start",
        prefix: "since ",
        staleAfterMs: 2 * 3600000
      });
      if (timeNode) {
        metaParts.push(
          el("span", { className: "flow-need__age" }, [
            svgIcon("ob-ic-clock", "ob-icon--sm"),
            timeNode
          ])
        );
      }

      var actionButtons = [];
      var hasPrimaryAction = false;
      if (card.answerWhere === "github" && card.answerUrl) {
        hasPrimaryAction = true;
        actionButtons.push(
          el("a", {
            className: "ob-btn ob-btn--sm calm-need-btn calm-need-btn--primary",
            href: card.answerUrl,
            target: "_blank",
            rel: "noopener noreferrer"
          }, [
            el("span", { text: "Approve on GitHub" }),
            svgIcon("ob-ic-external", "ob-icon--sm")
          ])
        );
      } else if (card.paneId !== null) {
        hasPrimaryAction = true;
        actionButtons.push(
          makeJumpButton(
            card.paneId,
            card.lane,
            "jump-need-" + card.id,
            "calm",
            card.fromLive ? "Answer in Tern" : "Jump to tab"
          )
        );
      }

      if (card.openUrl && card.openUrl !== card.answerUrl) {
        var isRun = card.openUrl.indexOf("/actions/runs/") !== -1;
        actionButtons.push(
          el("a", {
            className: "ob-btn ob-btn--sm calm-need-btn",
            href: card.openUrl,
            target: "_blank",
            rel: "noopener noreferrer"
          }, [
            el("span", { text: isRun ? "Workflow run" : "View ticket" }),
            svgIcon("ob-ic-external", "ob-icon--sm")
          ])
        );
      }
      if (card.changelog) {
        actionButtons.push(
          el("a", {
            className: "ob-btn ob-btn--sm calm-need-btn",
            href: card.changelog,
            target: "_blank",
            rel: "noopener noreferrer"
          }, [
            el("span", { text: "Changelog" }),
            svgIcon("ob-ic-external", "ob-icon--sm")
          ])
        );
      }
      if (card.sessionKey) {
        actionButtons.push(makeHoldButton(card.sessionKey, card.lane, "hold-need-" + card.id, { quiet: "calm" }));
      }

      var detailsFocusKey = "need-details-" + card.id;
      actionButtons.push(
        el("button", {
          type: "button",
          className: hasPrimaryAction
            ? "ob-btn ob-btn--sm calm-need-btn"
            : "ob-btn ob-btn--sm calm-need-btn calm-need-btn--tinted",
          "data-focus-key": detailsFocusKey,
          onClick: function () { openDrawer("need", card.id, detailsFocusKey); }
        }, [
          el("span", { text: "Details" }),
          svgIcon("ob-ic-chevron", "ob-icon--sm")
        ])
      );

      list.appendChild(
        el("article", { className: "calm-need-card", "data-status": "waiting-you" }, [
          el("span", { className: "calm-icon-chip", "data-status": "waiting-you", "aria-hidden": "true" }, [
            svgIcon("ob-ic-waiting-you", "ob-icon--sm")
          ]),
          el("div", { className: "calm-need-card__body" }, [
            el("h3", { className: "calm-need-card__q", text: card.question }),
            metaParts.length > 0 ? el("div", { className: "calm-need-card__meta" }, metaParts) : null,
            el("div", { className: "calm-need-card__actions" }, actionButtons)
          ])
        ])
      );
    })(cards[c]);
  }

  body.appendChild(list);
}

/* --------------------------------------------------------------------------
   Shared Flow Track (Release Steps & Goal Stages)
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

function renderFlowTrack(steps, opts) {
  var options = opts || {};
  var count = steps.length;
  var cols = count <= 4 ? Math.max(1, count) : count <= 6 || count === 9 ? 3 : 4;
  var wrapped = count > cols;
  var trackClasses = ["flow-track"];
  if (wrapped) trackClasses.push("flow-track--wrapped");
  if (options.compact) trackClasses.push("flow-track--sm");

  var list = el("ol", {
    className: trackClasses.join(" "),
    style: { "--flow-cols": String(cols) }
  });

  for (var i = 0; i < count; i++) {
    var step = isPlainObject(steps[i]) ? steps[i] : {};
    var rawStatus = typeof step.status === "string" ? step.status : "unknown";
    var meta = getFlowStatusMeta(rawStatus);
    var label = cleanStr(step.label) || "Not reported";
    var owner = cleanStr(step.owner);
    var detail = cleanStr(step.detail);
    var links = getSafeLinks(step.links);
    var interactive = Boolean(options.allowDrawer && (detail || links.length > 0));
    var stepId = cleanStr(step.id) || "step-" + i;
    var focusKey = "step-" + stepId;

    var headChildren = [
      svgIcon(meta.icon, "flow-node__icon"),
      el("span", { className: "flow-node__status", text: meta.label })
    ];
    if (interactive) {
      headChildren.push(svgIcon("ob-ic-chevron", "flow-node__afford"));
    }

    var sinceMs = parseIsoMs(step.since);
    var nodeTitle = label + " — " + meta.label;
    if (sinceMs !== null) {
      nodeTitle += " (" + fmtParisAbs(sinceMs) + ", " + fmtAgePhrase(Math.max(0, getClockNowMs() - sinceMs), "", " ago") + ")";
    }

    var metaParts = [];
    if (owner) metaParts.push(owner);
    var showAge = !(options.hideDoneAge && rawStatus === "done");
    if (showAge) {
      var sinceNode = makeTimeEl(step.since, {
        focusable: !interactive,
        align: i === count - 1 ? "end" : i === 0 ? "start" : null
      });
      if (sinceNode) {
        if (metaParts.length > 0) metaParts.push(" · ");
        metaParts.push(sinceNode);
      }
    }

    var nodeChildren = [
      el("div", { className: "flow-node__head", title: meta.label }, headChildren),
      el("span", { className: "flow-node__label", text: label }),
      metaParts.length > 0 ? el("div", { className: "flow-node__meta" }, metaParts) : null
    ];

    var nodeEl;
    if (interactive) {
      nodeEl = el(
        "button",
        {
          type: "button",
          className: "flow-node flow-node--interactive",
          "data-status": meta.status,
          "data-focus-key": focusKey,
          title: nodeTitle,
          onClick: (function (sid, fk) {
            return function () { openDrawer("step", sid, fk); };
          })(stepId, focusKey)
        },
        nodeChildren
      );
    } else {
      nodeEl = el(
        "div",
        { className: "flow-node", "data-status": meta.status, title: nodeTitle },
        nodeChildren
      );
    }

    var isRowEnd = wrapped && ((i + 1) % cols === 0);
    list.appendChild(
      el(
        "li",
        {
          className: "flow-item",
          "data-status": meta.status,
          "data-row-end": isRowEnd ? "true" : null
        },
        [nodeEl]
      )
    );
  }

  return list;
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

function pickReleaseWaitingStep(steps) {
  var priority = ["needs-you", "blocked", "active"];
  for (var p = 0; p < priority.length; p++) {
    for (var i = 0; i < steps.length; i++) {
      if (isPlainObject(steps[i]) && steps[i].status === priority[p]) return steps[i];
    }
  }
  for (var j = 0; j < steps.length; j++) {
    if (isPlainObject(steps[j]) && steps[j].status !== "done") return steps[j];
  }
  return null;
}

function buildReleaseSentence(rel, steps, hasSteps, doneCount) {
  if (!hasSteps) return "Next release: steps are not reported.";
  if (steps.length === 0) return "Next release: no steps reported yet.";

  var total = steps.length;
  var base = "Next release: " + doneCount + " of " + total + " steps done";
  if (rel.status === "ready" || doneCount === total) {
    return base + ", ready to ship.";
  }
  if (rel.status === "shipping") {
    return base + ", shipping now.";
  }
  var waitStep = pickReleaseWaitingStep(steps);
  if (waitStep) {
    var waitLabel = cleanStr(waitStep.label) || "next step";
    var waitOwner = cleanStr(waitStep.owner);
    return base + ", waiting on " + waitLabel + (waitOwner ? " (" + waitOwner + ")" : "") + ".";
  }
  return base + ".";
}

function renderRelease() {
  var flow = appState.flow;
  var section = document.getElementById("release-section");
  if (!section) return;
  clearNode(section);

  section.appendChild(
    el("div", { className: "flow-sec-head" }, [
      el("h2", { className: "flow-sec-title", id: "release-heading" }, [
        el("span", { className: "calm-sec-icon calm-sec-icon--release", "aria-hidden": "true" }, [
          svgIcon("ob-ic-sec-release", "ob-icon--sm")
        ]),
        el("span", { text: "Next release" })
      ])
    ])
  );

  if (!flow || !isPlainObject(flow.release)) {
    var unknownMeta = getReleaseStatusMeta("unknown");
    section.appendChild(
      el("div", { className: "calm-release-card", "data-status": "unknown" }, [
        el("div", { className: "calm-release-card__top" }, [
          makeProgressRing(0, 0, { size: 72, stroke: 6, status: "unknown", centerText: "—" }),
          el("div", { className: "calm-release-card__summary" }, [
            el("div", { className: "calm-release-card__status-row" }, [makePill(unknownMeta, true)]),
            el("p", { className: "calm-release-card__sentence", text: "Next release status is not reported." })
          ])
        ])
      ])
    );
    return;
  }

  var rel = flow.release;
  var relMeta = getReleaseStatusMeta(rel.status);
  var hasSteps = Array.isArray(rel.steps);
  var steps = hasSteps ? rel.steps : [];
  var doneCount = 0;
  for (var i = 0; i < steps.length; i++) {
    if (isPlainObject(steps[i]) && steps[i].status === "done") doneCount++;
  }

  var ringStatus = relMeta.status;
  var sentence = buildReleaseSentence(rel, steps, hasSteps, doneCount);
  var panelId = "release-steps-panel";

  var toggleLabelEl = el("span", { className: "calm-disclosure-btn__label", text: "Show the steps" });
  var toggleBtn = el(
    "button",
    {
      type: "button",
      className: "calm-disclosure-btn",
      "aria-expanded": "false",
      "aria-controls": panelId,
      "data-disclosure-id": "release-steps",
      "data-focus-key": "release-steps-toggle"
    },
    [
      svgIcon("ob-ic-chevron", "ob-icon--sm calm-disclosure-btn__chev"),
      toggleLabelEl
    ]
  );

  var bodyContent;
  if (!hasSteps) {
    bodyContent = makeQuietLine("Release steps not reported.", "unknown");
  } else if (steps.length === 0) {
    bodyContent = makeQuietLine("No release steps.", "ok");
  } else {
    bodyContent = renderFlowTrack(steps, {
      allowDrawer: true,
      hideDoneAge: true
    });
  }

  var footItems = [buildLastShippedFooter(rel.lastShipped), buildEtaFooter(rel.eta)];
  var runLinks = getReleaseRunActionLinks();
  if (runLinks.length > 0) {
    footItems.push(
      el(
        "span",
        { className: "ob-cluster ob-cluster--xs" },
        runLinks.map(function (l) {
          return el("a", {
            className: "ob-chip ob-chip--link",
            href: l.url,
            target: "_blank",
            rel: "noopener noreferrer",
            text: l.label
          });
        })
      )
    );
  }
  footItems.push(
    el("button", {
      type: "button",
      className: "ob-btn ob-btn--secondary ob-btn--sm calm-release-details-btn",
      "data-focus-key": "release-details-btn",
      text: "Release details",
      onClick: function () { openDrawer("release", null, "release-details-btn"); }
    })
  );

  var panel = el(
    "div",
    { className: "calm-release-panel", id: panelId, hidden: true },
    [
      bodyContent,
      el("footer", { className: "flow-release__foot" }, footItems)
    ]
  );

  toggleBtn.addEventListener("click", function () {
    var nextOpen = toggleBtn.getAttribute("aria-expanded") !== "true";
    toggleBtn.setAttribute("aria-expanded", nextOpen ? "true" : "false");
    toggleLabelEl.textContent = nextOpen ? "Hide the steps" : "Show the steps";
    panel.hidden = !nextOpen;
  });

  section.appendChild(
    el("div", { className: "calm-release-card", "data-status": ringStatus }, [
      el("div", { className: "calm-release-card__top" }, [
        makeProgressRing(doneCount, hasSteps ? steps.length : 0, {
          size: 72,
          stroke: 6,
          status: ringStatus,
          centerText: hasSteps ? doneCount + "/" + steps.length : "—"
        }),
        el("div", { className: "calm-release-card__summary" }, [
          el("div", { className: "calm-release-card__status-row" }, [makePill(relMeta, true)]),
          el("p", { className: "calm-release-card__sentence", text: sentence })
        ])
      ]),
      el("div", { className: "calm-release-card__toggle-row" }, [toggleBtn]),
      panel
    ])
  );
}

function buildLastShippedFooter(ls) {
  if (!isPlainObject(ls)) {
    return el("span", { className: "flow-release__foot-item" }, [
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
    return el("span", { className: "flow-release__foot-item" }, [
      "Last shipped: ",
      makeInlineUnreported()
    ]);
  }

  return el("span", { className: "flow-release__foot-item" }, ["Last shipped ", parts]);
}

function buildEtaFooter(eta) {
  var text = cleanStr(eta);
  return el("span", { className: "flow-release__foot-item" }, [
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

function renderGoals() {
  var flow = appState.flow;
  var countSlot = document.getElementById("goals-count");
  var body = document.getElementById("goals-body");
  if (!countSlot || !body) return;
  clearNode(countSlot);
  clearNode(body);

  appState.goalTitlesById = Object.create(null);

  if (!flow || !Array.isArray(flow.goals)) {
    body.appendChild(makeQuietLine("Goals not reported.", "unknown"));
    return;
  }

  var goals = flow.goals.filter(isPlainObject);
  if (goals.length > 0) {
    countSlot.appendChild(
      el("span", {
        className: "calm-sec-count",
        text: goals.length + (goals.length === 1 ? " goal" : " goals")
      })
    );
  }

  if (goals.length === 0) {
    body.appendChild(makeQuietLine("No active goals right now.", "ok"));
    return;
  }

  var allDeps = getFlowDependencies();
  var listWrap = el("div", { className: "calm-goals-card" });

  for (var j = 0; j < goals.length; j++) {
    var g = goals[j];
    var gid = cleanStr(g.id) || "goal-" + j;
    var title = cleanStr(g.title) || "Not reported";
    appState.goalTitlesById[gid] = title;

    var meta = getFlowStatusMeta(g.status);
    var stages = Array.isArray(g.stages) ? g.stages : [];
    var doneStages = 0;
    for (var s = 0; s < stages.length; s++) {
      if (isPlainObject(stages[s]) && stages[s].status === "done") doneStages++;
    }

    var sinceMs = parseIsoMs(g.since);
    var sinceHHMM = sinceMs !== null ? fmtParisHHMM(sinceMs) : null;
    var sinceEl = sinceHHMM
      ? makeTimeEl(g.since, {
          fixedText: "since " + sinceHHMM,
          focusable: false,
          align: "start",
          extraClass: "flow-goal__since"
        })
      : null;

    var rightParts = [
      el("span", { className: "calm-goal__status", "data-status": meta.status, text: meta.label })
    ];
    if (stages.length > 0) {
      rightParts.push(
        el("span", { className: "calm-goal__progress", title: doneStages + " of " + stages.length + " stages done" }, [
          makeProgressRing(doneStages, stages.length, {
            size: 24,
            stroke: 3.2,
            mini: true,
            status: meta.status
          }),
          el("span", { className: "calm-goal__frac", text: doneStages + " of " + stages.length })
        ])
      );
    }
    rightParts.push(svgIcon("ob-ic-chevron", "ob-icon--sm flow-goal__chev"));

    var summary = el(
      "summary",
      { className: "calm-goal__summary", "data-focus-key": "goal-" + gid },
      [
        el("span", { className: "calm-icon-chip calm-icon-chip--sm", "data-status": meta.status, "aria-hidden": "true" }, [
          svgIcon(meta.icon, "ob-icon--sm")
        ]),
        el("span", { className: "calm-goal__title", text: title, title: title }),
        el("span", { className: "calm-goal__right" }, rightParts)
      ]
    );

    var expandedChildren = [];

    if (title.length > 52) {
      expandedChildren.push(el("p", { className: "flow-goal__fulltitle", text: title }));
    }
    if (stages.length > 0) {
      expandedChildren.push(renderFlowTrack(stages, { compact: true, allowDrawer: false }));
    } else {
      expandedChildren.push(makeQuietLine("Goal stages not reported.", "unknown"));
    }

    var goalDeps = allDeps.filter(function (d) { return d.goalId === gid; });
    if (goalDeps.length > 0) {
      expandedChildren.push(
        el("div", { className: "ob-stack ob-stack--xs" }, [
          el("h4", { className: "ob-h ob-h--eyebrow", text: "Waits" }),
          el("ul", { className: "flow-deps-list" }, goalDeps.map(buildDependencyRow))
        ])
      );
    }

    var footerChips = [];
    if (sinceEl) footerChips.push(sinceEl);
    var lanes = Array.isArray(g.lanes) ? g.lanes : [];
    for (var k = 0; k < lanes.length; k++) {
      var ln = cleanStr(lanes[k]);
      if (!ln) continue;
      footerChips.push(
        el("span", { className: "ob-chip" }, [
          el("span", { className: "ob-chip__lane", text: ln })
        ])
      );
    }
    if (footerChips.length > 0) {
      expandedChildren.push(el("div", { className: "ob-cluster ob-cluster--xs calm-goal__foot" }, footerChips));
    }

    listWrap.appendChild(
      el(
        "details",
        {
          className: "calm-goal flow-goal",
          "data-details-id": "goal-" + gid,
          "data-status": meta.status
        },
        [summary, el("div", { className: "calm-goal__body" }, expandedChildren)]
      )
    );
  }

  body.appendChild(listWrap);
}

/* --------------------------------------------------------------------------
   More Area (Hairline-separated toggle rows)
   -------------------------------------------------------------------------- */

function buildFoldShell(id, title, metaText, bodyChildren, opts) {
  var options = opts || {};
  var isAttention = Boolean(options.attention);
  var detailsAttrs = {
    className: isAttention ? "calm-fold fold calm-fold--attention" : "calm-fold fold",
    "data-details-id": id
  };
  if (options.domId) detailsAttrs.id = options.domId;

  var metaEl;
  if (isAttention && metaText) {
    metaEl = el("span", {
      className: "ob-pill ob-pill--sm calm-fold__attn-pill",
      "data-status": "stale",
      id: options.metaId || null
    }, [
      svgIcon("ob-ic-fold-gaps", "ob-icon--sm"),
      el("span", { text: metaText })
    ]);
  } else {
    metaEl = el("span", {
      className: "fold__meta",
      id: options.metaId || null,
      text: metaText || ""
    });
    if (!metaText) metaEl.hidden = true;
  }

  var iconEl = options.icon
    ? el(
        "span",
        {
          className: isAttention ? "calm-fold__icon-wrap calm-fold__icon-wrap--attention" : "calm-fold__icon-wrap",
          "data-status": isAttention ? "stale" : null,
          "aria-hidden": "true"
        },
        [svgIcon(options.icon, "ob-icon--sm")]
      )
    : null;

  var summaryChildren = [
    iconEl,
    el("span", { className: "fold__title", text: title }),
    el("span", { className: "calm-fold__right" }, [
      metaEl,
      svgIcon("ob-ic-chevron", "ob-icon--sm fold__chev")
    ])
  ];

  var details = el("details", detailsAttrs, [
    el("summary", { className: "fold__summary", "data-focus-key": id }, summaryChildren),
    el(
      "div",
      { className: options.flush ? "fold__body fold__body--flush" : "fold__body", id: options.bodyId || null },
      bodyChildren
    )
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

  body.appendChild(buildSessionsFold());
  body.appendChild(buildOpenPrsFold());
  body.appendChild(buildDependenciesFold());
  body.appendChild(buildTodayFold());
  body.appendChild(buildCapacityFold());
  body.appendChild(buildGapsFold());
}

/* ---- Fold 1: Sessions (managed lanes + Other sessions + Dependencies) ---- */

function isReasonRedundant(reason, waitingOn) {
  if (!reason || !waitingOn) return false;
  var rLow = reason.toLowerCase();
  var wLow = waitingOn.toLowerCase();
  if (rLow.indexOf("waiting on") === 0) return true;
  if (rLow.indexOf("while waiting on") !== -1) return true;
  if (rLow.indexOf(wLow) !== -1) return true;
  return false;
}

function buildSessionsFold() {
  var flow = appState.flow;
  var hasFlowLanes = flow && Array.isArray(flow.lanes);
  var managed = hasFlowLanes ? getFlowLanes() : [];
  var otherSessions = getOtherSessions();

  if (!hasFlowLanes && otherSessions.length === 0 && getRawLanes().length === 0) {
    return buildFoldShell("fold-sessions", "Sessions", "Not reported", [
      makeUnreported("Session list unavailable")
    ], { icon: "ob-ic-fold-sessions" });
  }

  // Fallback PR counts from S.items when lane.counts.openPrs is absent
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

  var grouped = Object.create(null);
  for (var j = 0; j < managed.length; j++) {
    var entry = managed[j];
    var rawH = typeof entry.health === "string" ? entry.health : "unknown";
    var hKey = Object.prototype.hasOwnProperty.call(HEALTH_META, rawH) ? rawH : "unknown";
    if (!grouped[hKey]) grouped[hKey] = [];
    grouped[hKey].push(entry);
  }

  // Summary: "9 sessions · 4 working · 2 contradictory · 3 waiting"
  var order = HEALTH_ORDER.concat(["unknown"]);
  var summaryOrder = ["working", "stale", "contradictory", "restless", "waiting", "parked", "idle", "unknown"];
  var summaryParts = [];
  if (managed.length > 0) {
    summaryParts.push(managed.length + (managed.length === 1 ? " session" : " sessions"));
    for (var sIdx = 0; sIdx < summaryOrder.length; sIdx++) {
      var sk = summaryOrder[sIdx];
      if (grouped[sk] && grouped[sk].length > 0) {
        summaryParts.push(grouped[sk].length + " " + HEALTH_META[sk].word);
      }
    }
  } else if (otherSessions.length > 0) {
    summaryParts.push(otherSessions.length + " other");
  }

  // Health breakdown inside fold
  var breakdownParts = [];
  for (var o = 0; o < order.length; o++) {
    var hk = order[o];
    if (grouped[hk] && grouped[hk].length > 0) {
      breakdownParts.push(grouped[hk].length + " " + HEALTH_META[hk].word);
    }
  }

  var bodyChildren = [];
  if (breakdownParts.length > 0) {
    bodyChildren.push(el("p", { className: "flow-fold-breakdown", text: breakdownParts.join(" · ") }));
  }

  if (managed.length === 0 && otherSessions.length === 0) {
    bodyChildren.push(el("div", { className: "fold__body" }, [makeEmpty("No active sessions")]));
  } else {
    for (var g = 0; g < order.length; g++) {
      var gKey = order[g];
      var rows = grouped[gKey];
      if (!rows || rows.length === 0) continue;
      var hMeta = HEALTH_META[gKey];
      var rowEls = [];
      for (var r = 0; r < rows.length; r++) {
        var laneObj = rows[r];
        var prCount = isPlainObject(laneObj.counts) && typeof laneObj.counts.openPrs === "number"
          ? laneObj.counts.openPrs
          : (fallbackPrCounts[laneObj.id] || 0);
        rowEls.push(buildSessionRow(laneObj, hMeta, gKey + "-" + r, prCount, activeAskCounts[laneObj.id] || 0));
      }
      bodyChildren.push(
        el("div", { className: "flow-session-group" }, [
          el("h3", {
            className: "flow-session-group__head",
            text: hMeta.label + " · " + rows.length + (rows.length === 1 ? " session" : " sessions")
          }),
          el("div", null, rowEls)
        ])
      );
    }
  }

  if (otherSessions.length > 0) {
    bodyChildren.push(buildOtherSessionsSubfold(otherSessions));
  }

  return buildFoldShell(
    "fold-sessions",
    "Sessions",
    summaryParts.join(" · ") || "0 sessions",
    bodyChildren,
    { flush: true, icon: "ob-ic-fold-sessions" }
  );
}

function buildSessionRow(lane, hMeta, fallbackIdx, openPrCount, askCount) {
  var laneId = cleanStr(lane.id) || "lane-" + fallbackIdx;
  var name = cleanStr(lane.name) || "Not reported";
  var nowText = cleanStr(lane.now);
  var waitingOn = cleanStr(lane.waitingOn);
  var reason = cleanStr(lane.reason);
  var focusKey = "lane-" + laneId;

  var mainChildren = [];
  if (nowText) {
    mainChildren.push(el("span", { className: "ob-session__goal", text: cleanTokens(nowText) }));
  }
  if (waitingOn) {
    var waitParts = ["waiting on " + cleanTokens(waitingOn)];
    var waitAge = makeTimeEl(lane.since, { focusable: false });
    if (waitAge) {
      waitParts.push(" · ");
      waitParts.push(waitAge);
    }
    mainChildren.push(el("span", { className: "ob-session__wait" }, waitParts));
  }
  if (reason && !isReasonRedundant(reason, waitingOn)) {
    mainChildren.push(
      el("span", {
        className: nowText || waitingOn ? "flow-session__reason" : "ob-session__goal",
        text: cleanTokens(reason)
      })
    );
  }
  if (mainChildren.length === 0) {
    mainChildren.push(el("span", { className: "flow-muted", text: "not reported" }));
  }

  var metaBadges = [];
  if (askCount > 0) {
    metaBadges.push(
      el("span", { className: "ob-pill ob-pill--sm", "data-status": "waiting-you" }, [
        svgIcon("ob-ic-waiting-you", "ob-icon--sm"),
        el("span", { text: "waiting on you" })
      ])
    );
  }
  if (openPrCount > 0) {
    metaBadges.push(
      el("span", {
        className: "ob-chip ob-chip--mono",
        text: openPrCount + (openPrCount === 1 ? " open PR" : " open PRs")
      })
    );
  }
  metaBadges.push(svgIcon("ob-ic-chevron", "ob-icon--sm flow-session__chev"));

  return el(
    "button",
    {
      type: "button",
      className: "ob-session flow-session-row",
      "data-status": hMeta.status,
      "data-lane-id": laneId,
      "data-focus-key": focusKey,
      onClick: function () { openDrawer("lane", laneId, focusKey); }
    },
    [
      el("span", { className: "ob-lane", text: name, title: name }),
      makePill(hMeta, true, "flow-lane-dot"),
      el("span", { className: "ob-session__main" }, mainChildren),
      el("span", { className: "ob-session__meta flow-session__badges" }, metaBadges)
    ]
  );
}

function buildOtherSessionsSubfold(otherSessions) {
  var liveAsks = getLiveAsks();
  var rows = [];
  for (var i = 0; i < otherSessions.length; i++) {
    (function (o) {
      var held = isSessionHeld(o.sessionKey, o.held);
      var waiting = !held && o.sessionKey && liveAsks.some(function (a) { return a.sessionKey === o.sessionKey; });
      var hMeta = held
        ? { status: "parked", icon: "ob-ic-parked", label: "Held" }
        : waiting
          ? { status: "waiting-you", icon: "ob-ic-waiting-you", label: "Waiting" }
          : o.health
            ? getHealthMeta(o.health)
            : o.working
              ? HEALTH_META.working
              : HEALTH_META.idle;

      var subText = o.reason || (o.waitingOn ? "Waiting on " + o.waitingOn : o.quietMs != null ? "Quiet for " + fmtAge(o.quietMs) : null);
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

  return el("details", { className: "flow-subfold", "data-details-id": "fold-other-sessions" }, [
    el("summary", { className: "flow-subfold__summary", "data-focus-key": "fold-other-sessions" }, [
      svgIcon("ob-ic-chevron", "ob-icon--sm flow-subfold__chev"),
      el("span", { text: "Other sessions (not managed)" }),
      el("span", {
        className: "flow-subfold__meta",
        text: otherSessions.length + (otherSessions.length === 1 ? " session" : " sessions")
      })
    ]),
    el("div", { className: "flow-subfold__body flow-subfold__body--flush" }, rows)
  ]);
}

function buildDependenciesFold() {
  var B = getBoard();
  var flow = appState.flow;
  var hasDepsSource = Boolean((B && Array.isArray(B.edges)) || (flow && Array.isArray(flow.dependencies)));
  var edges = B && Array.isArray(B.edges)
    ? B.edges.filter(function (e) { return isPlainObject(e) && e.from && e.to && e.from !== e.to && e.count > 0; })
    : [];
  var itemDeps = getFlowDependencies();

  if (!hasDepsSource && edges.length === 0 && itemDeps.length === 0) {
    return buildFoldShell("fold-deps", "Dependency map", "Not reported", [
      makeQuietLine("Dependencies not reported.", "unknown")
    ], { icon: "ob-ic-fold-deps" });
  }

  var metaParts = [];
  if (edges.length > 0) metaParts.push(edges.length + " cross-lane");
  if (itemDeps.length > 0) {
    metaParts.push(itemDeps.length + (itemDeps.length === 1 ? " open wait" : " open waits"));
  }
  var summaryText = metaParts.length > 0 ? metaParts.join(" · ") : "No blockers";

  var bodyNodes = [];
  if (edges.length === 0) {
    bodyNodes.push(el("p", { className: "flow-muted", text: "No cross-lane blockers." }));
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

  return buildFoldShell("fold-deps", "Dependency map", summaryText, [
    el("div", { className: "ob-stack ob-stack--md" }, bodyNodes)
  ], { icon: "ob-ic-fold-deps" });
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
  var nodeW = 86;
  var nodeH = 32;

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
        svgEl("circle", { cx: bx.toFixed(1), cy: by.toFixed(1), r: "12" }),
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
    return buildFoldShell("fold-today", "Recent merges & today", "Not reported", [
      makeQuietLine("Events and merges not reported.", "unknown")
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

  return buildFoldShell("fold-today", "Recent merges & today", summaryText, [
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
    if (minPct !== null) {
      return minPct + "% lowest" + (minProvider ? " (" + minProvider + ")" : "");
    }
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
    pct === null ? (stale ? "stale" : "unknown") : pct <= 10 ? "blocked" : pct <= 25 ? "stale" : "done";
  return { pct: pct, text: text, status: status, stale: stale };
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

  var notice = !appState.served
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

        winEls.push(
          el("div", { className: "flow-cap-win", "data-status": info.status }, [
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
          ])
        );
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
  var staleList = hasStale ? S.stale.filter(isPlainObject) : [];

  var gapParts = [];
  if (hasGaps) {
    if (gaps.length > 0) gapParts.push(gaps.length + (gaps.length === 1 ? " gap" : " gaps"));
    if (hasStale && staleList.length > 0) {
      gapParts.push(staleList.length + (staleList.length === 1 ? " sync check" : " sync checks"));
    }
  } else if (hasStale) {
    if (staleList.length > 0) {
      gapParts.push(staleList.length + (staleList.length === 1 ? " sync check" : " sync checks"));
    }
  }
  var summaryText = !hasGaps && !hasStale
    ? "Not reported"
    : gapParts.length > 0
      ? gapParts.join(" · ")
      : "No gaps";

  var bodyNodes = [];
  if (!hasGaps && !hasStale) {
    bodyNodes.push(makeUnreported("Data gap report unavailable"));
  } else {
    if (hasGaps) {
      if (gaps.length === 0) {
        bodyNodes.push(makeEmpty("No gaps reported"));
      } else {
        bodyNodes.push(
          el("div", { className: "ob-stack ob-stack--xs" }, [
            el("h3", { className: "ob-h ob-h--eyebrow", text: "Data gaps · " + gaps.length }),
            el("ul", { className: "flow-gaps" }, gaps.map(function (g) { return el("li", { text: g }); }))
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

  var hasAttention = gaps.length > 0 || staleList.length > 0;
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
        ? { status: "waiting-you", icon: "ob-ic-waiting-you", label: "Waiting on you" }
        : HEALTH_META.idle;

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

  var laneAsks = computeActiveAsks().filter(function (a) { return a.lane === laneId; });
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
  var held = isSessionHeld(s.sessionKey, s.held);
  var hMeta = held
    ? { status: "parked", icon: "ob-ic-parked", label: "Held" }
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
  if (s.waitingOn) rows.push(makeDlRow("Waiting on", s.waitingOn));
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

function buildNeedView(needId) {
  var singleAsk = buildSingleAskView(needId);
  if (singleAsk) return singleAsk;

  var cards = collectNeedsCards().cards;
  var card = null;
  for (var i = 0; i < cards.length; i++) {
    if (cards[i].id === needId) { card = cards[i]; break; }
  }
  if (!card) return null;

  var body = [];
  var actions = [];
  if (card.answerWhere === "github" && card.answerUrl) {
    actions.push(
      el("a", {
        className: "ob-btn ob-btn--primary ob-btn--sm",
        href: card.answerUrl,
        target: "_blank",
        rel: "noopener noreferrer",
        text: "Approve on GitHub"
      })
    );
  } else if (card.paneId !== null) {
    actions.push(
      makeJumpButton(card.paneId, card.lane, "drawer-need-jump-" + card.id, true, card.fromLive ? "Answer in Tern" : "Jump to tab")
    );
  }
  if (card.openUrl && card.openUrl !== card.answerUrl) {
    actions.push(
      el("a", {
        className: "ob-btn ob-btn--secondary ob-btn--sm",
        href: card.openUrl,
        target: "_blank",
        rel: "noopener noreferrer",
        text: card.openUrl.indexOf("/actions/runs/") !== -1 ? "Workflow run" : "View ticket"
      })
    );
  }
  if (card.changelog) {
    actions.push(
      el("a", {
        className: "ob-btn ob-btn--secondary ob-btn--sm",
        href: card.changelog,
        target: "_blank",
        rel: "noopener noreferrer",
        text: "Changelog"
      })
    );
  }
  if (card.sessionKey) {
    actions.push(makeHoldButton(card.sessionKey, card.lane, "drawer-need-hold-" + card.id));
  }
  if (actions.length > 0) {
    body.push(el("div", { className: "flow-drawer__actions" }, actions));
  }

  var dlRows = [];
  if (card.unblocks) dlRows.push(makeDlRow("Unblocks", card.unblocks));
  if (card.lane) dlRows.push(makeDlRow("Lane", card.lane));
  var timeNode = makeTimeEl(card.askedAt, { align: "start", prefix: "since " });
  if (timeNode) dlRows.push(makeDlRow("Waiting", timeNode));
  if (card.more > 0) dlRows.push(makeDlRow("Additional prompts", "+" + card.more + " more"));
  if (dlRows.length > 0) {
    body.push(el("dl", { className: "flow-dl" }, dlRows));
  } else {
    body.push(el("p", { className: "flow-prose", text: "Waiting on your decision from the board." }));
  }

  return {
    title: card.question,
    sub: card.lane || "Needs your input",
    badges: [makePill({ status: "waiting-you", icon: "ob-ic-waiting-you", label: "Needs you" }, true)],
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
  need: buildNeedView,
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
    if (rank >= 0) ranked.push({ target: entry.target, tag: entry.tag, title: entry.title, rank: rank });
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
  var openDisclosures = Object.create(null);
  var discList = document.querySelectorAll("[data-disclosure-id]");
  for (var d = 0; d < discList.length; d++) {
    if (discList[d].getAttribute("aria-expanded") === "true") {
      openDisclosures[discList[d].getAttribute("data-disclosure-id")] = true;
    }
  }
  var drawer = document.getElementById("drawer");
  var active = document.activeElement;
  var focusKey = null;
  if (active && (!drawer || drawer.hidden || !drawer.contains(active)) && !isAnyNativeDialogOpen()) {
    focusKey = active.getAttribute ? active.getAttribute("data-focus-key") : null;
  }
  return {
    openIds: openIds,
    openDisclosures: openDisclosures,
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
  var discList = document.querySelectorAll("[data-disclosure-id]");
  for (var d = 0; d < discList.length; d++) {
    var did = discList[d].getAttribute("data-disclosure-id");
    if (saved.openDisclosures && saved.openDisclosures[did]) {
      discList[d].setAttribute("aria-expanded", "true");
      var panelId = discList[d].getAttribute("aria-controls");
      var panel = panelId ? document.getElementById(panelId) : null;
      if (panel) panel.hidden = false;
      var lbl = discList[d].querySelector(".calm-disclosure-btn__label");
      if (lbl && did === "release-steps") lbl.textContent = "Hide the steps";
    }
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
