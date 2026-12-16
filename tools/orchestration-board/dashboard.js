"use strict";
// The dashboard's script: state, small formatters, the drawer, refresh and theme, then the main screen.
// Everything clickable carries data-open="kind:id" and opens the drawer on that view.
let S = /*STATE*/null;
let B = S.board;
const $ = (s, r = document) => r.querySelector(s);
const esc = (s) => String(s ?? "").replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" })[c]);

const PATHS = {
  review: '<circle cx="12" cy="12" r="3"/><path d="M2.5 12S6 5.5 12 5.5 21.5 12 21.5 12 18 18.5 12 18.5 2.5 12 2.5 12Z"/>',
  blocked: '<circle cx="12" cy="12" r="9"/><path d="M5.7 5.7l12.6 12.6"/>',
  landed: '<path d="M4.5 12.5l5 5L19.5 7"/>',
  you: '<circle cx="12" cy="8" r="3.5"/><path d="M5 20c.6-3.6 3.4-5.5 7-5.5s6.4 1.9 7 5.5"/>',
  refresh: '<path d="M20 12a8 8 0 1 1-2.4-5.7"/><path d="M20 4v5h-5"/>',
  close: '<path d="M6 6l12 12M18 6L6 18"/>',
  arrow: '<path d="M5 12h14M13 6l6 6-6 6"/>',
  out: '<path d="M14 5h5v5M19 5l-8 8"/><path d="M19 14v4a1 1 0 0 1-1 1H6a1 1 0 0 1-1-1V6a1 1 0 0 1 1-1h4"/>',
  theme: '<path d="M20 14.5A8 8 0 0 1 9.5 4 8 8 0 1 0 20 14.5Z"/>',
  wait: '<path d="M7 3h10M7 21h10M8 3c0 5 8 5 8 9s-8 4-8 9M16 3c0 5-8 5-8 9s8 4 8 9"/>',
  free: '<path d="M4 12h9"/><path d="M10 8l4 4-4 4"/><path d="M17 5v14"/>',
};
const ic = (n) => `<svg class="ic" viewBox="0 0 24 24" aria-hidden="true">${PATHS[n]}</svg>`;

const age = (h) => (h == null ? "" : h < 1 ? `${Math.max(1, Math.round(h * 60))} min` : h < 48 ? `${Math.round(h)} h` : `${Math.round(h / 24)} d`);
const lane = (id) => B.lanes.find((l) => l.id === id);
const item = (n) => S.items.find((i) => i.number === n);
const label = (n) => B.labels[n]?.text ?? `#${n}`;
const laneChip = (id) => `<span class="chip">${esc(lane(id)?.name ?? id.toUpperCase())}</span>`;
const askLaneChip = (a) => a.laneLabel ? `<span class="chip">${esc(a.laneLabel)}</span>` : laneChip(a.lane);
const askLane = (a) => a.laneLabel ?? lane(a.lane)?.name ?? a.lane.toUpperCase();
const paris = (iso, opts) => new Intl.DateTimeFormat("en-GB", { timeZone: "Europe/Paris", ...opts }).format(new Date(iso));
const day = (name) => (/^\d{4}-\d{2}-\d{2}$/.test(name) ? paris(name + "T12:00:00Z", { day: "numeric", month: "short" }) : name);
const cap = (s) => s.charAt(0).toUpperCase() + s.slice(1);
const clock = (iso) => paris(iso, { hour: "2-digit", minute: "2-digit" });
const laneTone = (l) => l.state === "working" ? "green" : l.state === "waiting on you" ? "you" : "quiet";
const laneState = (l) => l.state + (l.quietMs != null && l.state !== "no session" ? ` · ${age(l.quietMs / 36e5)} ago` : "");
const laneItem = (i, status = false) => `<a class="lane-item" target="_blank" rel="noopener" href="${esc(i.url)}"><span>${esc(i.title)} <span class="muted">#${i.number}</span></span>${status ? `<span class="muted">${esc(({ draft: "draft", ready: "in review", changes: "in review", blocked: "blocked", approved: "approved", open: "open" })[i.state])}</span>` : ""}</a>`;
const STATE = { blocked: ["Blocked", "red"], changes: ["Fixing review", "amber"], ready: ["In review", "amber"], approved: ["Approved", "green"], draft: ["Draft", ""], open: ["Open", ""], merged: ["Landed", "green"] };
const STATUS = {
  asked: (a) => `You were asked${a.ageHours != null ? ` ${age(a.ageHours)} ago` : ""}`,
  flagged: (a) => `Decide in Suivi${a.ageHours != null ? `; flagged ${age(a.ageHours)} ago` : ""}`,
  replied: () => "You replied; the lane owes the follow-up",
  "not-asked": () => "Not asked yet",
  unspecified: () => "Not asked yet",
  "not-due": () => "Not due yet",
  delegated: () => "Handled by the release owner",
};
/** Where he answers: the Suivi ticket for a flag, the lane's Tern tab for a question asked there. Nothing for what was not put to him. */
function answerLink(a, cls) {
  if (!a.answer) return "";
  if (a.answer.where === "suivi") return `<a class="${cls}" target="_blank" rel="noopener" href="${esc(a.answer.url)}">Decide in Suivi ${ic("out")}</a>`;
  if (a.answer.where === "github") return `<a class="${cls}" target="_blank" rel="noopener" href="${esc(a.answer.url)}">Approve on GitHub ${ic("out")}</a>`;
  const pane = a.answer.paneId;
  return pane ? `<button class="${cls}" data-focus="${pane}">Answer in Tern ${ic("arrow")}</button>` : "";
}
const holdButton = (a) => a.sessionFile ? `<button class="hold-control" data-hold="${esc(a.sessionFile)}">Put on hold</button>` : "";
const extraLinks = (a, cls) => `${a.openUrl ? `<a class="${cls}" target="_blank" rel="noopener" href="${esc(a.openUrl)}">Open link ${ic("out")}</a>` : ""}${a.changelog ? `<a class="${cls}" target="_blank" rel="noopener" href="${esc(a.changelog)}">Changelog ${ic("out")}</a>` : ""}`;

