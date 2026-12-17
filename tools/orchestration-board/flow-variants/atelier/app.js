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
  caseMode: false,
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
    capSig: null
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

function hashStr(input) {
  var str = String(input == null ? "atelier" : input);
  var h = 2166136261 >>> 0;
  for (var i = 0; i < str.length; i++) {
    h ^= str.charCodeAt(i);
    h = Math.imul(h, 16777619) >>> 0;
  }
  return h || 1;
}

function makeSeededRand(seed) {
  var s = (typeof seed === "string" ? hashStr(seed) : (seed >>> 0)) || 1;
  return function () {
    s = (s * 1664525 + 1013904223) >>> 0;
    return s / 4294967296;
  };
}

/**
 * Reusable Atelier "sketch frame" helper: deterministic per id/text, never jitters on 15s poll.
 * Draws a double pencil-stroke irregular rectangle with small overshoots at the corners.
 */
function buildHandFrameSvg(seedInput, extraClass) {
  var rand = makeSeededRand(seedInput);
  var j = function (amp) { return (rand() - 0.5) * amp; };

  function makeBoxPath(inset, overshoot) {
    var x0 = inset + j(0.6);
    var y0 = inset + j(0.6);
    var x1 = 100 - inset + j(0.6);
    var y1 = 100 - inset + j(0.6);
    var ov = overshoot;
    return (
      "M " + (x0 - ov).toFixed(2) + " " + (y0 + j(0.4)).toFixed(2) +
      " Q " + (50 + j(4)).toFixed(2) + " " + (y0 + j(0.75)).toFixed(2) + " " + (x1 + ov).toFixed(2) + " " + (y0 + j(0.45)).toFixed(2) +
      " M " + (x1 + j(0.4)).toFixed(2) + " " + (y0 - ov).toFixed(2) +
      " Q " + (x1 + j(0.75)).toFixed(2) + " " + (50 + j(4)).toFixed(2) + " " + (x1 + j(0.4)).toFixed(2) + " " + (y1 + ov).toFixed(2) +
      " M " + (x1 + ov).toFixed(2) + " " + (y1 + j(0.4)).toFixed(2) +
      " Q " + (50 + j(4)).toFixed(2) + " " + (y1 + j(0.75)).toFixed(2) + " " + (x0 - ov).toFixed(2) + " " + (y1 + j(0.4)).toFixed(2) +
      " M " + (x0 + j(0.4)).toFixed(2) + " " + (y1 + ov).toFixed(2) +
      " Q " + (x0 + j(0.75)).toFixed(2) + " " + (50 + j(4)).toFixed(2) + " " + (x0 + j(0.4)).toFixed(2) + " " + (y0 - ov).toFixed(2)
    );
  }

  var kids = [
    svgEl("path", { class: "at-frame__stroke", d: makeBoxPath(1.4, 0.9), "vector-effect": "non-scaling-stroke" }),
    svgEl("path", { class: "at-frame__stroke-2", d: makeBoxPath(2.0, 0.55), "vector-effect": "non-scaling-stroke" })
  ];
  return svgEl("svg", {
    class: "at-frame" + (extraClass ? " " + extraClass : ""),
    viewBox: "0 0 100 100",
    preserveAspectRatio: "none",
    "aria-hidden": "true"
  }, kids);
}

function makeDrawnPinSvg() {
  return svgEl("svg", { class: "at-drawn-pin", viewBox: "0 0 22 22", "aria-hidden": "true" }, [
    svgEl("line", { class: "at-drawn-pin__needle", x1: "11", y1: "12", x2: "6", y2: "20" }),
    svgEl("circle", { class: "at-drawn-pin__head", cx: "12.5", cy: "8.5", r: "5.2" }),
    svgEl("circle", { class: "at-drawn-pin__shine", cx: "11", cy: "7", r: "1.6" })
  ]);
}

function makeSectionUnderlineSvg() {
  return svgEl("svg", { class: "at-sec-underline", viewBox: "0 0 180 10", preserveAspectRatio: "none", "aria-hidden": "true" }, [
    svgEl("path", { d: "M 2 6.4 Q 56 2.5 112 6.1 T 178 4.8", "vector-effect": "non-scaling-stroke" })
  ]);
}

function makeEmptySketch(kind) {
  if (kind === "unknown") {
    return svgEl("svg", { class: "at-calm-sketch", viewBox: "0 0 36 28", "aria-hidden": "true" }, [
      svgEl("circle", { cx: "18", cy: "14", r: "10", class: "at-calm-sketch__dashed" }),
      svgEl("path", { d: "M 13 14 H 23", class: "at-calm-sketch__ink" })
    ]);
  }
  return svgEl("svg", { class: "at-calm-sketch", viewBox: "0 0 36 28", "aria-hidden": "true" }, [
    svgEl("path", { d: "M 8 15 A 10 10 0 1 1 28 15 A 10 10 0 1 1 9 13", class: "at-calm-sketch__ring" }),
    svgEl("path", { d: "M 13 14.5 L 16.8 18.2 L 24 10.5", class: "at-calm-sketch__ink" })
  ]);
}

