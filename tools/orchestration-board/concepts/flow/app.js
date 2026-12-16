/* ==========================================================================
   Flow — Orchestration Board Concept
   Plain vanilla JS: normalise /state.json -> view model -> defensive render.
   ========================================================================== */

(function () {
  "use strict";

  var PARIS_TZ = "Europe/Paris";
  var POLL_MS = 15000;
  var KNOWN_LANES = ["HIST", "RELEASE", "CICD", "DESIGN", "TRIAGE", "FIXES", "TABS", "ROOF", "RELY"];

  var LANE_MONOGRAMS = {
    HIST: "HI",
    RELEASE: "RL",
    CICD: "CI",
    DESIGN: "DS",
    TRIAGE: "TR",
    FIXES: "FX",
    TABS: "TB",
    ROOF: "RF",
    RELY: "RY"
  };

  var LANE_COLOR_INDEX = {
    HIST: 0,
    RELEASE: 1,
    CICD: 2,
    DESIGN: 3,
    TRIAGE: 4,
    FIXES: 5,
    TABS: 6,
    ROOF: 7,
    RELY: 8
  };

  /* ------------------------------------------------------------------------
     Intl Date/Time Formatters (Europe/Paris)
     ------------------------------------------------------------------------ */

  var fmtParisHHMM = new Intl.DateTimeFormat("en-GB", {
    timeZone: PARIS_TZ,
    hour: "2-digit",
    minute: "2-digit",
    hour12: false
  });

  var fmtParisDayTitle = new Intl.DateTimeFormat("en-GB", {
    timeZone: PARIS_TZ,
    weekday: "short",
    day: "numeric",
    month: "short"
  });

  var fmtParisDateTime = new Intl.DateTimeFormat("en-GB", {
    timeZone: PARIS_TZ,
    day: "numeric",
    month: "short",
    hour: "2-digit",
    minute: "2-digit",
    hour12: false
  });

  var fmtParisIsoDay = new Intl.DateTimeFormat("en-CA", {
    timeZone: PARIS_TZ,
    year: "numeric",
    month: "2-digit",
    day: "2-digit"
  });

  var fmtParisHour = new Intl.DateTimeFormat("en-GB", {
    timeZone: PARIS_TZ,
    hour: "2-digit",
    hour12: false
  });

  /* ------------------------------------------------------------------------
     Inline SVG Icons
     ------------------------------------------------------------------------ */

  var STAGE_ICONS = {
    done: '<svg class="ic ic-sm" viewBox="0 0 16 16" aria-hidden="true"><circle cx="8" cy="8" r="6"></circle><path d="M5.4 8.2l1.8 1.8 3.5-3.8"></path></svg>',
    active: '<svg class="ic ic-sm" viewBox="0 0 16 16" aria-hidden="true"><circle cx="8" cy="8" r="6" stroke-dasharray="26 12"></circle><circle cx="8" cy="8" r="2.2" fill="currentColor" stroke="none"></circle></svg>',
    blocked: '<svg class="ic ic-sm" viewBox="0 0 16 16" aria-hidden="true"><circle cx="8" cy="8" r="6"></circle><path d="M5 8h6"></path></svg>',
    operator: '<svg class="ic ic-sm" viewBox="0 0 16 16" aria-hidden="true"><circle cx="8" cy="5.2" r="2.2"></circle><path d="M3.8 13.2c.6-2.2 2.2-3.4 4.2-3.4s3.6 1.2 4.2 3.4"></path></svg>',
    queued: '<svg class="ic ic-sm" viewBox="0 0 16 16" aria-hidden="true"><circle cx="8" cy="8" r="5.8" stroke-dasharray="3 2.5"></circle></svg>'
  };

  var THEME_ICONS = {
    auto: '<svg class="ic ic-sm" viewBox="0 0 16 16" aria-hidden="true"><circle cx="8" cy="8" r="5.5"></circle><path d="M8 2.5v11A5.5 5.5 0 0 0 8 2.5z" fill="currentColor" stroke="none"></path></svg>',
    light: '<svg class="ic ic-sm" viewBox="0 0 16 16" aria-hidden="true"><circle cx="8" cy="8" r="3"></circle><path d="M8 1.5v1.6M8 12.9v1.6M1.5 8h1.6M12.9 8h1.6M3.4 3.4l1.1 1.1M11.5 11.5l1.1 1.1M12.6 3.4l-1.1 1.1M4.5 11.5l-1.1 1.1"></path></svg>',
    dark: '<svg class="ic ic-sm" viewBox="0 0 16 16" aria-hidden="true"><path d="M12.7 9.8A5.2 5.2 0 0 1 6.2 3.3a5.5 5.5 0 1 0 6.5 6.5z"></path></svg>'
  };

  var CHEV_ICON = '<svg class="ic ic-sm pr-chev" viewBox="0 0 16 16" aria-hidden="true"><path d="M6 4l4 4-4 4"></path></svg>';
  var CLOSE_ICON = '<svg class="ic ic-sm" viewBox="0 0 16 16" aria-hidden="true"><path d="M4 4l8 8M12 4l-8 8"></path></svg>';

  var STATE_LABELS = {
    done: "Done",
    active: "Active",
    blocked: "Blocked",
    operator: "Needs you",
    queued: "Queued"
  };

  /* ------------------------------------------------------------------------
     Safe Formatting & Sanitization Helpers
     ------------------------------------------------------------------------ */

  function esc(val) {
    if (val === null || val === undefined) return "";
    return String(val)
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;")
      .replace(/'/g, "&#39;");
  }

  function cleanStr(val) {
    if (typeof val !== "string") return null;
    var t = val.trim();
    return t.length > 0 ? t : null;
  }

  function safeHttpUrl(url) {
    if (typeof url !== "string") return null;
    var trimmed = url.trim();
    if (!/^https?:\/\//i.test(trimmed)) return null;
    try {
      var parsed = new URL(trimmed);
      if (parsed.protocol === "http:" || parsed.protocol === "https:") {
        return parsed.href;
      }
    } catch (_) {
      return null;
    }
    return null;
  }

  function parseIsoMs(val) {
    if (typeof val !== "string" || !val.trim()) return null;
    var ms = Date.parse(val);
    return Number.isFinite(ms) ? ms : null;
  }

  function pad2(n) {
    return n < 10 ? "0" + n : String(n);
  }

  function fmtCompactDuration(ms) {
    if (!Number.isFinite(ms)) return null;
    var clamped = Math.max(0, ms);
    var mins = Math.floor(clamped / 60000);
    if (mins < 1) return "<1m";
    if (mins < 60) return mins + "m";
    var hours = Math.floor(mins / 60);
    if (hours < 24) return hours + "h";
    var days = Math.floor(hours / 24);
    return days + "d";
  }

  function fmtDetailedDuration(ms) {
    if (!Number.isFinite(ms)) return null;
    var clamped = Math.max(0, ms);
    var totalMins = Math.floor(clamped / 60000);
    if (totalMins < 1) return "<1m";
    if (totalMins < 60) return totalMins + "m";
    var hours = Math.floor(totalMins / 60);
    var remMins = totalMins % 60;
    if (hours < 24) {
      return remMins > 0 ? hours + "h " + pad2(remMins) + "m" : hours + "h";
    }
    var days = Math.floor(hours / 24);
    var remHours = hours % 24;
    return remHours > 0 ? days + "d " + remHours + "h" : days + "d";
  }

  function fmtFreshness(ms) {
    if (!Number.isFinite(ms)) return "updated: not reported";
    var clamped = Math.max(0, ms);
    var secs = Math.floor(clamped / 1000);
    if (secs < 60) return "updated " + secs + "s ago";
    var mins = Math.floor(secs / 60);
    if (mins < 60) return "updated " + mins + "m ago";
    var hours = Math.floor(mins / 60);
    if (hours < 24) return "updated " + hours + "h ago";
    var days = Math.floor(hours / 24);
    return "updated " + days + "d ago";
  }

  function fmtManifestAge(hours) {
    if (typeof hours !== "number" || !Number.isFinite(hours) || hours < 0) {
      return "not reported";
    }
    if (hours === 0) return "<1m ago";
    return fmtDetailedDuration(hours * 3600000) + " ago";
  }

  function parisHHMM(ms) {
    if (!Number.isFinite(ms)) return null;
    try {
      return fmtParisHHMM.format(new Date(ms));
    } catch (_) {
      return null;
    }
  }

  function parisDateTime(ms) {
    if (!Number.isFinite(ms)) return null;
    try {
      return fmtParisDateTime.format(new Date(ms)) + " Paris";
    } catch (_) {
      return null;
    }
  }

  function parisIsoDay(ms) {
    if (!Number.isFinite(ms)) return null;
    try {
      return fmtParisIsoDay.format(new Date(ms));
    } catch (_) {
      return null;
    }
  }

  function parisDayTitle(ms) {
    if (!Number.isFinite(ms)) return "not reported";
    try {
      return fmtParisDayTitle.format(new Date(ms));
    } catch (_) {
      return "not reported";
    }
  }

  function parisHourKey(ms) {
    if (!Number.isFinite(ms)) return null;
    try {
      var h = fmtParisHour.format(new Date(ms));
      if (h === "24") h = "00";
      return pad2(parseInt(h, 10) || 0);
    } catch (_) {
      return null;
    }
  }

  function hashColorIndex(name) {
    if (Object.prototype.hasOwnProperty.call(LANE_COLOR_INDEX, name)) {
      return LANE_COLOR_INDEX[name];
    }
    var h = 0;
    for (var i = 0; i < name.length; i++) {
      h = (h * 31 + name.charCodeAt(i)) >>> 0;
    }
    return h % 9;
  }

  function laneMonogram(name) {
    if (Object.prototype.hasOwnProperty.call(LANE_MONOGRAMS, name)) {
      return LANE_MONOGRAMS[name];
    }
    var clean = String(name || "").replace(/[^A-Za-z0-9]/g, "").toUpperCase();
    return clean.slice(0, 2) || "??";
  }

  /* ------------------------------------------------------------------------
     Text Analysis: References, Operator Detection, Wait Clause Ownership
     ------------------------------------------------------------------------ */

  function extractRefs(text) {
    var refs = new Set();
    if (typeof text !== "string" || !text) return refs;

    var m;
    var ticketRe = /\bn[°º]\s*(\d+)\b/gi;
    while ((m = ticketRe.exec(text)) !== null) {
      refs.add("ticket:" + m[1]);
    }

    var ghRe = /(?:#|\bpr[-\s#]?)(\d+)\b/gi;
    while ((m = ghRe.exec(text)) !== null) {
      refs.add("gh:" + m[1]);
    }

    return refs;
  }

  function extractGhNumbers(text) {
    var nums = [];
    if (typeof text !== "string" || !text) return nums;
    var re = /(?:#|\bpr[-\s#]?)(\d+)\b/gi;
    var m;
    while ((m = re.exec(text)) !== null) {
      nums.push(m[1]);
    }
    return nums;
  }

  function mentionsOperator(text) {
    if (typeof text !== "string" || !text) return false;
    return /\b(your\s+call|you|your)\b/i.test(text);
  }

  function extractWaitOwner(clause, lanesByName) {
    if (typeof clause !== "string" || !clause) return null;

    var candidateNames = Object.keys(lanesByName);
    for (var i = 0; i < KNOWN_LANES.length; i++) {
      if (candidateNames.indexOf(KNOWN_LANES[i]) === -1) {
        candidateNames.push(KNOWN_LANES[i]);
      }
    }

    // Prefer exact uppercase lane names first (e.g. "FIXES to land the follow-up")
    for (var a = 0; a < candidateNames.length; a++) {
      var upper = candidateNames[a];
      var exactRe = new RegExp("\\b" + upper.replace(/[.*+?^${}()|[\]\\]/g, "\\$&") + "\\b");
      if (exactRe.test(clause)) {
        return { kind: lanesByName[upper] ? "lane" : "label", name: upper };
      }
    }

    // Check for CI wait (e.g. "a green CI run")
    if (/\bCI\b/.test(clause)) {
      return { kind: "ci", name: "CI" };
    }

    return null;
  }

  function sharesRef(setA, setB) {
    if (!setA || !setB || setA.size === 0 || setB.size === 0) return false;
    var found = false;
    setA.forEach(function (tok) {
      if (setB.has(tok)) found = true;
    });
    return found;
  }

  /* ------------------------------------------------------------------------
     State Normalisation -> View Model
     ------------------------------------------------------------------------ */

  function buildLanesIndex(state) {
    var lanesByName = Object.create(null);
    var nameById = Object.create(null);
    var hasAnyLaneData = false;

    function ensureLane(rawName, rawId) {
      var normName = cleanStr(rawName);
      var normId = cleanStr(rawId);
      if (!normName && normId) normName = normId.toUpperCase();
      if (!normName) return null;

      var key = normName.toUpperCase();
      if (!lanesByName[key]) {
        lanesByName[key] = {
          id: normId ? normId.toLowerCase() : key.toLowerCase(),
          name: key,
          monogram: laneMonogram(key),
          colorVar: "var(--lane-" + hashColorIndex(key) + ")",
          forText: null,
          waitingOn: null,
          since: null,
          sinceMs: null,
          now: null,
          owns: null,
          doesNotOwn: null,
          working: false,
          live: false,
          stale: false,
          light: null,
          why: null,
          quietMs: null,
          manifestAgeHours: null,
          manifestUpdatedAt: null,
          sessionTab: null,
          sessionTitle: null,
          needsYouCount: 0,
          fromBoardOrReport: false
        };
      }
      if (normId) {
        var lowId = normId.toLowerCase();
        lanesByName[key].id = lowId;
        nameById[lowId] = key;
      }
      nameById[key.toLowerCase()] = key;
      return lanesByName[key];
    }

    // 1. Top-level lanes[] (owns, now, session, manifestUpdatedAt, manifestAgeHours)
    if (Array.isArray(state.lanes) && state.lanes.length > 0) {
      hasAnyLaneData = true;
      for (var i = 0; i < state.lanes.length; i++) {
        var tl = state.lanes[i];
        if (!tl || typeof tl !== "object") continue;
        var tid = cleanStr(tl.id);
        var tname = cleanStr(tl.name);
        // Skip synthetic unlabelled bucket when it has no session or active work
        if (tid && tid.toLowerCase() === "unlabelled" && !tl.session && !cleanStr(tl.now)) {
          continue;
        }
        var lane = ensureLane(tname, tid);
        if (!lane) continue;
        lane.now = cleanStr(tl.now) || lane.now;
        lane.owns = cleanStr(tl.owns) || lane.owns;
        lane.doesNotOwn = cleanStr(tl.doesNotOwn) || lane.doesNotOwn;
        lane.manifestUpdatedAt = cleanStr(tl.manifestUpdatedAt) || lane.manifestUpdatedAt;
        if (typeof tl.manifestAgeHours === "number" && Number.isFinite(tl.manifestAgeHours)) {
          lane.manifestAgeHours = tl.manifestAgeHours;
        }
        if (tl.session && typeof tl.session === "object") {
          lane.live = Boolean(tl.session.live);
          lane.working = Boolean(tl.session.working);
          lane.sessionTab = cleanStr(tl.session.tab) || lane.sessionTab;
          lane.sessionTitle = cleanStr(tl.session.title) || lane.sessionTitle;
          if (typeof tl.session.quietMs === "number" && Number.isFinite(tl.session.quietMs)) {
            lane.quietMs = tl.session.quietMs;
          }
        }
      }
    }

    // 2. board.lanes[] (state, light, why, live, stale, now, board:{for,waitingOn,since})
    var boardLanes = state.board && Array.isArray(state.board.lanes) ? state.board.lanes : [];
    if (boardLanes.length > 0) {
      hasAnyLaneData = true;
      for (var j = 0; j < boardLanes.length; j++) {
        var bl = boardLanes[j];
        if (!bl || typeof bl !== "object") continue;
        var blId = cleanStr(bl.id);
        var blName = cleanStr(bl.name) || (blId && nameById[blId.toLowerCase()]) || (blId ? blId.toUpperCase() : null);
        var blLane = ensureLane(blName, blId);
        if (!blLane) continue;
        blLane.fromBoardOrReport = true;
        if (cleanStr(bl.state)) {
          blLane.working = bl.state === "working";
        }
        if (typeof bl.live === "boolean") blLane.live = bl.live;
        if (typeof bl.stale === "boolean") blLane.stale = bl.stale;
        blLane.light = cleanStr(bl.light) || blLane.light;
        blLane.why = cleanStr(bl.why) || blLane.why;
        blLane.now = cleanStr(bl.now) || blLane.now;
        if (typeof bl.quietMs === "number" && Number.isFinite(bl.quietMs)) {
          blLane.quietMs = bl.quietMs;
        }
        if (typeof bl.manifestAgeHours === "number" && Number.isFinite(bl.manifestAgeHours)) {
          blLane.manifestAgeHours = bl.manifestAgeHours;
        }
        blLane.manifestUpdatedAt = cleanStr(bl.manifestUpdatedAt) || blLane.manifestUpdatedAt;
        if (typeof bl.needsYou === "number" && Number.isFinite(bl.needsYou)) {
          blLane.needsYouCount = bl.needsYou;
        }
        if (bl.board && typeof bl.board === "object") {
          blLane.forText = cleanStr(bl.board["for"]) || blLane.forText;
          blLane.waitingOn = cleanStr(bl.board.waitingOn) || blLane.waitingOn;
          blLane.since = cleanStr(bl.board.since) || blLane.since;
        }
        if (!blLane.waitingOn && Array.isArray(bl.waitingOn) && bl.waitingOn.length > 0) {
          var joined = bl.waitingOn.map(cleanStr).filter(Boolean).join(", ");
          if (joined) blLane.waitingOn = joined;
        }
      }
    }

    // 3. boardReport.lanes.entries[] (authoritative board summary: for, waitingOn, since)
    var brLanes = state.boardReport && state.boardReport.lanes;
    if (brLanes && brLanes.reported !== false && Array.isArray(brLanes.entries)) {
      hasAnyLaneData = true;
      for (var k = 0; k < brLanes.entries.length; k++) {
        var re = brLanes.entries[k];
        if (!re || typeof re !== "object") continue;
        var reName = cleanStr(re.lane);
        if (!reName) continue;
        var mappedName = nameById[reName.toLowerCase()] || reName.toUpperCase();
        var reLane = ensureLane(mappedName, null);
        if (!reLane) continue;
        reLane.fromBoardOrReport = true;
        reLane.forText = cleanStr(re["for"]) || reLane.forText;
        reLane.waitingOn = cleanStr(re.waitingOn) || reLane.waitingOn;
        reLane.since = cleanStr(re.since) || reLane.since;
      }
    }

    // Finalise parsed sinceMs and reference tokens for each lane
    var allNames = Object.keys(lanesByName);
    for (var m = 0; m < allNames.length; m++) {
      var l = lanesByName[allNames[m]];
      l.sinceMs = parseIsoMs(l.since);
      l.forRefs = extractRefs(l.forText || "");
    }

    function lookup(key) {
      var c = cleanStr(key);
      if (!c) return null;
      var up = c.toUpperCase();
      if (lanesByName[up]) return lanesByName[up];
      var low = c.toLowerCase();
      if (nameById[low] && lanesByName[nameById[low]]) {
        return lanesByName[nameById[low]];
      }
      return null;
    }

    return {
      byName: lanesByName,
      lookup: lookup,
      hasAny: hasAnyLaneData
    };
  }

  function collectOperatorRefs(state) {
    var nums = new Set();
    var questionsByNum = Object.create(null);

    function addQuestion(numStr, question) {
      if (!numStr) return;
      var key = String(numStr);
      nums.add(key);
      if (!questionsByNum[key]) questionsByNum[key] = [];
      if (question && questionsByNum[key].indexOf(question) === -1) {
        questionsByNum[key].push(question);
      }
    }

    // boardReport.needsYou.entries
    var ny = state.boardReport && state.boardReport.needsYou;
    if (ny && ny.reported !== false && Array.isArray(ny.entries)) {
      for (var i = 0; i < ny.entries.length; i++) {
        var e = ny.entries[i];
        if (!e || typeof e !== "object") continue;
        var q = cleanStr(e.question);
        var u = cleanStr(e.unblocks);
        extractGhNumbers((q || "") + " " + (u || "")).forEach(function (n) {
          addQuestion(n, q || u);
        });
      }
    }

    // operatorDecisions[].items
    if (Array.isArray(state.operatorDecisions)) {
      for (var j = 0; j < state.operatorDecisions.length; j++) {
        var od = state.operatorDecisions[j];
        if (!od || typeof od !== "object") continue;
        var odQ = cleanStr(od.question);
        if (Array.isArray(od.items)) {
          for (var a = 0; a < od.items.length; a++) {
            if (od.items[a] !== null && od.items[a] !== undefined) {
              addQuestion(String(od.items[a]), odQ);
            }
          }
        }
        extractGhNumbers(odQ || "").forEach(function (n) {
          addQuestion(n, odQ);
        });
      }
    }

    // board.asks[].refs
    var asks = state.board && Array.isArray(state.board.asks) ? state.board.asks : [];
    for (var k = 0; k < asks.length; k++) {
      var ask = asks[k];
      if (!ask || typeof ask !== "object") continue;
      var askQ = cleanStr(ask.question) || cleanStr(ask.label);
      if (Array.isArray(ask.refs)) {
        for (var r = 0; r < ask.refs.length; r++) {
          var ref = ask.refs[r];
          if (ref && typeof ref === "object") {
            extractGhNumbers(ref.text || "").forEach(function (n) {
              addQuestion(n, askQ);
            });
          }
        }
      }
      extractGhNumbers(askQ || "").forEach(function (n) {
        addQuestion(n, askQ);
      });
    }

    return { nums: nums, questionsByNum: questionsByNum };
  }

  function makeLaneAvatar(lane) {
    return {
      kind: "lane",
      key: "lane:" + lane.name,
      name: lane.name,
      monogram: lane.monogram,
      colorVar: lane.colorVar,
      working: lane.working,
      live: lane.live,
      lane: lane
    };
  }

  function makeYouAvatar(contextText, linkedQuestions) {
    return {
      kind: "you",
      key: "you",
      name: "YOU",
      monogram: "Y",
      colorVar: "var(--lane-you)",
      working: false,
      live: true,
      contextText: contextText || null,
      linkedQuestions: linkedQuestions || []
    };
  }

  function pushUniqueAvatar(list, av) {
    for (var i = 0; i < list.length; i++) {
      if (list[i].key === av.key) return;
    }
    list.push(av);
  }

  function buildReleasePipeline(state, lanesIndex, opRefs, refNowMs, attachedLanes) {
    var boardRelease = (state.board && state.board.release) || {};
    var topRelease = state.release || {};
    var lastShippedRaw = boardRelease.lastShipped || topRelease.lastShipped || null;
    var lastShipped = null;
    if (lastShippedRaw && typeof lastShippedRaw === "object") {
      var lsName = cleanStr(lastShippedRaw.name);
      var lsAtMs = parseIsoMs(lastShippedRaw.at);
      var lsAgeMs = null;
      if (lsAtMs !== null) {
        lsAgeMs = Math.max(0, refNowMs - lsAtMs);
      } else if (typeof lastShippedRaw.ageHours === "number" && Number.isFinite(lastShippedRaw.ageHours)) {
        lsAgeMs = Math.max(0, lastShippedRaw.ageHours * 3600000);
      }
      if (lsName || lsAtMs !== null) {
        lastShipped = {
          name: lsName || "not reported",
          atMs: lsAtMs,
          ageCompact: lsAgeMs !== null ? fmtCompactDuration(lsAgeMs) : null,
          url: safeHttpUrl(lastShippedRaw.url)
        };
      }
    }

    var checklist = state.board && state.board.releaseChecklist;
    var brRelease = state.boardReport && state.boardReport.release;
    var stepsRaw = null;
    var checklistReported = false;
    var checklistLabel = null;
    var checklistStatus = null;

    if (checklist && checklist.reported !== false && Array.isArray(checklist.steps)) {
      checklistReported = true;
      stepsRaw = checklist.steps;
      checklistLabel = cleanStr(checklist.label);
      checklistStatus = cleanStr(checklist.status);
    } else if (brRelease && brRelease.reported !== false && Array.isArray(brRelease.entries)) {
      checklistReported = true;
      stepsRaw = brRelease.entries;
    }

    if (!checklistReported || !stepsRaw) {
      return {
        reported: false,
        verdictText: "Next release — not reported",
        verdictState: "queued",
        lastShipped: lastShipped,
        pipeline: null
      };
    }

    var totalSteps = stepsRaw.length;
    var doneCount = 0;
    var stages = [];
    var releaseAttachedNames = new Set();

    // Anchor stage: Last shipped
    var anchorLabel = lastShipped ? "Last shipped " + lastShipped.name : "Last shipped: not reported";
    stages.push({
      id: "rel-anchor",
      kind: "anchor",
      state: "done",
      stateLabel: "Shipped",
      shortText: anchorLabel,
      fullText: lastShipped
        ? "Last shipped release " + lastShipped.name + (lastShipped.atMs ? " (" + parisDateTime(lastShipped.atMs) + ")" : "")
        : "Last shipped release: not reported",
      ownerLabel: "Release train",
      reason: null,
      sinceMs: lastShipped ? lastShipped.atMs : null,
      avatars: []
    });

    var hasOperatorStage = false;
    var hasBlockedStage = false;
    var hasActiveStage = false;

    for (var i = 0; i < stepsRaw.length; i++) {
      var step = stepsRaw[i];
      if (!step || typeof step !== "object") continue;
      var text = cleanStr(step.text) || "not reported";
      var rawOwner = cleanStr(step.owner);
      var ownerLane = lanesIndex.lookup(rawOwner);
      var stepDone = Boolean(step.done);
      var stageState = "queued";
      var ownerLabel = ownerLane ? ownerLane.name : null;
      var reason = null;
      var sinceMs = null;
      var avatars = [];
      var matchedQuestions = [];

      if (stepDone) {
        doneCount++;
        stageState = "done";
        if (ownerLane) {
          pushUniqueAvatar(avatars, makeLaneAvatar(ownerLane));
          releaseAttachedNames.add(ownerLane.name);
          attachedLanes.add(ownerLane.name);
        } else if (rawOwner) {
          // Often a completion timestamp like "19:40 UTC"
          ownerLabel = rawOwner;
        }
      } else {
        // Check if step references any #NNNN appearing in operator asks/decisions/needsYou
        var stepNums = extractGhNumbers(text);
        var hitsOperatorRef = false;
        for (var n = 0; n < stepNums.length; n++) {
          if (opRefs.nums.has(stepNums[n])) {
            hitsOperatorRef = true;
            var qs = opRefs.questionsByNum[stepNums[n]] || [];
            for (var q = 0; q < qs.length; q++) {
              if (matchedQuestions.indexOf(qs[q]) === -1) matchedQuestions.push(qs[q]);
            }
          }
        }

        if (ownerLane) {
          pushUniqueAvatar(avatars, makeLaneAvatar(ownerLane));
          releaseAttachedNames.add(ownerLane.name);
          attachedLanes.add(ownerLane.name);
          sinceMs = ownerLane.sinceMs;

          if (hitsOperatorRef || mentionsOperator(ownerLane.waitingOn)) {
            stageState = "operator";
            reason = ownerLane.waitingOn || (matchedQuestions[0] || "Waiting on operator decision");
          } else if (ownerLane.waitingOn) {
            stageState = "blocked";
            reason = ownerLane.waitingOn;
          } else if (ownerLane.working) {
            stageState = "active";
            reason = ownerLane.now || null;
          } else {
            stageState = "queued";
          }
        } else if (hitsOperatorRef) {
          stageState = "operator";
          ownerLabel = "YOU";
          reason = matchedQuestions[0] || "Waiting on operator decision";
        } else {
          stageState = "queued";
          ownerLabel = null; // renders "not reported"
        }

        if (stageState === "operator") {
          hasOperatorStage = true;
          pushUniqueAvatar(avatars, makeYouAvatar(reason, matchedQuestions));
        } else if (stageState === "blocked") {
          hasBlockedStage = true;
        } else if (stageState === "active") {
          hasActiveStage = true;
        }
      }

      stages.push({
        id: "rel-step-" + i,
        kind: "step",
        state: stageState,
        stateLabel: STATE_LABELS[stageState],
        shortText: text,
        fullText: text,
        ownerLabel: ownerLabel,
        hasDeclaredLaneOwner: Boolean(ownerLane),
        done: stepDone,
        reason: reason,
        sinceMs: sinceMs,
        avatars: avatars
      });
    }

    // Endpoint stage: Ship
    stages.push({
      id: "rel-ship",
      kind: "endpoint",
      state: "queued",
      stateLabel: "Ship",
      shortText: "Ship next release",
      fullText: cleanStr(boardRelease.eta)
        ? "Ship next release (" + cleanStr(boardRelease.eta) + ")"
        : "Ship next release",
      ownerLabel: "RELEASE",
      reason: null,
      sinceMs: null,
      avatars: []
    });

    // Attach any lane whose `for` mentions "release" to first not-done unowned stage (or pipeline head)
    var firstUnownedIdx = -1;
    for (var s = 1; s < stages.length - 1; s++) {
      if (!stages[s].done && !stages[s].hasDeclaredLaneOwner) {
        firstUnownedIdx = s;
        break;
      }
    }
    var targetIdx = firstUnownedIdx !== -1 ? firstUnownedIdx : 0;

    var allLaneNames = Object.keys(lanesIndex.byName);
    for (var ln = 0; ln < allLaneNames.length; ln++) {
      var lane = lanesIndex.byName[allLaneNames[ln]];
      if (lane.forText && /\brelease\b/i.test(lane.forText)) {
        lane.isReleaseLane = true;
        attachedLanes.add(lane.name);
        if (!releaseAttachedNames.has(lane.name)) {
          pushUniqueAvatar(stages[targetIdx].avatars, makeLaneAvatar(lane));
          releaseAttachedNames.add(lane.name);
        }
      }
    }

    // Progress fill up to last done stage
    var lastDoneIdx = 0;
    for (var p = 0; p < stages.length; p++) {
      if (stages[p].state === "done") lastDoneIdx = p;
    }
    var progressRatio = stages.length > 1 ? Number((lastDoneIdx / (stages.length - 1)).toFixed(4)) : 0;

    // Verdict derived strictly from checklist status/counts (never board.release.state alone)
    var verdictWord = checklistLabel || (checklistStatus ? checklistStatus.charAt(0).toUpperCase() + checklistStatus.slice(1) : null);
    var verdictState = "queued";
    if (totalSteps > 0 && doneCount === totalSteps) {
      verdictWord = verdictWord || "Ready";
      verdictState = "done";
    } else if (checklistStatus === "blocked" || hasBlockedStage) {
      verdictWord = verdictWord || "Blocked";
      verdictState = hasOperatorStage && checklistStatus !== "blocked" ? "operator" : "blocked";
    } else if (hasOperatorStage) {
      verdictWord = verdictWord || "Needs you";
      verdictState = "operator";
    } else if (hasActiveStage || doneCount > 0) {
      verdictWord = verdictWord || "In progress";
      verdictState = "active";
    } else {
      verdictWord = verdictWord || "Queued";
      verdictState = "queued";
    }

    var verdictText = "Next release — " + verdictWord + " — " + doneCount + "/" + totalSteps + " steps";

    return {
      reported: true,
      verdictText: verdictText,
      verdictState: verdictState,
      verdictWord: verdictWord,
      doneCount: doneCount,
      totalSteps: totalSteps,
      eta: cleanStr(boardRelease.eta) || cleanStr(topRelease.declared && topRelease.declared.eta),
      lastShipped: lastShipped,
      pipeline: {
        id: "release",
        isRelease: true,
        title: "Next release",
        fullTitle: verdictText,
        statusLabel: verdictWord,
        statusState: verdictState,
        doneCount: doneCount,
        totalSteps: totalSteps,
        eta: cleanStr(boardRelease.eta) || cleanStr(topRelease.declared && topRelease.declared.eta),
        progressRatio: progressRatio,
        stages: stages
      }
    };
  }

  function laneMatchesGoal(lane, goalText, goalOwnerName, goalRefs) {
    if (lane.isReleaseLane) return false;
    if (goalOwnerName && lane.name === goalOwnerName) return true;
    if (sharesRef(lane.forRefs, goalRefs)) return true;
    if (lane.forText) {
      var lowFor = lane.forText.toLowerCase().trim();
      if (lowFor.length >= 6 && goalText.toLowerCase().indexOf(lowFor) !== -1) {
        return true;
      }
    }
    return false;
  }

  function buildGoalPipelines(state, lanesIndex, refNowMs, attachedLanes) {
    var brGoals = state.boardReport && state.boardReport.goals;
    if (!brGoals || brGoals.reported === false || !Array.isArray(brGoals.entries)) {
      return { reported: false, pipelines: [] };
    }

    var pipelines = [];
    var allLaneNames = Object.keys(lanesIndex.byName);

    for (var i = 0; i < brGoals.entries.length; i++) {
      var entry = brGoals.entries[i];
      if (!entry || typeof entry !== "object") continue;

      var goalText = cleanStr(entry.goal);
      if (!goalText) continue;

      // Skip the release goal if its text mentions the release
      if (/\b(the\s+release|next\s+release|release\s+train)\b/i.test(goalText)) {
        continue;
      }

      var goalRefs = extractRefs(goalText);
      var declaredOwnerLane = lanesIndex.lookup(entry.owner);
      var declaredOwnerName = declaredOwnerLane ? declaredOwnerLane.name : cleanStr(entry.owner);
      var sinceMs = parseIsoMs(entry.since);
      var waitingRaw = cleanStr(entry.waitingOn);
      var clauses = waitingRaw
        ? waitingRaw.split(/,\s*then\s+/i).map(cleanStr).filter(Boolean)
        : [];

      // Find all lanes matching this goal (rule 3)
      var startedAvatars = [];
      if (declaredOwnerLane) {
        pushUniqueAvatar(startedAvatars, makeLaneAvatar(declaredOwnerLane));
        attachedLanes.add(declaredOwnerLane.name);
      }
      for (var ln = 0; ln < allLaneNames.length; ln++) {
        var lane = lanesIndex.byName[allLaneNames[ln]];
        if (laneMatchesGoal(lane, goalText, declaredOwnerName, goalRefs)) {
          pushUniqueAvatar(startedAvatars, makeLaneAvatar(lane));
          attachedLanes.add(lane.name);
        }
      }

      var anyStartedWorking = startedAvatars.some(function (a) { return a.working; });
      var stages = [];
      var hasOperator = false;
      var hasBlocked = false;

      // Stage 0: Started
      var startState = clauses.length > 0 ? "done" : (anyStartedWorking ? "active" : "done");
      stages.push({
        id: "goal-" + i + "-start",
        kind: "anchor",
        state: startState,
        stateLabel: startState === "active" ? "Active" : "Started",
        shortText: sinceMs ? "since " + fmtParisHHMM.format(new Date(sinceMs)) : "since: not reported",
        fullText: "Goal started: " + goalText,
        ownerLabel: declaredOwnerName || (startedAvatars[0] ? startedAvatars[0].name : null),
        reason: null,
        sinceMs: sinceMs,
        avatars: startedAvatars
      });

      // Wait clause stages
      for (var c = 0; c < clauses.length; c++) {
        var clause = clauses[c];
        var isCurrent = c === 0;
        var stState = "queued";
        var stLabel = "Next";
        var stOwner = null;
        var stAvatars = [];

        if (isCurrent) {
          if (mentionsOperator(clause)) {
            stState = "operator";
            stLabel = STATE_LABELS.operator;
            stOwner = "YOU";
            hasOperator = true;
            pushUniqueAvatar(stAvatars, makeYouAvatar(clause, []));
          } else {
            stState = "blocked";
            stLabel = STATE_LABELS.blocked;
            hasBlocked = true;
            var wo = extractWaitOwner(clause, lanesIndex.byName);
            if (wo) {
              stOwner = wo.name;
              if (wo.kind === "lane" && lanesIndex.byName[wo.name]) {
                var waitLane = lanesIndex.byName[wo.name];
                pushUniqueAvatar(stAvatars, makeLaneAvatar(waitLane));
                attachedLanes.add(waitLane.name);
              }
            }
          }
        } else {
          // Subsequent `, then` clauses are queued
          stState = "queued";
          stLabel = "Then";
          if (mentionsOperator(clause)) {
            stOwner = "YOU";
          } else {
            var nextWo = extractWaitOwner(clause, lanesIndex.byName);
            if (nextWo) stOwner = nextWo.name;
          }
        }

        stages.push({
          id: "goal-" + i + "-clause-" + c,
          kind: "step",
          state: stState,
          stateLabel: stLabel,
          shortText: clause,
          fullText: clause,
          ownerLabel: stOwner,
          reason: isCurrent ? clause : null,
          sinceMs: isCurrent ? sinceMs : null,
          avatars: stAvatars
        });
      }

      // Final stage: Outcome endpoint
      stages.push({
        id: "goal-" + i + "-outcome",
        kind: "endpoint",
        state: "queued",
        stateLabel: "Outcome",
        shortText: goalText,
        fullText: goalText,
        ownerLabel: declaredOwnerName,
        reason: null,
        sinceMs: null,
        avatars: []
      });

      var pipeStatus = hasOperator ? "operator" : (hasBlocked ? "blocked" : (anyStartedWorking ? "active" : "queued"));
      var waitCompact = sinceMs !== null ? fmtCompactDuration(refNowMs - sinceMs) : null;

      pipelines.push({
        id: "goal-" + i,
        origIndex: i,
        isRelease: false,
        title: goalText,
        fullTitle: goalText,
        statusState: pipeStatus,
        statusLabel: STATE_LABELS[pipeStatus],
        hasOperator: hasOperator,
        hasBlocked: hasBlocked,
        sinceMs: sinceMs,
        waitCompact: waitCompact,
        progressRatio: 0,
        stages: stages
      });
    }

    // Rule 4 ordering: operator first, then blocked, then oldest since
    pipelines.sort(function (a, b) {
      if (a.hasOperator !== b.hasOperator) return a.hasOperator ? -1 : 1;
      if (a.hasBlocked !== b.hasBlocked) return a.hasBlocked ? -1 : 1;
      var aHas = a.sinceMs !== null;
      var bHas = b.sinceMs !== null;
      if (aHas && bHas && a.sinceMs !== b.sinceMs) return a.sinceMs - b.sinceMs;
      if (aHas !== bHas) return aHas ? -1 : 1;
      return a.origIndex - b.origIndex;
    });

    return { reported: true, pipelines: pipelines };
  }

  function buildOtherWork(state, lanesIndex, attachedLanes) {
    var unattachedLanes = [];
    var allNames = Object.keys(lanesIndex.byName);
    for (var i = 0; i < allNames.length; i++) {
      var lane = lanesIndex.byName[allNames[i]];
      if (!attachedLanes.has(lane.name)) {
        unattachedLanes.push(lane);
      }
    }

    var hasOtherSessions = Array.isArray(state.otherSessions);
    var activeSessions = [];
    var quietSessions = [];

    if (hasOtherSessions) {
      for (var j = 0; j < state.otherSessions.length; j++) {
        var s = state.otherSessions[j];
        if (!s || typeof s !== "object") continue;
        var item = {
          session: cleanStr(s.session) || "not reported",
          tab: cleanStr(s.tab) || "not reported",
          working: Boolean(s.working),
          quietMs: typeof s.quietMs === "number" && Number.isFinite(s.quietMs) ? s.quietMs : null
        };
        if (item.working) activeSessions.push(item);
        else quietSessions.push(item);
      }
    }

    return {
      reported: lanesIndex.hasAny || hasOtherSessions,
      unattachedLanes: unattachedLanes,
      activeSessions: activeSessions,
      quietSessions: quietSessions
    };
  }

  function buildTimeline(state, lanesIndex, refNowMs) {
    var btl = state.board && state.board.timeline;
    var brtl = state.boardReport && state.boardReport.timeline;

    var eventsReported = false;
    var rawEntries = [];

    if (btl && typeof btl === "object") {
      eventsReported = btl.eventsReported !== false;
      if (Array.isArray(btl.entries)) {
        rawEntries = btl.entries;
      }
    } else if (brtl && typeof brtl === "object") {
      eventsReported = brtl.reported !== false;
      if (Array.isArray(brtl.entries)) {
        rawEntries = brtl.entries.map(function (e) {
          return {
            kind: "event",
            at: e && e.at,
            title: e && e.event,
            lane: null,
            number: null,
            url: null
          };
        });
      }
    } else {
      return {
        reported: false,
        eventsReported: false,
        todayLabel: parisDayTitle(refNowMs),
        todayEventsCount: 0,
        todayPrsCount: 0,
        earlierCount: 0,
        todayHours: [],
        earlierGroups: []
      };
    }

    var todayDay = parisIsoDay(refNowMs);
    var todayLabel = parisDayTitle(refNowMs);
    var todayHourMap = Object.create(null);
    var earlierBucketMap = Object.create(null);
    var todayEventsCount = 0;
    var todayPrsCount = 0;
    var earlierCount = 0;

    for (var i = 0; i < rawEntries.length; i++) {
      var e = rawEntries[i];
      if (!e || typeof e !== "object") continue;
      var kind = e.kind === "pr-merged" ? "pr-merged" : "event";
      if (kind === "event" && !eventsReported) continue;

      var atMs = parseIsoMs(e.at);
      var dayKey = atMs !== null ? parisIsoDay(atMs) : null;
      var hourKey = atMs !== null ? parisHourKey(atMs) : "??";
      var timeLabel = atMs !== null ? parisHHMM(atMs) : "not reported";
      var laneObj = lanesIndex.lookup(e.lane);

      var norm = {
        kind: kind,
        atMs: atMs,
        timeLabel: timeLabel,
        title: cleanStr(e.title) || "not reported",
        lane: laneObj,
        number: (e.number !== null && e.number !== undefined && String(e.number).trim() !== "") ? String(e.number) : null,
        url: safeHttpUrl(e.url)
      };

      var isToday = dayKey !== null && dayKey === todayDay;
      if (isToday) {
        if (kind === "event") todayEventsCount++;
        else todayPrsCount++;

        var tKey = todayDay + ":" + hourKey;
        if (!todayHourMap[tKey]) {
          todayHourMap[tKey] = {
            key: tKey,
            sortKey: hourKey,
            label: hourKey + ":00",
            events: [],
            prs: []
          };
        }
        if (kind === "event") todayHourMap[tKey].events.push(norm);
        else todayHourMap[tKey].prs.push(norm);
      } else {
        earlierCount++;
        var eDay = dayKey || "0000-00-00";
        var eKey = eDay + ":" + hourKey;
        if (!earlierBucketMap[eKey]) {
          earlierBucketMap[eKey] = {
            key: eKey,
            sortKey: eDay + " " + hourKey,
            label: (atMs !== null ? parisDayTitle(atMs) + " · " + hourKey + ":00" : "Time not reported"),
            events: [],
            prs: []
          };
        }
        if (kind === "event") earlierBucketMap[eKey].events.push(norm);
        else earlierBucketMap[eKey].prs.push(norm);
      }
    }

    function sortGroups(map) {
      return Object.keys(map)
        .map(function (k) { return map[k]; })
        .sort(function (a, b) { return b.sortKey.localeCompare(a.sortKey); })
        .map(function (g) {
          g.events.sort(function (a, b) { return (b.atMs || 0) - (a.atMs || 0); });
          g.prs.sort(function (a, b) { return (b.atMs || 0) - (a.atMs || 0); });
          return g;
        });
    }

    return {
      reported: eventsReported || todayPrsCount > 0 || earlierCount > 0,
      eventsReported: eventsReported,
      todayLabel: todayLabel,
      todayEventsCount: todayEventsCount,
      todayPrsCount: todayPrsCount,
      earlierCount: earlierCount,
      todayHours: sortGroups(todayHourMap),
      earlierGroups: sortGroups(earlierBucketMap)
    };
  }

  function normalizeState(raw) {
    var state = raw && typeof raw === "object" ? raw : {};
    var generatedAtMs = parseIsoMs(state.generatedAt);
    var browserNowMs = Date.now();
    // Use generatedAt for relative durations/day when inspecting an older snapshot (>10m),
    // while always comparing freshness strictly against browserNowMs.
    var refNowMs = (generatedAtMs !== null && Math.abs(browserNowMs - generatedAtMs) > 600000)
      ? generatedAtMs
      : browserNowMs;

    var repoFull = cleanStr(state.repo);
    var productName = repoFull
      ? (repoFull.indexOf("/") !== -1 ? repoFull.split("/").pop() : repoFull)
      : "not reported";

    var lanesIndex = buildLanesIndex(state);
    var opRefs = collectOperatorRefs(state);
    var attachedLanes = new Set();

    // Needs you rail
    var nyRaw = state.boardReport && state.boardReport.needsYou;
    var needsYouReported = Boolean(nyRaw && nyRaw.reported !== false && Array.isArray(nyRaw.entries));
    var needsYouEntries = [];
    if (needsYouReported) {
      for (var i = 0; i < nyRaw.entries.length; i++) {
        var ne = nyRaw.entries[i];
        if (!ne || typeof ne !== "object") continue;
        var askedMs = parseIsoMs(ne.asked);
        needsYouEntries.push({
          id: "ny-" + i,
          question: cleanStr(ne.question) || "not reported",
          unblocks: cleanStr(ne.unblocks) || "not reported",
          askedMs: askedMs,
          ageCompact: askedMs !== null ? fmtCompactDuration(refNowMs - askedMs) : null
        });
      }
    }

    var release = buildReleasePipeline(state, lanesIndex, opRefs, refNowMs, attachedLanes);
    var goals = buildGoalPipelines(state, lanesIndex, refNowMs, attachedLanes);
    var otherWork = buildOtherWork(state, lanesIndex, attachedLanes);
    var timeline = buildTimeline(state, lanesIndex, refNowMs);

    return {
      generatedAtMs: generatedAtMs,
      refNowMs: refNowMs,
      repoFull: repoFull,
      productName: productName,
      lanesIndex: lanesIndex,
      needsYou: {
        reported: needsYouReported,
        entries: needsYouEntries
      },
      release: release,
      goals: goals,
      otherWork: otherWork,
      timeline: timeline
    };
  }

  /* ------------------------------------------------------------------------
     Application State (Survives 15s Polls)
     ------------------------------------------------------------------------ */

  var appState = {
    vm: null,
    lastSignature: null,
    lastGeneratedAtMs: null,
    lastGoodFetchMs: null,
    isOffline: false,
    themeMode: "auto",
    // Selection: { scope: 'pipeline' | 'tray', pipelineId, kind: 'stage' | 'avatar' | 'tray-lane', id }
    selected: null,
    expandedNeeds: new Set(),
    expandedPrGroups: new Set(),
    drawerOpen: false,
    pollTimer: null,
    freshnessTimer: null
  };

  /* ------------------------------------------------------------------------
     Rendering Helpers & Focus Preservation
     ------------------------------------------------------------------------ */

  function renderSectionSafe(el, sectionLabel, renderFn) {
    if (!el) return;
    var activeEl = document.activeElement;
    var savedFocusKey = (activeEl && el.contains(activeEl) && activeEl.dataset)
      ? activeEl.dataset.focusKey
      : null;

    try {
      el.innerHTML = renderFn();
    } catch (_) {
      el.innerHTML = '<p class="not-reported">' + esc(sectionLabel) + ": not reported (render error)</p>";
    }

    if (savedFocusKey) {
      var target = el.querySelector('[data-focus-key="' + cssEscapeAttr(savedFocusKey) + '"]');
      if (target && typeof target.focus === "function") {
        target.focus({ preventScroll: true });
      }
    }
  }

  function cssEscapeAttr(val) {
    return String(val).replace(/\\/g, "\\\\").replace(/"/g, '\\"');
  }

  function renderAvatarHtml(av, pipelineId, stageId) {
    var focusKey = "av:" + pipelineId + ":" + stageId + ":" + av.key;
    var isSelected = Boolean(
      appState.selected &&
      appState.selected.scope === "pipeline" &&
      appState.selected.pipelineId === pipelineId &&
      appState.selected.kind === "avatar" &&
      appState.selected.stageId === stageId &&
      appState.selected.id === av.key
    );

    var dotClass = av.kind === "you"
      ? "is-you"
      : (av.working ? "is-working" : "is-quiet");

    var ariaParts = [av.name];
    if (av.kind === "you") {
      ariaParts.push("waiting on operator");
      if (av.contextText) ariaParts.push(av.contextText);
    } else {
      ariaParts.push(av.working ? "working" : "quiet");
      if (av.lane && av.lane.waitingOn) ariaParts.push("waiting on " + av.lane.waitingOn);
      else if (av.lane && av.lane.now) ariaParts.push(av.lane.now);
    }

    var titleText = ariaParts.join(" — ");

    return (
      '<button type="button" class="avatar-chip' +
      (av.kind === "you" ? " is-you" : "") +
      (isSelected ? " is-selected" : "") +
      '" data-action="select-avatar"' +
      ' data-pipeline="' + esc(pipelineId) + '"' +
      ' data-stage="' + esc(stageId) + '"' +
      ' data-avatar="' + esc(av.key) + '"' +
      ' data-focus-key="' + esc(focusKey) + '"' +
      ' aria-expanded="' + (isSelected ? "true" : "false") + '"' +
      ' aria-label="' + esc(ariaParts.join(", ")) + '"' +
      ' title="' + esc(titleText) + '">' +
        '<span class="avatar-mono" style="--av-bg:' + esc(av.colorVar) + '">' + esc(av.monogram) + "</span>" +
        '<span class="avatar-name">' + esc(av.name) + "</span>" +
        '<span class="live-dot ' + dotClass + '" aria-hidden="true"></span>' +
      "</button>"
    );
  }

  function renderStageHtml(stage, pipeline, refNowMs) {
    var focusKey = "st:" + pipeline.id + ":" + stage.id;
    var isSelected = Boolean(
      appState.selected &&
      appState.selected.scope === "pipeline" &&
      appState.selected.pipelineId === pipeline.id &&
      appState.selected.kind === "stage" &&
      appState.selected.id === stage.id
    );

    var sinceChip = stage.sinceMs !== null ? fmtCompactDuration(refNowMs - stage.sinceMs) : null;
    var ownerText = stage.ownerLabel || "not reported";

    var ariaLabel = stage.fullText + ", " + stage.stateLabel.toLowerCase() + ", owner " + ownerText;
    if (stage.reason) ariaLabel += ", " + stage.reason;

    var titleParts = [stage.fullText, "State: " + stage.stateLabel, "Owner: " + ownerText];
    if (stage.reason) titleParts.push("Waiting on: " + stage.reason);
    if (stage.sinceMs !== null) titleParts.push("Since: " + parisDateTime(stage.sinceMs));

    var extraClasses = "";
    if (stage.kind === "anchor") extraClasses += " is-anchor";
    if (stage.kind === "endpoint") extraClasses += " is-endpoint";
    if (isSelected) extraClasses += " is-selected";

    var avatarsHtml = "";
    if (stage.avatars && stage.avatars.length > 0) {
      avatarsHtml = '<div class="stage-avatars">';
      for (var i = 0; i < stage.avatars.length; i++) {
        avatarsHtml += renderAvatarHtml(stage.avatars[i], pipeline.id, stage.id);
      }
      avatarsHtml += "</div>";
    }

    return (
      '<div class="stage-node">' +
        '<button type="button" class="stage-btn st-' + esc(stage.state) + extraClasses + '"' +
        ' data-action="select-stage"' +
        ' data-pipeline="' + esc(pipeline.id) + '"' +
        ' data-stage="' + esc(stage.id) + '"' +
        ' data-focus-key="' + esc(focusKey) + '"' +
        ' aria-expanded="' + (isSelected ? "true" : "false") + '"' +
        ' aria-label="' + esc(ariaLabel) + '"' +
        ' title="' + esc(titleParts.join("\n")) + '">' +
          '<div class="stage-top">' +
            '<span class="stage-glyph">' + (STAGE_ICONS[stage.state] || STAGE_ICONS.queued) + "</span>" +
            '<span class="stage-state-lbl">' + esc(stage.stateLabel) + "</span>" +
            (sinceChip ? '<span class="stage-since">' + esc(sinceChip) + "</span>" : "") +
          "</div>" +
          '<div class="stage-text">' + esc(stage.shortText) + "</div>" +
        "</button>" +
        avatarsHtml +
      "</div>"
    );
  }

  function renderLaneDetailFields(lane, refNowMs) {
    var statusLabel = lane.working ? "Working" : (lane.live ? "Quiet (live)" : "Not live");
    if (lane.stale) statusLabel += " · Stale manifest";
    var waitSince = lane.sinceMs !== null
      ? "waiting " + fmtDetailedDuration(refNowMs - lane.sinceMs) + " (since " + parisDateTime(lane.sinceMs) + ")"
      : "since: not reported";
    var manifestStr = fmtManifestAge(lane.manifestAgeHours);
    if (lane.manifestUpdatedAt) {
      var mMs = parseIsoMs(lane.manifestUpdatedAt);
      if (mMs !== null) manifestStr += " (" + parisDateTime(mMs) + ")";
    }

    return (
      '<dl class="detail-grid">' +
        '<div class="detail-field"><dt>Session status</dt><dd>' + esc(statusLabel) + (lane.sessionTab ? " · tab: " + esc(lane.sessionTab) : "") + "</dd></div>" +
        '<div class="detail-field"><dt>Working toward</dt><dd>' + esc(lane.forText || "not reported") + "</dd></div>" +
        '<div class="detail-field"><dt>Now</dt><dd>' + esc(lane.now || "not reported") + "</dd></div>" +
        '<div class="detail-field"><dt>Waiting on</dt><dd>' + esc(lane.waitingOn || "None reported") + "</dd></div>" +
        '<div class="detail-field"><dt>Waiting since</dt><dd>' + esc(waitSince) + "</dd></div>" +
        '<div class="detail-field"><dt>Manifest age</dt><dd>' + esc(manifestStr) + "</dd></div>" +
        '<div class="detail-field"><dt>Owns</dt><dd>' + esc(lane.owns || "not reported") + "</dd></div>" +
      "</dl>"
    );
  }

  function renderPipelineDetailHtml(pipeline, refNowMs) {
    var sel = appState.selected;
    if (!sel || sel.scope !== "pipeline" || sel.pipelineId !== pipeline.id) return "";

    var stage = null;
    var stageIdToFind = sel.kind === "stage" ? sel.id : sel.stageId;
    for (var i = 0; i < pipeline.stages.length; i++) {
      if (pipeline.stages[i].id === stageIdToFind) {
        stage = pipeline.stages[i];
        break;
      }
    }
    if (!stage) return "";

    var closeBtn = (
      '<button type="button" class="detail-close" data-action="close-detail"' +
      ' data-focus-key="close:' + esc(pipeline.id) + '" aria-label="Close detail panel">' +
      CLOSE_ICON +
      "</button>"
    );

    // Avatar detail selected
    if (sel.kind === "avatar") {
      var av = null;
      for (var a = 0; a < stage.avatars.length; a++) {
        if (stage.avatars[a].key === sel.id) {
          av = stage.avatars[a];
          break;
        }
      }
      if (!av) return "";

      if (av.kind === "you") {
        var qsHtml = "";
        if (av.linkedQuestions && av.linkedQuestions.length > 0) {
          qsHtml = '<div class="detail-sublist">';
          for (var q = 0; q < av.linkedQuestions.length; q++) {
            qsHtml += '<div class="detail-lane-card"><p class="detail-lane-line">' + esc(av.linkedQuestions[q]) + "</p></div>";
          }
          qsHtml += "</div>";
        }
        var sinceYou = stage.sinceMs !== null
          ? "waiting " + fmtDetailedDuration(refNowMs - stage.sinceMs) + " (since " + parisDateTime(stage.sinceMs) + ")"
          : "since: not reported";
        return (
          '<div class="detail-panel" role="region" aria-label="Operator action detail">' +
            '<div class="detail-head">' +
              '<div class="detail-title-wrap">' +
                '<div class="detail-badges">' +
                  '<span class="pipeline-status-tag st-operator">' + STAGE_ICONS.operator + " Operator decision needed</span>" +
                "</div>" +
                '<h3 class="detail-title">' + esc(stage.fullText) + "</h3>" +
              "</div>" +
              closeBtn +
            "</div>" +
            '<dl class="detail-grid">' +
              '<div class="detail-field"><dt>Needs your call</dt><dd>' + esc(av.contextText || stage.reason || "not reported") + "</dd></div>" +
              '<div class="detail-field"><dt>Waiting since</dt><dd>' + esc(sinceYou) + "</dd></div>" +
              '<div class="detail-field"><dt>Pipeline</dt><dd>' + esc(pipeline.fullTitle) + "</dd></div>" +
            "</dl>" +
            qsHtml +
          "</div>"
        );
      }

      // Lane avatar detail
      var lane = av.lane;
      return (
        '<div class="detail-panel" role="region" aria-label="Session detail for ' + esc(lane.name) + '">' +
          '<div class="detail-head">' +
            '<div class="detail-title-wrap">' +
              '<div class="detail-badges">' +
                '<span class="avatar-mono" style="--av-bg:' + esc(lane.colorVar) + '">' + esc(lane.monogram) + "</span>" +
                '<span class="pipeline-status-tag st-' + esc(stage.state) + '">On stage: ' + esc(stage.shortText) + "</span>" +
              "</div>" +
              '<h3 class="detail-title">' + esc(lane.name) + (lane.sessionTitle ? " — " + esc(lane.sessionTitle) : "") + "</h3>" +
            "</div>" +
            closeBtn +
          "</div>" +
          renderLaneDetailFields(lane, refNowMs) +
        "</div>"
      );
    }

    // Stage detail selected
    var sinceStr = stage.sinceMs !== null
      ? "waiting " + fmtDetailedDuration(refNowMs - stage.sinceMs) + " (since " + parisDateTime(stage.sinceMs) + ")"
      : "since: not reported";

    var attachedLaneCards = "";
    var laneAvatars = (stage.avatars || []).filter(function (x) { return x.kind === "lane" && x.lane; });
    if (laneAvatars.length > 0) {
      attachedLaneCards = '<div class="detail-sublist">';
      for (var lc = 0; lc < laneAvatars.length; lc++) {
        var ln = laneAvatars[lc].lane;
        attachedLaneCards += (
          '<div class="detail-lane-card">' +
            '<div class="detail-lane-head">' +
              '<span class="avatar-mono" style="--av-bg:' + esc(ln.colorVar) + '">' + esc(ln.monogram) + "</span>" +
              "<span>" + esc(ln.name) + "</span>" +
              '<span class="muted">· ' + (ln.working ? "working" : "quiet") + " · manifest " + esc(fmtManifestAge(ln.manifestAgeHours)) + "</span>" +
            "</div>" +
            '<p class="detail-lane-line"><strong>Now:</strong> ' + esc(ln.now || "not reported") + "</p>" +
            '<p class="detail-lane-line"><strong>Owns:</strong> ' + esc(ln.owns || "not reported") + "</p>" +
          "</div>"
        );
      }
      attachedLaneCards += "</div>";
    }

    return (
      '<div class="detail-panel" role="region" aria-label="Stage detail">' +
        '<div class="detail-head">' +
          '<div class="detail-title-wrap">' +
            '<div class="detail-badges">' +
              '<span class="pipeline-status-tag st-' + esc(stage.state) + '">' +
                (STAGE_ICONS[stage.state] || STAGE_ICONS.queued) + " " + esc(stage.stateLabel) +
              "</span>" +
            "</div>" +
            '<h3 class="detail-title">' + esc(stage.fullText) + "</h3>" +
          "</div>" +
          closeBtn +
        "</div>" +
        '<dl class="detail-grid">' +
          '<div class="detail-field"><dt>Owner</dt><dd>' + esc(stage.ownerLabel || "not reported") + "</dd></div>" +
          '<div class="detail-field"><dt>Waiting on</dt><dd>' + esc(stage.reason || "not reported") + "</dd></div>" +
          '<div class="detail-field"><dt>Waiting since</dt><dd>' + esc(sinceStr) + "</dd></div>" +
          '<div class="detail-field"><dt>Goal</dt><dd>' + esc(pipeline.fullTitle) + "</dd></div>" +
        "</dl>" +
        attachedLaneCards +
      "</div>"
    );
  }

  function renderPipelineCardHtml(pipeline, refNowMs) {
    var count = pipeline.stages.length;
    var isCompact = count >= 8;
    var isWrapped = count > 12;
    var wrapCols = Math.ceil(count / 2);

    var trackClasses = "flow-track";
    if (isCompact) trackClasses += " is-compact";
    if (isWrapped) trackClasses += " is-wrapped";

    var trackStyle = "--stage-count:" + count + ";--wrap-cols:" + wrapCols + ";--progress-ratio:" + (pipeline.progressRatio || 0) + ";";

    var stagesHtml = "";
    for (var i = 0; i < count; i++) {
      stagesHtml += renderStageHtml(pipeline.stages[i], pipeline, refNowMs);
    }

    var metaHtml = "";
    if (pipeline.isRelease) {
      metaHtml = (
        '<span class="pipeline-status-tag st-' + esc(pipeline.statusState) + '">' +
          (STAGE_ICONS[pipeline.statusState] || "") + " " + esc(pipeline.statusLabel) +
        "</span>" +
        '<span class="release-fraction">' +
          esc(pipeline.doneCount) + "/" + esc(pipeline.totalSteps) + " <small>steps</small>" +
        "</span>"
      );
    } else {
      metaHtml = (
        '<span class="pipeline-status-tag st-' + esc(pipeline.statusState) + '">' +
          (STAGE_ICONS[pipeline.statusState] || "") + " " + esc(pipeline.statusLabel) +
        "</span>" +
        (pipeline.waitCompact
          ? '<span class="pipeline-wait-badge" title="' + esc("Since " + parisDateTime(pipeline.sinceMs)) + '">waiting ' + esc(pipeline.waitCompact) + "</span>"
          : '<span class="pipeline-wait-badge">since: not reported</span>')
      );
    }

    var etaHtml = pipeline.isRelease && pipeline.eta
      ? '<span class="pipeline-eta" title="' + esc("ETA: " + pipeline.eta) + '">ETA: ' + esc(pipeline.eta) + "</span>"
      : "";

    return (
      '<article class="pipeline-card' + (pipeline.isRelease ? " is-release" : "") + '" data-pipeline-id="' + esc(pipeline.id) + '">' +
        '<div class="pipeline-head">' +
          '<div class="pipeline-title-group">' +
            '<h2 class="pipeline-title" title="' + esc(pipeline.fullTitle) + '">' + esc(pipeline.title) + "</h2>" +
            etaHtml +
          "</div>" +
          '<div class="pipeline-meta">' + metaHtml + "</div>" +
        "</div>" +
        '<div class="' + trackClasses + '" style="' + trackStyle + '">' +
          (pipeline.isRelease ? '<div class="flow-progress-fill" aria-hidden="true"></div>' : "") +
          stagesHtml +
        "</div>" +
        renderPipelineDetailHtml(pipeline, refNowMs) +
      "</article>"
    );
  }

  /* ------------------------------------------------------------------------
     Section Renderers (Each Isolated in try/catch)
     ------------------------------------------------------------------------ */

  function renderHeader(vm) {
    var nameEl = document.getElementById("product-name");
    var verdictEl = document.getElementById("release-verdict");
    var shippedEl = document.getElementById("last-shipped");
    var needsChip = document.getElementById("needs-you-chip");
    var needsCountEl = document.getElementById("needs-you-count");
    var todayBadge = document.getElementById("today-btn-count");

    try {
      if (nameEl) {
        nameEl.textContent = vm.productName;
        nameEl.title = vm.repoFull || "Repository: not reported";
      }
      document.title = (vm.productName !== "not reported" ? vm.productName + " — " : "") + "Flow";

      if (verdictEl) {
        verdictEl.className = "verdict-pill st-" + vm.release.verdictState;
        verdictEl.innerHTML = (STAGE_ICONS[vm.release.verdictState] || STAGE_ICONS.queued) + " <span>" + esc(vm.release.verdictText) + "</span>";
      }

      if (shippedEl) {
        var ls = vm.release.lastShipped;
        if (ls) {
          var nameHtml = ls.url
            ? '<a href="' + esc(ls.url) + '" target="_blank" rel="noopener noreferrer">' + esc(ls.name) + "</a>"
            : esc(ls.name);
          var ageTxt = ls.ageCompact ? " · " + esc(ls.ageCompact) + " ago" : "";
          shippedEl.innerHTML = "Last shipped " + nameHtml + ageTxt;
          shippedEl.title = ls.atMs ? "Shipped " + parisDateTime(ls.atMs) : "";
        } else {
          shippedEl.textContent = "Last shipped: not reported";
          shippedEl.title = "";
        }
      }

      if (needsChip && needsCountEl) {
        needsChip.classList.remove("has-needs", "is-calm");
        if (!vm.needsYou.reported) {
          needsCountEl.textContent = "—";
          needsChip.title = "Needs you: not reported";
          needsChip.setAttribute("aria-label", "Needs you: not reported");
        } else {
          var cnt = vm.needsYou.entries.length;
          needsCountEl.textContent = String(cnt);
          if (cnt > 0) needsChip.classList.add("has-needs");
          else needsChip.classList.add("is-calm");
          needsChip.title = cnt > 0 ? cnt + " item(s) waiting on you — jump to list" : "Nothing needs you";
          needsChip.setAttribute("aria-label", "Needs you: " + cnt);
        }
      }

      if (todayBadge) {
        if (vm.timeline.reported) {
          var totalToday = vm.timeline.todayEventsCount + vm.timeline.todayPrsCount;
          todayBadge.textContent = String(totalToday);
          todayBadge.hidden = false;
        } else {
          todayBadge.hidden = true;
        }
      }
    } catch (_) {
      if (verdictEl) verdictEl.textContent = "Header: not reported (render error)";
    }
  }

  function renderNeedsYou(vm) {
    var el = document.getElementById("needs-you-section");
    if (!el) return;

    el.classList.toggle("has-items", vm.needsYou.reported && vm.needsYou.entries.length > 0);

    renderSectionSafe(el, "Needs you", function () {
      if (!vm.needsYou.reported) {
        return '<p class="not-reported">Needs you: not reported</p>';
      }
      var entries = vm.needsYou.entries;
      if (entries.length === 0) {
        return (
          '<p class="needs-calm">' +
            STAGE_ICONS.done +
            "<span>Nothing needs you</span>" +
          "</p>"
        );
      }

      var cards = "";
      for (var i = 0; i < entries.length; i++) {
        var item = entries[i];
        var expanded = appState.expandedNeeds.has(item.id);
        var ageStr = item.ageCompact ? item.ageCompact + " ago" : "asked: not reported";
        var ageTitle = item.askedMs !== null ? "Asked " + parisDateTime(item.askedMs) : "Asked time not reported";

        cards += (
          '<button type="button" class="needs-card' + (expanded ? " is-expanded" : "") + '"' +
          ' data-action="toggle-need"' +
          ' data-need-id="' + esc(item.id) + '"' +
          ' data-focus-key="need:' + esc(item.id) + '"' +
          ' aria-expanded="' + (expanded ? "true" : "false") + '"' +
          ' title="' + esc(item.question + "\nUnblocks: " + item.unblocks) + '">' +
            '<div class="needs-card-row">' +
              '<span class="needs-q">' + esc(item.question) + "</span>" +
              '<span class="needs-age" title="' + esc(ageTitle) + '">' + esc(ageStr) + "</span>" +
            "</div>" +
            '<div class="needs-unblocks">' +
              '<span class="needs-arrow" aria-hidden="true">→</span>' +
              '<span class="needs-unblocks-text"><strong>unblocks:</strong> ' + esc(item.unblocks) + "</span>" +
            "</div>" +
          "</button>"
        );
      }

      return (
        '<div class="needs-rail-head">' +
          '<h2 class="eyebrow">Needs you (' + entries.length + ")</h2>" +
        "</div>" +
        '<div class="needs-cards">' + cards + "</div>"
      );
    });
  }

  function renderRelease(vm) {
    var el = document.getElementById("release-section");
    renderSectionSafe(el, "Release", function () {
      if (!vm.release.reported || !vm.release.pipeline) {
        return (
          '<article class="pipeline-card is-release">' +
            '<div class="pipeline-head"><h2 class="pipeline-title">Next release</h2></div>' +
            '<p class="not-reported">Release: not reported</p>' +
          "</article>"
        );
      }
      return renderPipelineCardHtml(vm.release.pipeline, vm.refNowMs);
    });
  }

  function renderGoals(vm) {
    var el = document.getElementById("goals-section");
    renderSectionSafe(el, "Goals", function () {
      if (!vm.goals.reported) {
        return (
          '<div class="section-bar"><h2 class="eyebrow">Active goals</h2></div>' +
          '<div class="pipeline-card"><p class="not-reported">Goals: not reported</p></div>'
        );
      }
      if (vm.goals.pipelines.length === 0) {
        return (
          '<div class="section-bar"><h2 class="eyebrow">Active goals</h2><span class="section-count">0</span></div>' +
          '<div class="pipeline-card"><p class="not-reported">No additional goal pipelines reported</p></div>'
        );
      }

      var html = (
        '<div class="section-bar">' +
          '<h2 class="eyebrow">Active goals</h2>' +
          '<span class="section-count">' + vm.goals.pipelines.length + " pipelines</span>" +
        "</div>" +
        '<div class="goals-stack">'
      );
      for (var i = 0; i < vm.goals.pipelines.length; i++) {
        html += renderPipelineCardHtml(vm.goals.pipelines[i], vm.refNowMs);
      }
      html += "</div>";
      return html;
    });
  }

  function renderOtherWork(vm) {
    var el = document.getElementById("other-work-section");
    renderSectionSafe(el, "Other work", function () {
      var ow = vm.otherWork;
      if (!ow.reported) {
        return (
          '<div class="tray-head"><h2 class="eyebrow">Other work</h2></div>' +
          '<p class="not-reported">Other work: not reported</p>'
        );
      }

      var totalSessions = ow.activeSessions.length + ow.quietSessions.length;
      var metaParts = [];
      if (ow.unattachedLanes.length > 0) metaParts.push(ow.unattachedLanes.length + " lanes");
      if (totalSessions > 0) metaParts.push(totalSessions + " other sessions");
      var countText = metaParts.length > 0 ? metaParts.join(" · ") : "none";

      if (ow.unattachedLanes.length === 0 && totalSessions === 0) {
        return (
          '<div class="tray-head"><h2 class="eyebrow">Other work</h2><span class="section-count">0</span></div>' +
          '<p class="not-reported">All lanes are attached to pipelines · no other sessions</p>'
        );
      }

      var groupsHtml = '<div class="tray-groups">';

      // Unattached lanes
      if (ow.unattachedLanes.length > 0) {
        groupsHtml += '<div class="tray-group"><span class="tray-sublabel">Lanes not attached to a goal</span><div class="tray-chips">';
        for (var i = 0; i < ow.unattachedLanes.length; i++) {
          var lane = ow.unattachedLanes[i];
          var isSel = Boolean(
            appState.selected &&
            appState.selected.scope === "tray" &&
            appState.selected.id === lane.name
          );
          var waitShort = lane.waitingOn ? "waiting: " + lane.waitingOn : (lane.now || "not reported");
          var titleFull = lane.name + " — " + (lane.forText || "not reported") + (lane.waitingOn ? "\nWaiting on: " + lane.waitingOn : "");

          groupsHtml += (
            '<button type="button" class="tray-lane-chip' + (isSel ? " is-selected" : "") + '"' +
            ' data-action="select-tray-lane"' +
            ' data-lane="' + esc(lane.name) + '"' +
            ' data-focus-key="tray:' + esc(lane.name) + '"' +
            ' aria-expanded="' + (isSel ? "true" : "false") + '"' +
            ' aria-label="' + esc(lane.name + ", " + (lane.working ? "working" : "quiet") + ", " + (lane.forText || "not reported")) + '"' +
            ' title="' + esc(titleFull) + '">' +
              '<span class="avatar-mono" style="--av-bg:' + esc(lane.colorVar) + '">' + esc(lane.monogram) + "</span>" +
              '<div class="tray-lane-body">' +
                '<div class="tray-lane-top">' +
                  "<span>" + esc(lane.name) + "</span>" +
                  '<span class="live-dot ' + (lane.working ? "is-working" : "is-quiet") + '" aria-hidden="true"></span>' +
                  '<span class="tray-lane-for">' + esc(lane.forText || "not reported") + "</span>" +
                "</div>" +
                '<span class="tray-lane-wait">' + esc(waitShort) + "</span>" +
              "</div>" +
            "</button>"
          );
        }
        groupsHtml += "</div></div>";
      }

      // Active otherSessions
      if (ow.activeSessions.length > 0) {
        groupsHtml += '<div class="tray-group"><span class="tray-sublabel">Other sessions — working (' + ow.activeSessions.length + ')</span><div class="tray-chips">';
        for (var a = 0; a < ow.activeSessions.length; a++) {
          var s = ow.activeSessions[a];
          groupsHtml += (
            '<div class="session-chip" title="' + esc(s.session + " / " + s.tab + " — working") + '">' +
              '<span class="live-dot is-working" aria-hidden="true"></span>' +
              '<span class="session-chip-name">' + esc(s.session) + "</span>" +
              '<span class="session-chip-tab">/ ' + esc(s.tab) + "</span>" +
              '<span class="session-chip-state">working</span>' +
            "</div>"
          );
        }
        groupsHtml += "</div></div>";
      }

      // Quiet otherSessions (grouped and muted)
      if (ow.quietSessions.length > 0) {
        groupsHtml += '<div class="tray-group"><span class="tray-sublabel">Quiet (' + ow.quietSessions.length + ')</span><div class="tray-chips">';
        for (var q = 0; q < ow.quietSessions.length; q++) {
          var qs = ow.quietSessions[q];
          var quietDur = qs.quietMs !== null ? fmtCompactDuration(qs.quietMs) : null;
          groupsHtml += (
            '<div class="session-chip is-quiet" title="' + esc(qs.session + " / " + qs.tab + " — quiet" + (quietDur ? " " + quietDur : "")) + '">' +
              '<span class="live-dot is-quiet" aria-hidden="true"></span>' +
              '<span class="session-chip-name">' + esc(qs.session) + "</span>" +
              '<span class="session-chip-tab">/ ' + esc(qs.tab) + "</span>" +
              '<span class="session-chip-state">quiet' + (quietDur ? " " + esc(quietDur) : "") + "</span>" +
            "</div>"
          );
        }
        groupsHtml += "</div></div>";
      }

      groupsHtml += "</div>";

      // Inline detail if a tray lane is selected
      var detailHtml = "";
      if (appState.selected && appState.selected.scope === "tray") {
        var selLane = vm.lanesIndex.lookup(appState.selected.id);
        if (selLane) {
          detailHtml = (
            '<div class="detail-panel" role="region" aria-label="Lane detail for ' + esc(selLane.name) + '">' +
              '<div class="detail-head">' +
                '<div class="detail-title-wrap">' +
                  '<div class="detail-badges">' +
                    '<span class="avatar-mono" style="--av-bg:' + esc(selLane.colorVar) + '">' + esc(selLane.monogram) + "</span>" +
                    '<span class="muted">' + esc(selLane.name) + "</span>" +
                  "</div>" +
                  '<h3 class="detail-title">' + esc(selLane.sessionTitle || selLane.forText || selLane.name) + "</h3>" +
                "</div>" +
                '<button type="button" class="detail-close" data-action="close-detail" data-focus-key="close:tray" aria-label="Close detail panel">' +
                  CLOSE_ICON +
                "</button>" +
              "</div>" +
              renderLaneDetailFields(selLane, vm.refNowMs) +
            "</div>"
          );
        }
      }

      return (
        '<div class="tray-head">' +
          '<h2 class="eyebrow">Other work</h2>' +
          '<span class="section-count">' + esc(countText) + "</span>" +
        "</div>" +
        groupsHtml +
        detailHtml
      );
    });
  }

  function renderTimelineHourGroup(group) {
    var html = '<section class="hour-group"><div class="hour-label">' + esc(group.label) + "</div>";

    if (group.events.length > 0) {
      html += '<ul class="event-list">';
      for (var i = 0; i < group.events.length; i++) {
        var ev = group.events[i];
        var avHtml = ev.lane
          ? '<span class="avatar-mono" style="--av-bg:' + esc(ev.lane.colorVar) + '" title="' + esc(ev.lane.name) + '">' + esc(ev.lane.monogram) + "</span>"
          : "";
        html += (
          '<li class="event-row">' +
            '<span class="event-time">' + esc(ev.timeLabel) + "</span>" +
            avHtml +
            '<span class="event-title">' + esc(ev.title) + "</span>" +
          "</li>"
        );
      }
      html += "</ul>";
    }

    if (group.prs.length > 0) {
      var expanded = appState.expandedPrGroups.has(group.key);
      var prLabel = group.prs.length === 1 ? "1 PR merged" : group.prs.length + " PRs merged";
      html += (
        '<div class="pr-group">' +
          '<button type="button" class="pr-toggle"' +
          ' data-action="toggle-pr-group"' +
          ' data-pr-key="' + esc(group.key) + '"' +
          ' data-focus-key="pr:' + esc(group.key) + '"' +
          ' aria-expanded="' + (expanded ? "true" : "false") + '">' +
            CHEV_ICON +
            "<span>" + esc(prLabel) + "</span>" +
          "</button>"
      );

      if (expanded) {
        html += '<ul class="pr-list">';
        for (var p = 0; p < group.prs.length; p++) {
          var pr = group.prs[p];
          var numTxt = pr.number ? "#" + pr.number : "#?";
          var laneTag = pr.lane ? ' <span class="muted">(' + esc(pr.lane.name) + ")</span>" : "";
          var linkHtml = pr.url
            ? '<a href="' + esc(pr.url) + '" target="_blank" rel="noopener noreferrer">' + esc(pr.title) + "</a>"
            : "<span>" + esc(pr.title) + "</span>";
          html += (
            '<li class="pr-item">' +
              '<span class="pr-num mono">' + esc(numTxt) + "</span>" +
              "<span>" + linkHtml + laneTag + "</span>" +
            "</li>"
          );
        }
        html += "</ul>";
      }

      html += "</div>";
    }

    html += "</section>";
    return html;
  }

  function renderTodayDrawer(vm) {
    var titleEl = document.getElementById("today-drawer-title");
    var totalsEl = document.getElementById("today-drawer-totals");
    var bodyEl = document.getElementById("today-drawer-body");

    var tl = vm.timeline;
    if (titleEl) {
      titleEl.textContent = "Today — " + tl.todayLabel;
    }
    if (totalsEl) {
      if (!tl.reported) {
        totalsEl.textContent = "not reported";
      } else {
        var evTxt = tl.eventsReported
          ? tl.todayEventsCount + (tl.todayEventsCount === 1 ? " event" : " events")
          : "events: not reported";
        var prTxt = tl.todayPrsCount + (tl.todayPrsCount === 1 ? " merged PR" : " merged PRs");
        totalsEl.textContent = evTxt + " — " + prTxt;
      }
    }

    renderSectionSafe(bodyEl, "Today", function () {
      if (!tl.reported) {
        return '<p class="not-reported">Events: not reported</p>';
      }

      var html = "";
      if (!tl.eventsReported) {
        html += '<p class="not-reported">Events: not reported</p>';
      }

      if (tl.todayHours.length === 0 && tl.earlierGroups.length === 0) {
        return html + '<p class="not-reported">No events or merged PRs recorded</p>';
      }

      if (tl.todayHours.length === 0) {
        html += '<p class="not-reported">No activity recorded today</p>';
      } else {
        for (var i = 0; i < tl.todayHours.length; i++) {
          html += renderTimelineHourGroup(tl.todayHours[i]);
        }
      }

      if (tl.earlierGroups.length > 0) {
        html += '<div class="earlier-divider">Earlier</div>';
        for (var j = 0; j < tl.earlierGroups.length; j++) {
          html += renderTimelineHourGroup(tl.earlierGroups[j]);
        }
      }

      return html;
    });
  }

  function renderAll(vm) {
    renderHeader(vm);
    renderNeedsYou(vm);
    renderRelease(vm);
    renderGoals(vm);
    renderOtherWork(vm);
    renderTodayDrawer(vm);
    updateFreshnessDisplay();
  }

  /* ------------------------------------------------------------------------
     Freshness Ticker (1s interval, never re-renders pipelines)
     ------------------------------------------------------------------------ */

  function updateFreshnessDisplay() {
    var el = document.getElementById("freshness-text");
    if (!el) return;
    if (appState.lastGeneratedAtMs === null) {
      el.textContent = "updated: not reported";
      el.classList.remove("is-stale");
      el.title = "Snapshot timestamp not reported";
      return;
    }
    var ageMs = Math.max(0, Date.now() - appState.lastGeneratedAtMs);
    el.textContent = fmtFreshness(ageMs);
    el.classList.toggle("is-stale", ageMs > 120000);
    el.title = "Generated " + parisDateTime(appState.lastGeneratedAtMs);
  }

  function updateOfflineBanner() {
    var banner = document.getElementById("offline-banner");
    var text = document.getElementById("offline-text");
    if (!banner || !text) return;

    if (!appState.isOffline) {
      banner.hidden = true;
      return;
    }
    var refMs = appState.lastGeneratedAtMs !== null ? appState.lastGeneratedAtMs : appState.lastGoodFetchMs;
    var hhmm = refMs !== null ? parisHHMM(refMs) : null;
    text.textContent = hhmm
      ? "Offline — showing data from " + hhmm
      : "Offline — unable to load /state.json";
    banner.hidden = false;
  }

  /* ------------------------------------------------------------------------
     Theme Controller (auto / light / dark, honours ?theme=)
     ------------------------------------------------------------------------ */

  function initTheme() {
    var mode = "auto";
    try {
      var param = new URLSearchParams(window.location.search).get("theme");
      if (param === "light" || param === "dark" || param === "auto") {
        mode = param;
      } else {
        var stored = window.localStorage.getItem("flow-theme");
        if (stored === "light" || stored === "dark") mode = stored;
      }
    } catch (_) {}
    applyTheme(mode, false);
  }

  function applyTheme(mode, syncUrl) {
    appState.themeMode = mode;
    if (mode === "light" || mode === "dark") {
      document.documentElement.dataset.theme = mode;
    } else {
      delete document.documentElement.dataset.theme;
    }

    try {
      if (mode === "auto") window.localStorage.removeItem("flow-theme");
      else window.localStorage.setItem("flow-theme", mode);
    } catch (_) {}

    if (syncUrl) {
      try {
        var url = new URL(window.location.href);
        if (mode === "auto") url.searchParams.delete("theme");
        else url.searchParams.set("theme", mode);
        window.history.replaceState(null, "", url.toString());
      } catch (_) {}
    }

    var btn = document.getElementById("theme-toggle");
    var iconEl = document.getElementById("theme-icon");
    var labelEl = document.getElementById("theme-label");
    var nextMode = mode === "auto" ? "light" : (mode === "light" ? "dark" : "auto");
    var cap = mode.charAt(0).toUpperCase() + mode.slice(1);
    var nextCap = nextMode.charAt(0).toUpperCase() + nextMode.slice(1);

    if (iconEl) iconEl.innerHTML = THEME_ICONS[mode] || THEME_ICONS.auto;
    if (labelEl) labelEl.textContent = cap;
    if (btn) btn.setAttribute("aria-label", "Theme: " + cap + " (switch to " + nextCap + ")");
  }

  /* ------------------------------------------------------------------------
     Today Drawer Focus Trap-Lite & Lifecycle
     ------------------------------------------------------------------------ */

  function openDrawer() {
    var drawer = document.getElementById("today-drawer");
    var backdrop = document.getElementById("drawer-backdrop");
    var trigger = document.getElementById("today-btn");
    if (!drawer || !backdrop) return;

    appState.drawerOpen = true;
    drawer.hidden = false;
    backdrop.hidden = false;
    if (trigger) trigger.setAttribute("aria-expanded", "true");

    // Allow transition on next frame
    window.requestAnimationFrame(function () {
      drawer.classList.add("is-open");
      backdrop.classList.add("is-open");
    });

    var closeBtn = document.getElementById("today-close-btn");
    if (closeBtn) closeBtn.focus();
  }

  function closeDrawer() {
    var drawer = document.getElementById("today-drawer");
    var backdrop = document.getElementById("drawer-backdrop");
    var trigger = document.getElementById("today-btn");
    if (!drawer || !backdrop || !appState.drawerOpen) return;

    appState.drawerOpen = false;
    drawer.classList.remove("is-open");
    backdrop.classList.remove("is-open");
    if (trigger) trigger.setAttribute("aria-expanded", "false");

    var reduced = window.matchMedia && window.matchMedia("(prefers-reduced-motion: reduce)").matches;
    if (reduced) {
      drawer.hidden = true;
      backdrop.hidden = true;
    } else {
      window.setTimeout(function () {
        if (!appState.drawerOpen) {
          drawer.hidden = true;
          backdrop.hidden = true;
        }
      }, 220);
    }

    if (trigger) trigger.focus();
  }

  function trapDrawerTab(event) {
    var drawer = document.getElementById("today-drawer");
    if (!drawer || !appState.drawerOpen) return;
    var focusables = drawer.querySelectorAll(
      'button:not([disabled]), a[href], [tabindex]:not([tabindex="-1"])'
    );
    if (!focusables.length) return;
    var first = focusables[0];
    var last = focusables[focusables.length - 1];
    if (event.shiftKey && document.activeElement === first) {
      event.preventDefault();
      last.focus();
    } else if (!event.shiftKey && document.activeElement === last) {
      event.preventDefault();
      first.focus();
    }
  }

  /* ------------------------------------------------------------------------
     Event Delegation
     ------------------------------------------------------------------------ */

  function rerenderAffectedPipeline(pipelineId) {
    if (!appState.vm) return;
    if (pipelineId === "release") renderRelease(appState.vm);
    else renderGoals(appState.vm);
  }

  function handleInteractionClick(event) {
    var btn = event.target.closest("[data-action]");
    if (!btn || !appState.vm) return;
    var action = btn.dataset.action;

    if (action === "select-stage") {
      var pId = btn.dataset.pipeline;
      var sId = btn.dataset.stage;
      var prev = appState.selected;
      var same = prev && prev.scope === "pipeline" && prev.pipelineId === pId && prev.kind === "stage" && prev.id === sId;
      appState.selected = same ? null : { scope: "pipeline", pipelineId: pId, kind: "stage", id: sId };
      if (prev && prev.scope === "pipeline" && prev.pipelineId !== pId) rerenderAffectedPipeline(prev.pipelineId);
      if (prev && prev.scope === "tray") renderOtherWork(appState.vm);
      rerenderAffectedPipeline(pId);
      return;
    }

    if (action === "select-avatar") {
      var apId = btn.dataset.pipeline;
      var asId = btn.dataset.stage;
      var avKey = btn.dataset.avatar;
      var prevA = appState.selected;
      var sameA = prevA && prevA.scope === "pipeline" && prevA.pipelineId === apId && prevA.kind === "avatar" && prevA.stageId === asId && prevA.id === avKey;
      appState.selected = sameA ? null : { scope: "pipeline", pipelineId: apId, kind: "avatar", stageId: asId, id: avKey };
      if (prevA && prevA.scope === "pipeline" && prevA.pipelineId !== apId) rerenderAffectedPipeline(prevA.pipelineId);
      if (prevA && prevA.scope === "tray") renderOtherWork(appState.vm);
      rerenderAffectedPipeline(apId);
      return;
    }

    if (action === "select-tray-lane") {
      var laneName = btn.dataset.lane;
      var prevT = appState.selected;
      var sameT = prevT && prevT.scope === "tray" && prevT.id === laneName;
      appState.selected = sameT ? null : { scope: "tray", id: laneName };
      if (prevT && prevT.scope === "pipeline") rerenderAffectedPipeline(prevT.pipelineId);
      renderOtherWork(appState.vm);
      return;
    }

    if (action === "close-detail") {
      var prevC = appState.selected;
      appState.selected = null;
      if (prevC && prevC.scope === "pipeline") rerenderAffectedPipeline(prevC.pipelineId);
      else if (prevC && prevC.scope === "tray") renderOtherWork(appState.vm);
      return;
    }

    if (action === "toggle-need") {
      var nId = btn.dataset.needId;
      if (appState.expandedNeeds.has(nId)) appState.expandedNeeds.delete(nId);
      else appState.expandedNeeds.add(nId);
      renderNeedsYou(appState.vm);
      return;
    }

    if (action === "toggle-pr-group") {
      var prKey = btn.dataset.prKey;
      if (appState.expandedPrGroups.has(prKey)) appState.expandedPrGroups.delete(prKey);
      else appState.expandedPrGroups.add(prKey);
      renderTodayDrawer(appState.vm);
    }
  }

  /* ------------------------------------------------------------------------
     Polling & Payload Diffing
     ------------------------------------------------------------------------ */

  function computeSignature(raw) {
    if (!raw || typeof raw !== "object") return "null";
    try {
      // Ignore top-level generatedAt-only churn so untouched polls never re-render
      var clone = Object.assign({}, raw);
      delete clone.generatedAt;
      return JSON.stringify(clone);
    } catch (_) {
      return String(Date.now());
    }
  }

  function fetchState() {
    return window.fetch("/state.json", { cache: "no-store" })
      .then(function (resp) {
        if (!resp.ok) throw new Error("HTTP " + resp.status);
        return resp.json();
      })
      .then(function (raw) {
        appState.isOffline = false;
        appState.lastGoodFetchMs = Date.now();
        appState.lastGeneratedAtMs = raw && typeof raw === "object" ? parseIsoMs(raw.generatedAt) : null;
        updateOfflineBanner();
        updateFreshnessDisplay();

        var sig = computeSignature(raw);
        if (sig === appState.lastSignature && appState.vm !== null) {
          return;
        }
        appState.lastSignature = sig;
        appState.vm = normalizeState(raw);
        renderAll(appState.vm);
      })
      .catch(function () {
        appState.isOffline = true;
        updateOfflineBanner();
        if (appState.vm === null) {
          // Render explicit "not reported" placeholders on initial offline load
          appState.vm = normalizeState({});
          renderAll(appState.vm);
        }
      });
  }

  function startPolling() {
    stopPolling();
    if (!document.hidden) {
      appState.pollTimer = window.setInterval(function () {
        if (!document.hidden) fetchState();
      }, POLL_MS);
    }
  }

  function stopPolling() {
    if (appState.pollTimer !== null) {
      window.clearInterval(appState.pollTimer);
      appState.pollTimer = null;
    }
  }

  /* ------------------------------------------------------------------------
     Bootstrap
     ------------------------------------------------------------------------ */

  function init() {
    initTheme();

    var themeBtn = document.getElementById("theme-toggle");
    if (themeBtn) {
      themeBtn.addEventListener("click", function () {
        var next = appState.themeMode === "auto" ? "light" : (appState.themeMode === "light" ? "dark" : "auto");
        applyTheme(next, true);
      });
    }

    var todayBtn = document.getElementById("today-btn");
    if (todayBtn) {
      todayBtn.addEventListener("click", function () {
        if (appState.drawerOpen) closeDrawer();
        else openDrawer();
      });
    }

    var closeBtn = document.getElementById("today-close-btn");
    if (closeBtn) closeBtn.addEventListener("click", closeDrawer);

    var backdrop = document.getElementById("drawer-backdrop");
    if (backdrop) backdrop.addEventListener("click", closeDrawer);

    var needsChip = document.getElementById("needs-you-chip");
    if (needsChip) {
      needsChip.addEventListener("click", function () {
        var rail = document.getElementById("needs-you-section");
        if (rail) {
          var reduced = window.matchMedia && window.matchMedia("(prefers-reduced-motion: reduce)").matches;
          rail.scrollIntoView({ behavior: reduced ? "auto" : "smooth", block: "nearest" });
        }
      });
    }

    document.addEventListener("click", handleInteractionClick);

    document.addEventListener("keydown", function (event) {
      if (event.key === "Escape") {
        if (appState.drawerOpen) {
          event.preventDefault();
          closeDrawer();
        } else if (appState.selected) {
          event.preventDefault();
          var prev = appState.selected;
          appState.selected = null;
          if (prev.scope === "pipeline") rerenderAffectedPipeline(prev.pipelineId);
          else if (prev.scope === "tray") renderOtherWork(appState.vm);
        }
      } else if (event.key === "Tab" && appState.drawerOpen) {
        trapDrawerTab(event);
      }
    });

    document.addEventListener("visibilitychange", function () {
      if (document.hidden) {
        stopPolling();
      } else {
        fetchState();
        startPolling();
      }
    });

    appState.freshnessTimer = window.setInterval(updateFreshnessDisplay, 1000);

    fetchState();
    startPolling();
  }

  // Expose pure normalise hook only if a test harness inspects window.__flowTest
  if (typeof window !== "undefined") {
    window.__flowTest = {
      normalizeState: normalizeState,
      extractRefs: extractRefs,
      extractWaitOwner: extractWaitOwner
    };
  }

  if (typeof document !== "undefined") {
    if (document.readyState === "loading") {
      document.addEventListener("DOMContentLoaded", init);
    } else {
      init();
    }
  }
})();