// ---------------------------------------------------------------- top bar
function barHTML() {
  return `<span class="brand">${esc(S.repo.split("/")[1])} <span>orchestration</span></span><span class="grow"></span>
    <span class="fresh" id="fresh"></span>
    <button class="presence" id="presence" role="switch" aria-checked="${S.presence?.mode === "away"}" ${served ? "" : "disabled"}><span class="switch" aria-hidden="true"></span>${S.presence?.mode === "away" ? "Away" : "Available"}</button>${S.presence?.since ? `<span class="presence-since">since ${clock(S.presence.since)}</span>` : ""}
    <button class="iconbtn" id="refresh" title="Refresh now" aria-label="Refresh now">${ic("refresh")}</button>
    <button class="iconbtn" id="theme" title="Light or dark" aria-label="Light or dark">${ic("theme")}</button>`;
}
function freshness() {
  const el = $("#fresh");
  if (!el) return;
  const min = Math.max(0, Math.round((Date.now() - +new Date(S.generatedAt)) / 6e4));
  el.innerHTML = `<span class="when">${offline ? "Server not reachable" : paris(S.generatedAt, { weekday: "short", day: "numeric", month: "short", hour: "2-digit", minute: "2-digit" })} · </span>${min < 1 ? "just now" : age(min / 60) + " ago"}`;
  el.classList.toggle("old", offline || min > 15);
}

// ---------------------------------------------------------------- drawer rows
function itemRow(n) {
  const it = item(n);
  if (!it) return "";
  const [word, tone] = STATE[it.state];
  const note = it.blocker ? `Blocked by: ${esc(it.blocker)}`
    : it.heldBy.length ? "Held by the landing freeze"
    : it.next ? `Next: ${esc(it.next)}` : "";
  return `<a class="row ${tone}" href="${esc(it.url)}" target="_blank" rel="noopener"><span class="dot"></span><span class="l one">${esc(label(n))}</span>
    <span class="meta">${word}${it.ci === "red" ? " · CI red" : ""} · #${n} ${ic("out")}</span>${note ? `<span class="more">${note}</span>` : ""}</a>`;
}
function askRow(a) {
  return `<button class="row ${a.group === "yours" ? "you" : ""}" data-open="ask:${esc(a.id)}"><span class="dot"></span><span class="l one">${esc(a.label)}</span>
    <span class="meta">${a.unblocks > 1 ? `${ic("free")}${a.unblocks}` : ""} ${askLaneChip(a)} ${a.ageHours != null ? age(a.ageHours) : ""}</span>
    ${a.answer ? `<span class="more">${a.answer.where === "suivi" ? "Decide in Suivi" : a.answer.where === "github" ? "Approve on GitHub" : "Answer in Tern"}</span>` : ""}</button>`;
}
const section = (title, html, n) => (html ? `<section><div class="eyebrow">${esc(title)}${n != null ? ` · ${n}` : ""}</div>${html}</section>` : "");
const rows = (nums) => nums.map(itemRow).join("");

