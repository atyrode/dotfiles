"use strict";
// Personal localhost orchestration dashboard: state, formatters, flash-free region patching,
// collapsible Sessions sidebar, Open PRs & Lane drawers, dependency map with neighbor highlighting.
let S = /*STATE*/null;
let B = S.board;

const $ = (s, r = document) => r.querySelector(s);
const $$ = (s, r = document) => [...r.querySelectorAll(s)];
const esc = (s) => String(s ?? "").replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" })[c]);
const cleanTokens = (s) => String(s ?? "").replace(/\{\{\s*ticket\s*:\s*(\d+)\s*\}\}/gi, "ticket #$1");

// ---------------------------------------------------------------- crafted line icons
const PATHS = {
  find: '<circle cx="10.5" cy="10.5" r="6.5"/><path d="m16 16 5 5"/>',
  capacity: '<path d="M3 18a10 10 0 1 1 18 0H3ZM12 14l5-6M5 12h1M12 6v1M18 12h1"/><circle cx="12" cy="14" r="1"/>',
  landed: '<path d="M5 12.5l4.5 4.5L19 7.5"/>',
  pr: '<circle cx="6" cy="6" r="2.5"/><circle cx="6" cy="18" r="2.5"/><circle cx="18" cy="18" r="2.5"/><path d="M6 8.5v7M18 15.5v-5a4 4 0 0 0-4-4h-2.5"/><path d="M13.5 4.5L11 6.5l2.5 2"/>',
  you: '<circle cx="12" cy="8.5" r="3.2"/><path d="M5.5 19.5c.7-3.4 3.2-5 6.5-5s5.8 1.6 6.5 5"/>',
  refresh: '<path d="M20 12a8 8 0 1 1-2.4-5.7"/><path d="M20 4.5V9h-4.5"/>',
  close: '<path d="M6 6l12 12M18 6L6 18"/>',
  arrow: '<path d="M5 12h14M13 6l6 6-6 6"/>',
  out: '<path d="M14 5h5v5M19 5l-8 8"/><path d="M19 14v4a1 1 0 0 1-1 1H6a1 1 0 0 1-1-1V6a1 1 0 0 1 1-1h4"/>',
  moon: '<path d="M20 14.5A8 8 0 0 1 9.5 4 8 8 0 1 0 20 14.5Z"/>',
  sun: '<circle cx="12" cy="12" r="4"/><path d="M12 3v2M12 19v2M4.9 4.9l1.4 1.4M17.7 17.7l1.4 1.4M3 12h2M19 12h2M4.9 19.1l1.4-1.4M17.7 6.3l1.4-1.4"/>',
  wait: '<circle cx="12" cy="12" r="8.5"/><path d="M12 7.5V12l3 2"/>',
  free: '<path d="M4 12h9"/><path d="M10 8l4 4-4 4"/><path d="M17 5v14"/>',
  sidebar: '<rect x="3.5" y="4.5" width="17" height="15" rx="2.5"/><path d="M9.5 4.5v15"/>',
  chevron: '<path d="M9 6l6 6-6 6"/>',
  terminal: '<rect x="3.5" y="4.5" width="17" height="15" rx="2.5"/><path d="M7.5 10l3 2.5-3 2.5M12.5 15h4"/>',
  rocket: '<path d="M14.5 4.5c2.8 0 5 2.2 5 5 0 3.2-2.6 6.2-6.5 8.5l-4.5-4.5c2.3-3.9 5.3-6.5 8.5-6.5Z"/><path d="M8.5 13.5L5 14.5 6 11"/><path d="M11 16l-1 3.5 3.5-1"/><circle cx="14.5" cy="9.5" r="1.2"/>',
  pause: '<rect x="6.5" y="5" width="3.5" height="14" rx="1"/><rect x="14" y="5" width="3.5" height="14" rx="1"/>',
  map: '<circle cx="12" cy="12" r="2.5"/><circle cx="5.5" cy="6.5" r="2"/><circle cx="18.5" cy="6.5" r="2"/><circle cx="18.5" cy="17.5" r="2"/><circle cx="5.5" cy="17.5" r="2"/><path d="M7.2 7.8l2.8 2.4M16.8 7.8L14 10.2M16.8 16.2L14 13.8M7.2 16.2l2.8-2.4"/>',
  grid: '<rect x="4" y="4" width="6.5" height="6.5" rx="1.5"/><rect x="13.5" y="4" width="6.5" height="6.5" rx="1.5"/><rect x="4" y="13.5" width="6.5" height="6.5" rx="1.5"/><rect x="13.5" y="13.5" width="6.5" height="6.5" rx="1.5"/>',
  checkCircle: '<circle cx="12" cy="12" r="9"/><path d="M8.5 12.5l2.3 2.3 4.7-5"/>',
  info: '<circle cx="12" cy="12" r="9"/><path d="M12 11v5M12 8h.01"/>',
};
const ic = (n, cls = "") => `<svg class="ic ${cls}" viewBox="0 0 24 24" aria-hidden="true">${PATHS[n] ?? ""}</svg>`;

// ---------------------------------------------------------------- formatters & selectors
const age = (h) => (h == null ? "" : h < 1 ? `${Math.max(1, Math.round(h * 60))}m` : h < 48 ? `${Math.round(h)}h` : `${Math.round(h / 24)}d`);
const ageVerbose = (h) => (h == null ? "" : h < 1 ? `${Math.max(1, Math.round(h * 60))} min` : h < 48 ? `${Math.round(h)} h` : `${Math.round(h / 24)} d`);
const lane = (id) => B.lanes.find((l) => l.id === id);
const rawLane = (id) => (S.lanes ?? []).find((l) => l.id === id);
const item = (n) => (S.items ?? []).find((i) => i.number === n);
const label = (n) => cleanTokens(B.labels?.[n]?.text ?? `#${n}`);
const cap = (s) => (s ? s.charAt(0).toUpperCase() + s.slice(1) : "");
const paris = (iso, opts) => {
  try { return new Intl.DateTimeFormat("en-GB", { timeZone: "Europe/Paris", ...opts }).format(new Date(iso)); }
  catch { return String(iso ?? ""); }
};
const clock = (iso) => paris(iso, { hour: "2-digit", minute: "2-digit" });
const parisDate = (iso) => paris(iso, { year: "numeric", month: "2-digit", day: "2-digit" });
let displayedDay = parisDate(Date.now());
const mergedToday = (i) => i.state === "merged" && parisDate(i.updatedAt) === displayedDay;
const runSource = (run) => run.sha ? run.sha.slice(0, 8) : `Run #${run.id}`;
const deployedSource = () => {
  const run = S.releaseRun;
  return run?.status === "deployed" && run.deployedAt
    ? `Deployed ${runSource(run)} · ${paris(run.deployedAt, { day: "numeric", month: "short" })}`
    : "Deployment unknown";
};
const boardReport = () => S.boardReport ?? {
  reported: false,
  goals: { reported: false },
  needsYou: { reported: false },
  release: { reported: false },
  lanes: { reported: false },
  timeline: { reported: false },
};
const releaseChecklist = () => B.releaseChecklist ?? {
  reported: false,
  status: "not-reported",
  label: "Not reported",
  tone: "quiet",
  doneCount: 0,
  remainingCount: 0,
  skipped: 0,
  steps: [],
  blockers: [],
};
const productionPin = () => {
  const run = S.releaseRun;
  if (run?.status === "deployed" && run.sha) return runSource(run);
  if (B.release?.pin) return B.release.pin.slice(0, 8);
  if (S.release?.lastShipped?.name) return S.release.lastShipped.name;
  return "unknown";
};
const skippedTag = (n) => (n > 0 ? `<span class="skipped-note" title="${n} malformed line${n === 1 ? "" : "s"} skipped">${n} skipped</span>` : "");
const releaseLaneChip = () => {
  const rc = releaseChecklist();
  if (rc.reported) return `<span class="chip tone ${rc.tone}">${esc(rc.label)}</span>`;
  const r = B.release;
  return `<span class="chip tone ${r.light === "green" ? "teal" : r.light}">${esc(cap(r.state))}</span>`;
};

function laneTabName(l) {
  const raw = rawLane(l.id);
  return raw?.session?.tab || l.tab || l.name;
}
function laneShortCode(l) {
  const t = laneTabName(l).replace(/[^a-zA-Z0-9]/g, "");
  return (t.slice(0, 3) || l.id.slice(0, 3)).toUpperCase();
}
function laneStateMeta(l) {
  if (l.state === "working") return { cls: "working", label: "Working", short: "Working", tone: "teal" };
  if (l.state === "waiting on you") return { cls: "waiting", label: "Waiting on you", short: "Waiting", tone: "you" };
  if (l.state === "idle") return { cls: "idle", label: "Idle", short: "Idle", tone: "quiet" };
  return { cls: "none", label: "No session", short: "No session", tone: "quiet" };
}
function laneStateLine(l) {
  const m = laneStateMeta(l);
  if (l.state === "no session" || l.quietMs == null) return m.label;
  if (l.state === "working" && l.quietMs < 60_000) return "Working now";
  return `${m.label} · ${age(l.quietMs / 36e5)} ago`;
}
const laneChip = (id) => `<span class="chip">${esc(lane(id)?.name ?? id.toUpperCase())}</span>`;
const askLaneChip = (a) => (a.laneLabel ? `<span class="chip">${esc(a.laneLabel)}</span>` : laneChip(a.lane));
const askLane = (a) => a.laneLabel ?? lane(a.lane)?.name ?? (a.lane ? a.lane.toUpperCase() : "Session");

const PR_STATE = {
  blocked: ["Blocked", "red"],
  changes: ["Changes requested", "amber"],
  ready: ["In review", "teal"],
  approved: ["Approved", "teal"],
  draft: ["Draft", "quiet"],
  open: ["Open", "quiet"],
  merged: ["Merged", "teal"],
};
const STATUS = {
  asked: (a) => `Waiting on you${a.ageHours != null ? ` for ${ageVerbose(a.ageHours)}` : ""}`,
  flagged: (a) => `Decision flagged in Suivi${a.ageHours != null ? ` ${ageVerbose(a.ageHours)} ago` : ""}`,
  replied: () => "Replied — waiting on lane follow-up",
  "not-asked": () => "Queued by lane — not asked yet",
  unspecified: () => "Queued by lane — not asked yet",
  "not-due": () => "Not due yet",
  delegated: () => "Handled by release owner",
};

function onHold(key) {
  return key && S.held?.some((h) => h.sessionKey === key);
}
function activeAsks() {
  return B.asks.filter((a) => a.group === "yours");
}
function prBucket(it) {
  if (it.state === "blocked" || (it.heldBy && it.heldBy.length > 0) || it.blockerKind === "freeze" || it.blockerKind === "ci-capacity") {
    return "blocked";
  }
  if (it.state === "draft" || it.draft) return "draft";
  return "review";
}
const isOpenPR = (i) => i.kind === "pr" && i.state !== "merged";
function openPrsSummary() {
  const all = (S.items ?? [])
    .filter(isOpenPR)
    .sort((a, b) => {
      const rank = { blocked: 0, review: 1, draft: 2 };
      return rank[prBucket(a)] - rank[prBucket(b)] || b.ageHours - a.ageHours;
    });
  const draft = all.filter((i) => i.state === "draft" || i.draft);
  const review = all.filter((i) => i.state !== "draft" && !i.draft);
  const blocked = all.filter((i) => prBucket(i) === "blocked");
  return { all, review, draft, blocked };
}
let mergedCache, mergedItems, mergedDay;
function recentMerges() {
  if (mergedItems !== S.items || mergedDay !== displayedDay) {
    mergedItems = S.items;
    mergedDay = displayedDay;
    mergedCache = S.items.filter((i) => i.kind === "pr" && mergedToday(i)).sort((a, b) => b.updatedAt.localeCompare(a.updatedAt));
  }
  return mergedCache;
}
function sessionCounts() {
  const c = { working: 0, waiting: 0, idle: 0, none: 0 };
  for (const l of B.lanes ?? []) {
    const k = laneStateMeta(l).cls;
    c[k]++;
  }
  return c;
}