function makeLaneArrow() {
  return el("div", { className: "syn-lane__arrow", "aria-hidden": "true" }, [
    svgEl(
      "svg",
      { class: "syn-lane__arrow-h", viewBox: "0 0 32 16" },
      [
        svgEl("path", { d: "M 2 9 Q 14 6.5 27 8.2" }),
        svgEl("path", { d: "M 22 4.5 Q 25 6.8 28 8.2 Q 24.8 9.8 21.8 12" })
      ]
    ),
    svgEl(
      "svg",
      { class: "syn-lane__arrow-v", viewBox: "0 0 16 26" },
      [
        svgEl("path", { d: "M 7.5 2 Q 9.2 11 8 22" }),
        svgEl("path", { d: "M 4.5 17.5 Q 6.8 20 8 22.5 Q 9.5 19.8 11.8 17.2" })
      ]
    )
  ]);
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
  var kind = status === "unknown" ? "unknown" : "done";
  return el("p", { className: "syn-calm-note", "data-status": status || null }, [
    makeEmptySketch(kind),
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
    primary === "ghost"
      ? "ob-btn ob-btn--ghost ob-btn--sm flow-need__btn"
      : primary
        ? "ob-btn ob-btn--primary ob-btn--sm"
        : "ob-btn ob-btn--secondary ob-btn--sm";
  var label = labelText || "Jump to tab";
  var attrs = {
    type: "button",
    className: cls,
    "data-focus-key": focusKey,
    disabled: !appState.served
  };
  var children = options.withIcon
    ? [svgIcon("ob-ic-arrow-right", "ob-icon--sm"), el("span", { text: label })]
    : null;
  if (!children) attrs.text = label;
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
  var hlAct = document.getElementById("headline-action");
  var needs = getNeedsCards();
  var sess = computeSessionsBreakdown();
  var relObj = appState.flow && isPlainObject(appState.flow.release) ? appState.flow.release : null;
  var relNow = relObj ? (relObj.now === undefined ? deriveReleaseNow(Array.isArray(relObj.steps) ? relObj.steps.filter(isPlainObject) : []) : isPlainObject(relObj.now) ? relObj.now : null) : null;
  var relStatus = relObj && typeof relObj.status === "string" ? relObj.status : "unknown";
  var relWho = relNow && cleanStr(relNow.who) ? cleanStr(relNow.who).split(/\s+/)[0] : "release";
  var relShort = !relNow
    ? ""
    : relNow.waitingOn === "you"
      ? "approve release"
      : relNow.waitingOn === "stuck"
        ? relWho + " stuck"
        : relStatus === "blocked"
          ? relWho + " blocking"
          : relWho + " preparing";

  // Crisp one-line headline (<= 6 words) built from live state
  if (hlNode) {
    if (!needs.reported && !sess.reported) {
      hlNode.textContent = "No data yet";
    } else if (!needs.reported) {
      hlNode.textContent = sess.working > 0 ? sess.working + " working" : "Needs unreported";
    } else if (needs.cards.length > 0) {
      var nWord = needs.cards.length === 1 ? "1 needs you" : needs.cards.length + " need you";
      hlNode.textContent = relShort ? nWord + " · " + relShort : nWord;
    } else if (relShort) {
      hlNode.textContent = "All clear · " + relShort;
    } else {
      hlNode.textContent = sess.reported && sess.working > 0 ? "All quiet · " + sess.working + " working" : "All quiet";
    }
  }
  if (hlSub) {
    hlSub.textContent = "";
    hlSub.hidden = true;
  }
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
        "aria-label": appState.offline ? "Server unreachable" : "Update time not reported",
        title: appState.offline ? "Server unreachable" : "Update time not reported"
      }, [
        svgIcon("ob-ic-clock", "ob-icon--sm"),
        el("span", { text: appState.offline ? "Offline" : "—" })
      ])
    );
    return;
  }

  var nowMs = getClockNowMs();
  var deltaMs = Math.max(0, nowMs - ms);
  var isOld = appState.offline || deltaMs > FRESHNESS_STALE_MS;
  var hhmm = fmtParisHHMM(ms);
  var relAgo = fmtAgePhrase(deltaMs, "", " ago");
  var absTip = (appState.offline ? "Server unreachable · " : "Updated ") + fmtParisAbs(ms) + " · " + relAgo;

  // Compact clock icon + HH:MM only at rest (full phrasing in title & aria-label)
  var label = appState.offline ? "Offline · " + relAgo : hhmm;

  slot.appendChild(
    el("time", {
      className: isOld ? "ob-time ob-time--align-start ob-time--stale at-clock-stamp" : "ob-time ob-time--align-start at-clock-stamp",
      datetime: iso,
      tabindex: "0",
      "data-abs": absTip,
      "aria-label": absTip,
      title: absTip
    }, [
      svgIcon("ob-ic-clock", "ob-icon--sm"),
      el("span", { text: label })
    ])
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
  // Deterministic gentle note tilt (-1.4deg to +1.4deg)
  var rot = ((hashStr(spec.title || "note") % 29) - 14) / 10;
  node.style.setProperty("--tip-rot", rot.toFixed(1) + "deg");
  // Hand-drawn scrap frame + masking tape
  node.appendChild(buildHandFrameSvg("tip-" + (spec.title || "note"), "at-tip__frame"));
  node.appendChild(el("span", { className: "at-tip__tape", "aria-hidden": "true" }));

  var inner = el("div", { className: "at-tip__inner" });
  inner.appendChild(el("p", { className: "cp-tip__title", text: spec.title }));
  if (spec.status) {
    inner.appendChild(el("p", { className: "cp-tip__status" }, [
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
    inner.appendChild(dl);
  }
  if (spec.lines) {
    for (var j = 0; j < spec.lines.length; j++) {
      if (spec.lines[j]) inner.appendChild(el("p", { className: "cp-tip__line", text: spec.lines[j] }));
    }
  }
  if (spec.list && spec.list.length > 0) {
    var ul = el("ul", { className: "cp-tip__list" });
    for (var k = 0; k < spec.list.length; k++) ul.appendChild(el("li", { text: spec.list[k] }));
    inner.appendChild(ul);
  }
  if (spec.hint) inner.appendChild(el("p", { className: "cp-tip__hint", text: spec.hint }));
  node.appendChild(inner);
}

function getTipConnector() {
  return document.getElementById("at-tip-connector");
}

function drawTipConnector(sx, sy, ex, ey, statusAttr) {
  var svg = getTipConnector();
  if (!svg) return;
  clearNode(svg);
  svg.setAttribute("data-status", statusAttr || "");

  var dx = ex - sx;
  var dy = ey - sy;
  var dist = Math.hypot(dx, dy) || 1;
  var nx = -dy / dist;
  var ny = dx / dist;
  var bowSign = (sx + sy) % 2 < 1 ? 1 : -1;
  var bow = Math.min(26, Math.max(10, dist * 0.24)) * bowSign;
  var cx = (sx + ex) / 2 + nx * bow;
  var cy = (sy + ey) / 2 + ny * bow;

  // Tangent at end point (ex, ey) for crisp hand-drawn arrowhead
  var tx = ex - cx;
  var ty = ey - cy;
  var tLen = Math.hypot(tx, ty) || 1;
  var ux = tx / tLen;
  var uy = ty / tLen;
  var headLen = 11.5;
  var headSpread = 6;
  var ax1 = ex - ux * headLen - uy * headSpread;
  var ay1 = ey - uy * headLen + ux * headSpread;
  var ax2 = ex - ux * headLen + uy * headSpread;
  var ay2 = ey - uy * headLen - ux * headSpread;

  // Tight viewport bounding box around the arrow so the wobble filter stays tiny & never clips
  var pad = 24;
  var minX = Math.min(sx, cx, ex, ax1, ax2);
  var maxX = Math.max(sx, cx, ex, ax1, ax2);
  var minY = Math.min(sy, cy, ey, ay1, ay2);
  var maxY = Math.max(sy, cy, ey, ay1, ay2);
  var bx = Math.floor(minX - pad);
  var by = Math.floor(minY - pad);
  var bw = Math.max(48, Math.ceil(maxX - minX + pad * 2));
  var bh = Math.max(48, Math.ceil(maxY - minY + pad * 2));

  svg.style.left = bx + "px";
  svg.style.top = by + "px";
  svg.style.width = bw + "px";
  svg.style.height = bh + "px";
  svg.setAttribute("width", String(bw));
  svg.setAttribute("height", String(bh));
  svg.setAttribute("viewBox", "0 0 " + bw + " " + bh);

  var lsx = sx - bx;
  var lsy = sy - by;
  var lcx = cx - bx;
  var lcy = cy - by;
  var lex = ex - bx;
  var ley = ey - by;
  var lax1 = ax1 - bx;
  var lay1 = ay1 - by;
  var lax2 = ax2 - bx;
  var lay2 = ay2 - by;

  // Transparent bbox expander keeps #at-wobble-fine valid even for perfectly horizontal/vertical arrows
  var grp = svgEl("g", { class: "at-tip-connector__g" }, [
    svgEl("rect", { x: "0", y: "0", width: String(bw), height: String(bh), fill: "transparent", stroke: "none" }),
    svgEl("path", {
      class: "at-tip-connector__stem",
      d: "M " + lsx.toFixed(1) + " " + lsy.toFixed(1) + " Q " + lcx.toFixed(1) + " " + lcy.toFixed(1) + " " + lex.toFixed(1) + " " + ley.toFixed(1)
    }),
    svgEl("path", {
      class: "at-tip-connector__head",
      d: "M " + lax1.toFixed(1) + " " + lay1.toFixed(1) + " L " + lex.toFixed(1) + " " + ley.toFixed(1) + " L " + lax2.toFixed(1) + " " + lay2.toFixed(1)
    }),
    svgEl("circle", { class: "at-tip-connector__dot", cx: lex.toFixed(1), cy: ley.toFixed(1), r: "3.2" })
  ]);
  svg.appendChild(grp);
  svg.removeAttribute("hidden");
  svg.classList.add("at-tip-connector--open");
}

function hideTipConnector() {
  var svg = getTipConnector();
  if (svg) {
    svg.classList.remove("at-tip-connector--open");
    clearNode(svg);
  }
}

function rectOverlapArea(a, b) {
  var ox = Math.max(0, Math.min(a.right, b.right) - Math.max(a.left, b.left));
  var oy = Math.max(0, Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top));
  return ox * oy;
}

function positionTip(target) {
  var node = tipState.node;
  if (!node || !target) return;
  node.style.left = "0px";
  node.style.top = "0px";
  var tr = target.getBoundingClientRect();
  var avoidEl = target.closest ? (target.closest(".cp-dial, .at-ruler, .at-prot-card, .at-needs-emblem, .at-need-pins") || target) : target;
  var ar = avoidEl && typeof avoidEl.getBoundingClientRect === "function" ? avoidEl.getBoundingClientRect() : tr;
  // On wide desktop, .cp-dial holds the unified ring (left ~55%) + drafting block (right); avoid the ring area so the note hugs it cleanly
  if (
    avoidEl &&
    avoidEl.classList &&
    avoidEl.classList.contains("cp-dial") &&
    target.classList &&
    target.classList.contains("cp-seg") &&
    (document.documentElement.clientWidth || window.innerWidth || 1440) >= 1180
  ) {
    ar = { left: ar.left, top: ar.top, right: ar.left + ar.width * 0.55, bottom: ar.bottom, width: ar.width * 0.55, height: ar.height };
  }
  var tw = node.offsetWidth;
  var th = node.offsetHeight;
  var vw = document.documentElement.clientWidth || window.innerWidth || 1440;
  var vh = window.innerHeight || 900;
  var header = document.querySelector ? document.querySelector(".flow-header") : null;
  var headerBottom = header && typeof header.getBoundingClientRect === "function" ? Math.max(0, header.getBoundingClientRect().bottom) : 0;
  var edge = 10;
  var minTop = Math.max(edge, Math.round(headerBottom) + 10);
  var gap = 24;

  var tcx = tr.left + tr.width / 2;
  var tcy = tr.top + tr.height / 2;
  var clampX = function (x) { return Math.min(Math.max(edge, x), Math.max(edge, vw - tw - edge)); };
  var clampY = function (y) { return Math.min(Math.max(minTop, y), Math.max(minTop, vh - th - edge)); };

  var chosen;
  if (vw < 640) {
    // Phone (390px): place full-width cleanly below or above the segment, never over header or segment
    var pLeft = clampX(tcx - tw / 2);
    var pBelow = tr.bottom + gap;
    var pAbove = tr.top - th - gap;
    if (pBelow + th <= vh - edge) {
      chosen = { left: pLeft, top: pBelow, place: "below" };
    } else if (pAbove >= minTop) {
      chosen = { left: pLeft, top: pAbove, place: "above" };
    } else if (vh - tr.bottom >= tr.top - minTop) {
      chosen = { left: pLeft, top: clampY(pBelow), place: "below" };
    } else {
      chosen = { left: pLeft, top: clampY(pAbove), place: "above" };
    }
  } else {
    // Desktop/Tablet: prefer sitting BESIDE the gauge (left/right outside ring/sheet), never over ring center or header
    var onRightHalf = tcx >= ar.left + ar.width / 2;
    var rawCands = onRightHalf
      ? [
          { place: "right", left: ar.right + gap, top: clampY(tcy - th / 2) },
          { place: "left", left: ar.left - tw - gap, top: clampY(tcy - th / 2) },
          { place: "below", left: clampX(tcx - tw / 2), top: ar.bottom + gap },
          { place: "above", left: clampX(tcx - tw / 2), top: ar.top - th - gap }
        ]
      : [
          { place: "left", left: ar.left - tw - gap, top: clampY(tcy - th / 2) },
          { place: "right", left: ar.right + gap, top: clampY(tcy - th / 2) },
          { place: "below", left: clampX(tcx - tw / 2), top: ar.bottom + gap },
          { place: "above", left: clampX(tcx - tw / 2), top: ar.top - th - gap }
        ];

    var best = null;
    var bestScore = Infinity;
    for (var i = 0; i < rawCands.length; i++) {
      var c = rawCands[i];
      var fits = c.left >= edge && c.left + tw <= vw - edge && c.top >= minTop && c.top + th <= vh - edge;
      var cl = clampX(c.left);
      var ct = clampY(c.top);
      var box = { left: cl, top: ct, right: cl + tw, bottom: ct + th };
      var ovAvoid = rectOverlapArea(box, ar);
      var ovSeg = rectOverlapArea(box, tr);
      if (fits && ovAvoid === 0 && ovSeg === 0) {
        best = { left: cl, top: ct, place: c.place };
        break;
      }
      var score = ovSeg * 100 + ovAvoid * 2 + (fits ? 0 : 20000) + i * 50;
      if (score < bestScore) {
        bestScore = score;
        best = { left: cl, top: ct, place: c.place };
      }
    }
    chosen = best || { left: clampX(tcx - tw / 2), top: clampY(tr.bottom + gap), place: "below" };
  }

  var left = Math.round(chosen.left);
  var top = Math.round(chosen.top);
  node.setAttribute("data-placement", chosen.place);
  node.style.left = left + "px";
  node.style.top = top + "px";

  // Nearest edge point on note box -> exact touching edge point on segment
  var nr = { left: left, top: top, right: left + tw, bottom: top + th };
  var sx;
  var sy;
  var ex;
  var ey;
  var insetX = Math.min(8, tr.width * 0.22);
  var insetY = Math.min(8, tr.height * 0.22);

  if (nr.left >= tr.right - 2) {
    sx = nr.left + 1;
    sy = Math.max(nr.top + 22, Math.min(nr.bottom - 22, tcy));
    ex = tr.right - insetX;
    ey = tcy;
  } else if (nr.right <= tr.left + 2) {
    sx = nr.right - 1;
    sy = Math.max(nr.top + 22, Math.min(nr.bottom - 22, tcy));
    ex = tr.left + insetX;
    ey = tcy;
  } else if (nr.top >= tr.bottom - 2) {
    sx = Math.max(nr.left + 26, Math.min(nr.right - 26, tcx));
    sy = nr.top + 1;
    ex = tcx;
    ey = tr.bottom - insetY;
  } else if (nr.bottom <= tr.top + 2) {
    sx = Math.max(nr.left + 26, Math.min(nr.right - 26, tcx));
    sy = nr.bottom - 1;
    ex = tcx;
    ey = tr.top + insetY;
  } else {
    sx = Math.max(nr.left + 16, Math.min(nr.right - 16, tcx));
    sy = tcy < (nr.top + nr.bottom) / 2 ? nr.top + 1 : nr.bottom - 1;
    ex = tcx;
    ey = tcy;
  }

  if (Math.hypot(ex - sx, ey - sy) > 8) {
    drawTipConnector(sx, sy, ex, ey, node.getAttribute("data-status"));
  } else {
    hideTipConnector();
  }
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
  if (root && root !== target) {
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
  hideTipConnector();
}

function scheduleTipHide() {
  clearTimeout(tipState.timer);
  tipState.timer = setTimeout(hideTip, 140);
}

/**
 * Make `node` a focusable segment with a tooltip. `getSpec` runs when the tip opens, so it always reads live data.
 * `activate` is the click-through; on a phone the first tap opens the tip and the second activates.
 */
function attachTip(node, getSpec, activate, opts) {
  var options = opts || {};
  var native = node.tagName === "BUTTON" || node.tagName === "A";
  if (!node.hasAttribute("tabindex") && !native) node.setAttribute("tabindex", "0");
  if (!node.hasAttribute("data-seg") && !options.isRootControl) node.setAttribute("data-seg", "true");
  node.addEventListener("pointerenter", function (ev) {
    if (options.stopProp) ev.stopPropagation();
    if (ev.pointerType === "mouse") showTip(node, getSpec(), false);
  });
  node.addEventListener("pointerleave", function (ev) {
    if (options.stopProp) ev.stopPropagation();
    if (ev.pointerType === "mouse" && tipState.target === node && !tipState.pinned) scheduleTipHide();
  });
  node.addEventListener("focus", function (ev) {
    if (options.stopProp) ev.stopPropagation();
    if (tipState.target !== node) showTip(node, getSpec(), false);
  });
  node.addEventListener("blur", function () {
    if (tipState.target === node) hideTip();
  });
  node.addEventListener("click", function (ev) {
    if (options.isRootControl && ev.target && ev.target !== node && ev.target.closest && ev.target.closest("[data-seg],a,button")) {
      return;
    }
    var touchLike = ev.detail !== 0 && (tipState.pointerType === "touch" || tipState.pointerType === "pen");
    if (touchLike && activate && !(tipState.target === node && tipState.pinned)) {
      showTip(node, getSpec(), true);
      ev.preventDefault();
      ev.stopPropagation();
      return;
    }
    if (!activate) return;
    if (options.stopProp) ev.stopPropagation();
    hideTip();
    activate(ev);
  });
  if (!native) {
    node.addEventListener("keydown", function (ev) {
      if (options.isRootControl && ev.target !== node) return;
      if ((ev.key === "Enter" || ev.key === " ") && activate) {
        ev.preventDefault();
        if (options.stopProp) ev.stopPropagation();
        hideTip();
        activate(ev);
      }
    });
  }
  return node;
}

/** Hand-drawn closed focus loop hugging an arc segment (visible on keyboard :focus-visible). */
function describeArcFocusLoop(cx, cy, r, startA, endA) {
  var rOut = r + 13.5;
  var rIn = Math.max(12, r - 13.5);
  var span = endA - startA;
  var largeArc = span > 180 ? 1 : 0;
  var oStart = polarToCartesian(cx, cy, rOut, startA);
  var oEnd = polarToCartesian(cx, cy, rOut, endA);
  var iEnd = polarToCartesian(cx, cy, rIn, endA);
  var iStart = polarToCartesian(cx, cy, rIn, startA);
  var capR = ((rOut - rIn) / 2).toFixed(1);
  return [
    "M", oStart.x.toFixed(1), oStart.y.toFixed(1),
    "A", rOut.toFixed(1), rOut.toFixed(1), 0, largeArc, 1, oEnd.x.toFixed(1), oEnd.y.toFixed(1),
    "A", capR, capR, 0, 0, 1, iEnd.x.toFixed(1), iEnd.y.toFixed(1),
    "A", rIn.toFixed(1), rIn.toFixed(1), 0, largeArc, 0, iStart.x.toFixed(1), iStart.y.toFixed(1),
    "A", capR, capR, 0, 0, 1, oStart.x.toFixed(1), oStart.y.toFixed(1),
    "Z"
  ].join(" ");
}

/** Hand-drawn slightly organic closed loop around a rectangular gauge group (for keyboard :focus-visible). */
function describeBoxFocusLoop(x1, y1, x2, y2) {
  var mx = ((x1 + x2) / 2).toFixed(1);
  var my = ((y1 + y2) / 2).toFixed(1);
  var rx = Math.min(12, (x2 - x1) / 3);
  return [
    "M", (x1 + rx).toFixed(1), y1.toFixed(1),
    "Q", mx, (y1 - 2.4).toFixed(1), (x2 - rx).toFixed(1), y1.toFixed(1),
    "Q", (x2 + 2.5).toFixed(1), my, (x2 - rx).toFixed(1), y2.toFixed(1),
    "Q", mx, (y2 + 2.4).toFixed(1), (x1 + rx).toFixed(1), y2.toFixed(1),
    "Q", (x1 - 2.5).toFixed(1), my, (x1 + rx).toFixed(1), y1.toFixed(1),
    "Z"
  ].join(" ");
}

/** An SVG segment: a focusable group with a generous invisible hit area and a drawn focus loop. */
function makeSegment(arcPaths, hitD, hitWidth, label, focusKey, extraClass, focusLoopD) {
  var hit = svgEl("path", { class: "cp-seg__hit", d: hitD, "stroke-width": String(hitWidth) });
  var kids = [hit].concat(arcPaths);
  if (focusLoopD) {
    kids.push(svgEl("path", { class: "cp-seg__focus-loop", d: focusLoopD, "aria-hidden": "true" }));
  }
  return svgEl(
    "g",
    {
      class: "cp-seg" + (extraClass ? " " + extraClass : ""),
      role: "button",
      "aria-label": label,
      "data-seg": "true",
      "data-focus-key": focusKey
    },
    kids
  );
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

function polarToCartesian(cx, cy, r, angleDeg) {
  var rad = ((angleDeg - 90) * Math.PI) / 180;
  return {
    x: cx + r * Math.cos(rad),
    y: cy + r * Math.sin(rad)
  };
}

function describeArc(cx, cy, r, startAngle, endAngle) {
  var start = polarToCartesian(cx, cy, r, startAngle);
  var end = polarToCartesian(cx, cy, r, endAngle);
  var sweep = endAngle - startAngle;
  var largeArc = Math.abs(sweep) > 180 ? 1 : 0;
  var sweepFlag = sweep >= 0 ? 1 : 0;
  return (
    "M " +
    start.x.toFixed(2) +
    " " +
    start.y.toFixed(2) +
    " A " +
    r.toFixed(2) +
    " " +
    r.toFixed(2) +
    " 0 " +
    largeArc +
    " " +
    sweepFlag +
    " " +
    end.x.toFixed(2) +
    " " +
    end.y.toFixed(2)
  );
}

function arcLength(r, sweepDeg) {
  return 2 * Math.PI * r * (Math.abs(sweepDeg) / 360);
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

/** One Atelier drafting sheet in the cockpit: irregular hand-drawn frame, tape/pin/curl decoration, minimal text. */
function makeInstrumentCard(id, cls, ariaLabel, seed, tapeStyle, onJump, headChildren, bodyChildren, opts) {
  var options = opts || {};
  var attrs = {
    id: id,
    className: "cp-inst at-sheet " + cls + (options.curl ? " at-sheet--curled" : ""),
    "aria-label": ariaLabel,
    "data-tip-root": "true"
  };
  if (options.isFocusableCard) {
    attrs.role = "button";
    attrs.tabindex = "0";
    attrs["data-focus-key"] = options.focusKey || id;
  } else {
    attrs.role = "group";
    attrs.onClick = function (ev) {
      var t = ev.target;
      if (t && t.closest && t.closest("[data-seg],[data-tip],a,button,[tabindex],.cp-tip")) return;
      onJump();
    };
  }
  var kids = [
    buildHandFrameSvg(seed, "at-sheet__frame"),
    tapeStyle ? el("span", { className: "at-tape " + tapeStyle, "aria-hidden": "true" }) : null,
    options.pin ? el("span", { className: "at-pin " + options.pin, "aria-hidden": "true" }) : null,
    el("div", { className: "cp-inst__head" }, headChildren),
    el("div", { className: "cp-inst__body" }, bodyChildren)
  ];
  return el("div", attrs, kids);
}

function instTag(meta, text) {
  return el("span", { className: "cp-inst__tag", "data-status": meta.status }, [
    svgIcon(meta.icon, "ob-icon--sm"),
    text ? el("span", { text: text }) : null
  ]);
}

function instLabel(icon, text) {
  return el("span", { className: "cp-inst__label" }, [svgIcon(icon, "cp-inst__label-ic"), el("span", { text: text })]);
}

/** The concrete thing to do about a need: a real link, a jump to the tab, or plain words. */
function makeNeedAction(card, focusKey) {
  var act = card && card.action;
  if (act && act.url) {
    return el("a", {
      className: "ob-btn ob-btn--primary ob-btn--sm cp-act__btn",
      href: act.url,
      target: "_blank",
      rel: "noopener noreferrer",
      "data-focus-key": focusKey
    }, [el("span", { text: act.label }), svgIcon("ob-ic-link", "ob-icon--sm")]);
  }
  if (act && isValidPaneId(act.paneId)) {
    return makeJumpButton(act.paneId, card.lane, focusKey, true, act.label);
  }
  if (card && card.paneId !== null && card.paneId !== undefined && isValidPaneId(card.paneId)) {
    return makeJumpButton(card.paneId, card.lane, focusKey, true, "Answer in Tern");
  }
  return el("p", { className: "cp-act__plain", text: act && act.label ? act.label + " (in the orchestrator session)" : "Answer in the session that asked" });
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

function buildNeedsInstrument() {
  var needs = getNeedsCards();
  var heldCount = getHeld().length;
  var count = needs.cards.length;
  var isLit = needs.reported && count > 0;
  var stateKind = !needs.reported ? "unknown" : isLit ? "lit" : "clear";

  var sig = [needs.reported, count].join(",");
  var shouldAnimate = appState.gauges.needsSig !== sig;
  appState.gauges.needsSig = sig;

  var jump = function () { scrollToTarget(document.getElementById("needs-section")); };
  var jumpToNeed = function (idx) {
    return function () {
      var row = document.getElementById("need-row-" + idx);
      if (row) scrollToTarget(row);
      else jump();
    };
  };

  // Wide, bold double pen-circle with overshoot around giant Fraunces numeral (viewBox 264x176)
  var ringKids = [];
  if (!needs.reported) {
    ringKids.push(
      svgEl("ellipse", {
        class: "at-needs-circle at-needs-circle--dashed",
        cx: "132",
        cy: "88",
        rx: "94",
        ry: "70"
      })
    );
  } else if (count === 0) {
    var calmLoop1 = svgEl("path", {
      class: "at-needs-circle at-needs-circle--calm",
      d: "M 42 72 C 58 14 198 12 222 76 C 236 122 188 162 122 158 C 56 154 28 112 48 60 C 60 36 88 22 118 18"
    });
    var calmTick = svgEl("path", {
      class: "at-needs-tick",
      d: "M 88 92 L 118 122 L 178 56"
    });
    animateSvgStroke(calmLoop1, 560, shouldAnimate);
    animateSvgStroke(calmTick, 148, shouldAnimate);
    ringKids.push(calmLoop1, calmTick);
  } else {
    var litLoop1 = svgEl("path", {
      class: "at-needs-circle at-needs-circle--lit-outer",
      d: "M 36 84 C 46 18 206 10 228 74 C 244 124 192 166 118 160 C 46 154 24 106 44 56 C 64 16 156 12 204 40"
    });
    var litLoop2 = svgEl("path", {
      class: "at-needs-circle at-needs-circle--lit-inner",
      d: "M 48 66 C 84 20 210 26 222 88 C 228 136 172 162 112 154 C 52 146 38 102 60 58"
    });
    animateSvgStroke(litLoop1, 660, shouldAnimate);
    animateSvgStroke(litLoop2, 500, shouldAnimate);
    ringKids.push(litLoop1, litLoop2);
  }

  var ariaSummary = !needs.reported
    ? "Needs you: not reported"
    : count === 0
      ? "Needs you: 0, all clear" + (heldCount > 0 ? ", " + heldCount + " on hold" : "")
      : "Needs you: " + count + (count === 1 ? " decision waiting" : " decisions waiting") + (heldCount > 0 ? ", " + heldCount + " on hold" : "");

  var circleWrap = el("div", { className: "at-needs-emblem at-needs-emblem--" + stateKind, role: "img", "aria-label": ariaSummary }, [
    svgEl("svg", { class: "at-needs-emblem__svg", viewBox: "0 0 264 176", "aria-hidden": "true" }, ringKids),
    count !== 0 || !needs.reported
      ? el("span", { className: "at-needs-emblem__num", text: needs.reported ? String(count) : "—" })
      : null
  ]);

  var bodyNodes = [circleWrap];

  // Bigger hand-drawn push-pins / drawing pins in a loose fan beneath the circle
  if (isLit) {
    var pipCount = Math.min(12, count);
    var pips = [];
    var fanAngles = [-14, 9, -8, 13, -11, 7, -6, 12, -13, 8, -7, 10];
    for (var i = 0; i < pipCount; i++) {
      (function (idx) {
        var c = needs.cards[idx];
        var rot = fanAngles[idx % fanAngles.length];
        var pinSvg = svgEl("svg", { class: "at-need-pin__svg", viewBox: "0 0 28 28", "aria-hidden": "true" }, [
          svgEl("line", { class: "at-need-pin__needle", x1: "14", y1: "16", x2: "8.5", y2: "26" }),
          svgEl("circle", { class: "at-need-pin__shadow", cx: "15.5", cy: "12.5", r: "8.2" }),
          svgEl("circle", { class: "at-need-pin__ring", cx: "14.5", cy: "11", r: "8.2" }),
          svgEl("circle", { class: "at-need-pin__dot", cx: "14.5", cy: "11", r: "4.6" }),
          svgEl("circle", { class: "at-need-pin__shine", cx: "12.2", cy: "8.6", r: "1.9" })
        ]);
        var pip = el("button", {
          type: "button",
          className: "at-need-pin",
          "data-focus-key": "pip-need-" + idx,
          "aria-label": "Decision " + (idx + 1) + " of " + count + ": " + c.question + ". Jump to it",
          style: { "--pin-rot": rot + "deg" }
        }, [pinSvg]);
        attachTip(pip, function () { return needTipSpec(c, idx, count); }, jumpToNeed(idx), { stopProp: true });
        pips.push(pip);
      })(i);
    }
    if (count > 12) {
      var more = el("button", {
        type: "button",
        className: "at-need-pin at-need-pin--more",
        "data-focus-key": "pip-need-more",
        "aria-label": "Plus " + (count - 12) + " more decisions. Open the queue",
        text: "+" + (count - 12)
      });
      attachTip(more, function () {
        return {
          title: (count - 12) + " more decisions",
          status: { word: "Needs you", status: "waiting-you", icon: "ob-ic-waiting-you" },
          list: needs.cards.slice(12, 18).map(function (c) { return c.question; }),
          hint: tapWord() + " to open the queue"
        };
      }, jump, { stopProp: true });
      pips.push(more);
    }
    bodyNodes.push(el("div", { className: "at-need-pins", role: "group", "aria-label": count + " waiting items" }, pips));
  }

  var card = makeInstrumentCard(
    "inst-needs",
    "cp-inst--needs cp-inst--needs-" + stateKind,
    ariaSummary + ". Jump to Needs you section",
    "inst-needs-sheet",
    "at-tape--top",
    jump,
    [instLabel("ob-ic-waiting-you", "Needs")],
    [el("div", { className: "at-needs-stage" }, bodyNodes)],
    {
      isFocusableCard: true,
      focusKey: "inst-needs",
      pin: isLit ? "at-pin--needs" : null,
      curl: true
    }
  );

  attachTip(card, function () {
    if (!needs.reported) {
      return {
        title: "Needs you",
        status: { word: "Not reported", status: "unknown", icon: "ob-ic-unknown" },
        lines: ["The needs-you queue was not reported yet."],
        hint: tapWord() + " to open the section"
      };
    }
    if (count === 0) {
      return {
        title: "Nothing needs you",
        status: { word: "All clear", status: "done", icon: "ob-ic-done" },
        lines: ["No decision, approval or answer is waiting on you right now." + (heldCount > 0 ? " (" + heldCount + " held)" : "")],
        hint: tapWord() + " to open the section"
      };
    }
    var names = needs.cards.slice(0, 6).map(function (c) { return c.question; });
    if (needs.cards.length > 6) names.push("+" + (needs.cards.length - 6) + " more");
    return {
      title: count + (count === 1 ? " decision waits on you" : " decisions wait on you"),
      status: { word: "Needs you", status: "waiting-you", icon: "ob-ic-waiting-you" },
      list: names,
      lines: heldCount > 0 ? [heldCount + " session" + (heldCount === 1 ? "" : "s") + " on hold."] : [],
      hint: tapWord() + " to jump to the queue"
    };
  }, jump, { isRootControl: true });

  return card;
}

/** Real approval URL only — never fabricated when no URL exists. */
function getReleaseApprovalAction(now) {
  if (now && now.waitingOn === "you" && isPlainObject(now.action)) {
    var u = safeHttpUrl(now.action.url);
    if (u) return { url: u, label: cleanStr(now.action.label) || "Approve on GitHub" };
  }
  var runLinks = getReleaseRunActionLinks();
  for (var i = 0; i < runLinks.length; i++) {
    if (runLinks[i].primary && safeHttpUrl(runLinks[i].url)) {
      return { url: safeHttpUrl(runLinks[i].url), label: runLinks[i].label || "Approve on GitHub" };
    }
  }
  return null;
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
    action: mine ? { label: "Approve on GitHub", url: pick.links && pick.links[0] ? safeHttpUrl(pick.links[0].url) : null, paneId: null } : null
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

/**
 * Working drafting compass anchored directly onto the Release ring:
 * - Steel needle leg anchored at ring center (cx, cy) with fine dashed pencil radius line
 * - Graphite pencil leg resting on the ring track at `drawAngle` (end of current / last-done arc)
 * - Equal-leg isosceles triangulation with handle above, clamped cleanly inside the drawing
 */
function buildWorkingCompassGroup(cx, cy, r, drawAngle) {
  var tip = polarToCartesian(cx, cy, r, drawAngle);
  var midX = (cx + tip.x) / 2;
  var midY = (cy + tip.y) / 2;
  var vx = tip.x - cx;
  var vy = tip.y - cy;
  var chord = Math.hypot(vx, vy) || r;
  var ux = vx / chord;
  var uy = vy / chord;
  var p1x = -uy;
  var p1y = ux;
  var p2x = uy;
  var p2y = -ux;
  // Prefer the upward-pointing perpendicular so the handle rises above the ring; tie-break right
  var nx;
  var ny;
  if (Math.abs(p1y - p2y) > 0.25) {
    if (p1y < p2y) {
      nx = p1x;
      ny = p1y;
    } else {
      nx = p2x;
      ny = p2y;
    }
  } else if (p1x >= p2x) {
    nx = p1x;
    ny = p1y;
  } else {
    nx = p2x;
    ny = p2y;
  }
  var alt = 138;
  var hx = Math.max(46, Math.min(364, midX + nx * alt));
  var hy = Math.max(36, Math.min(316, midY + ny * alt));

  var bvx = hx - midX;
  var bvy = hy - midY;
  var bLen = Math.hypot(bvx, bvy) || 1;
  var bux = bvx / bLen;
  var buy = bvy / bLen;
  var hTopX = hx + bux * 24;
  var hTopY = Math.max(10, hy + buy * 24);
  var knurlX = hx + bux * 16;
  var knurlY = Math.max(15, hy + buy * 16);

  var w1x = hx + (cx - hx) * 0.54;
  var w1y = hy + (cy - hy) * 0.54;
  var w2x = hx + (tip.x - hx) * 0.54;
  var w2y = hy + (tip.y - hy) * 0.54;
  var wCtrlX = (w1x + w2x) / 2 - bux * 12;
  var wCtrlY = (w1y + w2y) / 2 - buy * 12;

  var nRibX = hx + (cx - hx) * 0.78;
  var nRibY = hy + (cy - hy) * 0.78;
  var pRibX = hx + (tip.x - hx) * 0.78;
  var pRibY = hy + (tip.y - hy) * 0.78;

  return svgEl("g", { class: "at-compass", "aria-hidden": "true" }, [
    svgEl("line", {
      class: "at-compass__radius",
      x1: cx.toFixed(1),
      y1: cy.toFixed(1),
      x2: tip.x.toFixed(1),
      y2: tip.y.toFixed(1)
    }),
    svgEl("circle", { class: "at-compass__anchor", cx: cx.toFixed(1), cy: cy.toFixed(1), r: "4" }),
    svgEl("line", { class: "at-compass__handle", x1: hx.toFixed(1), y1: hy.toFixed(1), x2: hTopX.toFixed(1), y2: hTopY.toFixed(1) }),
    svgEl("line", {
      class: "at-compass__knurl",
      x1: (knurlX - buy * 5).toFixed(1),
      y1: (knurlY + bux * 5).toFixed(1),
      x2: (knurlX + buy * 5).toFixed(1),
      y2: (knurlY - bux * 5).toFixed(1)
    }),
    svgEl("line", { class: "at-compass__leg", x1: hx.toFixed(1), y1: hy.toFixed(1), x2: cx.toFixed(1), y2: cy.toFixed(1) }),
    svgEl("line", { class: "at-compass__leg-inner", x1: (hx + 2.2).toFixed(1), y1: (hy + 1.5).toFixed(1), x2: nRibX.toFixed(1), y2: nRibY.toFixed(1) }),
    svgEl("line", { class: "at-compass__leg", x1: hx.toFixed(1), y1: hy.toFixed(1), x2: tip.x.toFixed(1), y2: tip.y.toFixed(1) }),
    svgEl("line", { class: "at-compass__leg-inner", x1: (hx - 2.2).toFixed(1), y1: (hy + 1.5).toFixed(1), x2: pRibX.toFixed(1), y2: pRibY.toFixed(1) }),
    svgEl("path", {
      class: "at-compass__wing",
      d: "M " + w1x.toFixed(1) + " " + w1y.toFixed(1) + " Q " + wCtrlX.toFixed(1) + " " + wCtrlY.toFixed(1) + " " + w2x.toFixed(1) + " " + w2y.toFixed(1)
    }),
    svgEl("circle", { class: "at-compass__screw", cx: ((w1x + w2x) / 2 - bux * 6).toFixed(1), cy: ((w1y + w2y) / 2 - buy * 6).toFixed(1), r: "3.8" }),
    svgEl("circle", { class: "at-compass__hinge", cx: hx.toFixed(1), cy: hy.toFixed(1), r: "9.5" }),
    svgEl("circle", { class: "at-compass__pin", cx: hx.toFixed(1), cy: hy.toFixed(1), r: "3.2" }),
    svgEl("circle", { class: "at-compass__lead-halo", cx: tip.x.toFixed(1), cy: tip.y.toFixed(1), r: "7" }),
    svgEl("circle", { class: "at-compass__lead", cx: tip.x.toFixed(1), cy: tip.y.toFixed(1), r: "3.6" })
  ]);
}

function isCompactReleaseViewport() {
  var vw = document.documentElement.clientWidth || window.innerWidth || 1440;
  return vw < 640;
}

function syncReleaseDialViewBox() {
  var svg = document.getElementById("at-release-dial-svg");
  if (!svg) return;
  svg.setAttribute("viewBox", isCompactReleaseViewport() ? "12 24 326 326" : "0 0 620 356");
}

function buildReleaseInstrument() {
  var flow = appState.flow;
  var rel = flow && isPlainObject(flow.release) ? flow.release : null;
  var steps = rel && Array.isArray(rel.steps) ? rel.steps.filter(isPlainObject) : [];
  var relStatusKey = rel && typeof rel.status === "string" ? rel.status : "unknown";
  var relMeta = getReleaseStatusMeta(relStatusKey);
  var shortStatusWord =
    relStatusKey === "ready"
      ? "Needs you"
      : relStatusKey === "blocked"
        ? "Blocked"
        : relStatusKey === "preparing"
          ? "Preparing"
          : relStatusKey === "shipping"
            ? "Shipping"
            : "Empty";

  var doneCount = 0;
  var sigParts = [relStatusKey];
  for (var i = 0; i < steps.length; i++) {
    var st = typeof steps[i].status === "string" ? steps[i].status : "unknown";
    sigParts.push(st);
    if (st === "done") doneCount++;
  }
  var now = rel ? (rel.now === undefined ? deriveReleaseNow(steps) : isPlainObject(rel.now) ? rel.now : null) : null;
  var currentId = now ? cleanStr(now.stepId) : null;
  var approvalAction = getReleaseApprovalAction(now);

  var sig = sigParts.join(",");
  var shouldAnimate = appState.gauges.releaseSig !== sig;
  appState.gauges.releaseSig = sig;

  // ONE unified drawing: viewBox 620x356 (desktop) / 12 24 326 326 (compact)
  // Ring dominates left-centre: cx=175, cy=188, r=120 (~300px diameter on 1440px)
  var cx = 175;
  var cy = 188;
  var r = 120;
  var svgChildren = [
    svgEl("circle", { class: "at-guide-circle", cx: cx, cy: cy, r: "142" }),
    svgEl("circle", { class: "at-guide-circle at-guide-circle--inner", cx: cx, cy: cy, r: "88" }),
    svgEl("line", { class: "at-guide-cross", x1: cx - 12, y1: cy, x2: cx + 12, y2: cy }),
    svgEl("line", { class: "at-guide-cross", x1: cx, y1: cy - 12, x2: cx, y2: cy + 12 })
  ];

  var compassAngle = 62;
  var leaderAngle = 67.5;
  var hasSteps = steps.length > 0;

  if (!hasSteps) {
    svgChildren.push(svgEl("circle", { class: "cp-arc-track--dashed", cx: cx, cy: cy, r: r }));
  } else {
    var n = steps.length;
    var gap = n === 1 ? 0 : Math.min(9, Math.max(5, Math.round(68 / n)));
    var stepSpan = 360 / n;
    var segSweep = Math.max(6, stepSpan - gap);

    // Compass tip rests at end of current or last-done step; leader attaches directly to current step arc
    var currentIdx = -1;
    var lastDoneIdx = -1;
    for (var fi = 0; fi < n; fi++) {
      var fid = cleanStr(steps[fi].id) || "step-" + fi;
      var fst = typeof steps[fi].status === "string" ? steps[fi].status : "unknown";
      if (fst === "done") lastDoneIdx = fi;
      if (currentId && fid === currentId) currentIdx = fi;
    }
    if (currentIdx < 0) {
      for (var fj = 0; fj < n; fj++) {
        var fjst = typeof steps[fj].status === "string" ? steps[fj].status : "unknown";
        if (fjst === "needs-you" || fjst === "blocked" || fjst === "active") {
          currentIdx = fj;
          break;
        }
      }
    }
    var compassIdx = currentIdx >= 0 ? currentIdx : (lastDoneIdx >= 0 ? lastDoneIdx : 0);
    compassAngle = compassIdx * stepSpan + gap / 2 + segSweep;
    var leaderIdx = currentIdx >= 0 ? currentIdx : (lastDoneIdx >= 0 ? lastDoneIdx : 0);
    leaderAngle = leaderIdx * stepSpan + stepSpan / 2;

    for (var t = 0; t < n; t++) {
      var tickAngle = t * stepSpan;
      var tIn = polarToCartesian(cx, cy, r + 10, tickAngle);
      var tOut = polarToCartesian(cx, cy, r + 20, tickAngle);
      svgChildren.push(
        svgEl("line", {
          class: "at-guide-tick",
          x1: tIn.x.toFixed(1),
          y1: tIn.y.toFixed(1),
          x2: tOut.x.toFixed(1),
          y2: tOut.y.toFixed(1)
        })
      );
      var numAngle = t * stepSpan + stepSpan / 2;
      var numPt = polarToCartesian(cx, cy, r + 31, numAngle);
      svgChildren.push(
        svgEl("text", {
          class: "at-step-num",
          x: numPt.x.toFixed(1),
          y: numPt.y.toFixed(1),
          "aria-hidden": "true",
          text: String(t + 1)
        })
      );
    }

    for (var s = 0; s < n; s++) {
      (function (stepObj, s) {
        var status = typeof stepObj.status === "string" ? stepObj.status : "unknown";
        var startA = s * stepSpan + gap / 2;
        var endA = startA + segSweep;
        var effectiveEnd = n === 1 ? 359.5 : endA;
        var midA = (startA + effectiveEnd) / 2;
        var stepId = cleanStr(stepObj.id) || "step-" + s;
        var arcs = [];
        var extras = [];

        if (status === "blocked" && segSweep > 14) {
          var notchHalf = Math.min(6.2, segSweep * 0.18);
          var pLeft = svgEl("path", { class: "cp-arc-seg cp-arc-seg--blocked", d: describeArc(cx, cy, r, startA, midA - notchHalf) });
          var pRight = svgEl("path", { class: "cp-arc-seg cp-arc-seg--blocked", d: describeArc(cx, cy, r, midA + notchHalf, effectiveEnd) });
          animateSvgStroke(pLeft, arcLength(r, midA - notchHalf - startA), shouldAnimate);
          animateSvgStroke(pRight, arcLength(r, effectiveEnd - (midA + notchHalf)), shouldAnimate);
          arcs.push(pLeft, pRight);
          var mp = polarToCartesian(cx, cy, r, midA);
          arcs.push(
            svgEl("line", { class: "cp-arc-notch", x1: (mp.x - 8).toFixed(1), y1: (mp.y - 8).toFixed(1), x2: (mp.x + 8).toFixed(1), y2: (mp.y + 8).toFixed(1) }),
            svgEl("line", { class: "cp-arc-notch", x1: (mp.x + 8).toFixed(1), y1: (mp.y - 8).toFixed(1), x2: (mp.x - 8).toFixed(1), y2: (mp.y + 8).toFixed(1) })
          );
        } else if (status === "queued") {
          var qOuter = svgEl("path", { class: "cp-arc-seg cp-arc-seg--queued", d: describeArc(cx, cy, r + 4.4, startA, effectiveEnd) });
          var qInner = svgEl("path", { class: "cp-arc-seg cp-arc-seg--queued", d: describeArc(cx, cy, r - 4.4, startA, effectiveEnd) });
          arcs.push(qOuter, qInner);
        } else {
          var segClass =
            status === "done"
              ? "cp-arc-seg cp-arc-seg--done"
              : status === "active"
                ? "cp-arc-seg cp-arc-seg--active"
                : status === "needs-you"
                  ? "cp-arc-seg cp-arc-seg--needs-you"
                  : status === "blocked"
                    ? "cp-arc-seg cp-arc-seg--blocked"
                    : "cp-arc-seg cp-arc-seg--unknown";
          var segPath = svgEl("path", { class: segClass, d: describeArc(cx, cy, r, startA, effectiveEnd) });
          if (status !== "unknown") animateSvgStroke(segPath, arcLength(r, effectiveEnd - startA), shouldAnimate);
          arcs.push(segPath);

          if (status === "active") {
            var tip = polarToCartesian(cx, cy, r, effectiveEnd);
            extras.push(
              svgEl("circle", { class: "cp-arc-needle-halo", cx: tip.x.toFixed(1), cy: tip.y.toFixed(1), r: "11" }),
              svgEl("circle", { class: "cp-arc-needle", cx: tip.x.toFixed(1), cy: tip.y.toFixed(1), r: "5.5" })
            );
          } else if (status === "needs-you") {
            var fBase = polarToCartesian(cx, cy, r + 7, midA);
            var fTop = polarToCartesian(cx, cy, r + 27, midA);
            var fMid = polarToCartesian(cx, cy, r + 17, midA);
            var fTip = polarToCartesian(cx, cy, r + 22, midA + 10);
            extras.push(
              svgEl("line", { class: "at-arc-flag__pole", x1: fBase.x.toFixed(1), y1: fBase.y.toFixed(1), x2: fTop.x.toFixed(1), y2: fTop.y.toFixed(1) }),
              svgEl("polygon", { class: "at-arc-flag__pennant", points: fTop.x.toFixed(1) + "," + fTop.y.toFixed(1) + " " + fTip.x.toFixed(1) + "," + fTip.y.toFixed(1) + " " + fMid.x.toFixed(1) + "," + fMid.y.toFixed(1) })
            );
          } else if (status === "done") {
            var dp = polarToCartesian(cx, cy, r - 18, midA);
            extras.push(
              svgEl("path", {
                class: "at-arc-done-tick",
                d: "M " + (dp.x - 4.5).toFixed(1) + " " + (dp.y + 0.5).toFixed(1) + " L " + (dp.x - 0.8).toFixed(1) + " " + (dp.y + 4.2).toFixed(1) + " L " + (dp.x + 5.2).toFixed(1) + " " + (dp.y - 3.6).toFixed(1)
              })
            );
          }
        }

        var meta = getFlowStatusMeta(status);
        var stepLabel = cleanStr(stepObj.label) || "Release step";
        var ownerWord = cleanStr(stepObj.owner);
        var seg = makeSegment(
          arcs.concat(extras),
          describeArc(cx, cy, r, startA, effectiveEnd),
          32,
          "Step " + (s + 1) + " of " + n + ": " + stepLabel + ", " + meta.label + (ownerWord ? ", owner " + ownerWord : "") + ". Open step details",
          "seg-release-" + stepId,
          stepId === currentId ? "cp-seg--current" : "",
          describeArcFocusLoop(cx, cy, r, startA, effectiveEnd)
        );
        attachTip(seg, function () { return releaseStepSpec(stepObj, s, n, rel); }, function () {
          openDrawer("step", stepId, "seg-release-" + stepId);
        });
        svgChildren.push(seg);
      })(steps[s], s);
    }
  }

  // Compass working directly on the ring (center needle -> pencil tip on ring track)
  svgChildren.push(buildWorkingCompassGroup(cx, cy, r, compassAngle));

  // Right-hand unified blueprint zone: construction lines + REAL leader anchored to current step arc + drafting title block
  var fracText = hasSteps ? doneCount + "/" + steps.length : "—";
  var arcAnchor = polarToCartesian(cx, cy, r + 7, leaderAngle);
  var normA = ((leaderAngle % 360) + 360) % 360;
  var tagAnchorX = 398;
  var tagAnchorY;
  var leaderPathD;
  if (normA <= 180) {
    tagAnchorY = Math.max(76, Math.min(198, Math.round(arcAnchor.y)));
    var ctrlX = (arcAnchor.x + tagAnchorX) / 2;
    var ctrlY = (arcAnchor.y + tagAnchorY) / 2 - 12;
    leaderPathD =
      "M " + arcAnchor.x.toFixed(1) + " " + arcAnchor.y.toFixed(1) +
      " Q " + ctrlX.toFixed(1) + " " + ctrlY.toFixed(1) +
      " " + tagAnchorX + " " + tagAnchorY;
  } else {
    var upper = normA >= 270;
    tagAnchorY = upper ? 62 : 204;
    var elbowOut = polarToCartesian(cx, cy, r + 38, leaderAngle);
    var bendX = Math.max(110, Math.min(345, Math.round(elbowOut.x + 56)));
    leaderPathD =
      "M " + arcAnchor.x.toFixed(1) + " " + arcAnchor.y.toFixed(1) +
      " L " + bendX + " " + tagAnchorY +
      " L " + tagAnchorX + " " + tagAnchorY;
  }

  var rightZoneKids = [
    svgEl("line", { class: "at-constr-line", x1: "322", y1: String(cy), x2: "606", y2: String(cy) }),
    svgEl("line", { class: "at-constr-line", x1: "286", y1: "330", x2: "606", y2: "330" }),
    svgEl("line", { class: "at-constr-line", x1: "596", y1: "22", x2: "596", y2: "340" }),
    svgEl("path", { class: "at-constr-arc", d: "M 358 330 A 96 96 0 0 1 464 246" }),
    svgEl("path", { class: "at-constr-crop", d: "M 584 22 H 596 V 34" }),
    svgEl("g", { class: "at-title-block" }, [
      svgEl("path", { class: "at-title-block__box", d: "M 442 252 Q 518 250 596 252 L 595 326 Q 518 328 441 326 Z" }),
      svgEl("line", { class: "at-title-block__rule", x1: "442", y1: "274", x2: "595", y2: "274" }),
      svgEl("line", { class: "at-title-block__rule", x1: "488", y1: "252", x2: "488", y2: "274" }),
      svgEl("line", { class: "at-title-block__rule", x1: "542", y1: "252", x2: "542", y2: "274" }),
      svgEl("circle", { class: "at-title-block__dot", cx: "465", cy: "263", r: "3" }),
      svgEl("line", { class: "at-title-block__rule", x1: "500", y1: "263", x2: "530", y2: "263" }),
      svgEl("line", { class: "at-title-block__rule", x1: "554", y1: "263", x2: "582", y2: "263" }),
      svgEl("text", { class: "at-title-block__num", x: "518.5", y: "301", text: fracText })
    ])
  ];

  if (hasSteps) {
    rightZoneKids.push(
      svgEl("g", { class: "at-leader" }, [
        svgEl("circle", { class: "at-leader__dot", cx: arcAnchor.x.toFixed(1), cy: arcAnchor.y.toFixed(1), r: "4.2" }),
        svgEl("path", { class: "at-leader__line", d: leaderPathD }),
        svgEl("circle", { class: "at-leader__end", cx: String(tagAnchorX), cy: String(tagAnchorY), r: "2.4" })
      ])
    );
  }
  svgChildren.push(svgEl("g", { class: "at-release-right-svg", "aria-hidden": "true" }, rightZoneKids));

  var dialAria = !hasSteps
    ? "Next release: no data"
    : "Next release, " + doneCount + " of " + steps.length + " steps done, status " + shortStatusWord + (now && cleanStr(now.who) ? ", waiting on " + cleanStr(now.who) : "");

  var dialSvg = svgEl("svg", {
    class: "cp-dial__svg",
    id: "at-release-dial-svg",
    viewBox: isCompactReleaseViewport() ? "12 24 326 326" : "0 0 620 356"
  }, svgChildren);

  var centerEl = el("div", { className: "cp-dial__center" }, [
    !hasSteps
      ? el("span", { className: "cp-dial__ratio" }, [el("span", { className: "cp-dial__done cp-dial__done--empty", text: "—" })])
      : el("span", { className: "cp-dial__ratio" }, [
          el("span", { className: "cp-dial__done", text: String(doneCount) }),
          el("span", { className: "cp-dial__total", text: "/" + steps.length })
        ]),
    svgIcon(relMeta.icon, "at-dial__ic")
  ]);

  var waiterWho = now ? (now.waitingOn === "you" ? "You" : cleanStr(now.who) || "Owner") : (hasSteps ? "Done" : "—");
  var waiterStatus = !now
    ? (hasSteps ? "done" : "unknown")
    : now.waitingOn === "you"
      ? "waiting-you"
      : now.waitingOn === "stuck"
        ? "blocked"
        : "waiting-session";
  var waiterIcon = !now
    ? (hasSteps ? "ob-ic-done" : "ob-ic-unknown")
    : now.waitingOn === "you"
      ? "ob-ic-waiting-you"
      : now.waitingOn === "stuck"
        ? "ob-ic-blocked"
        : "ob-ic-owner";

  var jump = function () { scrollToTarget(document.getElementById("release-section")); };

  var ownerTagBtn = el("button", {
    type: "button",
    className: "at-waiter-stamp",
    "data-status": waiterStatus,
    "data-seg": "true",
    "data-focus-key": "inst-release",
    "aria-label": now
      ? "Release waiting on " + waiterWho + (cleanStr(now.step) ? " at " + cleanStr(now.step) : "") + ". Jump to release flow"
      : "Next release: " + shortStatusWord + ". Jump to release flow"
  }, [
    buildHandFrameSvg("release-owner-" + waiterWho, "at-tag__frame"),
    svgIcon(waiterIcon, "ob-icon--sm"),
    el("span", { className: "at-waiter-stamp__who", text: waiterWho })
  ]);

  attachTip(ownerTagBtn, function () {
    if (!now) {
      return {
        title: hasSteps ? "All " + steps.length + " release steps done" : "Next release",
        status: { word: shortStatusWord, status: relMeta.status, icon: relMeta.icon },
        lines: [hasSteps ? "Pipeline complete." : "Release status was not reported yet."],
        hint: tapWord() + " to jump to the release flow"
      };
    }
    var rows = [
      ["Waiting on", now.waitingOn === "you" ? "You" : (cleanStr(now.who) || "No named owner")],
      ["Step", cleanStr(now.step) || "Current step"]
    ];
    var sinceMs = parseIsoMs(now.since);
    if (sinceMs !== null) rows.push(["Since", tipWhen(sinceMs)]);
    if (rel && cleanStr(rel.eta)) rows.push(["ETA", cleanStr(rel.eta)]);
    return {
      title: now.waitingOn === "you" ? "Release needs you now" : "Release waits on " + (cleanStr(now.who) || "owner"),
      status: { word: shortStatusWord, status: relMeta.status, icon: relMeta.icon },
      rows: rows,
      lines: [cleanStr(now.detail)],
      hint: tapWord() + " to jump to the release flow"
    };
  }, jump);

  var overlayKids = [];
  if (hasSteps) overlayKids.push(ownerTagBtn);
  if (approvalAction) {
    overlayKids.push(
      el("a", {
        className: "ob-btn ob-btn--primary ob-btn--sm at-approve-btn",
        href: approvalAction.url,
        target: "_blank",
        rel: "noopener noreferrer",
        "data-focus-key": "release-now-action"
      }, [el("span", { text: approvalAction.label }), svgIcon("ob-ic-link", "ob-icon--sm")])
    );
  }

  var overlayEl = overlayKids.length > 0
    ? el("div", {
        className: "at-release-overlay",
        style: { "--tag-y": ((tagAnchorY / 356) * 100).toFixed(1) + "%" }
      }, overlayKids)
    : null;

  var dialBox = el("div", { className: "cp-dial", role: "group", "aria-label": dialAria, "data-status": relMeta.status }, [
    dialSvg,
    centerEl,
    overlayEl
  ]);

  return makeInstrumentCard(
    "inst-release",
    "cp-inst--release",
    dialAria,
    "inst-release-sheet",
    "at-tape--tr",
    jump,
    [instLabel("ob-ic-sec-release", "Release"), instTag(relMeta, shortStatusWord)],
    [dialBox],
    { curl: true }
  );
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

/** Bold, legible hand-drawn drafting pegs on the Sessions ruler (>= 16px wide heads on desktop). */
function buildSessionPegSvg(x, baselineY, catKey, segCls) {
  var gKids = [];
  if (catKey === "working") {
    gKids.push(
      svgEl("line", { class: "at-peg__stem " + segCls, x1: x.toFixed(1), y1: baselineY, x2: x.toFixed(1), y2: (baselineY - 29).toFixed(1) }),
      svgEl("circle", { class: "at-peg__head-solid " + segCls, cx: x.toFixed(1), cy: (baselineY - 37).toFixed(1), r: "8.2" })
    );
  } else if (catKey === "waitingYou") {
    gKids.push(
      svgEl("line", { class: "at-peg__stem " + segCls, x1: x.toFixed(1), y1: baselineY, x2: x.toFixed(1), y2: (baselineY - 36).toFixed(1) }),
      svgEl("circle", { class: "at-peg__head-ring " + segCls, cx: x.toFixed(1), cy: (baselineY - 45).toFixed(1), r: "9.2" }),
      svgEl("circle", { class: "at-peg__head-solid " + segCls, cx: x.toFixed(1), cy: (baselineY - 45).toFixed(1), r: "4" })
    );
  } else if (catKey === "waitingSession") {
    var ty = baselineY - 33;
    gKids.push(
      svgEl("line", { class: "at-peg__stem " + segCls, x1: x.toFixed(1), y1: baselineY, x2: x.toFixed(1), y2: (ty + 8).toFixed(1) }),
      svgEl("polygon", {
        class: "at-peg__head-ring " + segCls,
        points: x.toFixed(1) + "," + (ty - 8.5).toFixed(1) + " " + (x + 8.5).toFixed(1) + "," + ty.toFixed(1) + " " + x.toFixed(1) + "," + (ty + 8.5).toFixed(1) + " " + (x - 8.5).toFixed(1) + "," + ty.toFixed(1)
      })
    );
  } else if (catKey === "held") {
    gKids.push(
      svgEl("line", { class: "at-peg__stem " + segCls, x1: x.toFixed(1), y1: baselineY, x2: x.toFixed(1), y2: (baselineY - 25).toFixed(1) }),
      svgEl("line", { class: "at-peg__cap " + segCls, x1: (x - 8.5).toFixed(1), y1: (baselineY - 25).toFixed(1), x2: (x + 8.5).toFixed(1), y2: (baselineY - 25).toFixed(1) })
    );
  } else {
    gKids.push(
      svgEl("line", { class: "at-peg__stem at-peg__stem--dashed " + segCls, x1: x.toFixed(1), y1: baselineY, x2: x.toFixed(1), y2: (baselineY - 23).toFixed(1) }),
      svgEl("circle", { class: "at-peg__head-hollow " + segCls, cx: x.toFixed(1), cy: (baselineY - 31).toFixed(1), r: "7.4" })
    );
  }
  return svgEl("g", { class: "at-peg" }, gKids);
}

function buildSessionsInstrument() {
  var s = computeSessionsBreakdown();
  var categories = SESSION_CATEGORIES.map(function (c) {
    return { key: c.key, label: c.label, count: s[c.count], status: c.status, icon: c.icon, segCls: c.segCls, cat: c };
  });

  var sig = [s.reported, s.working, s.waitingYou, s.waitingSession, s.held, s.other].join(",");
  var shouldAnimate = appState.gauges.sessionsSig !== sig;
  appState.gauges.sessionsSig = sig;

  // Tight bold drafting ruler (viewBox 340x86) so pegs are >= 16px wide on desktop with zero wasted gap
  var xStart = 18;
  var xEnd = 322;
  var spanW = xEnd - xStart;
  var baseY = 66;
  var svgChildren = [];
  var filter = appState.sessionFilter;

  svgChildren.push(
    svgEl("line", { class: "at-ruler__cap", x1: xStart, y1: baseY - 11, x2: xStart, y2: baseY + 13 }),
    svgEl("line", { class: "at-ruler__cap", x1: xEnd, y1: baseY - 11, x2: xEnd, y2: baseY + 13 })
  );

  if (!s.reported || s.total === 0) {
    svgChildren.push(
      svgEl("line", { class: "at-ruler__base at-ruler__base--dashed", x1: xStart, y1: baseY, x2: xEnd, y2: baseY })
    );
    for (var et = 0; et <= 8; et++) {
      var ex = xStart + (et / 8) * spanW;
      svgChildren.push(svgEl("line", { class: "at-ruler__tick", x1: ex.toFixed(1), y1: baseY, x2: ex.toFixed(1), y2: baseY + (et % 2 === 0 ? 10 : 6) }));
    }
  } else {
    svgChildren.push(
      svgEl("path", { class: "at-ruler__base", d: "M " + xStart + " " + baseY + " Q 170 " + (baseY - 1.8) + " " + xEnd + " " + baseY })
    );

    var activeCats = categories.filter(function (c) { return c.count > 0; });
    var totalSlots = s.total;
    var slotW = spanW / Math.max(1, totalSlots);

    for (var tk = 0; tk <= totalSlots; tk++) {
      var tx = xStart + tk * slotW;
      svgChildren.push(
        svgEl("line", { class: "at-ruler__tick", x1: tx.toFixed(1), y1: baseY, x2: tx.toFixed(1), y2: baseY + (tk === 0 || tk === totalSlots ? 11 : 7) })
      );
    }

    var slotIdx = 0;
    for (var i = 0; i < activeCats.length; i++) {
      var cat = activeCats[i];
      var gStart = xStart + slotIdx * slotW + 3;
      var gEnd = xStart + (slotIdx + cat.count) * slotW - 3;
      if (gEnd < gStart + 8) gEnd = gStart + 8;
      var groupNodes = [];

      var spanPath = svgEl("path", {
        class: "cp-sess-seg " + cat.segCls,
        d: "M " + gStart.toFixed(1) + " " + baseY + " L " + gEnd.toFixed(1) + " " + baseY
      });
      animateSvgStroke(spanPath, Math.max(4, gEnd - gStart), shouldAnimate);
      groupNodes.push(spanPath);

      var visualPegs = Math.min(cat.count, 7);
      for (var p = 0; p < visualPegs; p++) {
        var px = xStart + (slotIdx + ((p + 0.5) * cat.count) / visualPegs) * slotW;
        groupNodes.push(buildSessionPegSvg(px, baseY, cat.key, cat.segCls));
      }

      var hitD = "M " + (gStart - 4).toFixed(1) + " " + (baseY - 22) + " L " + (gEnd + 4).toFixed(1) + " " + (baseY - 22);
      var seg = makeSegment(
        groupNodes,
        hitD,
        64,
        cat.label + ": " + cat.count + (cat.count === 1 ? " session" : " sessions") + ". Filter the lanes to this category",
        "seg-sessions-" + cat.key,
        filter === cat.key ? "cp-seg--selected" : "",
        describeBoxFocusLoop(gStart - 8, 6, gEnd + 8, baseY + 12)
      );
      seg.setAttribute("aria-pressed", filter === cat.key ? "true" : "false");
      (function (c) {
        attachTip(seg, function () { return sessionTipSpec(c.cat, s); }, function () { setSessionFilter(c.key, true); });
      })(cat);
      svgChildren.push(seg);
      slotIdx += cat.count;
    }
  }

  var legendItems = [];
  var ariaParts = [];
  for (var k = 0; k < categories.length; k++) {
    var c = categories[k];
    if (c.count <= 0) continue;
    ariaParts.push(c.count + " " + c.label.toLowerCase());
    var btn = el("button", {
      type: "button",
      className: "cp-sess-legend__btn",
      "aria-pressed": filter === c.key ? "true" : "false",
      "aria-label": c.label + ": " + c.count + ". Filter the lanes to this category",
      "data-focus-key": "legend-sessions-" + c.key,
      "data-seg": "legend"
    }, [
      svgIcon(c.icon, "cp-sess-legend__ic"),
      el("span", { className: "cp-sess-legend__val", text: String(c.count) })
    ]);
    (function (cc) {
      attachTip(btn, function () { return sessionTipSpec(cc.cat, s); }, function () { setSessionFilter(cc.key, true); });
    })(c);
    legendItems.push(el("li", { className: "cp-sess-legend__item", "data-status": c.status, "data-selected": filter === c.key ? "true" : null }, [btn]));
  }

  var semiAria = !s.reported
    ? "Sessions: not reported"
    : s.total === 0
      ? "Sessions: 0 active"
      : "Sessions: " + s.total + " total, " + ariaParts.join(", ");

  // Place bold ratio right in the header beside "Sessions" so zero wasted gap sits above the pegs
  var headRatio = el("span", { className: "at-sess-ratio", "aria-hidden": "true" }, [
    el("span", { className: "at-sess-ratio__num", text: s.reported ? String(s.working) : "—" }),
    s.reported ? el("span", { className: "at-sess-ratio__tot", text: "/" + s.total }) : null
  ]);

  var rulerBox = el("div", { className: "at-ruler", role: "group", "aria-label": semiAria }, [
    svgEl("svg", { class: "at-ruler__svg", viewBox: "0 0 340 86" }, svgChildren)
  ]);

  return makeInstrumentCard(
    "inst-sessions",
    "cp-inst--sessions",
    semiAria,
    "inst-sessions-sheet",
    "at-tape--tl",
    function () { setSessionFilter(null, true); },
    [instLabel("ob-ic-fold-sessions", "Sessions"), headRatio],
    [rulerBox, legendItems.length > 0 ? el("ul", { className: "cp-sess-legend" }, legendItems) : null]
  );
}

/** Tiny drawn circular tick/ring per usage window: filled arc = remaining %, dashed hollow = unknown. */
function buildWindowDotSvg(win) {
  var kids = [];
  if (win.pct === null || win.status === "unknown") {
    kids.push(svgEl("circle", { class: "at-win-dot__dashed", cx: "8", cy: "8", r: "5.2" }));
  } else {
    var clamped = Math.max(0, Math.min(100, win.pct));
    kids.push(svgEl("circle", { class: "at-win-dot__ring", cx: "8", cy: "8", r: "5.2" }));
    if (clamped >= 98) {
      kids.push(svgEl("circle", { class: "at-win-dot__fill", cx: "8", cy: "8", r: "5.2" }));
    } else if (clamped > 2) {
      var sweep = (clamped / 100) * 360;
      var endPt = polarToCartesian(8, 8, 5.2, sweep);
      var largeArc = sweep > 180 ? 1 : 0;
      var d = "M 8 8 L 8 2.8 A 5.2 5.2 0 " + largeArc + " 1 " + endPt.x.toFixed(2) + " " + endPt.y.toFixed(2) + " Z";
      kids.push(svgEl("path", { class: "at-win-dot__fill", d: d }));
    }
  }
  return svgEl("svg", { class: "at-win-dot__svg", viewBox: "0 0 16 16", "aria-hidden": "true" }, kids);
}

/** Bold 0–180 degree drafting protractor with 0 / 50 / 100 numerals and needle crossing the scale (viewBox 184x118). */
function buildProtractorSvg(item, meterAttrs, shouldAnimate) {
  var cx = 92;
  var cy = 96;
  var rOuter = 64;
  var rInner = 37;
  var children = [];
  var isUnknown = item.pct === null;

  children.push(
    svgEl("line", { class: "at-prot__base" + (isUnknown ? " at-prot__base--dashed" : ""), x1: "18", y1: String(cy), x2: "166", y2: String(cy) }),
    svgEl("path", { class: "at-prot__guide", d: describeArc(cx, cy, rInner, -90, 90) }),
    svgEl("path", {
      class: isUnknown ? "at-prot__track at-prot__track--dashed" : "at-prot__track",
      d: describeArc(cx, cy, rOuter, -90, 90)
    })
  );

  // Tick marks at 25% intervals (0, 25, 50, 75, 100) + minor 12.5% ticks
  for (var t = 0; t <= 8; t++) {
    var ang = -90 + t * 22.5;
    var major = t % 2 === 0;
    var pIn = polarToCartesian(cx, cy, major ? rOuter - 9 : rOuter - 5, ang);
    var pOut = polarToCartesian(cx, cy, major ? rOuter + 6 : rOuter + 3, ang);
    children.push(
      svgEl("line", {
        class: major ? "at-prot__tick at-prot__tick--major" : "at-prot__tick",
        x1: pIn.x.toFixed(1),
        y1: pIn.y.toFixed(1),
        x2: pOut.x.toFixed(1),
        y2: pOut.y.toFixed(1)
      })
    );
  }

  // Drafting numerals: 0, 50, 100 (SVG 15px => >= 13.3px even at 390px phone)
  children.push(
    svgEl("text", { class: "at-prot__num", x: "14", y: "112", "text-anchor": "start", "aria-hidden": "true", text: "0" }),
    svgEl("text", { class: "at-prot__num", x: String(cx), y: "15", "text-anchor": "middle", "aria-hidden": "true", text: "50" }),
    svgEl("text", { class: "at-prot__num", x: "170", y: "112", "text-anchor": "end", "aria-hidden": "true", text: "100" })
  );

  if (!isUnknown) {
    var clamped = Math.max(0, Math.min(100, item.pct));
    var endDeg = -90 + (clamped / 100) * 180;
    if (clamped > 0) {
      var fillPath = svgEl("path", {
        class: "at-prot__fill",
        d: describeArc(cx, cy, rOuter, -90, endDeg)
      });
      animateSvgStroke(fillPath, arcLength(rOuter, endDeg + 90), shouldAnimate);
      children.push(fillPath);
    }
    // Hand-drawn pencil needle whose tip clearly crosses the outer scale arc (rOuter + 11)
    var tip = polarToCartesian(cx, cy, rOuter + 11, endDeg);
    var tail = polarToCartesian(cx, cy, 10, endDeg + 180);
    children.push(
      svgEl("line", {
        class: "at-prot__needle",
        x1: tail.x.toFixed(1),
        y1: tail.y.toFixed(1),
        x2: tip.x.toFixed(1),
        y2: tip.y.toFixed(1)
      }),
      svgEl("circle", { class: "at-prot__needle-tip", cx: tip.x.toFixed(1), cy: tip.y.toFixed(1), r: "2.3" }),
      svgEl("circle", { class: "at-prot__pivot", cx: String(cx), cy: String(cy), r: "5.2" })
    );
  } else {
    children.push(
      svgEl("line", { class: "at-prot__needle at-prot__needle--dashed", x1: String(cx), y1: String(cy), x2: String(cx), y2: String(cy - 54) }),
      svgEl("circle", { class: "at-prot__pivot at-prot__pivot--hollow", cx: String(cx), cy: String(cy), r: "5.2" })
    );
  }

  if (item.status === "stale" || item.status === "blocked") {
    children.push(
      svgEl("g", { class: "at-prot__warn", "aria-hidden": "true" }, [
        svgEl("path", { class: "at-prot__warn-tri", d: "M 162 10 L 175 31 H 149 Z" }),
        svgEl("line", { class: "at-prot__warn-bang", x1: "162", y1: "17.5", x2: "162", y2: "24" }),
        svgEl("circle", { class: "at-prot__warn-dot", cx: "162", cy: "27.6", r: "1.3" })
      ])
    );
  }

  // Hand-drawn focus loop around protractor (lights up on keyboard :focus-visible)
  children.push(
    svgEl("path", {
      class: "at-prot__focus-loop",
      d: "M 12 103 C 10 38 46 6 92 6 C 138 6 174 38 172 103 Q 92 110 12 103 Z",
      "aria-hidden": "true"
    })
  );

  var attrs = { class: "at-prot__svg", viewBox: "0 0 184 118" };
  var keys = Object.keys(meterAttrs || {});
  for (var j = 0; j < keys.length; j++) attrs[keys[j]] = meterAttrs[keys[j]];
  return svgEl("svg", attrs, children);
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

function buildCapacityInstrument() {
  var u = appState.usage;
  var summaries = computeProviderCapacitySummaries();
  var bodyNodes = [];
  var tagMeta = { status: "unknown", icon: "ob-ic-unknown", label: "—" };
  var ariaSummary = "Capacity: loading";

  var buildEmptyProtractor = function (labelText) {
    var emptySvg = buildProtractorSvg(
      { name: "Capacity", pct: null, status: "unknown" },
      { role: "img", "aria-label": labelText },
      false
    );
    return el("div", { className: "at-cap-empty" }, [emptySvg]);
  };

  if (!appState.served && !u.data) {
    tagMeta = { status: "unknown", icon: "ob-ic-unknown", label: "Offline" };
    ariaSummary = "Capacity: unavailable offline";
    bodyNodes.push(buildEmptyProtractor(ariaSummary));
  } else if (u.inflight && !u.data) {
    tagMeta = { status: "working", icon: "ob-ic-working", label: "…" };
    ariaSummary = "Capacity: loading";
    bodyNodes.push(
      el("div", { className: "at-cap-grid at-cap-grid--loading", "aria-busy": "true" }, [
        buildEmptyProtractor("Loading"),
        buildEmptyProtractor("Loading"),
        buildEmptyProtractor("Loading")
      ])
    );
  } else if (u.error && !u.data) {
    tagMeta = { status: "unknown", icon: "ob-ic-unknown", label: "—" };
    ariaSummary = "Capacity: unavailable";
    bodyNodes.push(buildEmptyProtractor(ariaSummary));
  } else if (!summaries || summaries.length === 0) {
    tagMeta = { status: "unknown", icon: "ob-ic-unknown", label: "—" };
    ariaSummary = "Capacity: not reported";
    bodyNodes.push(buildEmptyProtractor(ariaSummary));
  } else {
    var lowestPct = null;
    var worstStatus = "done";
    var rankMap = { blocked: 3, stale: 2, unknown: 1, done: 0 };
    var cards = [];
    var parts = [];
    var sigParts = [];

    for (var sIdx = 0; sIdx < summaries.length; sIdx++) {
      sigParts.push(summaries[sIdx].name + ":" + String(summaries[sIdx].pct) + ":" + summaries[sIdx].status);
    }
    var capSig = sigParts.join("|");
    var shouldAnimate = appState.gauges.capSig !== capSig;
    appState.gauges.capSig = capSig;

    for (var i = 0; i < summaries.length; i++) {
      var item = summaries[i];
      if (item.pct !== null) {
        if (lowestPct === null || item.pct < lowestPct) lowestPct = item.pct;
        if ((rankMap[item.status] || 0) > (rankMap[worstStatus] || 0)) worstStatus = item.status;
      }
      parts.push(item.name + " " + item.valText + " (" + item.badgeText + ")" + (item.accountsNote ? ", " + item.accountsNote : ""));

      var meterAttrs = { role: "meter" };
      meterAttrs["aria-label"] = item.name + " capacity, " + item.valText + ", " + item.badgeText + (item.accountsNote ? ", " + item.accountsNote : "");
      meterAttrs["aria-valuemin"] = "0";
      meterAttrs["aria-valuemax"] = "100";
      if (item.pct !== null) {
        meterAttrs["aria-valuenow"] = String(item.pct);
        meterAttrs["aria-valuetext"] = item.valText;
      } else {
        meterAttrs["aria-valuetext"] = item.badgeText;
      }
      meterAttrs.tabindex = "0";
      meterAttrs["data-seg"] = "true";
      meterAttrs["data-focus-key"] = "cap-bar-" + i;
      var protSvg = buildProtractorSvg(item, meterAttrs, shouldAnimate);
      (function (it) {
        attachTip(protSvg, function () { return capProviderSpec(it); }, function () { openCapacitySection(); });
      })(item);

      // Meaningful per-window filled/hollow pie dots (each dot shows that window's exact remaining %)
      var winBeads = [];
      var best = item.accounts && item.accounts[item.bestIdx] ? item.accounts[item.bestIdx] : null;
      if (best) {
        for (var w = 0; w < best.windows.length; w++) {
          (function (win, accLabel, it) {
            var bead = el("button", {
              type: "button",
              className: "at-cap-bead",
              "data-status": win.status,
              "data-seg": "true",
              "data-focus-key": "cap-win-" + it.name + "-" + win.label,
              "aria-label": it.name + " " + accLabel + ", " + win.label + ": " + (win.pct !== null ? win.pct + "% remaining" : win.text) + (win.resetMs !== null && win.resetMs !== undefined ? ", resets " + fmtParisShortAbs(win.resetMs) + " Paris" : "")
            }, [buildWindowDotSvg(win)]);
            attachTip(bead, function () { return capWindowSpec(it.name, accLabel, win); }, function () { openCapacitySection(); });
            winBeads.push(bead);
          })(best.windows[w], best.label, item);
        }
      }

      var shortProv = item.name.split(/\s+/)[0] || item.name;
      var pctDisplay = item.pct !== null ? item.pct + "%" : "—";
      var headReadout = [
        el("span", { className: "at-prot-card__pct", text: pctDisplay }),
        item.status === "stale" || item.status === "blocked" ? svgIcon(item.badgeIcon, "ob-icon--sm at-prot-card__warn-ic") : null
      ];

      cards.push(
        el("div", { className: "at-prot-card", role: "group", "aria-label": item.name, "data-status": item.status }, [
          protSvg,
          el("div", { className: "at-prot-card__meta" }, [
            el("div", { className: "at-prot-card__readout" }, headReadout),
            el("span", { className: "at-prot-card__name", text: shortProv }),
            winBeads.length > 0 ? el("div", { className: "at-cap-beads" }, winBeads) : null
          ])
        ])
      );
    }

    if (lowestPct !== null) {
      var minLabel = lowestPct + "%";
      tagMeta =
        worstStatus === "blocked"
          ? { status: "blocked", icon: "ob-ic-blocked", label: minLabel }
          : worstStatus === "stale"
            ? { status: "stale", icon: "ob-ic-stale", label: minLabel }
            : { status: "done", icon: "ob-ic-done", label: minLabel };
    } else {
      for (var j = 0; j < summaries.length; j++) {
        if ((rankMap[summaries[j].status] || 0) > (rankMap[worstStatus] || 0)) worstStatus = summaries[j].status;
      }
      if (worstStatus === "stale") tagMeta = { status: "stale", icon: "ob-ic-stale", label: "Stale" };
    }
    ariaSummary = "Capacity: " + parts.join(", ");
    bodyNodes.push(el("div", { className: "at-cap-grid" }, cards));
  }

  return makeInstrumentCard(
    "inst-capacity",
    "cp-inst--capacity",
    ariaSummary,
    "inst-capacity-sheet",
    "at-tape--tr",
    function () { openCapacitySection(); },
    [instLabel("ob-ic-fold-capacity", "Capacity"), instTag(tagMeta, tagMeta.label)],
    bodyNodes
  );
}

function renderInstruments() {
  var host = document.getElementById("instruments");
  if (!host) return;
  hideTip();
  clearNode(host);
  host.appendChild(buildNeedsInstrument());
  host.appendChild(buildReleaseInstrument());
  host.appendChild(buildSessionsInstrument());
  host.appendChild(buildCapacityInstrument());
}

function renderCapacityInstrument() {
  var host = document.getElementById("instruments");
  if (!host) return;
  var existing = document.getElementById("inst-capacity");
  var active = document.activeElement;
  var focusKey = existing && active && existing.contains(active) && active.getAttribute ? active.getAttribute("data-focus-key") : null;
  if (existing && existing.contains(tipState.target)) hideTip();
  var nextCard = buildCapacityInstrument();
  if (existing && existing.parentNode === host) {
    host.replaceChild(nextCard, existing);
  } else {
    host.appendChild(nextCard);
  }
  if (focusKey) {
    var again = findByFocusKey(focusKey);
    if (again && typeof again.focus === "function") again.focus({ preventScroll: true });
  }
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

    var needTilt = (((hashStr("need-rot-" + card.id) % 9) - 4) * 0.08).toFixed(2) + "deg";
    list.appendChild(
      el(
        "li",
        {
          className: "syn-need-row at-notebook-card",
          id: "need-row-" + c,
          tabindex: "-1",
          "data-status": "waiting-you",
          "data-need-lane": card.lane ? card.lane.toLowerCase() : null,
          style: { "--card-rot": needTilt }
        },
        [
          buildHandFrameSvg("need-card-" + card.id, "at-card__frame"),
          makeDrawnPinSvg(),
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

/** Hand-drawn station circle with overshoot (release flow) or sketched block (goal mini-pipeline). */
function buildStationNodeSvg(status, kind) {
  if (kind === "goal") {
    var bk = [];
    if (status === "done") {
      bk.push(
        svgEl("path", { class: "at-gblock__fill", d: "M 5 7 Q 18 5 31 7.2 L 30.2 21.8 Q 18 23.5 5.4 21.5 Z" }),
        svgEl("path", { class: "at-gblock__tick", d: "M 12.5 14.5 L 16.5 18.2 L 24 10.5" })
      );
    } else if (status === "blocked") {
      bk.push(
        svgEl("path", { class: "at-gblock__outline at-gblock__outline--blocked", d: "M 4.5 6.5 Q 18 5 31.5 6.8 L 31 22 Q 18 23.5 5 22 Z" }),
        svgEl("line", { class: "at-gblock__cross", x1: "11", y1: "9.5", x2: "25", y2: "19.5" }),
        svgEl("line", { class: "at-gblock__cross", x1: "25", y1: "9.5", x2: "11", y2: "19.5" })
      );
    } else if (status === "waiting-you") {
      bk.push(
        svgEl("path", { class: "at-gblock__outline at-gblock__outline--you", d: "M 4.5 6.5 Q 18 5 31.5 6.8 L 31 22 Q 18 23.5 5 22 Z" }),
        svgEl("circle", { class: "at-gblock__dot", cx: "18", cy: "14.5", r: "4.2" })
      );
    } else if (status === "working") {
      bk.push(
        svgEl("path", { class: "at-gblock__outline at-gblock__outline--active", d: "M 4.5 6.5 Q 18 5 31.5 6.8 L 31 22 Q 18 23.5 5 22 Z" }),
        svgEl("circle", { class: "at-gblock__dot", cx: "18", cy: "14.5", r: "3.5" })
      );
    } else if (status === "unknown") {
      bk.push(
        svgEl("path", { class: "at-gblock__outline at-gblock__outline--dashed", d: "M 5 7 Q 18 5.5 31 7 L 30.5 21.8 Q 18 23 5.2 21.8 Z" })
      );
    } else {
      bk.push(
        svgEl("path", { class: "at-gblock__outline", d: "M 5 7 Q 18 5.5 31 7 L 30.5 21.8 Q 18 23 5.2 21.8 Z" })
      );
    }
    return svgEl("svg", { class: "at-gblock__svg", viewBox: "0 0 36 28", "aria-hidden": "true" }, bk);
  }

  // Release flow: double-stroked hand-drawn circle with overshoot (+ bold drawn red cross when blocked)
  var rk = [
    svgEl("path", {
      class: "at-rnode__ring" + (status === "parked" || status === "unknown" ? " at-rnode__ring--dashed" : ""),
      d: "M 6 19 C 7 6 31 5 34 18 C 36 29 26 36 16 35 C 6 34 3 24 8 13 C 11 8 17 5 24 6"
    })
  ];
  if (status === "blocked") {
    rk.push(
      svgEl("line", { class: "at-rnode__cross", x1: "11", y1: "11", x2: "29", y2: "29" }),
      svgEl("line", { class: "at-rnode__cross", x1: "29", y1: "11", x2: "11", y2: "29" })
    );
  }
  return svgEl("svg", { class: "at-rnode__svg", viewBox: "0 0 40 40", "aria-hidden": "true" }, rk);
}

function makeDrawnPointerSvg() {
  return svgEl("svg", { class: "at-owner-point", viewBox: "0 0 22 14", "aria-hidden": "true" }, [
    svgEl("path", { d: "M 2 7 Q 10 5.5 18 7.2" }),
    svgEl("path", { d: "M 13.5 3.5 L 18.5 7.2 L 13.2 10.8" })
  ]);
}

function renderLine(stations, opts) {
  var options = opts || {};
  var rawList = Array.isArray(stations) ? stations.filter(isPlainObject) : [];
  var count = rawList.length;
  var kind = options.kind === "goal" ? "goal" : "release";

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

  // Compact sketched mini-pipeline for Goals: drawn blocks/dots, stage names in hover/focus/tap annotations
  if (kind === "goal") {
    var gList = el("ol", { className: "at-goal-pipe__list", "data-tip-root": "true" });
    for (var gi = 0; gi < count; gi++) {
      (function (stObj, idx) {
        var rawSt = typeof stObj.status === "string" ? stObj.status : "unknown";
        var stMeta = getFlowStatusMeta(rawSt);
        var stLabel = cleanStr(stObj.label) || "Not reported";
        if (count > 1 && idx === count - 1 && stLabel === cleanStr(options.lineLabel)) stLabel = "Goal reached";
        var stOwner = cleanStr(stObj.owner);
        var stSinceMs = parseIsoMs(stObj.since);
        var stId = (options.goalId || "goal") + "::" + idx;
        var stFk = "stage-" + (options.goalId || "goal") + "-" + idx;
        var isCur = idx === firstNotDoneIdx;
        var ariaText = "Stage " + (idx + 1) + " of " + count + ": " + stLabel + ", " + stMeta.label + (stOwner ? ", owner " + stOwner : "");

        var btn = el(
          "button",
          {
            type: "button",
            className: "at-goal-pipe__btn",
            "data-status": stMeta.status,
            "data-current": isCur ? "true" : null,
            "data-focus-key": stFk,
            "aria-label": ariaText
          },
          [
            buildStationNodeSvg(stMeta.status, "goal"),
            el("span", { className: "ob-sr-only", text: stLabel + " (" + stMeta.label + ")" })
          ]
        );

        attachTip(
          btn,
          function () {
            var rows = [["Stage", (idx + 1) + " of " + count]];
            if (stOwner) rows.push(["Owner", stOwner]);
            if (stSinceMs !== null) rows.push(["Since", tipWhen(stSinceMs)]);
            return {
              title: stLabel,
              status: { word: stMeta.label, status: stMeta.status, icon: stMeta.icon },
              rows: rows,
              lines: [cleanStr(stObj.detail)],
              hint: tapWord() + " to open stage details"
            };
          },
          function () { openDrawer("stage", stId, stFk); }
        );

        var leftS = idx === 0 ? "none" : (firstNotDoneIdx === -1 || idx <= firstNotDoneIdx) ? "travelled" : "ahead";
        var rightS = idx === count - 1 ? "none" : (firstNotDoneIdx === -1 || idx < firstNotDoneIdx) ? "travelled" : "ahead";

        gList.appendChild(
          el("li", {
            className: "at-goal-pipe__item",
            "data-status": stMeta.status,
            "data-left-seg": leftS,
            "data-right-seg": rightS
          }, [btn])
        );
      })(rawList[gi], gi);
    }
    return el("div", {
      className: "syn-line at-goal-pipe",
      "data-kind": "goal",
      "data-line-status": lineStatus,
      role: "group",
      "aria-label": options.lineLabel ? options.lineLabel + " stages" : "Goal stages"
    }, [gList]);
  }

  var colsLg = count <= 8 ? Math.max(1, count) : Math.ceil(count / 2);
  var colsMd = count <= 4 ? Math.max(1, count) : Math.ceil(count / 2);
  var wrapLg = count > colsLg;
  var wrapMd = count > colsMd;

  var list = el("ol", {
    className: "syn-line__list",
    style: {
      "--line-cols-lg": String(colsLg),
      "--line-cols-md": String(colsMd)
    }
  });

  for (var i = 0; i < count; i++) {
    var step = rawList[i];
    var rawStatus = typeof step.status === "string" ? step.status : "unknown";
    var meta = getFlowStatusMeta(rawStatus);
    var label = cleanStr(step.label) || "Not reported";
    var owner = cleanStr(step.owner);
    var isCurrent = i === firstNotDoneIdx;

    var leftSeg = i === 0
      ? "none"
      : (firstNotDoneIdx === -1 || i <= firstNotDoneIdx)
        ? "travelled"
        : "ahead";
    var rightSeg = i === count - 1
      ? "none"
      : (firstNotDoneIdx === -1 || i < firstNotDoneIdx)
        ? "travelled"
        : "ahead";

    var stepId = cleanStr(step.id) || "step-" + i;
    var focusKey = "step-" + stepId;

    var sinceMs = parseIsoMs(step.since);
    var ariaParts = [label, meta.label];
    if (owner) ariaParts.push("owner " + owner);
    var ariaLabel = ariaParts.join(", ");

    var nodeTitle = label + " — " + meta.label + (owner ? " (" + owner + ")" : "");
    if (sinceMs !== null) {
      nodeTitle += " (" + fmtParisAbs(sinceMs) + ", " + fmtAgePhrase(Math.max(0, getClockNowMs() - sinceMs), "", " ago") + ")";
    }

    var bodyParts = [
      el("span", { className: "syn-station__label", text: label }),
      makePill(meta, true)
    ];
    if (owner) {
      bodyParts.push(
        el("span", { className: "ob-lane at-owner-tag" + (isCurrent ? " at-owner-tag--current" : "") }, [
          isCurrent ? makeDrawnPointerSvg() : null,
          el("span", { text: owner })
        ])
      );
    }
    var showAge = !(options.hideDoneAge && rawStatus === "done");
    if (showAge) {
      var sinceNode = makeTimeEl(step.since, {
        focusable: false,
        align: i === count - 1 ? "end" : i === 0 ? "start" : null
      });
      if (sinceNode) bodyParts.push(sinceNode);
    }

    var nodeChildren = [buildStationNodeSvg(meta.status, "release")];
    if (meta.status !== "blocked") {
      nodeChildren.push(svgIcon(meta.icon, "syn-station__glyph"));
    }

    var btn = el(
      "button",
      {
        type: "button",
        className: "syn-station__btn",
        "data-status": meta.status,
        "data-focus-key": focusKey,
        "aria-label": ariaLabel,
        title: nodeTitle,
        onClick: (function (argId, fk) {
          return function () { openDrawer("step", argId, fk); };
        })(stepId, focusKey)
      },
      [
        el(
          "span",
          {
            className: "syn-station__node",
            "data-status": meta.status,
            "data-current": isCurrent ? "true" : null,
            "aria-hidden": "true"
          },
          nodeChildren
        ),
        el("span", { className: "syn-station__body" }, bodyParts)
      ]
    );

    var isMdRowEnd = wrapMd && i === colsMd - 1;
    var isMdRowStart = wrapMd && i === colsMd;
    var isLgRowEnd = wrapLg && i === colsLg - 1;
    var isLgRowStart = wrapLg && i === colsLg;

    var liChildren = [btn];
    if (i < count - 1) {
      liChildren.push(
        svgEl("svg", { class: "at-route-arrow", viewBox: "0 0 14 14", "aria-hidden": "true" }, [
          svgEl("path", { d: "M 4 3 L 10 7 L 4 11" })
        ])
      );
    }
    if (isMdRowStart || isLgRowStart) {
      liChildren.push(el("span", { className: "syn-station__bridge", "aria-hidden": "true" }));
    }

    list.appendChild(
      el(
        "li",
        {
          className: "syn-station",
          "data-status": meta.status,
          "data-left-seg": leftSeg,
          "data-right-seg": rightSeg,
          "data-md-row-end": isMdRowEnd ? "true" : null,
          "data-md-row-start": isMdRowStart ? "true" : null,
          "data-lg-row-end": isLgRowEnd ? "true" : null,
          "data-lg-row-start": isLgRowStart ? "true" : null
        },
        liChildren
      )
    );
  }

  return el(
    "div",
    {
      className: "syn-line",
      "data-kind": "release",
      "data-line-status": lineStatus,
      role: "group",
      "aria-label": options.lineLabel ? options.lineLabel + " stations" : "Stations"
    },
    [list]
  );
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
  section.appendChild(buildHandFrameSvg("release-panel-sheet", "at-panel__frame"));
  section.appendChild(el("span", { className: "at-tape at-tape--tl", "aria-hidden": "true" }));

  if (!flow || !isPlainObject(flow.release)) {
    section.appendChild(
      el("div", { className: "flow-sec-head" }, [
        el("div", { className: "flow-sec-head__left" }, [
          el("h2", { className: "flow-sec-title", id: "release-heading" }, [
            svgIcon("ob-ic-sec-release", "flow-sec-title__icon"),
            el("span", { className: "at-sec-title__text" }, ["Next release", makeSectionUnderlineSvg()])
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
  for (var i = 0; i < steps.length; i++) {
    if (steps[i].status === "done") doneCount++;
  }

  var progressPhrase = hasSteps
    ? steps.length === 0
      ? "0 steps"
      : doneCount + "/" + steps.length + " done"
    : "Steps not reported";

  var now = rel.now === undefined ? deriveReleaseNow(steps) : isPlainObject(rel.now) ? rel.now : null;
  var approvalAction = getReleaseApprovalAction(now);
  var waitingPhrase = !now
    ? (steps.length > 0 ? "Complete" : "")
    : now.waitingOn === "you"
      ? "Waiting on you"
      : "Waiting on " + (cleanStr(now.who) || "owner");

  var headRightKids = [];
  if (approvalAction) {
    headRightKids.push(
      el("a", {
        className: "ob-btn ob-btn--primary ob-btn--sm",
        href: approvalAction.url,
        target: "_blank",
        rel: "noopener noreferrer",
        "data-focus-key": "release-approve-btn"
      }, [el("span", { text: approvalAction.label }), svgIcon("ob-ic-link", "ob-icon--sm")])
    );
  }
  headRightKids.push(
    el("button", {
      type: "button",
      className: "ob-btn ob-btn--secondary ob-btn--sm",
      "data-focus-key": "release-details-btn",
      text: "Release details",
      onClick: function () { openDrawer("release", null, "release-details-btn"); }
    })
  );

  var headRow = el("div", { className: "flow-sec-head" }, [
    el("div", { className: "flow-sec-head__left" }, [
      el("h2", { className: "flow-sec-title", id: "release-heading" }, [
        svgIcon("ob-ic-sec-release", "flow-sec-title__icon"),
        el("span", { className: "at-sec-title__text" }, ["Next release", makeSectionUnderlineSvg()])
      ]),
      makePill(relMeta, false),
      el("span", { className: "syn-sec-summary", text: waitingPhrase ? progressPhrase + " · " + waitingPhrase : progressPhrase })
    ]),
    el("div", { className: "flow-sec-head__right" }, headRightKids)
  ]);

  section.appendChild(headRow);

  var bodyContent;
  if (!hasSteps) {
    bodyContent = makeUnreported("Release steps unavailable");
  } else if (steps.length === 0) {
    bodyContent = makeEmpty("No release steps");
  } else {
    bodyContent = renderLine(steps, {
      kind: "release",
      hideDoneAge: true,
      lineLabel: "Next release"
    });
  }
  section.appendChild(bodyContent);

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

  section.appendChild(el("footer", { className: "flow-release__foot" }, footItems));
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

/** The temporary "Backlog drain" goal row: progress on the tracker issue, the count left and the days to the end of 22 Dec. */
function buildBacklogGoalCard() {
  var b = appState.flow && isPlainObject(appState.flow.backlog) ? appState.flow.backlog : null;
  if (!b) return null;
  var url = safeHttpUrl(b.url);
  var known = typeof b.done === "number" && typeof b.total === "number" && b.total >= 0;
  var pct = known && b.total > 0 ? Math.round((b.done / b.total) * 100) : 0;
  var endMs = parseIsoMs(b.endsAt);
  var daysText = "";
  if (endMs !== null) {
    var leftMs = endMs - getClockNowMs();
    if (leftMs <= 0) {
      daysText = "past the deadline (" + fmtParisShortAbs(endMs - 60000) + " Paris)";
    } else {
      var dd = Math.floor(leftMs / 86400000);
      var hh = Math.floor((leftMs % 86400000) / 3600000);
      var mm = Math.floor((leftMs % 3600000) / 60000);
      var span = dd > 0 ? dd + (dd === 1 ? " day " : " days ") + hh + " h" : hh > 0 ? hh + " h " + mm + " min" : mm + " min";
      daysText = span + " left, until " + fmtParisShortAbs(endMs - 60000) + " Paris";
    }
  }
  var number = typeof b.number === "number" ? b.number : null;
  var facts = [];
  if (known) facts.push(b.done + " of " + b.total + " done");
  if (known) facts.push((b.total - b.done) + " left");
  if (daysText) facts.push(daysText);
  var kids = [
    buildHandFrameSvg("goal-backlog", "at-card__frame"),
    el("div", { className: "syn-goal__head" }, [
      el("h3", { className: "syn-goal__title", text: "Backlog drain" }),
      el("div", { className: "syn-goal__meta" }, [
        el("span", { className: "at-goal-corner-num", text: known ? b.done + "/" + b.total : "—" })
      ])
    ])
  ];
  if (known) {
    kids.push(
      el("div", {
        className: "flow-meter cp-backlog__meter",
        "data-status": "done",
        role: "progressbar",
        "aria-label": "Backlog drain progress",
        "aria-valuemin": "0",
        "aria-valuemax": String(b.total),
        "aria-valuenow": String(b.done),
        "aria-valuetext": b.done + " of " + b.total + " done"
      }, [el("div", { className: "flow-meter__fill", style: { width: pct + "%" } })])
    );
  }
  kids.push(el("p", { className: "cp-backlog__facts", text: facts.length > 0 ? facts.join(" · ") : "No checkbox count is available for the tracker; open it for the list." }));
  if (url) {
    kids.push(
      el("div", { className: "flow-drawer__actions" }, [
        el("a", {
          className: "ob-btn ob-btn--secondary ob-btn--sm",
          href: url,
          target: "_blank",
          rel: "noopener noreferrer",
          "data-focus-key": "backlog-tracker"
        }, [el("span", { text: number !== null ? "Open tracker #" + number : "Open tracker" }), svgIcon("ob-ic-link", "ob-icon--sm")])
      ])
    );
  }
  return el("article", { className: "syn-goal cp-backlog", id: "goal-card-backlog", tabindex: "-1", "data-status": "working" }, kids);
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
    countSlot.textContent = "Not reported";
    body.appendChild(makeUnreported("Goals not reported."));
    return;
  }

  var backlogCard = buildBacklogGoalCard();
  var backlogRef = backlogCard && typeof flow.backlog.number === "number" ? "#" + flow.backlog.number : null;
  // The widget is the live view of the tracker goal the Board already lists in words: show it once.
  var goals = flow.goals.filter(function (g) {
    return isPlainObject(g) && !(backlogRef && (cleanStr(g.title) || "").indexOf(backlogRef) !== -1);
  });
  var goalTotal = goals.length + (backlogCard ? 1 : 0);
  countSlot.textContent = goalTotal + (goalTotal === 1 ? " goal" : " goals");

  if (goals.length === 0 && !backlogCard) {
    body.appendChild(makeEmpty("No active goals."));
    return;
  }
  if (backlogCard) body.appendChild(backlogCard);

  var allDeps = getFlowDependencies();

  for (var j = 0; j < goals.length; j++) {
    var g = goals[j];
    var gid = cleanStr(g.id) || "goal-" + j;
    var title = cleanStr(g.title) || "Not reported";
    appState.goalTitlesById[gid] = title;

    var meta = getFlowStatusMeta(g.status);
    var stages = Array.isArray(g.stages) ? g.stages.filter(isPlainObject) : [];
    var doneStages = 0;
    for (var sIdx = 0; sIdx < stages.length; sIdx++) {
      if (stages[sIdx].status === "done") doneStages++;
    }

    var cornerRatio = stages.length > 0 ? doneStages + "/" + stages.length : "—";
    var goalTilt = (((hashStr("goal-rot-" + gid) % 9) - 4) * 0.08).toFixed(2) + "deg";

    var cardChildren = [
      buildHandFrameSvg("goal-card-" + gid, "at-card__frame"),
      el("div", { className: "syn-goal__head" }, [
        el("h3", { className: "syn-goal__title", text: title }),
        el("div", { className: "syn-goal__meta" }, [
          svgIcon(meta.icon, "ob-icon--sm at-goal__status-ic"),
          el("span", { className: "at-goal-corner-num", "aria-label": doneStages + " of " + stages.length + " stages done", text: cornerRatio })
        ])
      ])
    ];

    if (stages.length > 0) {
      cardChildren.push(
        renderLine(stages, {
          kind: "goal",
          goalId: gid,
          lineLabel: title
        })
      );
    } else {
      cardChildren.push(el("p", { className: "syn-goal__empty", text: "No stages" }));
    }

    var goalDeps = allDeps.filter(function (d) { return d.goalId === gid; });
    var lanes = Array.isArray(g.lanes) ? g.lanes : [];
    var laneChips = [];
    for (var k = 0; k < lanes.length; k++) {
      var ln = cleanStr(lanes[k]);
      if (!ln) continue;
      var matchedLaneId = findLaneIdByOwner(ln);
      if (matchedLaneId) {
        var fk = "goal-" + gid + "-lane-" + k;
        laneChips.push(
          el("button", {
            type: "button",
            className: "ob-chip ob-chip--link",
            "data-focus-key": fk,
            title: "Open " + ln.toUpperCase() + " lane details",
            onClick: (function (lid, key) {
              return function () { openDrawer("lane", lid, key); };
            })(matchedLaneId, fk)
          }, [el("span", { className: "ob-chip__lane", text: ln })])
        );
      } else {
        laneChips.push(
          el("span", { className: "ob-chip" }, [
            el("span", { className: "ob-chip__lane", text: ln })
          ])
        );
      }
    }

    if (goalDeps.length > 0 || laneChips.length > 0) {
      var footParts = [];
      if (goalDeps.length > 0) {
        footParts.push(
          el("div", { className: "syn-goal__waits" }, [
            el("h4", { className: "syn-goal__waits-head" }, [
              svgIcon("ob-ic-waits", "ob-icon--sm"),
              el("span", { text: "Waits" })
            ]),
            el("ul", { className: "flow-deps-list" }, goalDeps.map(buildDependencyRow))
          ])
        );
      }
      if (laneChips.length > 0) {
        footParts.push(el("div", { className: "ob-cluster ob-cluster--xs" }, laneChips));
      }
      cardChildren.push(el("div", { className: "syn-goal__foot" }, footParts));
    }

    body.appendChild(
      el(
        "article",
        {
          className: "syn-goal",
          id: "goal-card-" + gid,
          tabindex: "-1",
          "data-status": meta.status,
          style: { "--card-rot": goalTilt }
        },
        cardChildren
      )
    );
  }
}

/* --------------------------------------------------------------------------
   Section: Sessions (Swimlanes — Tab | Now -> Waits on -> Goal)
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

function isUsefulLaneReason(lane, waitingOn) {
  var reason = cleanStr(lane.reason);
  if (!reason) return false;
  if (isReasonRedundant(reason, waitingOn)) return false;
  var rLow = reason.toLowerCase();
  if (lane.health === "working" && rLow.indexOf("session is live and working") === 0) return false;
  if ((lane.health === "idle" || lane.health === "parked") && rLow.indexOf("session is live and idle") === 0) return false;
  return true;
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

function jumpToLaneCard(targetLaneId) {
  if (!targetLaneId) return;
  var card = document.getElementById("lane-card-" + targetLaneId);
  if (!card && !appState.lanesExpanded) {
    appState.lanesExpanded = true;
    renderSessions();
    card = document.getElementById("lane-card-" + targetLaneId);
  }
  if (card) {
    scrollToTarget(card, ".syn-lane__name-btn");
    flashElement(card);
  }
}

function jumpToNeedForLane(laneName) {
  var low = cleanStr(laneName) ? laneName.toLowerCase() : null;
  var target = low ? document.querySelector('.syn-need-row[data-need-lane="' + low + '"]') : null;
  if (!target) target = document.getElementById("needs-section");
  if (target) {
    scrollToTarget(target);
    flashElement(target);
  }
}

function jumpToGoalLine(goalId) {
  if (!goalId) return;
  var target = goalId === "release"
    ? document.getElementById("release-section")
    : document.getElementById("goal-card-" + goalId);
  if (target) {
    scrollToTarget(target);
    flashElement(target);
  }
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
    summarySlot.textContent = "0 lanes";
    body.appendChild(makeEmpty("No active sessions."));
    return;
  }

  // Order by health priority (contradictory -> restless -> stale -> waiting -> working -> parked -> idle -> unknown)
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

  // Build goals lookup by id
  var goalsById = Object.create(null);
  var flowGoals = Array.isArray(flow.goals) ? flow.goals.filter(isPlainObject) : [];
  for (var gi = 0; gi < flowGoals.length; gi++) {
    var gId = cleanStr(flowGoals[gi].id) || "goal-" + gi;
    goalsById[gId] = flowGoals[gi];
  }

  // Fallback open PR counts & single ask index
  var fallbackPrCounts = Object.create(null);
  var openPrs = openPrsSummary().all;
  for (var p = 0; p < openPrs.length; p++) {
    if (openPrs[p].lane) fallbackPrCounts[openPrs[p].lane] = (fallbackPrCounts[openPrs[p].lane] || 0) + 1;
  }
  var askIdx = getAskIndex();
  var sessBreakdown = computeSessionsBreakdown();

  // Compute summary metrics across all ordered lanes (counts match Sessions gauge)
  var workingCount = 0;
  var waitingYouCount = 0;
  var claimCount = 0;
  var heldCount = 0;
  for (var c = 0; c < orderedLanes.length; c++) {
    var cl = orderedLanes[c];
    var cHeld = isSessionHeld(extractItemSessionKey(cl), cl.held);
    if (cHeld) {
      heldCount++;
      continue;
    }
    var cHasAsk = sessionHasAsk(cl, askIdx, true);
    var cClaim = isUnconfirmedOperatorClaim(cl, false, cHasAsk);
    if (cHasAsk) {
      waitingYouCount++;
    } else if (cl.working === true || cl.health === "working" || (Array.isArray(cl.flags) && cl.flags.indexOf("working") !== -1)) {
      workingCount++;
    }
    if (cClaim) claimCount++;
  }

  var summaryParts = [orderedLanes.length + (orderedLanes.length === 1 ? " lane" : " lanes")];
  if (workingCount > 0) summaryParts.push(workingCount + " working");
  if (waitingYouCount > 0) summaryParts.push(waitingYouCount + " waiting on you");
  if (sessBreakdown.otherWaitingYou > 0) {
    summaryParts.push(
      sessBreakdown.otherWaitingYou +
        (sessBreakdown.otherWaitingYou === 1 ? " other session asking" : " other sessions asking")
    );
  }
  if (claimCount > 0) {
    summaryParts.push(
      claimCount + (claimCount === 1 ? " says it waits on you, nothing asked" : " say they wait on you, nothing asked")
    );
  }
  if (heldCount > 0) summaryParts.push(heldCount + " held");
  summarySlot.textContent = summaryParts.join(" · ");

  var waitsGraph = computeLaneWaits(orderedLanes);

  // A click on a Sessions gauge arc narrows the lanes to that category.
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
      (catOthers > 0 ? " and " + catOthers + (catOthers === 1 ? " other session" : " other sessions") + " (see Other sessions)" : "");
    body.appendChild(
      el("div", { className: "cp-sess-filter", role: "status", "data-status": activeCat.status }, [
        svgIcon(activeCat.icon, "ob-icon--sm"),
        el("span", { text: chipText }),
        el("button", {
          type: "button",
          className: "ob-btn ob-btn--secondary ob-btn--sm",
          "data-focus-key": "sessions-filter-clear",
          text: "Show all lanes",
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

  var list = el("div", { className: "syn-lanes-list" });

  for (var idx = 0; idx < visibleCount; idx++) {
    (function (lane, laneIdx) {
      var laneId = cleanStr(lane.id) || "lane-" + laneIdx;
      var laneName = cleanStr(lane.name) || laneId.toUpperCase();
      var held = isSessionHeld(extractItemSessionKey(lane), lane.held);
      var waitingOn = cleanStr(lane.waitingOn);
      var isWaitingYou = Boolean(!held && sessionHasAsk(lane, askIdx, true));
      var isClaim = isUnconfirmedOperatorClaim(lane, held, isWaitingYou);
      var waitsNothing = Boolean(waitingOn && /^(nothing|none|no one|nobody)\b/i.test(waitingOn));
      var hasWait = Boolean((waitingOn && !waitsNothing) || (waitsGraph.waitTargetsByLane[laneId] && waitsGraph.waitTargetsByLane[laneId].length > 0));
      var showWaitArrow = Boolean(isWaitingYou || (hasWait && !isClaim));

      var tabMeta = getLaneStatusMeta(lane, held, isWaitingYou, isClaim);

      var laneStatus = tabMeta.status;
      var focusKey = "lane-" + laneId;

      // Secondary counts preserved from old Sessions fold (PRs, issues, merged, activity)
      var openPrsCount = isPlainObject(lane.counts) && typeof lane.counts.openPrs === "number"
        ? lane.counts.openPrs
        : (fallbackPrCounts[laneId] || 0);
      var openIssuesCount = isPlainObject(lane.counts) && typeof lane.counts.openIssues === "number"
        ? lane.counts.openIssues
        : 0;
      var mergedCount = isPlainObject(lane.counts) && typeof lane.counts.mergedToday === "number"
        ? lane.counts.mergedToday
        : 0;
      var statParts = [];
      if (openPrsCount > 0) statParts.push(openPrsCount + (openPrsCount === 1 ? " PR" : " PRs"));
      if (openIssuesCount > 0) statParts.push(openIssuesCount + (openIssuesCount === 1 ? " issue" : " issues"));
      if (mergedCount > 0) statParts.push(mergedCount + " merged");

      var waitersCount = waitsGraph.waitersCountByLane[laneId] || 0;

      var tabActions = [];
      if (isValidPaneId(lane.paneId)) {
        tabActions.push(makeJumpButton(lane.paneId, laneName, "lane-jump-" + laneId, false, "Jump to tab", { withIcon: true }));
      }
      if (cleanStr(lane.sessionKey)) {
        tabActions.push(makeHoldButton(lane.sessionKey, laneName, "lane-hold-" + laneId, {
          held: held,
          withIcon: true,
          resumeLabel: "Resume"
        }));
      }

      var tabCol = el("div", { className: "syn-lane__tab" }, [
        el("div", { className: "syn-lane__tab-head" }, [
          el(
            "button",
            {
              type: "button",
              className: "syn-lane__name-btn",
              "data-focus-key": focusKey,
              title: "Open " + laneName + " lane details (" + tabMeta.label + ")",
              "aria-label": laneName + ", " + tabMeta.label + ". Open lane details",
              onClick: function () { openDrawer("lane", laneId, focusKey); }
            },
            [
              svgIcon(tabMeta.icon, "ob-icon--sm at-lane__status-ic"),
              el("span", { className: "syn-lane__name", text: laneName })
            ]
          )
        ]),
        tabActions.length > 0 ? el("div", { className: "syn-lane__actions" }, tabActions) : null,
        waitersCount > 0
          ? el("span", { className: "syn-lane__waiters" }, [
              svgIcon("ob-ic-waits", "ob-icon--sm"),
              el("span", { text: waitersCount + " waiting" })
            ])
          : null
      ]);

      // 2. NOW column (click opens lane drawer)
      var nowText = cleanStr(lane.now);
      var showReason = isUsefulLaneReason(lane, waitingOn);
      var nowBtnChildren = [
        el("span", {
          className: nowText ? "syn-lane__now-text" : "syn-lane__empty",
          text: nowText ? cleanTokens(nowText) : "No active task reported"
        })
      ];
      if (showReason) {
        nowBtnChildren.push(
          el("span", { className: "syn-lane__note", text: cleanTokens(lane.reason) })
        );
      }

      var nowCol = el("div", { className: "syn-lane__now" }, [
        el("div", { className: "syn-lane__col-head" }, [
          el("span", { className: "syn-lane__kicker", text: "Now" }),
          lane.quietMs != null && !held && lane.health === "working"
            ? el("span", { className: "syn-lane__quiet", text: "quiet " + fmtAge(lane.quietMs) })
            : null
        ]),
        el(
          "button",
          {
            type: "button",
            className: "syn-lane__now-btn",
            "data-focus-key": "lane-now-" + laneId,
            title: "Open " + laneName + " details",
            onClick: function () { openDrawer("lane", laneId, "lane-now-" + laneId); }
          },
          nowBtnChildren
        )
      ]);

      // 3. Arrow 1 (when actively waiting with a confirmed target)
      var arrow1 = showWaitArrow ? makeLaneArrow() : el("div", { className: "syn-lane__spacer", "aria-hidden": "true" });

      // 4. WAITS ON column
      var waitTargets = waitsGraph.waitTargetsByLane[laneId] || [];
      var waitAge = isWaitingYou || (hasWait && !waitsNothing) ? makeTimeEl(lane.since, { focusable: false }) : null;
      var waitBodyNodes = [];

      if (isWaitingYou) {
        waitBodyNodes.push(
          el(
            "button",
            {
              type: "button",
              className: "syn-lane__target syn-lane__target--you",
              "data-status": "waiting-you",
              "data-focus-key": "lane-wait-you-" + laneId,
              title: "Scroll to Needs you item",
              onClick: function () { jumpToNeedForLane(laneName); }
            },
            [
              svgIcon("ob-ic-waiting-you", "ob-icon--sm"),
              el("span", { text: "You" })
            ]
          )
        );
        if (waitingOn && waitingOn.toLowerCase() !== "you") {
          waitBodyNodes.push(el("span", { className: "syn-lane__wait-text", text: cleanTokens(waitingOn) }));
        }
      } else if (isClaim) {
        waitBodyNodes.push(
          el("span", { className: "syn-lane__claim" }, [
            svgIcon("ob-ic-unknown", "ob-icon--sm"),
            el("span", { text: "Says it waits on you · nothing asked" })
          ])
        );
        if (waitingOn && !isBareOperatorText(waitingOn)) {
          waitBodyNodes.push(el("span", { className: "syn-lane__claim-raw", text: cleanTokens(waitingOn) }));
        }
      } else if (!hasWait) {
        if (waitsNothing) waitBodyNodes.push(el("span", { className: "syn-lane__wait-text", text: cleanTokens(waitingOn) }));
        else waitBodyNodes.push(el("span", { className: "syn-lane__empty", text: "Nothing" }));
      } else if (waitTargets.length > 0) {
        var peerEls = [];
        for (var pt = 0; pt < waitTargets.length; pt++) {
          (function (tgt, pIdx) {
            peerEls.push(
              el(
                "button",
                {
                  type: "button",
                  className: "ob-chip ob-chip--link syn-lane__peer",
                  "data-focus-key": "lane-peer-" + laneId + "-" + pIdx,
                  title: "Jump to " + tgt.name + " lane",
                  onClick: function () { jumpToLaneCard(tgt.id); }
                },
                [
                  svgIcon("ob-ic-link", "ob-icon--sm"),
                  el("span", { text: tgt.name })
                ]
              )
            );
          })(waitTargets[pt], pt);
        }
        waitBodyNodes.push(el("div", { className: "ob-cluster ob-cluster--xs" }, peerEls));
        if (waitingOn) {
          waitBodyNodes.push(el("span", { className: "syn-lane__wait-text", text: cleanTokens(waitingOn) }));
        }
      } else {
        waitBodyNodes.push(el("span", { className: "syn-lane__wait-text", text: cleanTokens(waitingOn) }));
      }

      var waitCol = el("div", { className: "syn-lane__wait" }, [
        el("div", { className: "syn-lane__col-head" }, [
          el("span", { className: "syn-lane__kicker", text: "Waits on" }),
          waitAge
        ]),
        el("div", { className: "syn-lane__wait-body" }, waitBodyNodes)
      ]);

      // 5. Goal lookup + Arrow 2
      var goalId = cleanStr(lane.goalId);
      var goalTitle = null;
      var goalMeta = null;
      if (goalId === "release" && isPlainObject(flow.release)) {
        goalTitle = "Next release";
        goalMeta = getReleaseStatusMeta(flow.release.status);
      } else if (goalId && goalsById[goalId]) {
        goalTitle = cleanStr(goalsById[goalId].title) || goalId;
        goalMeta = getFlowStatusMeta(goalsById[goalId].status);
      } else if (goalId) {
        goalTitle = appState.goalTitlesById[goalId] || goalId;
        goalMeta = getFlowStatusMeta("unknown");
      }

      var arrow2 = goalTitle ? makeLaneArrow() : el("div", { className: "syn-lane__spacer", "aria-hidden": "true" });

      // 6. GOAL column
      var goalColBody = goalTitle
        ? el(
            "button",
            {
              type: "button",
              className: "syn-lane__goal-btn",
              "data-focus-key": "lane-goal-" + laneId,
              title: "Scroll to goal: " + goalTitle,
              onClick: function () { jumpToGoalLine(goalId); }
            },
            [
              el("span", { className: "syn-lane__goal-title", text: goalTitle }),
              goalMeta ? makePill(goalMeta, true) : null
            ]
          )
        : el("span", { className: "syn-lane__empty", text: "No goal" });

      var goalCol = el("div", { className: "syn-lane__goal" }, [
        el("div", { className: "syn-lane__col-head" }, [
          el("span", { className: "syn-lane__kicker", text: "Goal" })
        ]),
        goalColBody
      ]);

      var laneTilt = (((hashStr("lane-rot-" + laneId) % 9) - 4) * 0.07).toFixed(2) + "deg";
      list.appendChild(
        el(
          "article",
          {
            className: "syn-lane",
            id: "lane-card-" + laneId,
            "data-status": laneStatus,
            style: { "--card-rot": laneTilt }
          },
          [
            buildHandFrameSvg("lane-card-" + laneId, "at-card__frame"),
            el("div", { className: "syn-lane__grid" }, [
              tabCol,
              nowCol,
              arrow1,
              waitCol,
              arrow2,
              goalCol
            ])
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
            ? "Show fewer lanes"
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

function buildFoldShell(id, title, metaText, bodyChildren, opts) {
  var options = opts || {};
  var isAttention = Boolean(options.attention);
  var detailsAttrs = {
    className: isAttention ? "fold fold--attention" : "fold",
    "data-details-id": id
  };
  if (options.domId) detailsAttrs.id = options.domId;

  var metaEl;
  if (isAttention && metaText) {
    metaEl = el("span", {
      className: "fold__meta fold__meta--attention",
      id: options.metaId || null
    }, [
      svgIcon("ob-ic-stale", "ob-icon--sm"),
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

  var summaryChildren = [
    buildHandFrameSvg("fold-tab-" + id, "at-fold-tab__frame"),
    options.icon ? svgIcon(options.icon, "ob-icon--sm fold__icon") : null,
    el("span", { className: "fold__title", text: title }),
    metaEl,
    svgIcon("ob-ic-chevron", "ob-icon--sm fold__chev")
  ];

  var bodyWrapChildren = [buildHandFrameSvg("fold-body-" + id, "at-fold-sheet__frame")].concat(
    Array.isArray(bodyChildren) ? bodyChildren : [bodyChildren]
  );

  var details = el("details", detailsAttrs, [
    el("summary", { className: "fold__summary", "data-focus-key": id }, summaryChildren),
    el(
      "div",
      { className: options.flush ? "fold__body fold__body--flush" : "fold__body", id: options.bodyId || null },
      bodyWrapChildren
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

  var tabOffsets = [0, 10, 20, 6, 16, 12];
  var tabRots = ["-0.18deg", "0.16deg", "-0.14deg", "0.2deg", "-0.16deg", "0.14deg"];
  for (var i = 0; i < folds.length; i++) {
    folds[i].style.setProperty("--tab-offset", tabOffsets[i % tabOffsets.length] + "px");
    folds[i].style.setProperty("--tab-rot", tabRots[i % tabRots.length]);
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
    { flush: true, icon: "ob-ic-fold-sessions" }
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
    metaEl.textContent = metaTxt;
    metaEl.hidden = !metaTxt;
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
    if (appState.caseMode) {
      return loadShiftedFixture()
        .then(function (fixtureFlow) {
          if (ver !== appState.stateVersion) return;
          commitData(fixtureFlow, null, true);
        })
        .catch(function () {
          if (ver !== appState.stateVersion) return;
          appState.offline = true;
          setOfflineBanner(true, null);
          appState.flow = {};
          renderAll();
        });
    }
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
    var caseParam = params.get("case");
    appState.caseMode = Boolean(caseParam);
    appState.forceFixture = params.get("fixture") === "1" || appState.caseMode;
  } catch (_) {}

  initTheme();
  initDrawerEvents();
  initPresenceDialog();
  initFinder();

  // Attach deterministic hand-drawn sketch frames to static overlays (drawer, dialogs)
  var staticFramed = [
    ["drawer", "drawer-sheet"],
    ["presence-dialog", "presence-dlg"],
    ["finder-dialog", "finder-dlg"]
  ];
  for (var sf = 0; sf < staticFramed.length; sf++) {
    var sfEl = document.getElementById(staticFramed[sf][0]);
    if (sfEl && (!sfEl.querySelector || !sfEl.querySelector(":scope > .at-frame"))) {
      sfEl.appendChild(buildHandFrameSvg(staticFramed[sf][1], "at-overlay__frame"));
    }
  }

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
  window.addEventListener("resize", syncReleaseDialViewBox);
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