// ---------------------------------------------------------------- drawer views
const VIEWS = {
  lane(id) {
    const l = lane(id);
    const goal = section("Goal", `<p class="prose">${esc(l.goal)}</p>${id !== "hist" && l.notTheirs ? `<p class="prose muted">Not theirs: ${esc(l.notTheirs)}</p>` : ""}`);
    const now = section("Now", `<p class="prose">${esc(l.now)}</p>`);
    const work = l.workingOn.slice(0, 6).map((i) => laneItem(i, true)).join("") + (l.workingOn.length > 6 ? `<p class="muted">+${l.workingOn.length - 6} more</p>` : "");
    return {
      title: esc(l.name),
      sub: id === "hist" ? "" : esc(laneState(l)),
      body: (id !== "hist" && l.paneId ? `<div class="actions"><button class="btn primary" data-focus="${l.paneId}">${ic("arrow")}Go to Tern tab</button></div>` : "")
        + goal + now + (id === "hist" ? "" :
          section("Working on", work || `<p class="muted">None</p>`)
          + section("Queued for you", l.queued.map((q) => `<p class="prose">${esc(q)}</p>`).join(""), l.queued.length)
          + section("Landed today", l.landedToday.slice(0, 5).map((i) => laneItem(i)).join("") || `<p class="muted">None</p>`, l.landedToday.length)),
    };
  },
  ask(id) {
    const a = B.asks.find((x) => x.id === id);
    return {
      title: esc(a.question),
      sub: `${esc(askLane(a))}${a.group === "yours" ? a.ageHours != null ? ` · waiting ${age(a.ageHours)}` : "" : ` · ${esc(STATUS[a.status](a))}`}${a.more ? ` · +${a.more} more` : ""}`,
      body: `<div class="actions">${answerLink(a, "btn primary")}${extraLinks(a, "btn")}${holdButton(a)}</div>`,
    };
  },
  asks() {
    const of = (g) => B.asks.filter((a) => a.group === g);
    const yours = of("yours"), lanes = yours.filter((a) => !a.laneLabel), others = yours.filter((a) => a.laneLabel);
    return {
      title: "Needs you",
      sub: `${yours.length} put to you · ${of("agents").length} the agents have not asked yet`,
      body: section("Put to you", lanes.map(askRow).join(""), lanes.length)
        + section("Other sessions", others.map(askRow).join(""), others.length)
        + section("Agents have not asked yet", of("agents").map(askRow).join(""), of("agents").length)
        + section("Not due, or handled elsewhere", of("later").map(askRow).join(""), of("later").length),
    };
  },
  held() {
    return {
      title: "Sessions on hold",
      sub: "Held until you bring them back.",
      body: S.held.map((h) => {
        const n = S.liveAsks.filter((a) => a.sessionFile === h.sessionFile).length;
        return `<div class="row"><span class="dot"></span><span class="l">${esc(h.label)}<span class="more">${n} open question${n === 1 ? "" : "s"}</span></span><button class="btn" data-unhold="${esc(h.sessionFile)}">Bring back</button></div>`;
      }).join("") || `<p class="prose">No sessions on hold.</p>`,
    };
  },
  stuck(id) {
    const causes = id ? B.stuck.filter((c) => c.id === id) : B.stuck;
    return {
      title: id ? esc(causes[0].label) : "Stuck",
      sub: `${causes.reduce((n, c) => n + c.items.length, 0)} pull requests cannot move on their own`,
      body: causes.map((c) => section(c.label, rows(c.items), c.items.length)).join(""),
    };
  },
  shipped() {
    const merged = S.items.filter((i) => i.state === "merged").sort((a, b) => a.ageHours - b.ageHours);
    const feats = new Set(B.shipped.highlights);
    return {
      title: "Landed today",
      sub: B.shipped.kinds.map((k) => `${k.count} ${k.label.toLowerCase()}`).join(" · "),
      body: section("Features", rows([...feats]), feats.size) + section("Everything else", rows(merged.filter((i) => !feats.has(i.number)).map((i) => i.number)), merged.length - feats.size),
    };
  },
  release() {
    const r = B.release, f = S.release;
    const waits = f.exempt.filter((n) => item(n) && item(n).state !== "merged");
    return {
      title: `<span class="light ${r.light}"></span>Release: ${esc(r.state)}`,
      sub: r.blocker ? `Blocked by ${esc(r.blocker.label)}` : "No blocker known",
      body: `<dl class="kv"><dt>State</dt><dd>${esc(cap(r.state))}</dd>
          <dt>Pin</dt><dd>${r.pin ? `<span class="mono">${esc(r.pin)}</span>${r.pinNote ? ` ${esc(r.pinNote)}` : ""}` : "none"}</dd>
          <dt>ETA</dt><dd>${r.eta ? esc(r.eta) : `<span class="muted">not given</span>`}</dd>
          <dt>Blocker</dt><dd>${r.blocker ? esc(r.blocker.detail ?? r.blocker.label) : `<span class="muted">none known</span>`}</dd>
          ${f.freezeUntil ? `<dt>Freeze until</dt><dd>${esc(f.freezeUntil)}</dd>` : ""}
          ${r.lastShipped ? `<dt>Last shipped</dt><dd><a href="${esc(r.lastShipped.url)}" target="_blank" rel="noopener">${esc(day(r.lastShipped.name))}, ${age(r.lastShipped.ageHours)} ago ${ic("out")}</a></dd>` : ""}</dl>`
        + (r.blocker?.number ? section("The blocker", itemRow(r.blocker.number)) : "")
        + section("The next pin waits for", rows(waits), waits.length)
        + section("Held by the freeze", rows(B.stuck.find((c) => c.id === "freeze")?.items ?? []), r.held),
    };
  },
  item(n) {
    const it = item(+n);
    return { title: esc(label(+n)), sub: `${laneChip(it.lane)} ${esc(it.title)}`, body: itemRow(+n) };
  },
  housekeeping() {
    return {
      title: "Housekeeping",
      sub: "Stale items and records that disagree with GitHub",
      body: S.stale.map((x) => `<p class="prose">${x.lane ? laneChip(x.lane) + " " : ""}${esc(x.reason)}</p>`).join(""),
    };
  },
};