// ---------------------------------------------------------------- UI state (preserved on fast refresh)
const served = location.protocol.startsWith("http");
let offline = false;
let shellMounted = false;
let current = null;
let selectedLane = null;
let lastDrawerTrigger = null;
let prFilter = { status: "all", lane: "all" };
let sidebarCollapsed = false;
let sidebarMobileOpen = false;
let otherSessionsExpanded = false;
let lanesViewMode = "auto"; // "auto" | "map" | "cards"
let releaseExpanded = false;
const laneWorkExpanded = new Set();
let hoveredLane = null;
let lastMapSig = "";
const focusFeedback = new Map(); // paneId -> { text, at }

try {
  sidebarCollapsed = localStorage.getItem("orch.sidebarCollapsed") === "1";
} catch { /* ignore storage restrictions */ }

// ---------------------------------------------------------------- flash-free patching & focus preservation
function getFocusDescriptor(el) {
  if (!el || el === document.body) return null;
  if (el.id) return { type: "id", value: el.id };
  for (const attr of ["data-focus-key", "data-open", "data-pr-status", "data-pr-lane", "data-lane-view", "data-toggle-other", "data-close", "data-hold", "data-unhold", "data-focus", "data-expand-release", "data-expand-work"]) {
    if (el.hasAttribute(attr)) return { type: "attr", attr, value: el.getAttribute(attr) };
  }
  return null;
}
function findFocusTarget(root, desc) {
  if (!desc || !root) return null;
  if (desc.type === "id") return document.getElementById(desc.value);
  const v = desc.value ?? "";
  return root.querySelector(`[${desc.attr}="${CSS.escape(v)}"]`);
}
function isExternalModalOpen() {
  if (document.querySelector("dialog[open]")) return true;
  for (const el of document.querySelectorAll('[role="dialog"], .modal, [aria-modal="true"]')) {
    if (el.id === "drawer") continue;
    if (el.offsetParent !== null || getComputedStyle(el).display !== "none") return true;
  }
  return false;
}
function patchHTML(el, html) {
  if (!el) return false;
  if (el._lastHtml === html) return false;

  const active = document.activeElement;
  const focusInside = !!(active && el.contains(active));
  const focusDesc = focusInside ? getFocusDescriptor(active) : null;

  // Save scroll positions of scrollable containers inside el (like sidebar-body or drawer-body)
  const scrollMap = new Map();
  if (el.scrollTop) scrollMap.set("__self__", el.scrollTop);
  for (const sc of el.querySelectorAll("[data-scroll-keep]")) {
    scrollMap.set(sc.getAttribute("data-scroll-keep"), sc.scrollTop);
  }

  el.innerHTML = html;
  el._lastHtml = html;

  if (scrollMap.has("__self__")) el.scrollTop = scrollMap.get("__self__");
  for (const sc of el.querySelectorAll("[data-scroll-keep]")) {
    const key = sc.getAttribute("data-scroll-keep");
    if (scrollMap.has(key)) sc.scrollTop = scrollMap.get(key);
  }

  if (focusInside && focusDesc) {
    const nextFocus = findFocusTarget(el, focusDesc);
    if (nextFocus && typeof nextFocus.focus === "function") {
      nextFocus.focus({ preventScroll: true });
    }
  }
  return true;
}

// ---------------------------------------------------------------- shared inline renderers
function answerLink(a, cls) {
  if (!a.answer) return "";
  if (a.answer.where === "github") return `<a class="${cls}" target="_blank" rel="noopener" href="${esc(a.answer.url)}">Approve on GitHub ${ic("out", "ic-sm")}</a>`;
  const pane = a.answer.paneId;
  return pane ? `<button class="${cls}" data-focus="${pane}" ${served ? "" : "disabled"}>Answer in Tern ${ic("terminal", "ic-sm")}</button>` : "";
}
function holdButton({ sessionKey }, compact = false) {
  if (!sessionKey) return "";
  const restore = onHold(sessionKey);
  const action = restore ? "Restore" : "Hold";
  const title = restore ? "Restore session to Needs you" : "Hide this session from Needs you until restored";
  return `<button class="${compact ? "iconbtn" : "hold-control"}" data-${restore ? "unhold" : "hold"}="${esc(sessionKey)}" title="${title}" aria-label="${title}" ${served ? "" : "disabled"}>${ic(restore ? "free" : "pause", "ic-sm")}${compact ? "" : action}</button>`;
}
function extraLinks(a, cls) {
  const run = a.openUrl?.includes("/actions/runs/");
  return `${a.openUrl ? `<a class="${cls}" target="_blank" rel="noopener" href="${esc(a.openUrl)}">${run ? "Workflow run" : "View ticket"} ${ic("out", "ic-sm")}</a>` : ""}${a.changelog ? `<a class="${cls}" target="_blank" rel="noopener" href="${esc(a.changelog)}">Changelog ${ic("out", "ic-sm")}</a>` : ""}`;
}
function section(title, html, n) {
  return html ? `<section><div class="eyebrow">${esc(title)}${n != null ? ` · ${n}` : ""}</div>${html}</section>` : "";
}

function itemRow(n) {
  const it = item(n);
  if (!it) return "";
  const [word, tone] = PR_STATE[it.state] ?? [cap(it.state), "quiet"];
  const note = it.blocker ? `Blocked: ${cleanTokens(it.blocker)}`
    : it.heldBy?.length ? "Held by landing freeze"
    : it.next ? `Next: ${cleanTokens(it.next)}` : "";
  return `<a class="row ${tone}" href="${esc(it.url)}" target="_blank" rel="noopener">
    <span class="dot"></span>
    <span class="l one">${esc(label(n))}</span>
    <span class="meta">${esc(word)}${it.ci === "red" ? " · CI red" : it.ci === "running" ? " · CI running" : ""} · #${n} ${ic("out", "ic-sm")}</span>
    ${note ? `<span class="more">${esc(note)}</span>` : ""}
  </a>`;
}
function prDetailRow(it) {
  const bucket = prBucket(it);
  const [word, tone] = it.heldBy?.length && it.state !== "blocked" ? ["Frozen", "amber"]
    : it.blockerKind === "ci-capacity" && it.state !== "blocked" ? ["CI slot wait", "amber"]
    : (PR_STATE[it.state] ?? [cap(it.state), "quiet"]);
  const chipTone = bucket === "blocked" ? (tone === "red" ? "red" : "amber") : tone;
  const note = it.blocker ? `Blocked: ${cleanTokens(it.blocker)}`
    : it.heldBy?.length ? "Held by landing freeze"
    : it.next ? `Next: ${cleanTokens(it.next)}` : "";
  return `<a class="pr-row ${chipTone}" href="${esc(it.url)}" target="_blank" rel="noopener">
    <span class="dot"></span>
    <span class="pr-title">${esc(cleanTokens(it.title))}</span>
    <span class="pr-ext">${ic("out", "ic-sm")}</span>
    <span class="pr-meta">${laneChip(it.lane)}<span class="chip tone ${chipTone}">${esc(word)}</span>${it.ci === "red" ? `<span class="chip tone red">CI red</span>` : it.ci === "running" ? `<span class="chip subtle">CI running</span>` : ""}<span>#${it.number}</span><span>${age(it.ageHours)}</span></span>
    ${note ? `<span class="more">${esc(note)}</span>` : ""}
  </a>`;
}
function laneWorkItem(it, showStatus = false) {
  const [word, tone] = PR_STATE[it.state] ?? [cap(it.state), "quiet"];
  const note = it.blocker ? `Blocked: ${cleanTokens(it.blocker)}`
    : it.heldBy?.length ? "Held by landing freeze"
    : it.next ? `Next: ${cleanTokens(it.next)}` : "";
  return `<a class="lane-item" target="_blank" rel="noopener" href="${esc(it.url)}">
    <span class="lane-item-title">${esc(cleanTokens(it.title))} <span class="muted">#${it.number}</span></span>
    <span class="meta">${showStatus ? `<span class="chip tone ${tone}">${esc(word)}</span>` : `<span>${age(it.ageHours)}</span>`}${it.ci === "red" ? `<span class="chip tone red">CI red</span>` : ""}${ic("out", "ic-sm")}</span>
    ${note ? `<span class="lane-item-sub">${esc(note)}</span>` : ""}
  </a>`;
}
function askRow(a) {
  return `<button class="row ${a.group === "yours" ? "you" : ""}" data-open="ask:${esc(a.id)}">
    <span class="dot"></span>
    <span class="l one">${esc(cleanTokens(a.label))}</span>
    <span class="meta">${a.unblocks > 1 ? `${ic("free", "ic-sm")}${a.unblocks}` : ""} ${askLaneChip(a)} ${a.ageHours != null ? age(a.ageHours) : ""}</span>
    ${a.answer ? `<span class="more">${a.answer.where === "github" ? "Approve on GitHub" : "Answer in Tern"}</span>` : ""}
  </button>`;
}

// ---------------------------------------------------------------- release notes markdown + {{ticket:N}} cleaner
function noteInline(s) {
  const re = /!\[[^\]]*\]\([^)]*\)|\{\{\s*ticket\s*:\s*(\d+)\s*\}\}|\[([^\]]+)\]\(([^)]+)\)|\*\*([^*]+)\*\*/gi;
  let out = "", start = 0;
  for (const m of s.matchAll(re)) {
    out += esc(s.slice(start, m.index));
    if (m[1]) {
      out += `<span class="ticket-chip">ticket #${esc(m[1])}</span>`;
    } else if (m[2]) {
      const sha = S.releaseRun?.sha;
      let url = null;
      if (/^(?:https:\/\/|\/|[^:]+$)/i.test(m[3]) && !/(?:^|\/)media\//i.test(m[3])) {
        try {
          if (/^https:\/\//i.test(m[3])) url = new URL(m[3]).href;
          else if (sha) url = new URL(m[3], `https://github.com/${S.repo}/blob/${sha}/release-notes/`).href;
        } catch { url = null; }
      }
      out += url ? `<a href="${esc(url)}" target="_blank" rel="noopener">${esc(cleanTokens(m[2]))}</a>` : esc(cleanTokens(m[2]));
    } else if (m[4]) {
      out += `<strong>${esc(cleanTokens(m[4]))}</strong>`;
    }
    start = m.index + m[0].length;
  }
  return out + esc(cleanTokens(s.slice(start)));
}
function noteHTML(text) {
  let list = false, out = "";
  for (const line of String(text ?? "").split("\n")) {
    const heading = /^(#{1,4})\s+(.+)$/.exec(line);
    const bullet = /^\s*[-*]\s+(.+)$/.exec(line);
    if (!bullet && list) { out += "</ul>"; list = false; }
    if (heading) out += `<h${heading[1].length + 2}>${noteInline(heading[2])}</h${heading[1].length + 2}>`;
    else if (bullet) { if (!list) { out += "<ul>"; list = true; } out += `<li>${noteInline(bullet[1])}</li>`; }
    else if (line.trim() && !/^\s*!\[/.test(line)) out += `<p>${noteInline(line)}</p>`;
  }
  return out + (list ? "</ul>" : "");
}

// ---------------------------------------------------------------- top bar & freshness
function currentTheme() {
  return document.documentElement.dataset.theme ?? (matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light");
}
function topbarHTML() {
  const sc = sessionCounts();
  const away = S.presence?.mode === "away";
  const dark = currentTheme() === "dark";
  const liveCount = sc.working + sc.waiting;
  return `<div class="topbar-inner">
    <div class="topbar-left">
      <button class="iconbtn sidebar-trigger" id="sidebar-toggle" title="Toggle sessions sidebar" aria-label="Toggle sessions sidebar" aria-controls="sidebar" aria-expanded="${mobileSidebar.matches ? sidebarMobileOpen : !sidebarCollapsed}">
        ${ic("sidebar")}
        <span class="trigger-label">Sessions</span>
        <span class="trigger-count">${liveCount}/${B.lanes.length}</span>
      </button>
      <span class="brand one"><span class="one">Atelier</span><span class="brand-sub">· myParcelle</span></span>
      <div class="pulse-strip" aria-label="Session activity summary">
        <span class="pulse-item"><span class="state-dot working"></span>${sc.working} active</span>
        ${sc.waiting ? `<span class="pulse-item" style="color:var(--you)"><span class="state-dot waiting"></span>${sc.waiting} paused</span>` : ""}
        <span class="pulse-item muted"><span class="state-dot idle"></span>${sc.idle} idle</span>
      </div>
      <a class="iconbtn capacity-link" href="#usage-host" title="Remaining capacity" aria-label="Jump to remaining capacity">${ic("capacity")}<span>Capacity</span></a>
    </div>
    <div class="topbar-right">
      <span class="fresh" id="fresh"></span>
      <button class="iconbtn" id="finder-toggle" title="Find session or PR (Ctrl / Cmd + K)" aria-label="Find session or PR" aria-haspopup="dialog" aria-keyshortcuts="Control+k Meta+k">${ic("find")}</button>
      <span class="presence-wrap">
        <button class="presence" id="presence" role="switch" aria-checked="${away}" ${served ? "" : "disabled"}>
          <span class="switch" aria-hidden="true"></span>
          <span>${away ? "Away" : "Available"}</span>
        </button>
        ${S.presence?.since ? `<span class="presence-since">since ${esc(clock(S.presence.since))}</span>` : ""}
      </span>
      ${served ? `<button class="iconbtn" id="refresh" title="Refresh state now" aria-label="Refresh state now">${ic("refresh")}</button>` : ""}
      <button class="iconbtn" id="theme" title="Switch to ${dark ? "light" : "dark"} theme" aria-label="Switch theme">${ic(dark ? "sun" : "moon")}</button>
    </div>
  </div>`;
}
function freshness() {
  const today = parisDate(Date.now());
  if (today !== displayedDay) {
    displayedDay = today;
    paint();
    return;
  }
  const el = $("#fresh");
  if (!el) return;
  const min = Math.max(0, Math.round((Date.now() - +new Date(S.generatedAt)) / 6e4));
  const when = offline
    ? "Server unreachable"
    : paris(S.generatedAt, { weekday: "short", day: "numeric", month: "short", hour: "2-digit", minute: "2-digit" });
  const rel = min < 1 ? "just now" : `${age(min / 60)} ago`;
  el.innerHTML = `<span class="when">${esc(when)} · </span><span>${esc(rel)}</span>`;
  el.classList.toggle("old", offline || min > 15);
}

// ---------------------------------------------------------------- collapsible left Sessions sidebar
function sidebarHTML() {
  const others = Array.isArray(S.otherSessions) ? S.otherSessions : [];

  const laneRows = (B.lanes ?? []).map((l) => {
    const tab = laneTabName(l);
    const showLaneTag = tab.toLowerCase() !== l.name.toLowerCase();
    const st = laneStateMeta(l);
    const isSel = selectedLane === l.id;
    const prs = l.workingOn.reduce((n, it) => isOpenPR(it) ? n + 1 : n, 0);
    const tip = `${tab}${showLaneTag ? ` (${l.name})` : ""} — ${laneStateLine(l)}`;
    const subCls = st.cls === "working" ? "state-working" : st.cls === "waiting" ? "state-waiting" : "";
    return `<button class="session-item ${isSel ? "is-selected" : ""}" data-open="lane:${esc(l.id)}" data-lane-id="${esc(l.id)}" ${l.needsYou ? 'data-needs="1"' : ""} title="${esc(tip)}" aria-current="${isSel ? "true" : "false"}">
      <span class="state-dot ${st.cls}" aria-hidden="true"></span>
      <span class="session-mini">${esc(laneShortCode(l))}</span>
      <span class="session-main">
        <span class="session-top">
          <span class="session-tab">${esc(tab)}</span>
          ${showLaneTag ? `<span class="session-lane-tag">${esc(l.name)}</span>` : ""}
        </span>
        <span class="session-sub ${subCls}">${onHold(rawLane(l.id)?.session?.sessionKey) ? "Held · " : ""}${esc(laneStateLine(l))}</span>
      </span>
      <span class="session-right">
        ${l.needsYou ? `<span class="chip tone you" title="${l.needsYou} waiting on you">${ic("you", "ic-sm")}${l.needsYou}<span class="sr-only"> waiting on you</span></span>` : ""}
        ${prs ? `<span class="chip subtle" title="${prs} open PR${prs === 1 ? "" : "s"}">${ic("pr", "ic-sm")}${prs}<span class="sr-only"> open pull requests</span></span>` : ""}
      </span>
    </button>`;
  }).join("");

  const otherSection = others.length ? `<div class="other-sessions" aria-label="Other non-orchestrated sessions">
    <button class="other-toggle" data-toggle-other aria-expanded="${otherSessionsExpanded}" aria-controls="other-sessions-list">
      ${ic("chevron", "ic-sm chev")}
      <span>Other sessions</span>
      <span class="muted">${others.length}</span>
      <span class="ro-tag">Not managed</span>
    </button>
    ${otherSessionsExpanded ? `<ul class="other-list" id="other-sessions-list">
      ${others.map((o) => {
        const held = onHold(o.sessionKey);
        const waiting = !held && S.liveAsks.some((a) => a.sessionKey === o.sessionKey);
        const dotCls = held ? "held" : waiting ? "waiting" : o.working ? "working" : "idle";
        const stateText = held ? "Held" : waiting ? "Waiting" : o.working ? "Working" : o.quietMs != null ? `Idle · ${age(o.quietMs / 36e5)}` : "Idle";
        return `<li class="other-row">
          <span class="state-dot ${dotCls}" aria-hidden="true"></span>
          <span class="session-main">
            <span class="other-tab" title="${esc(o.tab)}">${esc(o.tab || "Untitled tab")}</span>
            <span class="other-sub" title="${esc(o.session)}">${esc(o.session || "Session")} · ${esc(stateText)}</span>
          </span>
          ${o.paneId != null ? `<button class="iconbtn" data-focus="${esc(o.paneId)}" ${served ? "" : "disabled"} aria-label="Open ${esc(o.tab || "session")} in Tern" title="Open in Tern">${ic("terminal", "ic-sm")}</button>` : ""}
          ${holdButton(o, true)}
        </li>`;
      }).join("")}
    </ul>` : ""}
  </div>` : "";

  return `<div class="sidebar-head">
    <div class="sidebar-title-group">
      <span class="sidebar-title">Sessions</span>
      <span class="sidebar-meta">${B.lanes.length} managed</span>
    </div>
    <button class="iconbtn sidebar-collapse-btn" data-collapse-sidebar title="${sidebarCollapsed ? "Expand sessions sidebar" : "Collapse sessions sidebar"}" aria-label="${sidebarCollapsed ? "Expand sessions sidebar" : "Collapse sessions sidebar"}">
      ${ic("sidebar", "ic-sm")}
    </button>
    <button class="iconbtn sidebar-close" data-close-sidebar aria-label="Close sessions sidebar">
      ${ic("close", "ic-sm")}
    </button>
  </div>
  <div class="sidebar-body" data-scroll-keep="sidebar">
    ${laneRows}
    ${otherSection}
  </div>`;
}

// ---------------------------------------------------------------- goals strip (top of main view)
function goalsHTML() {
  const sec = boardReport().goals ?? { reported: false };
  const head = `<div class="goals-head">
    <h2 class="eyebrow">Goals</h2>
    ${sec.reported && sec.entries.length ? `<span class="count soft quiet">${sec.entries.length}</span>` : ""}
    ${sec.reported ? skippedTag(sec.skipped) : ""}
  </div>`;
  if (!sec.reported) return `${head}<p class="board-not-reported">Not reported</p>`;
  if (!sec.entries.length) return `${head}<p class="board-empty">No active goals</p>`;
  return `${head}<ul class="goals-list">${sec.entries.map((g) => {
    const hasWait = Boolean(g.waitingOn || g.owner);
    const waitHTML = hasWait
      ? `<span class="goal-wait"><span class="muted">Waiting on</span> ${g.waitingOn ? esc(cleanTokens(g.waitingOn)) : ""}${g.owner ? `${g.waitingOn ? " " : ""}<span class="chip subtle">${esc(cleanTokens(g.owner))}</span>` : ""}</span>`
      : "";
    const sinceHTML = g.since
      ? `<span class="goal-since mono" title="${esc(paris(g.since, { day: "numeric", month: "short", hour: "2-digit", minute: "2-digit" }))} Paris">since ${esc(clock(g.since))} Paris</span>`
      : "";
    return `<li class="goal-row">
      <span class="goal-name">${esc(cleanTokens(g.goal))}</span>
      ${(waitHTML || sinceHTML) ? `<span class="goal-meta">${waitHTML}${sinceHTML}</span>` : ""}
    </li>`;
  }).join("")}</ul>`;
}

// ---------------------------------------------------------------- summary strip (4 actionable tiles)
function summaryHTML() {
  const asks = activeAsks();
  const heldCount = (S.held ?? []).length;
  const prs = openPrsSummary();
  const merged = recentMerges();
  const r = B.release;
  const rc = releaseChecklist();
  const run = S.releaseRun?.id === r.currentRunId && r.currentRunId != null ? S.releaseRun : null;
  const prodPin = productionPin();

  // Tile 1: Needs you (from HIST.md ## Board ### Needs you)
  const needsSec = boardReport().needsYou ?? { reported: false };
  const needsEntries = needsSec.reported ? needsSec.entries : [];
  const needsTone = !needsSec.reported ? "quiet" : needsEntries.length ? "you" : "teal";
  const needsBody = !needsSec.reported
    ? `<p class="board-not-reported">Not reported</p>`
    : !needsEntries.length
      ? `<p class="board-calm">${ic("checkCircle", "ic-sm")}Nothing waiting on you</p>`
      : `<ul class="needs-list">${needsEntries.map((n) => `<li class="needs-item">
          <span class="needs-q">${esc(cleanTokens(n.question))}</span>
          ${(n.unblocks || n.asked) ? `<span class="needs-meta">
            ${n.unblocks ? `<span><span class="muted">Unblocks:</span> ${esc(cleanTokens(n.unblocks))}</span>` : ""}
            ${n.asked ? `<span class="mono" title="${esc(paris(n.asked, { day: "numeric", month: "short", hour: "2-digit", minute: "2-digit" }))} Paris">Asked ${esc(clock(n.asked))} Paris</span>` : ""}
          </span>` : ""}
        </li>`).join("")}</ul>`;

  // Tile 2: Actionable Open PRs derived from S.items
  const prTotal = prs.all.length;
  const prBar = prTotal
    ? `<span class="viz" aria-hidden="true">${prs.review.length ? `<i class="teal" style="flex:${prs.review.length}" title="${prs.review.length} non-draft"></i>` : ""}${prs.draft.length ? `<i class="dim" style="flex:${prs.draft.length}" title="${prs.draft.length} draft"></i>` : ""}</span>`
    : `<span class="viz" aria-hidden="true"><i class="off" style="flex:1"></i></span>`;

  // Tile 3: Merged today
  const mergedTotal = Math.min(B.shipped.total, merged.length);
  const mergedSub = "Since midnight, Paris";
  const mergedFoot = S.releaseRun?.status === "deployed" && S.releaseRun.deployedAt
    ? `Deployed ${paris(S.releaseRun.deployedAt, { day: "numeric", month: "short" })}`
    : "Deployment unknown";

  // Tile 4: Deployment / Release
  const deployMap = {
    waiting: ["Waiting for approval", "you"],
    deploying: ["Deploying", "teal"],
    deployed: ["Deployed", "teal"],
    failed: ["Deploy failed", "red"],
  };
  const hasRemaining = rc.reported && rc.remainingCount > 0;
  let depTitle, depTone, depSub, depFoot, depViz;
  if (hasRemaining) {
    depTitle = rc.label;
    depTone = rc.tone;
    const blockerOwners = [...new Set(rc.blockers.map((b) => b.owner).filter(Boolean))];
    depSub = rc.status === "blocked" && blockerOwners.length
      ? `Waiting on ${blockerOwners.join(", ")}`
      : `${rc.remainingCount} remaining · ${rc.doneCount} done`;
    depFoot = `Production: ${prodPin}`;
    depViz = `<span class="viz" aria-hidden="true">${rc.doneCount ? `<i class="teal" style="flex:${rc.doneCount}"></i>` : ""}<i class="${depTone}" style="flex:${rc.remainingCount}"></i></span>`;
  } else if (rc.reported) {
    const activeRun = run && (run.status === "waiting" || run.status === "deploying" || run.status === "failed") ? run : null;
    [depTitle, depTone] = activeRun ? (deployMap[activeRun.status] ?? [rc.label, rc.tone]) : [rc.label, rc.tone];
    depSub = rc.doneCount ? `${rc.doneCount}/${rc.steps.length} steps done` : "All checklist steps complete";
    depFoot = `Production: ${prodPin}`;
    depViz = `<span class="viz" aria-hidden="true"><i class="${depTone}" style="flex:1"></i></span>`;
  } else {
    [depTitle, depTone] = run
      ? (deployMap[run.status] ?? [cap(run.status), "amber"])
      : [cap(r.state), r.light === "green" ? "teal" : r.light];
    const stepIdx = run
      ? (run.recordedAt ? 3 : run.status === "deployed" ? 2 : run.status === "deploying" ? 1 : 0)
      : ({ frozen: 0, qualifying: 0, "waiting on go": 1, deploying: 2, shipped: 3 }[r.state] ?? -1);
    depSub = run
      ? `${runSource(run)}${run.status === "failed" && run.failedJob ? ` · ${run.failedJob}` : run.deployedAt ? ` · ${clock(run.deployedAt)}` : ""}`
      : r.blocker ? `Blocked: ${cleanTokens(r.blocker.label)}` : "No release blocker";
    depFoot = `Production: ${prodPin}`;
    depViz = `<span class="viz" aria-hidden="true">${[0, 1, 2, 3].map((i) => `<i style="flex:1" class="${i === stepIdx ? depTone : i < stepIdx ? "dim" : "off"}"></i>`).join("")}</span>`;
  }

  return `
    <div class="card tile tile-needs ${needsTone}">
      <div class="tile-head">
        <span class="eyebrow">Needs you</span>
        <span class="tile-head-right">
          ${needsSec.reported && needsEntries.length ? `<span class="count you">${needsEntries.length}</span>` : ""}
          ${needsSec.reported ? skippedTag(needsSec.skipped) : ""}
          ${ic("you")}
        </span>
      </div>
      <div class="tile-needs-body">${needsBody}</div>
      <div class="tile-needs-foot">
        <button class="text-link muted" data-open="asks">${asks.length ? `${asks.length} live ask${asks.length === 1 ? "" : "s"}` : "Decision queue"} →</button>
        ${heldCount ? `<span class="muted">${heldCount} on hold</span>` : ""}
      </div>
    </div>

    <div class="card tile ${prs.blocked.length ? "amber" : prTotal ? "teal" : "quiet"}">
      <button class="tile-main-btn" data-open="open-prs:all">
        <span class="tile-head"><span class="eyebrow">Open PRs</span>${ic("pr")}</span>
        <span class="tile-val">${prTotal}</span>
        ${prBar}
      </button>
      <div class="tile-chips" role="group" aria-label="Filter open pull requests">
        <button class="mini-filter teal" data-open="open-prs:review"><b>${prs.review.length}</b> non-draft</button>
        <span aria-hidden="true">·</span>
        <button class="mini-filter" data-open="open-prs:draft"><b>${prs.draft.length}</b> draft</button>
        <span aria-hidden="true">·</span>
        <button class="mini-filter ${prs.blocked.length ? "amber" : ""}" data-open="open-prs:blocked" title="Blocked PRs include drafts and non-drafts"><b>${prs.blocked.length}</b> blocked</button>
      </div>
    </div>

    <div class="card tile ${mergedTotal ? "teal" : "quiet"}">
      <button class="tile-main-btn" data-open="shipped">
        <span class="tile-head"><span class="eyebrow">Merged today</span>${ic("landed")}</span>
        <span class="tile-val">${mergedTotal}</span>
        <span class="tile-sub" title="${esc(mergedSub)}">${esc(mergedSub)}</span>
        <span class="tile-foot" title="${esc(mergedFoot)}">${esc(mergedFoot)}</span>
      </button>
    </div>

    <div class="card tile ${depTone}">
      <button class="tile-main-btn" data-scroll-release>
        <span class="tile-head"><span class="eyebrow">Release</span>${ic("rocket")}</span>
        <span class="tile-val status-val">${esc(depTitle)}</span>
        <span class="tile-sub" title="${esc(depSub)}">${esc(depSub)}</span>
        ${depViz}
        <span class="tile-foot" title="${esc(depFoot)}">${esc(depFoot)}</span>
      </button>
    </div>`;
}

// ---------------------------------------------------------------- attention & blockers panels
function askCardHTML(a) {
  return `<div class="ask-card">
    <span class="ask-accent" aria-hidden="true"></span>
    <div class="ask-content">
      <button class="ask-trigger" data-open="ask:${esc(a.id)}">
        <span class="ask-title" title="${esc(cleanTokens(a.label))}">${esc(cleanTokens(a.label))}</span>
        <span class="ask-meta">${askLaneChip(a)}${a.ageHours != null ? `<span>${a.deploy ? "waiting " : ""}${age(a.ageHours)}</span>` : ""}${a.more ? `<span>+${a.more} more</span>` : ""}</span>
      </button>
      <div class="ask-actions">${answerLink(a, "go")}${extraLinks(a, "go")}${holdButton(a)}</div>
    </div>
  </div>`;
}

function attentionHTML() {
  const asks = activeAsks();
  const held = S.held ?? [];
  const queuedCount = (B.asks ?? []).filter((a) => a.group !== "yours").length;
  const merges = recentMerges().slice(0, 5);

  let body = "";
  if (asks.length) {
    const laneAsks = asks.filter((a) => !a.laneLabel);
    const otherAsks = asks.filter((a) => a.laneLabel);
    body = laneAsks.map(askCardHTML).join("")
      + (otherAsks.length ? `<div class="eyebrow" style="margin-top:4px">Other sessions</div>${otherAsks.map(askCardHTML).join("")}` : "");
  } else {
    body = `<div class="calm-bar">${ic("checkCircle")}<span>Nothing waiting on you</span></div>`
      + (merges.length ? `<div class="recent-merges">
          <div class="recent-merges-head">
            <span class="eyebrow">Recent merges</span>
            <button class="text-link muted" data-open="shipped">All ${recentMerges().length}</button>
          </div>
          ${merges.map((it) => `<a class="merge-row" href="${esc(it.url)}" target="_blank" rel="noopener">
            <span class="merge-title" title="${esc(cleanTokens(it.title))}">${esc(cleanTokens(it.title))}</span>
            <span class="merge-meta">${laneChip(it.lane)}<span>#${it.number}</span><span>${age(it.ageHours)}</span></span>
          </a>`).join("")}
        </div>` : `<p class="calm-inline">No recent merges yet today.</p>`);
  }

  const hasFooter = held.length > 0 || queuedCount > 0;
  return `<div class="side-head">
      <div class="side-head-left">
        <h2>Needs you</h2>
        <span class="count ${asks.length ? "you" : "soft quiet"}">${asks.length}</span>
      </div>
      ${awaySummaryHTML() || (asks.length ? `<button class="text-link muted" data-open="asks">All items</button>` : "")}
    </div>
    <div class="side-body">${body}</div>
    ${hasFooter ? `<div class="side-foot">
      ${held.length ? `<button class="text-link" data-open="held">${ic("pause", "ic-sm")}${held.length} on hold · Restore</button>` : `<span></span>`}
      ${queuedCount ? `<button class="text-link muted" data-open="asks">${queuedCount} queued by lanes</button>` : ""}
    </div>` : ""}`;
}

function blockersHTML() {
  const causes = B.stuck ?? [];
  const total = causes.reduce((n, c) => n + c.items.length, 0);
  const prs = openPrsSummary();
  const TONE = { freeze: "amber", ci: "amber", conflict: "red", other: "red", queue: "quiet" };

  return `<div class="side-head">
      <div class="side-head-left">
        <h2>Blockers &amp; queues</h2>
        <span class="count ${total ? "amber" : "soft quiet"}">${total}</span>
      </div>
      ${total ? `<button class="text-link muted" data-open="stuck">Inspect</button>` : ""}
    </div>
    <div class="side-body">
      ${B.focus ? `<button class="blocker-row" data-open="item:${B.focus.number}">${ic("free", "ic-sm")}<span class="blocker-label">#${B.focus.number} · last dependency for ${B.focus.count} item${B.focus.count === 1 ? "" : "s"}</span>${ic("chevron", "ic-sm")}</button>` : ""}
      ${causes.length
        ? causes.map((c) => {
            const tone = TONE[c.id] ?? "amber";
            return `<button class="blocker-row ${tone}" data-open="stuck:${esc(c.id)}">
              <span class="light ${tone}" aria-hidden="true"></span>
              <span class="blocker-label">${esc(c.label)}</span>
              <span class="count soft ${tone}">${c.items.length}</span>
            </button>`;
          }).join("")
        : `<p class="calm-inline">No blocked PRs, freeze holds, or queue stalls.</p>`}
      ${prs.draft.length ? `<button class="text-link muted" data-open="open-prs:draft">${prs.draft.length} drafts ${ic("arrow", "ic-sm")}</button>` : ""}
    </div>`;
}

// ---------------------------------------------------------------- lanes panel + dependency map
function lanesHeadHTML(mapAvailable = canMap()) {
  const lanesSec = boardReport().lanes ?? { reported: false };
  return `<div class="panel-title-wrap">
      <h2 class="panel-title">Lanes &amp; dependencies</h2>
      <span class="panel-sub">${B.lanes.length} lanes</span>
      ${lanesSec.reported ? skippedTag(lanesSec.skipped) : `<span class="panel-sub">· Board lanes: Not reported</span>`}
    </div>
    <div class="panel-controls">
      <div class="seg" role="group" aria-label="Lanes view mode">
        <button class="${mapAvailable && showMap() ? "active" : ""}" aria-pressed="${mapAvailable && showMap()}" data-lane-view="map" title="${mapAvailable ? "Dependency map" : "Map requires more space"}" ${mapAvailable ? "" : "disabled"}>${ic("map", "ic-sm")}Map</button>
        <button class="${!mapAvailable || !showMap() ? "active" : ""}" aria-pressed="${!mapAvailable || !showMap()}" data-lane-view="cards" title="Lane cards">${ic("grid", "ic-sm")}Cards</button>
      </div>
    </div>`;
}
function lanesLegendHTML() {
  const edges = (B.edges ?? []).filter((e) => e.from !== e.to && e.count > 0);
  const links = edges.length <= 3 ? edges.map((e) => `<button class="text-link" data-open="lane:${esc(e.from)}">${esc(lane(e.from)?.name)} ${ic("arrow", "ic-sm")} ${esc(lane(e.to)?.name)} · ${e.count}</button>`).join("") : "";
  return `${edges.length ? `<span class="legend-edge">Waits on ${links || "· hover or focus a lane to trace"}</span>` : `<span>No cross-lane blockers</span>`}`;
}
function laneBoardFieldsHTML(l) {
  const b = l.board ?? { reported: false, for: null, waitingOn: null, since: null };
  const forVal = b.reported && b.for ? esc(cleanTokens(b.for)) : `<span class="muted">not reported</span>`;
  const waitVal = b.reported && b.waitingOn ? esc(cleanTokens(b.waitingOn)) : `<span class="muted">not reported</span>`;
  const sinceVal = b.reported && b.since
    ? ` <span class="lcard-since mono" title="${esc(paris(b.since, { day: "numeric", month: "short", hour: "2-digit", minute: "2-digit" }))} Paris">since ${esc(clock(b.since))} Paris</span>`
    : "";
  return `<span class="lcard-board">
    <span class="lcard-field"><span class="lcard-k">For</span><span class="lcard-v">${forVal}</span></span>
    <span class="lcard-field"><span class="lcard-k">Waiting on</span><span class="lcard-v">${waitVal}${sinceVal}</span></span>
  </span>`;
}
function lanesGridHTML() {
  return (B.lanes ?? []).map((l) => {
    const st = laneStateMeta(l);
    const tab = laneTabName(l);
    const showTab = tab.toLowerCase() !== l.name.toLowerCase();
    const isSel = selectedLane === l.id;
    return `<button class="lcard ${isSel ? "is-selected" : ""} ${l.stale ? "is-stale" : ""}" data-open="lane:${esc(l.id)}" data-lane-id="${esc(l.id)}">
      <span class="lcard-top">
        <span class="state-dot ${st.cls}" title="${esc(laneStateLine(l))}"></span>
        <span class="lcard-name one">${esc(l.name)}</span>
        ${showTab ? `<span class="lcard-tab mono">${esc(tab)}</span>` : ""}
        <span class="right">
          ${l.stale ? `<span class="chip tone amber stale-badge" title="Manifest not updated in the last 30 minutes">${ic("wait", "ic-sm")}STALE${l.manifestAgeHours != null ? ` · ${esc(age(l.manifestAgeHours))}` : ""}</span>` : ""}
          ${l.needsYou ? `<span class="count you" title="${l.needsYou} waiting on you">${l.needsYou}</span>` : l.id === "release" ? releaseLaneChip() : ""}
        </span>
      </span>
      <span class="lcard-now">${esc(cleanTokens(l.now))}</span>
      ${laneBoardFieldsHTML(l)}
      ${l.waitingOn?.length ? `<span class="lcard-foot"><span class="chip tone amber">${ic("wait", "ic-sm")}${esc(l.waitingOn[0].label)} · ${l.waitingOn[0].count}</span></span>` : ""}
    </button>`;
  }).join("");
}

function applyMapHighlight(laneId) {
  const box = $("#map");
  if (!box) return;
  hoveredLane = laneId;
  const nodes = $$(".node", box);
  const edgeEls = $$(".edge-group, .edge-badge", box);
  if (!laneId) {
    box.classList.remove("is-highlighting");
    for (const n of nodes) n.classList.remove("is-active", "is-neighbor");
    for (const e of edgeEls) e.classList.remove("is-edge-active");
    return;
  }
  const neighbors = new Set([laneId]);
  for (const e of B.edges ?? []) {
    if (e.from === e.to || !e.count) continue;
    if (e.from === laneId) neighbors.add(e.to);
    if (e.to === laneId) neighbors.add(e.from);
  }
  box.classList.add("is-highlighting");
  for (const n of nodes) {
    const id = n.dataset.laneId;
    n.classList.toggle("is-active", id === laneId);
    n.classList.toggle("is-neighbor", id !== laneId && neighbors.has(id));
  }
  for (const e of edgeEls) {
    const active = e.dataset.from === laneId || e.dataset.to === laneId;
    e.classList.toggle("is-edge-active", active);
  }
}

function canMap() {
  const count = B.lanes.length;
  const width = $("#lanes-panel")?.clientWidth ?? 0;
  if (!count || width < 656) return false;
  return count < 8 || (width / 2 - 22 - 82) * Math.sin(2 * Math.PI / (count - 1)) >= 176;
}
function showMap() {
  return lanesViewMode === "map" || (lanesViewMode === "auto" && B.edges.some((e) => e.from !== e.to && e.count > 0));
}

function drawMap(force = false) {
  const panel = $("#lanes-panel"), box = $("#map");
  if (!panel || !box) return;
  const mapAvailable = canMap();
  patchHTML($("#lanes-head"), lanesHeadHTML(mapAvailable));
  if (!mapAvailable || !showMap()) {
    panel.classList.add("as-cards");
    return;
  }

  panel.classList.remove("as-cards");
  const W = box.clientWidth;
  const H = box.clientHeight;

  const lanes = B.lanes;
  const validEdges = (B.edges ?? []).filter((e) => e.from !== e.to && e.count > 0);
  const rc = releaseChecklist();
  const sig = `${W}x${H}|${displayedDay}|${selectedLane}|${rc.status}|${lanes.map((l) => `${l.id}:${l.state}:${l.needsYou}:${l.stale}:${l.now}:${l.board?.reported}:${l.board?.for}:${l.board?.waitingOn}:${l.board?.since}`).join(";")}|${validEdges.map((e) => `${e.from}>${e.to}:${e.count}`).join(";")}`;
  if (!force && sig === lastMapSig && box.childElementCount > 0) return;

  const into = (id) => validEdges.filter((e) => e.to === id).reduce((n, e) => n + e.count, 0);
  const hub = lanes.reduce((a, b) => (into(b.id) > into(a.id) ? b : a), lane("release") ?? lanes[0]);
  const ring = lanes.filter((l) => l !== hub);
  const step = ring.length ? (2 * Math.PI) / ring.length : 0;
  const cx = W / 2, cy = H / 2;
  const ry = Math.max(126, H / 2 - 80);

  const nodeW = ring.length < 2 || ry * (1 - Math.cos(step)) >= 120
    ? Math.min(220, Math.floor(W * 0.26))
    : Math.min(212, Math.floor(((W / 2 - 22) * Math.sin(step) - 12) / (1 + Math.sin(step) / 2)));

  lastMapSig = sig;

  const rx = Math.max(146, W / 2 - nodeW / 2 - 22);
  const size = (l) => (l === hub ? [Math.min(242, nodeW + 24), 124] : [nodeW, 114]);
  const pos = new Map([[hub.id, [cx, cy]]]);
  ring.forEach((l, i) => {
    const a = -Math.PI / 2 + i * step;
    pos.set(l.id, [cx + rx * Math.cos(a), cy + ry * Math.sin(a)]);
  });

  // Exact ray intersection with a card rectangle + padding gap
  const borderPt = (fromPt, cardCenter, [w, h], gap) => {
    const dx = cardCenter[0] - fromPt[0];
    const dy = cardCenter[1] - fromPt[1];
    const k = Math.min((w / 2 + gap) / Math.abs(dx || 1e-6), (h / 2 + gap) / Math.abs(dy || 1e-6));
    return [cardCenter[0] - dx * k, cardCenter[1] - dy * k];
  };

  const byId = new Map(lanes.map((l) => [l.id, l]));
  const pairSet = new Set(validEdges.map((e) => `${e.from}>${e.to}`));
  let lines = "", badges = "";

  for (const e of validEdges) {
    if (!pos.has(e.from) || !pos.has(e.to)) continue;
    const pFrom = pos.get(e.from), pTo = pos.get(e.to);
    const sFrom = size(byId.get(e.from)), sTo = size(byId.get(e.to));
    const isBi = pairSet.has(`${e.to}>${e.from}`);
    const isRingToRing = e.from !== hub.id && e.to !== hub.id;

    // Curve control point: bow ring-to-ring edges away from hub so arrows never slice across the hub card
    const mx = (pFrom[0] + pTo[0]) / 2;
    const my = (pFrom[1] + pTo[1]) / 2;
    const dx = pTo[0] - pFrom[0], dy = pTo[1] - pFrom[1];
    const dist = Math.hypot(dx, dy) || 1;
    let ctrlX = mx, ctrlY = my;

    if (isRingToRing) {
      const outX = mx - cx, outY = my - cy;
      const outLen = Math.hypot(outX, outY) || 1;
      const bow = Math.min(54, dist * 0.18);
      ctrlX = mx + (outX / outLen) * bow;
      ctrlY = my + (outY / outLen) * bow;
    }
    if (isBi) {
      const nx = -dy / dist, ny = dx / dist;
      ctrlX += nx * 24;
      ctrlY += ny * 24;
    }

    const start = borderPt([ctrlX, ctrlY], pFrom, sFrom, 3);
    const end = borderPt([ctrlX, ctrlY], pTo, sTo, 10);
    if (Math.hypot(end[0] - start[0], end[1] - start[1]) < 14) continue;

    // Exact tangent at end of quadratic curve (direction from control point to end)
    const tx = end[0] - ctrlX, ty = end[1] - ctrlY;
    const tlen = Math.hypot(tx, ty) || 1;
    const ux = tx / tlen, uy = ty / tlen;
    const tip = [
      [end[0] + 4 * ux, end[1] + 4 * uy],
      [end[0] - 6.5 * ux - 4.5 * uy, end[1] - 6.5 * uy + 4.5 * ux],
      [end[0] - 6.5 * ux + 4.5 * uy, end[1] - 6.5 * uy - 4.5 * ux],
    ].map(([x, y]) => `${x.toFixed(1)},${y.toFixed(1)}`).join(" ");

    const pathD = `M${start[0].toFixed(1)},${start[1].toFixed(1)} Q${ctrlX.toFixed(1)},${ctrlY.toFixed(1)} ${end[0].toFixed(1)},${end[1].toFixed(1)}`;
    // Midpoint of quadratic curve at t = 0.5
    const bx = 0.25 * start[0] + 0.5 * ctrlX + 0.25 * end[0];
    const by = 0.25 * start[1] + 0.5 * ctrlY + 0.25 * end[1];
    const sw = (1.6 + Math.min(e.count, 8) * 0.28).toFixed(2);
    const fromName = byId.get(e.from)?.name ?? e.from;
    const toName = byId.get(e.to)?.name ?? e.to;

    lines += `<g class="edge-group" data-from="${esc(e.from)}" data-to="${esc(e.to)}">
      <title>${esc(`${e.count} item${e.count === 1 ? "" : "s"} in ${fromName} waiting on ${toName}`)}</title>
      <path class="edge-path" d="${pathD}" stroke-width="${sw}"/>
      <polygon class="edge-tip" points="${tip}"/>
    </g>`;
    badges += `<g class="edge-badge" data-from="${esc(e.from)}" data-to="${esc(e.to)}">
      <circle class="edge-pill" cx="${bx.toFixed(1)}" cy="${by.toFixed(1)}" r="10.5"/>
      <text x="${bx.toFixed(1)}" y="${by.toFixed(1)}">${e.count}</text>
    </g>`;
  }

  const nodesHTML = lanes.map((l) => {
    const [x, y] = pos.get(l.id);
    const [w, h] = size(l);
    const st = laneStateMeta(l);
    const isSel = selectedLane === l.id;
    const hubTone = l.light === "green" ? "teal" : l.light;
    const description = esc(cleanTokens(l.now));
    const b = l.board ?? { reported: false, for: null, waitingOn: null, since: null };
    const forLine = b.reported && b.for ? esc(cleanTokens(b.for)) : "not reported";
    const waitLine = b.reported && b.waitingOn
      ? `${esc(cleanTokens(b.waitingOn))}${b.since ? ` · ${esc(clock(b.since))}` : ""}`
      : "not reported";
    return `<button class="node ${hubTone} ${l === hub ? "hub" : ""} ${isSel ? "is-selected" : ""} ${l.stale ? "is-stale" : ""}" style="left:${x.toFixed(1)}px;top:${y.toFixed(1)}px;width:${w}px;height:${h}px" data-open="lane:${esc(l.id)}" data-lane-id="${esc(l.id)}">
      <span class="node-top">
        <span class="state-dot ${st.cls}" title="${esc(laneStateLine(l))}"></span>
        <span class="node-name">${esc(l.name)}</span>
        ${l.stale ? `<span class="chip tone amber stale-badge">STALE</span>` : ""}
        ${l.needsYou ? `<span class="count you" title="${l.needsYou} waiting on you">${l.needsYou}</span>` : l.id === "release" ? releaseLaneChip() : ""}
      </span>
      <span class="node-now" title="${description}">${description}</span>
      <span class="node-board">
        <span class="node-meta-line one ${b.reported && b.for ? "" : "muted"}" title="For: ${forLine}"><span class="muted">For:</span> ${forLine}</span>
        <span class="node-meta-line one ${b.reported && b.waitingOn ? "" : "muted"}" title="Waiting on: ${waitLine}"><span class="muted">Wait:</span> ${waitLine}</span>
      </span>
    </button>`;
  }).join("");

  patchHTML(box, `<svg aria-hidden="true">${lines}</svg>${nodesHTML}<svg class="over" aria-hidden="true">${badges}</svg>`);
  if (hoveredLane) applyMapHighlight(hoveredLane);
}

// ---------------------------------------------------------------- today's timeline (Europe/Paris)
function timelineHTML() {
  const tl = B.timeline ?? { eventsReported: false, skipped: 0, entries: [] };
  const head = `<div class="panel-head">
    <div class="panel-title-wrap">
      <h2 class="panel-title">Today’s timeline</h2>
      <span class="panel-sub">Europe/Paris · newest first</span>
      ${skippedTag(tl.skipped)}
    </div>
    <span class="panel-sub">${tl.entries.length} item${tl.entries.length === 1 ? "" : "s"}</span>
  </div>`;
  const notice = !tl.eventsReported
    ? `<p class="board-not-reported timeline-notice">Board events: Not reported</p>`
    : "";
  const list = tl.entries.length
    ? `<ol class="timeline-list">${tl.entries.map((e) => {
        const timeStr = e.at ? clock(e.at) : "—";
        const timeTitle = e.at
          ? `${paris(e.at, { day: "numeric", month: "short", hour: "2-digit", minute: "2-digit" })} Paris`
          : "Time not reported";
        const kindBadge = e.kind === "pr-merged"
          ? `<span class="chip tone teal">PR merged</span>`
          : `<span class="chip tone amber">Event</span>`;
        const main = e.kind === "pr-merged"
          ? `${e.lane ? laneChip(e.lane) : ""}<a class="timeline-link" href="${esc(e.url)}" target="_blank" rel="noopener">${esc(cleanTokens(e.title))} <span class="muted">#${e.number}</span> ${ic("out", "ic-sm")}</a>`
          : `<span class="timeline-event">${esc(cleanTokens(e.title))}</span>`;
        return `<li class="timeline-row ${e.kind}">
          <time class="timeline-time mono" title="${esc(timeTitle)}">${esc(timeStr)}</time>
          ${kindBadge}
          <span class="timeline-main">${main}</span>
        </li>`;
      }).join("")}</ol>`
    : `<p class="board-empty timeline-empty">${tl.eventsReported ? "No merged PRs or events recorded today." : "No PRs merged today."}</p>`;
  return `${head}<div class="timeline-body" tabindex="0" role="region" aria-label="Today’s timeline entries">${notice}${list}</div>`;
}

// ---------------------------------------------------------------- release section (under main)
function releaseChecklistHTML(rc) {
  if (!rc.reported) return `<p class="board-not-reported">Release checklist: Not reported</p>`;
  if (!rc.steps.length) return `<p class="board-empty">No steps in release checklist.</p>`;
  return `<ul class="release-checklist" aria-label="Release checklist">${rc.steps.map((step) => {
    const isBlocker = !step.done && rc.blockers.some((b) => b.text === step.text && b.owner === step.owner);
    const ownerCls = step.done ? "subtle" : isBlocker ? "tone red" : "tone you";
    return `<li class="checklist-item ${step.done ? "is-done" : "is-remaining"}">
      <span class="check-box" aria-hidden="true">${step.done ? "✓" : ""}</span>
      <span class="sr-only">${step.done ? "Done:" : "Remaining:"}</span>
      <span class="check-text">${esc(cleanTokens(step.text))}</span>
      ${step.owner ? `<span class="chip ${ownerCls}">${esc(cleanTokens(step.owner))}</span>` : ""}
    </li>`;
  }).join("")}</ul>`;
}

function releaseSectionHTML() {
  const run = S.releaseRun;
  const r = B.release;
  const rc = releaseChecklist();
  const hasRemaining = rc.reported && rc.remainingCount > 0;
  const isCurrent = run && r.currentRunId != null && run.id === r.currentRunId;
  const prodPin = productionPin();
  const prodFact = `<span class="release-prod-fact"><span class="muted">Production:</span> <span class="mono">${esc(prodPin)}</span>${run?.status === "deployed" && run.deployedAt ? ` <span class="muted">· ${esc(paris(run.deployedAt, { day: "numeric", month: "short" }))}</span>` : ""}</span>`;

  const rTone = r.light === "green" ? "teal" : r.light;
  const time = (s) => (s ? `${paris(s, { day: "numeric", month: "short", hour: "2-digit", minute: "2-digit" })} Paris` : "");
  const statusMap = {
    waiting: ["Waiting for approval", "you"],
    deploying: ["Deploying", "teal"],
    deployed: [`Deployed · ${time(run?.deployedAt)}`, "teal"],
    failed: [`Failed${run?.failedJob ? ` · ${run.failedJob}` : ""}`, "red"],
  };

  let statusChip = "";
  if (rc.reported) {
    statusChip = `<span class="chip tone ${rc.tone}">${esc(rc.label)}</span>`
      + (rc.steps.length ? `<span class="muted release-progress">${rc.doneCount}/${rc.steps.length} done</span>` : "")
      + skippedTag(rc.skipped);
  } else if (run) {
    const [statusLabel, statusTone] = statusMap[run.status] ?? [cap(run.status), "amber"];
    statusChip = `<span class="chip tone quiet">Checklist: Not reported</span><span class="chip tone ${statusTone}">${esc(statusLabel)}</span>`;
  } else {
    statusChip = `<span class="chip tone quiet">Checklist: Not reported</span><span class="chip tone ${rTone}">${esc(cap(r.state))}</span>`;
  }

  let runDetails = "";
  if (run) {
    const stages = [
      `Dispatched · ${time(run.dispatchedAt)}`,
      run.approvedBy ? `Approved · ${run.approvedBy}${run.approvedAt ? ` · ${time(run.approvedAt)}` : ""}` : null,
      run.deployedAt ? `Deployed · ${time(run.deployedAt)}` : null,
      run.recordedAt ? `Recorded · ${time(run.recordedAt)}` : null,
    ].filter(Boolean);
    const notesText = run.notes ?? "";
    const parts = notesText.split(/(?=^(?:##\s|\*\*[^*\n]+\*\*\s*$))/m);
    const first = parts.slice(0, parts[0]?.trim() ? 2 : 1).join("");
    const hasMore = notesText && notesText !== first;
    const runHeading = hasRemaining && run.status === "deployed"
      ? `<div class="eyebrow">Previous deployment · <span class="mono">${esc(runSource(run))}</span></div>`
      : "";
    runDetails = `${runHeading}
      <div class="release-timeline" aria-label="Release stages">
        ${stages.map((st, idx) => `${idx ? `<span class="stage-sep" aria-hidden="true"></span>` : ""}<span class="stage-step"><span class="stage-dot" aria-hidden="true"></span><span>${esc(st)}</span></span>`).join("")}
      </div>
      ${notesText ? `<div class="release-notes">${noteHTML(releaseExpanded ? notesText : first)}</div>
        ${hasMore ? `<div><button class="text-link" data-expand-release>${releaseExpanded ? "Show less" : "Show full release notes"}</button></div>` : ""}` : ""}`;
  } else if (!rc.reported && r) {
    runDetails = `<div class="release-compact-info">
      ${r.pin ? `<span class="mono">${esc(r.pin.slice(0, 10))}</span>` : ""}
      <span>${r.blocker ? `Blocked by ${esc(cleanTokens(r.blocker.label))}` : r.eta ? `ETA ${esc(r.eta)}` : "No release blocker known"}</span>
      <span class="muted">${esc(deployedSource())}</span>
    </div>`;
  }

  return `<section class="card release-section" id="release-section" aria-label="Release details">
    <div class="release-head">
      <div class="release-head-left">
        <h2>Release${run && isCurrent && !hasRemaining && run.date ? ` ${esc(run.date)}` : ""}</h2>
        ${statusChip}
        ${prodFact}
      </div>
      <div class="release-actions">
        ${run && isCurrent && run.status === "waiting" ? `<a class="btn primary sm" target="_blank" rel="noopener" href="${esc(run.url)}">Approve on GitHub ${ic("out", "ic-sm")}</a>` : ""}
        ${run ? `<a class="btn sm" target="_blank" rel="noopener" href="${esc(run.url)}">Workflow run ${ic("out", "ic-sm")}</a>` : ""}
        ${run?.changelog ? `<a class="btn sm" target="_blank" rel="noopener" href="${esc(run.changelog)}">Changelog ${ic("out", "ic-sm")}</a>` : ""}
        <button class="btn sm" data-open="release">Release details</button>
      </div>
    </div>
    ${releaseChecklistHTML(rc)}
    ${runDetails}
  </section>`;
}

// ---------------------------------------------------------------- drawer views
const VIEWS = {
  away: awayView,
  lane(id) {
    const l = lane(id);
    if (!l) return null;
    const tab = laneTabName(l);
    const st = laneStateMeta(l);
    const laneAsks = activeAsks().filter((a) => a.lane === l.id);
    const canJump = l.paneId != null && l.state !== "no session";
    const fb = l.paneId != null ? focusFeedback.get(String(l.paneId)) : null;
    const fbVisible = fb && Date.now() - fb.at < 4000;

    const actions = canJump
      ? `<div class="actions">
          <button class="btn primary" data-focus="${l.paneId}" ${served ? "" : "disabled"}>${ic("terminal", "ic-sm")}Jump to Tern tab</button>
          ${holdButton(rawLane(id).session)}
          ${fbVisible ? `<span class="jump-feedback">${esc(fb.text)}</span>` : !served ? `<span class="muted" style="font-size:12px">Static snapshot — jump requires live server</span>` : ""}
        </div>`
      : "";

    const b = l.board ?? { reported: false, for: null, waitingOn: null, since: null };
    const boardMeta = `<dl class="kv" style="margin-top:6px">
      <dt>For</dt><dd>${b.reported && b.for ? esc(cleanTokens(b.for)) : `<span class="muted">Not reported</span>`}</dd>
      <dt>Waiting on</dt><dd>${b.reported && b.waitingOn ? esc(cleanTokens(b.waitingOn)) : `<span class="muted">Not reported</span>`}</dd>
      ${b.reported && b.since ? `<dt>Since</dt><dd class="mono">${esc(clock(b.since))} Paris</dd>` : ""}
    </dl>`;
    const mission = section("Mission", `<p class="prose">${esc(cleanTokens(l.goal || "No mission documented."))}</p>${l.notTheirs ? `<p class="prose muted">Out of scope: ${esc(cleanTokens(l.notTheirs))}</p>` : ""}`);
    const now = section("Now", `<p class="prose">${esc(cleanTokens(l.now || "No current summary."))}</p>`
      + boardMeta
      + (l.waitingOn?.length ? `<div class="filter-tabs" style="margin-top:4px">${l.waitingOn.map((w) => w.lane
        ? `<button class="chip tone amber" data-open="lane:${esc(w.on)}">${ic("wait", "ic-sm")}Waiting on ${esc(w.label)} · ${w.count}</button>`
        : `<button class="chip tone amber" data-open="stuck:${esc(w.on)}">${ic("wait", "ic-sm")}${esc(w.label)} · ${w.count}</button>`).join("")}</div>` : ""));

    const queueParts = [];
    if (laneAsks.length) queueParts.push(laneAsks.map(askCardHTML).join(""));
    if (l.queued?.length) queueParts.push(l.queued.map((q) => `<p class="prose">${esc(cleanTokens(q))}</p>`).join(""));
    const queue = section("Queue", queueParts.join("") || `<p class="prose muted">Nothing queued for you.</p>`, laneAsks.length + (l.queued?.length ?? 0));

    const prs = [], issues = [];
    for (const it of l.workingOn) {
      if (isOpenPR(it)) prs.push(it);
      else if (it.kind === "issue") issues.push(it);
    }
    const workList = (items, key) => {
      const expanded = laneWorkExpanded.has(key);
      const visible = expanded || items.length <= 8 ? items : items.slice(0, 8);
      return visible.map((it) => laneWorkItem(it, true)).join("")
        + (items.length > 8 ? `<div><button class="text-link" data-expand-work="${esc(key)}" aria-expanded="${expanded}">${expanded ? "Show fewer" : `Show all ${items.length}`}</button></div>` : "");
    };
    const work = section("Open pull requests", workList(prs, id) || `<p class="prose muted">No open PRs.</p>`, prs.length);
    const inventory = section("Issue inventory", workList(issues, `${id}:issues`), issues.length);

    const landedToday = recentMerges().filter((i) => i.lane === l.id);
    const landedList = landedToday.slice(0, 8).map((i) => laneWorkItem(i, false)).join("");
    const landed = section("Landed today", landedList || `<p class="prose muted">Nothing merged today.</p>`, landedToday.length);

    return {
      title: `${esc(l.name)} <span class="chip">${esc(tab)}</span>${l.stale ? ` <span class="chip tone amber stale-badge">STALE${l.manifestAgeHours != null ? ` · ${esc(age(l.manifestAgeHours))}` : ""}</span>` : ""}`,
      sub: `<span class="state-dot ${st.cls}"></span><span>${esc(laneStateLine(l))}</span>${l.why ? `<span>· ${esc(l.why)}</span>` : ""}`,
      body: actions + mission + now + queue + work + inventory + landed,
    };
  },

  "open-prs"(statusArg) {
    if (statusArg && ["all", "review", "draft", "blocked"].includes(statusArg)) {
      prFilter.status = statusArg;
    }
    const prs = openPrsSummary();
    const byStatus = prFilter.status === "all" ? prs.all : prs[prFilter.status] ?? prs.all;

    // Lane counts within currently selected status bucket
    const laneCounts = new Map();
    for (const it of byStatus) laneCounts.set(it.lane, (laneCounts.get(it.lane) ?? 0) + 1);
    if (prFilter.lane !== "all" && !laneCounts.has(prFilter.lane)) prFilter.lane = "all";

    const filtered = prFilter.lane === "all" ? byStatus : byStatus.filter((i) => i.lane === prFilter.lane);
    const statusTabs = [
      ["all", `All`, prs.all.length],
      ["review", `Non-draft`, prs.review.length],
      ["draft", `Draft`, prs.draft.length],
      ["blocked", `Blocked`, prs.blocked.length],
    ];
    const laneList = [...laneCounts.entries()].sort((a, b) => b[1] - a[1]);

    const filters = `<div class="filter-bar">
      <div class="filter-tabs" role="tablist" aria-label="Filter pull requests by status">
        ${statusTabs.map(([k, lbl, n]) => `<button class="ftab ${prFilter.status === k ? "active" : ""}" role="tab" aria-selected="${prFilter.status === k}" data-pr-status="${k}">${esc(lbl)} <span class="muted">${n}</span></button>`).join("")}
      </div>
      ${laneList.length > 1 ? `<div class="filter-tabs" aria-label="Filter pull requests by lane">
        <button class="ftab lane-pill ${prFilter.lane === "all" ? "active" : ""}" data-pr-lane="all">All lanes</button>
        ${laneList.map(([id, n]) => `<button class="ftab lane-pill ${prFilter.lane === id ? "active" : ""}" data-pr-lane="${esc(id)}">${esc(lane(id)?.name ?? id)} <span class="muted">${n}</span></button>`).join("")}
      </div>` : ""}
    </div>`;

    const listHTML = filtered.length
      ? filtered.map(prDetailRow).join("")
      : `<p class="prose muted">No pull requests match this filter. <button class="text-link" data-pr-reset>Reset filters</button></p>`;

    return {
      title: `Open pull requests <span class="count soft quiet">${prs.all.length}</span>`,
      sub: `${prs.review.length} non-draft · ${prs.draft.length} draft · including ${prs.blocked.length} blocked`,
      body: filters + section(`Showing ${filtered.length}`, listHTML),
    };
  },

  ask(id) {
    const a = (B.asks ?? []).find((x) => x.id === id);
    if (!a) return null;
    const refs = a.refs?.length
      ? section("References", `<div class="actions">${a.refs.map((r) => `<a class="btn sm" target="_blank" rel="noopener" href="${esc(r.url)}">${esc(r.text)} ${ic("out", "ic-sm")}</a>`).join("")}</div>`)
      : "";
    return {
      title: esc(cleanTokens(a.question)),
      sub: `${esc(askLane(a))}${a.group === "yours" ? (a.ageHours != null ? ` · waiting ${ageVerbose(a.ageHours)}` : "") : ` · ${esc(STATUS[a.status]?.(a) ?? a.status)}`}${a.more ? ` · +${a.more} more` : ""}`,
      body: `<div class="actions">${answerLink(a, "btn primary")}${extraLinks(a, "btn")}${holdButton(a)}</div>${refs}`,
    };
  },

  asks() {
    const yours = activeAsks();
    const lanes = yours.filter((a) => !a.laneLabel);
    const others = yours.filter((a) => a.laneLabel);
    const agents = (B.asks ?? []).filter((a) => a.group === "agents");
    const later = (B.asks ?? []).filter((a) => a.group === "later");
    const heldCount = (S.held ?? []).length;
    return {
      title: "Needs you",
      sub: `${yours.length} active · ${agents.length} queued by lanes${heldCount ? ` · ${heldCount} on hold` : ""}`,
      body: (heldCount ? `<div class="actions"><button class="btn sm" data-open="held">${ic("pause", "ic-sm")}Restore held sessions (${heldCount})</button></div>` : "")
        + section("Waiting on you", lanes.map(askRow).join(""), lanes.length)
        + section("Other sessions", others.map(askRow).join(""), others.length)
        + section("Queued — not asked yet", agents.map(askRow).join(""), agents.length)
        + section("Not due or delegated", later.map(askRow).join(""), later.length)
        + (!yours.length && !agents.length && !later.length ? `<p class="prose muted">No open operator decisions.</p>` : ""),
    };
  },

  held() {
    const held = S.held ?? [];
    return {
      title: "Sessions on hold",
      sub: "Hidden from Needs you until restored. Work continues.",
      body: held.map((h) => {
        const n = S.liveAsks.filter((a) => a.sessionKey === h.sessionKey).length;
        return `<div class="row amber">
          <span class="dot"></span>
          <span class="l one">${esc(h.label)}</span>
          <button class="btn sm" data-unhold="${esc(h.sessionKey)}" ${served ? "" : "disabled"}>Restore</button>
          <span class="more">${n} open question${n === 1 ? "" : "s"}${h.heldAt ? ` · held since ${esc(clock(h.heldAt))}` : ""}</span>
        </div>`;
      }).join("") || `<p class="prose muted">No sessions are currently on hold.</p>`,
    };
  },

  stuck(id) {
    const causes = id ? (B.stuck ?? []).filter((c) => c.id === id) : (B.stuck ?? []);
    if (!causes.length) return { title: "Blockers & queues", sub: "No active blockers", body: `<p class="prose muted">No pull requests are currently blocked or held.</p>` };
    const total = causes.reduce((n, c) => n + c.items.length, 0);
    return {
      title: id ? esc(causes[0].label) : "Blockers & queues",
      sub: `${total} pull request${total === 1 ? "" : "s"} blocked or held (drafts tracked under Open PRs)`,
      body: causes.map((c) => section(c.label, c.items.map(itemRow).join(""), c.items.length)).join(""),
    };
  },

  shipped() {
    const merged = recentMerges();
    const feats = new Set(B.shipped?.highlights ?? []);
    const featNums = merged.filter((i) => feats.has(i.number)).map((i) => i.number);
    const restNums = merged.filter((i) => !feats.has(i.number)).map((i) => i.number);
    return {
      title: "Merged today",
      sub: `${Math.min(B.shipped.total, merged.length)} pull requests merged today`,
      body: section("Features", featNums.map(itemRow).join(""), featNums.length)
        + section("Fixes & other", restNums.map(itemRow).join(""), restNums.length)
        + (!merged.length ? `<p class="prose muted">Nothing has merged today.</p>` : ""),
    };
  },

  release() {
    const r = B.release, f = S.release, rc = releaseChecklist();
    const waits = (f.exempt ?? []).filter((n) => item(n) && item(n).state !== "merged");
    const rTone = r.light === "green" ? "teal" : r.light;
    const hasRemaining = rc.reported && rc.remainingCount > 0;
    const titleLabel = rc.reported ? rc.label : cap(r.state);
    const titleTone = rc.reported ? rc.tone : rTone;
    const subText = hasRemaining
      ? `${rc.remainingCount} remaining · ${rc.doneCount} done`
      : rc.reported
        ? `${rc.doneCount}/${rc.steps.length} checklist steps done`
        : r.blocker ? `Blocked by ${esc(cleanTokens(r.blocker.label))}` : "No release blocker known";
    return {
      title: `<span class="light ${titleTone}"></span>Release: ${esc(titleLabel)}`,
      sub: subText,
      body: section("Checklist", releaseChecklistHTML(rc))
        + `<dl class="kv">
          <dt>Status</dt><dd>${esc(titleLabel)}</dd>
          <dt>Production</dt><dd><span class="mono">${esc(productionPin())}</span></dd>
          <dt>Pin</dt><dd>${r.pin ? `<span class="mono">${esc(r.pin)}</span>${r.pinNote ? ` · ${esc(cleanTokens(r.pinNote))}` : ""}` : `<span class="muted">None</span>`}</dd>
          <dt>ETA</dt><dd>${r.eta ? esc(r.eta) : `<span class="muted">Not set</span>`}</dd>
          ${!hasRemaining ? `<dt>Blocker</dt><dd>${r.blocker ? esc(cleanTokens(r.blocker.detail ?? r.blocker.label)) : `<span class="muted">None known</span>`}</dd>` : ""}
          ${f.freezeUntil ? `<dt>Freeze until</dt><dd>${esc(f.freezeUntil)}</dd>` : ""}
          <dt>Deployed source</dt><dd>${esc(deployedSource())}</dd>
        </dl>`
        + (r.blocker?.number ? section("Release blocker", itemRow(r.blocker.number)) : "")
        + section("Waiting for next pin", waits.map(itemRow).join(""), waits.length)
        + section("Held by landing freeze", (B.stuck.find((c) => c.id === "freeze")?.items ?? []).map(itemRow).join(""), r.held),
    };
  },

  item(n) {
    const it = item(+n);
    if (!it) return null;
    return { title: esc(label(+n)), sub: `${laneChip(it.lane)} ${esc(cleanTokens(it.title))}`, body: itemRow(+n) };
  },

  housekeeping() {
    return {
      title: "Sync & stale checks",
      sub: "Stale items and manifest records that disagree with GitHub",
      body: (S.stale ?? []).map((x) => `<p class="prose">${x.lane ? laneChip(x.lane) + " " : ""}${esc(cleanTokens(x.reason))}</p>`).join("") || `<p class="prose muted">Everything is in sync.</p>`,
    };
  },
};

function openDrawer(target, triggerEl, opts = {}) {
  const isNew = current !== target;
  const fromOutside = triggerEl && !$("#drawer")?.contains(triggerEl);
  if (isNew && fromOutside) {
    lastDrawerTrigger = triggerEl;
    if (target.startsWith("open-prs:")) prFilter.lane = "all";
  }
  const idx = target.indexOf(":");
  const kind = idx < 0 ? target : target.slice(0, idx);
  const arg = idx < 0 ? "" : target.slice(idx + 1);
  const fn = VIEWS[kind];
  if (!fn) return;
  const v = fn(arg);
  if (!v) { closeDrawer(); return; }

  selectedLane = kind === "lane" ? arg : null;
  current = target;
  const drawer = $("#drawer");
  const drawerHTML = `<div class="drawer-header">
      <div class="t"><h2 id="drawer-title">${v.title}</h2><div class="sub">${v.sub}</div></div>
      <button class="iconbtn" data-close aria-label="Close details">${ic("close")}</button>
    </div>
    <div class="drawer-body" data-scroll-keep="drawer">${v.body}</div>`;

  patchHTML(drawer, drawerHTML);
  drawer.inert = false;
  document.body.classList.add("open");

  // Update selected lane highlight in sidebar & lanes without full re-render flash
  syncSelectedLaneUI();

  if (isNew && !opts.keepFocus && !isExternalModalOpen()) {
    const closeBtn = $("#drawer [data-close]");
    closeBtn?.focus({ preventScroll: true });
  }
}

function closeDrawer() {
  if (!current) return;
  document.body.classList.remove("open");
  $("#drawer").inert = true;
  current = null;
  selectedLane = null;
  syncSelectedLaneUI();
  if (lastDrawerTrigger && document.contains(lastDrawerTrigger) && !isExternalModalOpen()) {
    lastDrawerTrigger.focus({ preventScroll: true });
  }
  lastDrawerTrigger = null;
}

function syncSelectedLaneUI() {
  for (const el of $$("[data-lane-id]")) {
    const active = selectedLane != null && el.dataset.laneId === selectedLane;
    el.classList.toggle("is-selected", active);
    if (el.classList.contains("session-item")) {
      el.setAttribute("aria-current", active ? "true" : "false");
    }
  }
}

function setSidebarCollapsed(next) {
  sidebarCollapsed = !!next;
  try { localStorage.setItem("orch.sidebarCollapsed", sidebarCollapsed ? "1" : "0"); } catch { /* ignore */ }
  $("#app")?.classList.toggle("sidebar-collapsed", sidebarCollapsed);
  const btn = $("#sidebar-toggle");
  if (btn) btn.setAttribute("aria-expanded", String(!sidebarCollapsed));
  requestAnimationFrame(() => drawMap(true));
}

const mobileSidebar = matchMedia("(max-width: 1080px)");
function syncSidebar() {
  const mobile = mobileSidebar.matches;
  $("#sidebar").inert = mobile && !sidebarMobileOpen;
  $("#stage").inert = $("#topbar").inert = $("#delivery-slot").inert = mobile && sidebarMobileOpen;
  $("#sidebar-toggle").setAttribute("aria-expanded", String(mobile ? sidebarMobileOpen : !sidebarCollapsed));
}

function setSidebarMobile(open) {
  sidebarMobileOpen = !!open;
  $("#app")?.classList.toggle("sidebar-mobile-open", sidebarMobileOpen);
  syncSidebar();
  if (sidebarMobileOpen) {
    $(".sidebar-close")?.focus({ preventScroll: true });
  } else if (!isExternalModalOpen()) {
    $("#sidebar-toggle")?.focus({ preventScroll: true });
  }
}

// ---------------------------------------------------------------- renderMain & paint
function ensureShell() {
  if (shellMounted) return;
  const app = $("#app");
  app.classList.toggle("sidebar-collapsed", sidebarCollapsed);
  app.classList.toggle("sidebar-mobile-open", sidebarMobileOpen);
  app.innerHTML = `
    <header class="topbar" id="topbar"></header>
    <div class="delivery-slot" id="delivery-slot"></div>
    <div class="workspace" id="workspace">
      <div class="sidebar-scrim" data-close-sidebar></div>
      <aside class="sidebar" id="sidebar" aria-label="Sessions"></aside>
      <main class="stage" id="stage">
        <section class="card goals-strip" id="goals-strip" aria-label="Goals"></section>
        <section class="summary-strip" id="summary-strip" aria-label="Overview"></section>
        <div class="main-grid" id="main-grid">
          <section class="card lanes-panel" id="lanes-panel" aria-label="Lanes and dependencies">
            <div class="panel-head" id="lanes-head"></div>
            <div class="map-stage" id="map"></div>
            <div class="map-legend" id="lanes-legend"></div>
            <div class="lanes-grid" id="lanes-grid"></div>
          </section>
          <div class="side-stack" id="side-stack">
            <section class="card attention-panel" id="attention-panel" aria-label="Needs you"></section>
            <section class="card blockers-panel" id="blockers-panel" aria-label="Blockers and queues"></section>
          </div>
        </div>
        <section class="card timeline-panel" id="timeline-panel" aria-label="Today's timeline"></section>
        <div id="release-slot"></div>
        <div class="usage-host" id="usage-host" tabindex="-1"><div id="account-usage"></div></div>
        <div id="housekeeping-slot"></div>
      </main>
    </div>`;
  shellMounted = true;
}

function renderMain() {
  ensureShell();
  patchHTML($("#topbar"), topbarHTML());
  const delivery = typeof deliveryHTML === "function" ? (deliveryHTML(S) || "") : "";
  patchHTML($("#delivery-slot"), delivery);
  patchHTML($("#sidebar"), sidebarHTML());
  syncSidebar();
  patchHTML($("#goals-strip"), goalsHTML());
  patchHTML($("#summary-strip"), summaryHTML());

  const mainGrid = $("#main-grid");
  if (mainGrid) mainGrid.classList.toggle("has-asks", activeAsks().length > 0);

  patchHTML($("#lanes-legend"), lanesLegendHTML());
  patchHTML($("#lanes-grid"), lanesGridHTML());
  patchHTML($("#attention-panel"), attentionHTML());
  patchHTML($("#blockers-panel"), blockersHTML());
  patchHTML($("#timeline-panel"), timelineHTML());
  patchHTML($("#release-slot"), releaseSectionHTML());
  patchHTML($("#housekeeping-slot"), B.housekeeping
    ? `<div class="housekeeping-bar"><button class="house" data-open="housekeeping">${ic("info", "ic-sm")}Sync &amp; stale checks · ${B.housekeeping} item${B.housekeeping === 1 ? "" : "s"}</button></div>`
    : "");

  drawMap(false);
}

function paint() {
  renderMain();
  highlightChanges(B.lanes);
  if (typeof mountUsage === "function") mountUsage(document.getElementById("account-usage"));
  freshness();
  if (current) {
    if (current.startsWith("ask:") && !B.asks.some((a) => `ask:${a.id}` === current)) {
      closeDrawer();
    } else {
      openDrawer(current);
    }
  }
}

// ---------------------------------------------------------------- refresh, theme & events
let refreshVersion = 0;
async function refresh(force) {
  const version = ++refreshVersion;
  const btn = $("#refresh");
  btn?.classList.add("busy");
  try {
    const r = await fetch(force ? "/refresh" : "/state.json", { method: force ? "POST" : "GET" });
    if (version !== refreshVersion) return;
    offline = !r.ok;
    if (r.ok) {
      const updated = await r.json();
      if (version !== refreshVersion) return;
      S = updated;
      B = S.board;
    }
  } catch {
    if (version === refreshVersion) offline = true;
  } finally {
    btn?.classList.remove("busy");
  }
  paint();
}

function setTheme(t) {
  if (t === "light" || t === "dark") document.documentElement.dataset.theme = t;
}

document.addEventListener("click", (e) => {
  const t = e.target.closest("[data-open],[data-close],[data-focus],[data-hold],[data-unhold],[data-expand-release],[data-scroll-release],[data-toggle-other],[data-collapse-sidebar],[data-close-sidebar],[data-lane-view],[data-pr-status],[data-pr-lane],[data-pr-reset],[data-expand-work],#sidebar-toggle,#refresh,#theme,#presence,.scrim");
  if (!t) return;

  if (t.dataset.open) {
    let trigger = t;
    if (sidebarMobileOpen && t.closest("#sidebar")) {
      setSidebarMobile(false);
      trigger = $("#sidebar-toggle") ?? t;
    }
    openDrawer(t.dataset.open, trigger);
  } else if (t.hasAttribute("data-close") || t.classList.contains("scrim")) {
    closeDrawer();
  } else if (t.id === "sidebar-toggle") {
    if (matchMedia("(max-width: 1080px)").matches) setSidebarMobile(!sidebarMobileOpen);
    else setSidebarCollapsed(!sidebarCollapsed);
  } else if (t.hasAttribute("data-collapse-sidebar")) {
    setSidebarCollapsed(!sidebarCollapsed);
  } else if (t.hasAttribute("data-close-sidebar")) {
    setSidebarMobile(false);
  } else if (t.hasAttribute("data-toggle-other")) {
    otherSessionsExpanded = !otherSessionsExpanded;
    patchHTML($("#sidebar"), sidebarHTML());
  } else if (t.dataset.laneView) {
    lanesViewMode = t.dataset.laneView;
    patchHTML($("#lanes-head"), lanesHeadHTML());
    drawMap(true);
  } else if (t.dataset.prStatus) {
    prFilter.status = t.dataset.prStatus;
    openDrawer(`open-prs:${prFilter.status}`, null, { keepFocus: true });
  } else if (t.dataset.prLane) {
    prFilter.lane = t.dataset.prLane;
    openDrawer(`open-prs:${prFilter.status}`, null, { keepFocus: true });
  } else if (t.hasAttribute("data-pr-reset")) {
    prFilter = { status: "all", lane: "all" };
    openDrawer("open-prs:all", null, { keepFocus: true });
  } else if (t.dataset.expandWork) {
    const id = t.dataset.expandWork;
    if (laneWorkExpanded.has(id)) laneWorkExpanded.delete(id);
    else laneWorkExpanded.add(id);
    if (current) openDrawer(current, null, { keepFocus: true });
  } else if (t.hasAttribute("data-scroll-release")) {
    const sec = $("#release-section");
    if (sec) {
      sec.scrollIntoView({ behavior: matchMedia("(prefers-reduced-motion: reduce)").matches ? "auto" : "smooth", block: "start" });
    }
  } else if (t.hasAttribute("data-expand-release")) {
    releaseExpanded = !releaseExpanded;
    patchHTML($("#release-slot"), releaseSectionHTML());
  } else if (t.dataset.focus) {
    if (!served) return;
    const pane = t.dataset.focus;
    fetch("/focus", { method: "POST", body: pane }).then((r) => {
      focusFeedback.set(pane, { text: r.ok ? "Switched in Tern" : "Could not focus tab", at: Date.now() });
      if (current) openDrawer(current, null, { keepFocus: true });
    }).catch(() => {
      focusFeedback.set(pane, { text: "Server unreachable", at: Date.now() });
      if (current) openDrawer(current, null, { keepFocus: true });
    });
  } else if (t.dataset.hold || t.dataset.unhold) {
    if (!served) return;
    const holding = !!t.dataset.hold;
    fetch(holding ? "/hold" : "/unhold", { method: "POST", body: t.dataset.hold ?? t.dataset.unhold }).then(async (r) => {
      if (!r.ok) return refresh(false);
      S = await r.json();
      ++refreshVersion;
      B = S.board;
      if (holding && current?.startsWith("ask:")) closeDrawer();
      paint();
    }).catch(() => refresh(false));
  } else if (t.id === "presence") {
    if (!served) return;
    if (typeof confirmPresence === "function") {
      confirmPresence(S, async (next) => {
        if (!next) return;
        ++refreshVersion;
        S = next;
        B = next.board;
        paint();
      });
    }
  } else if (t.id === "refresh") {
    refresh(true);
  } else if (t.id === "theme") {
    const next = currentTheme() === "dark" ? "light" : "dark";
    setTheme(next);
    try { localStorage.setItem("theme", next); } catch { /* ignore */ }
    patchHTML($("#topbar"), topbarHTML());
    freshness();
  }
});

// Dependency neighbor hover & keyboard focus highlighting (from map nodes or sidebar lanes)
document.addEventListener("pointerover", (e) => {
  const node = e.target?.closest?.("#map .node[data-lane-id], #sidebar .session-item[data-lane-id]");
  if (node) applyMapHighlight(node.dataset.laneId);
});
document.addEventListener("pointerout", (e) => {
  const node = e.target?.closest?.("#map .node[data-lane-id], #sidebar .session-item[data-lane-id]");
  if (!node) return;
  const rel = e.relatedTarget?.closest?.("#map .node[data-lane-id], #sidebar .session-item[data-lane-id]");
  if (!rel) applyMapHighlight(null);
});
document.addEventListener("focusin", (e) => {
  const node = e.target?.closest?.("#map .node[data-lane-id], #sidebar .session-item[data-lane-id]");
  if (node) applyMapHighlight(node.dataset.laneId);
});
document.addEventListener("focusout", (e) => {
  const node = e.target?.closest?.("#map .node[data-lane-id], #sidebar .session-item[data-lane-id]");
  if (!node) return;
  const rel = e.relatedTarget?.closest?.("#map .node[data-lane-id], #sidebar .session-item[data-lane-id]");
  if (!rel) applyMapHighlight(null);
});

document.addEventListener("keydown", (e) => {
  if (e.key === "Tab" && current && !isExternalModalOpen()) {
    const drawer = $("#drawer");
    const focusable = $$('a[href], button:not([disabled]), input:not([disabled]), select:not([disabled]), textarea:not([disabled]), [tabindex]:not([tabindex="-1"])', drawer)
      .filter((el) => el.getClientRects().length);
    if (!focusable.length) { e.preventDefault(); drawer.focus(); return; }
    const first = focusable[0], last = focusable[focusable.length - 1];
    if (e.shiftKey && (document.activeElement === first || !drawer.contains(document.activeElement))) {
      e.preventDefault(); last.focus();
    } else if (!e.shiftKey && (document.activeElement === last || !drawer.contains(document.activeElement))) {
      e.preventDefault(); first.focus();
    }
    return;
  }
  if (e.key !== "Escape") return;
  if (isExternalModalOpen()) return;
  if (current) {
    e.preventDefault();
    closeDrawer();
  } else if (sidebarMobileOpen) {
    e.preventDefault();
    setSidebarMobile(false);
  }
});

mobileSidebar.addEventListener("change", () => {
  if (sidebarMobileOpen) setSidebarMobile(false);
  else syncSidebar();
});

function boot() {
  let savedTheme = null;
  try { savedTheme = localStorage.getItem("theme"); } catch { /* ignore */ }
  setTheme(new URLSearchParams(location.search).get("theme") ?? savedTheme);
  document.body.insertAdjacentHTML(
    "beforeend",
    `<div class="scrim"></div><aside class="drawer" id="drawer" role="dialog" aria-modal="true" aria-labelledby="drawer-title" tabindex="-1" inert></aside>`,
  );
  paint();
  setupFinder();
  new ResizeObserver(() => drawMap()).observe($("#lanes-panel"));
  setInterval(freshness, 30e3);
  if (served) setInterval(() => refresh(false), 15e3);
}

boot();