let current = null;
function openDrawer(target) {
  const i = target.indexOf(":");
  const v = VIEWS[i < 0 ? target : target.slice(0, i)](i < 0 ? "" : target.slice(i + 1));
  $("#drawer").innerHTML = `<header><div class="t"><h2>${v.title}</h2><div class="sub">${v.sub}</div></div><button class="iconbtn" data-close aria-label="Close">${ic("close")}</button></header><div class="body">${v.body}</div>`;
  document.body.classList.add("open");
  if (current !== target) $("#drawer [data-close]").focus({ preventScroll: true });
  current = target;
}
function closeDrawer() { document.body.classList.remove("open"); current = null; }

// ---------------------------------------------------------------- refresh, theme, wiring
const served = location.protocol.startsWith("http");
let offline = false;
async function refresh(force) {
  $("#refresh")?.classList.add("busy");
  try {
    const r = await fetch(force ? "/refresh" : "/state.json", { method: force ? "POST" : "GET" });
    offline = !r.ok;
    if (r.ok) { S = await r.json(); B = S.board; }
  } catch { offline = true; }
  paint();
}
function paint() {
  renderMain();
  freshness();
  if (current?.startsWith("ask:") && !B.asks.some((a) => `ask:${a.id}` === current)) closeDrawer();
  if (current) openDrawer(current);
}
function setTheme(t) {
  if (t) document.documentElement.dataset.theme = t;
}
document.addEventListener("click", (e) => {
  const t = e.target.closest("[data-open],[data-close],[data-focus],[data-hold],[data-unhold],[data-expand-release],[data-scroll-release],#refresh,#theme,#presence,.scrim");
  if (!t) return;
  if (t.dataset.open) openDrawer(t.dataset.open);
  else if (t.hasAttribute("data-scroll-release")) $("#release-section")?.scrollIntoView({ behavior: "smooth" });
  else if (t.hasAttribute("data-expand-release")) { releaseExpanded = !releaseExpanded; paint(); }
  else if (t.dataset.focus) fetch("/focus", { method: "POST", body: t.dataset.focus });
  else if (t.dataset.hold || t.dataset.unhold) {
    const holding = !!t.dataset.hold;
    fetch(holding ? "/hold" : "/unhold", { method: "POST", body: t.dataset.hold ?? t.dataset.unhold }).then(async (r) => {
      if (!r.ok) return;
      S = await r.json(); B = S.board;
      if (holding && current?.startsWith("ask:")) closeDrawer();
      paint();
    });
  }
  else if (t.id === "presence") {
    t.disabled = true;
    fetch("/presence", { method: "POST", body: S.presence?.mode === "away" ? "available" : "away" }).then(async (r) => {
      if (r.ok) { S = await r.json(); B = S.board; paint(); }
      else t.disabled = false;
    }).catch(() => { t.disabled = false; });
  }
  else if (t.id === "refresh") refresh(true);
  else if (t.id === "theme") {
    const dark = (document.documentElement.dataset.theme ?? (matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light")) === "dark";
    setTheme(dark ? "light" : "dark");
    localStorage.setItem("theme", dark ? "light" : "dark");
  } else closeDrawer();
});
document.addEventListener("keydown", (e) => { if (e.key === "Escape") closeDrawer(); });
/** Runs once, after everything below is defined. */
function boot() {
  setTheme(new URLSearchParams(location.search).get("theme") ?? localStorage.getItem("theme"));
  document.body.insertAdjacentHTML("beforeend", `<div class="scrim"></div><aside class="drawer" id="drawer" aria-label="Details"></aside>`);
  paint();
  setInterval(freshness, 30e3);
  if (served) setInterval(() => refresh(false), 15e3);
  else $("#refresh")?.remove();
}

// ---------------------------------------------------------------- main screen
const TONE = { freeze: "amber", ci: "amber", conflict: "red", other: "red", queue: "grey" };
const pill = (icon, n, tone, title) => `<span class="pill ${n ? tone : "zero"}" title="${title}">${ic(icon)}${n}</span>`;
const pills = (l) => pill("review", l.pills.review, "", "In review") + pill("blocked", l.pills.blocked, "red", "Blocked") + pill("landed", l.pills.landed, "green", "Landed today");
let releaseExpanded = false;
function noteInline(s) {
  const re = /!\[[^\]]*\]\([^)]*\)|\[([^\]]+)\]\(([^)]+)\)|\*\*([^*]+)\*\*/g;
  let out = "", start = 0;
  for (const m of s.matchAll(re)) {
    out += esc(s.slice(start, m.index));
    if (m[1]) {
      const url = /^(?:https:\/\/|\/|[^:]+$)/i.test(m[2]) && !/(?:^|\/)media\//i.test(m[2]) ? new URL(m[2], `https://github.com/${S.repo}/blob/${S.releaseRun.sha}/release-notes/`).href : null;
      out += url ? `<a href="${esc(url)}" target="_blank" rel="noopener">${esc(m[1])}</a>` : esc(m[1]);
    } else if (m[3]) out += `<strong>${esc(m[3])}</strong>`;
    start = m.index + m[0].length;
  }
  return out + esc(s.slice(start));
}
function noteHTML(text) {
  let list = false, out = "";
  for (const line of text.split("\n")) {
    const heading = /^(#{1,4})\s+(.+)$/.exec(line), bullet = /^\s*[-*]\s+(.+)$/.exec(line);
    if (!bullet && list) { out += "</ul>"; list = false; }
    if (heading) out += `<h${heading[1].length + 2}>${noteInline(heading[2])}</h${heading[1].length + 2}>`;
    else if (bullet) { if (!list) { out += "<ul>"; list = true; } out += `<li>${noteInline(bullet[1])}</li>`; }
    else if (line.trim() && !/^\s*!\[/.test(line)) out += `<p>${noteInline(line)}</p>`;
  }
  return out + (list ? "</ul>" : "");
}
function releaseSection(r) {
  if (!r) return "";
  const time = (s) => s ? paris(s, { day: "numeric", month: "short", hour: "2-digit", minute: "2-digit" }) + " Paris" : "";
  const status = r.status === "waiting" ? "Waiting for your approval" : r.status === "deploying" ? "Deploying" : r.status === "deployed" ? `Deployed ${time(r.deployedAt)}` : `Failed${r.failedJob ? ` · ${r.failedJob}` : ""}`;
  const stages = [`Dispatched · ${time(r.dispatchedAt)}`, r.approvedBy ? `Approved · ${r.approvedBy}${r.approvedAt ? ` · ${time(r.approvedAt)}` : ""}` : null, r.deployedAt ? `Deployed · ${time(r.deployedAt)}` : null, r.recordedAt ? `Recorded · ${time(r.recordedAt)}` : null].filter(Boolean);
  const parts = (r.notes ?? "").split(/(?=^(?:##\s|\*\*[^*\n]+\*\*\s*$))/m), first = parts.slice(0, parts[0]?.trim() ? 2 : 1).join("");
  return `<section class="card release-section" id="release-section"><div class="release-head"><h2>Release ${esc(r.date ?? "")} · ${esc(r.sha.slice(0, 8))}</h2><strong>${esc(status)}</strong></div>
    <div class="release-stages">${stages.map((s) => `<span>${esc(s)}</span>`).join("<span>→</span>")}</div>
    <div class="actions">${r.status === "waiting" ? `<a class="btn primary" target="_blank" rel="noopener" href="${esc(r.url)}">Approve on GitHub ${ic("out")}</a>` : ""}<a class="btn" target="_blank" rel="noopener" href="${esc(r.url)}">Run on GitHub ${ic("out")}</a>${r.changelog ? `<a class="btn" target="_blank" rel="noopener" href="${esc(r.changelog)}">Changelog on GitHub ${ic("out")}</a>` : ""}</div>
    ${r.notes ? `<div class="release-notes">${noteHTML(releaseExpanded ? r.notes : first)}</div>${r.notes !== first ? `<button class="held-link" data-expand-release>${releaseExpanded ? "Show less" : "Show all"}</button>` : ""}` : ""}</section>`;
}

/** One question put to him: the row opens its details, the button goes straight to where he answers. */
function askHTML(a) {
  return `<div class="ask"><span class="bar"></span><div class="c"><button class="q" data-open="ask:${esc(a.id)}"><span class="l" title="${esc(a.label)}">${esc(a.label)}</span>
    <span class="m">${esc(askLane(a))}${a.ageHours != null ? ` · ${a.deploy ? "waiting " : ""}${age(a.ageHours)}` : ""}${a.more ? ` · +${a.more} more` : ""}</span></button>
    <span class="ask-actions">${answerLink(a, "go")}${extraLinks(a, "go")}${holdButton(a)}</span></div></div>`;
}

/**
 * Lanes on an ellipse around the lane most others wait on; arrows point at the lane waited on.
 * When the card that still clears its ring neighbour would be too narrow to read, the lanes show as rows instead.
 */
function drawMap() {
  const main = $(".main"), box = $("#map");
  if (!box) return;
  main.classList.remove("as-rows");
  const W = box.clientWidth, H = box.clientHeight, cx = W / 2, cy = H / 2 + 6;
  const into = (id) => B.edges.filter((e) => e.to === id).reduce((n, e) => n + e.count, 0);
  const hub = B.lanes.reduce((a, b) => (into(b.id) > into(a.id) ? b : a), lane("release") ?? B.lanes[0]);
  const ring = B.lanes.filter((l) => l !== hub);
  const step = (2 * Math.PI) / ring.length, ry = H / 2 - 84;
  const nodeW = ring.length < 2 || ry * (1 - Math.cos(step)) >= 102 ? 208 : Math.min(208, Math.floor(((W / 2 - 18) * Math.sin(step) - 10) / (1 + Math.sin(step) / 2)));
  if (nodeW < 168) { main.classList.add("as-rows"); return; }
  const size = (l) => (l === hub ? [236, 108] : [nodeW, 92]);
  const pos = new Map([[hub.id, [cx, cy]]]);
  ring.forEach((l, i) => {
    const a = -Math.PI / 2 + i * step;
    pos.set(l.id, [cx + (W / 2 - nodeW / 2 - 18) * Math.cos(a), cy + ry * Math.sin(a)]);
  });
  // Where the line from `from` meets the edge of the card at `to`.
  const edgeOf = (from, to, [w, h], gap) => {
    const dx = to[0] - from[0], dy = to[1] - from[1];
    const k = Math.min((w / 2 + gap) / Math.abs(dx || 1e-6), (h / 2 + gap) / Math.abs(dy || 1e-6));
    return [to[0] - dx * k, to[1] - dy * k];
  };
  const byId = new Map(B.lanes.map((l) => [l.id, l]));
  // Lines run under the cards; the counts sit in a second layer above them, so a short edge keeps its number.
  let lines = "", counts = "";
  for (const e of B.edges) {
    if (!pos.has(e.from) || !pos.has(e.to)) continue;
    const a = edgeOf(pos.get(e.to), pos.get(e.from), size(byId.get(e.from)), 2), b = edgeOf(pos.get(e.from), pos.get(e.to), size(byId.get(e.to)), 9);
    const len = Math.hypot(b[0] - a[0], b[1] - a[1]) || 1, ux = (b[0] - a[0]) / len, uy = (b[1] - a[1]) / len;
    const tip = [[b[0] + 4 * ux, b[1] + 4 * uy], [b[0] - 6 * ux - 4.5 * uy, b[1] - 6 * uy + 4.5 * ux], [b[0] - 6 * ux + 4.5 * uy, b[1] - 6 * uy - 4.5 * ux]];
    lines += `<path class="edge" d="M${a}L${b}" stroke-width="${1.5 + Math.min(e.count, 10) * 0.35}"/><polygon class="tip" points="${tip.join(" ")}"/>`;
    counts += `<circle class="n" cx="${(a[0] + b[0]) / 2}" cy="${(a[1] + b[1]) / 2}" r="10"/><text x="${(a[0] + b[0]) / 2}" y="${(a[1] + b[1]) / 2}">${e.count}</text>`;
  }
  const r = B.release;
  box.innerHTML = `<svg aria-hidden="true">${lines}</svg><span class="eyebrow title">Lanes</span>
    ${B.lanes.map((l) => `<button class="node ${l.light} ${l === hub ? "hub" : ""}" style="left:${pos.get(l.id)[0]}px;top:${pos.get(l.id)[1]}px;width:${size(l)[0]}px;height:${size(l)[1]}px" data-open="lane:${esc(l.id)}">
      <span class="top"><span class="light ${laneTone(l)}" title="${esc(laneState(l))}"></span><span class="name">${esc(l.name)}</span>${l.needsYou ? `<span class="count you" title="Needs you">${l.needsYou}</span>` : l.id === "release" ? `<span class="chip tone ${r.light}">${esc(cap(r.state))}</span>` : ""}</span>
      <span class="now">${esc(l.now)}</span><span class="pills">${pills(l)}</span></button>`).join("")}
    <svg class="over" aria-hidden="true">${counts}</svg>
    <span class="legend"><span>${ic("arrow")} waits on, with how many</span><span class="pill">${ic("review")} in review</span><span class="pill red">${ic("blocked")} blocked</span><span class="pill green">${ic("landed")} landed today</span></span>`;
}

function renderMain() {
  const r = B.release, yours = B.asks.filter((a) => a.group === "yours");
  const laneAsks = yours.filter((a) => !a.laneLabel), otherAsks = yours.filter((a) => a.laneLabel);
  const at = ["frozen", "qualifying", "waiting on go", "shipped"].indexOf(r.state);
  const feats = B.shipped.kinds.find((k) => k.id === "feat")?.count ?? 0;
  const paused = S.liveAsks.filter((a) => a.lane);
  const pausedSessions = new Set(paused.map((a) => a.sessionFile)).size;
  $("#app").innerHTML = `
  <div class="bar">${barHTML()}</div>
  ${S.presence?.mode === "away" ? `<div class="away-banner">Away since ${clock(S.presence.since)}: sessions keep working and queue their questions.${pausedSessions ? ` ${pausedSessions} ${pausedSessions === 1 ? "session is" : "sessions are"} paused on a question: answer or cancel ${pausedSessions === 1 ? "it" : "them"}. ${paused.map((a) => `<button data-open="${B.asks.some((b) => b.id === `live:${a.paneId}:${a.id}`) ? `ask:live:${a.paneId}:${esc(a.id)}` : "held"}">${esc(lane(a.lane)?.name ?? a.lane)}</button>`).join(" · ")}` : ""}</div>` : ""}
  <div class="tiles">
    <button class="card tile ${B.counts.needsYou ? "you" : "quiet"}" data-open="asks"><span class="eyebrow">Needs you</span><span class="big">${B.counts.needsYou}</span>
      ${B.counts.held ? `<span class="sub">+${B.counts.held} on hold</span>` : ""}</button>
    <div class="card tile ${r.light}"><button class="release-detail" ${S.releaseRun ? "data-scroll-release" : `data-open="release"`}><span class="eyebrow">Release</span><span class="big">${esc(S.releaseRun ? ({ waiting: "Waiting for approval", deploying: "Deploying", deployed: "Deployed", failed: "Failed" })[S.releaseRun.status] : cap(r.state))}</span>
      <span class="sub">${S.releaseRun ? `View release ${esc(S.releaseRun.sha.slice(0, 8))} ↓` : r.blocker ? `Blocked by ${esc(r.blocker.label.charAt(0).toLowerCase() + r.blocker.label.slice(1))}` : "No blocker known"}</span>
      <span class="viz">${[0, 1, 2, 3].map((i) => `<i style="flex:1" class="${i === at ? "" : i < at ? "dim" : "off"}"></i>`).join("")}</span>
      <span class="sub muted">${r.pin ? `pin <span class="mono">${esc(r.pin)}</span>${r.pinNote ? " failed" : ""} · ` : ""}${r.eta ? `ETA ${esc(r.eta)}` : "no ETA"}</span></button></div>
    <button class="card tile ${B.counts.stuck ? "amber" : "quiet"}" data-open="stuck"><span class="eyebrow">Stuck</span><span class="big">${B.counts.stuck}</span>
      <span class="sub">${B.stuck.slice(0, 2).map((c) => `${c.items.length} ${esc(c.short === "freeze" ? "frozen" : c.on ? "on " + c.short : c.short)}`).join(" · ") || "Nothing is stuck"}</span>
      <span class="viz">${B.stuck.map((c) => `<i style="flex:${c.items.length}" class="${TONE[c.id] ?? "amber"}" title="${c.items.length} ${esc(c.label)}"></i>`).join("")}</span></button>
    <button class="card tile green" data-open="shipped"><span class="eyebrow">Landed today</span><span class="big">${B.shipped.total}</span>
      <span class="sub">${feats} features${r.lastShipped ? ` · last release ${esc(day(r.lastShipped.name))}` : ""}</span>
      <span class="viz">${B.shipped.kinds.map((k, i) => `<i style="flex:${k.count}" class="${i ? "dim" : ""}" title="${k.count} ${esc(k.label)}"></i>`).join("")}</span></button>
  </div>
  <div class="main">
    <div class="card map" id="map"></div>
    <div class="rows">${B.lanes.map((l) => `<button class="card lrow ${l.light}" data-open="lane:${esc(l.id)}"><span class="light ${laneTone(l)}" title="${esc(laneState(l))}"></span><span class="name">${esc(l.name)}</span>
      <span class="on">${l.waitingOn.slice(0, 1).map((w) => `<span class="chip">${w.lane ? ic("wait") : ""}${esc(w.label)} ${w.count}</span>`).join("")}${l.needsYou ? `<span class="count you">${l.needsYou}</span>` : ""}</span>
      <span class="now one">${esc(l.now)}</span></button>`).join("")}</div>
    <section class="card needs">
      <div class="head"><h1>Needs you</h1><span class="count ${B.counts.needsYou ? "you" : "quiet"}">${B.counts.needsYou}</span></div>
      ${laneAsks.map(askHTML).join("")}${otherAsks.length ? `<div class="eyebrow">Other sessions</div>${otherAsks.map(askHTML).join("")}` : ""}${yours.length ? "" : `<p class="calm">Nothing is waiting on you.</p>`}
      ${S.held.length ? `<button class="held-link" data-open="held">${B.counts.held} on hold ›</button>` : ""}
      <button class="all" data-open="asks">${B.counts.notAsked} not asked yet ${ic("arrow")}</button>
    </section>
  </div>
  ${releaseSection(S.releaseRun)}
  ${B.housekeeping ? `<button class="house" data-open="housekeeping">Housekeeping · ${B.housekeeping} records to tidy</button>` : ""}`;
  drawMap();
}
addEventListener("resize", drawMap);
boot();
