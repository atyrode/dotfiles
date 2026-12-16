(function (global) {
  "use strict";

  const CACHE_TTL = 30_000;
  const STALE_AFTER = 15 * 60_000;
  const dateFormat = new Intl.DateTimeFormat("en-GB", {
    timeZone: "Europe/Paris", day: "numeric", month: "short", hour: "2-digit", minute: "2-digit", hourCycle: "h23",
  });
  const expanded = new Set();
  let host = null;
  let data = null;
  let lastAttempt = 0;
  let error = null;
  let inflight = null;

  function escape(value) {
    return String(value ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]);
  }

  function localService() {
    const { protocol, hostname } = global.location;
    return (protocol === "http:" || protocol === "https:") &&
      (hostname === "localhost" || hostname.endsWith(".localhost") || hostname === "[::1]" || hostname === "::1" || /^127\.(\d{1,3}\.){2}\d{1,3}$/.test(hostname));
  }

  function timestamp(value) {
    const ms = Date.parse(value);
    return Number.isFinite(ms) ? `${dateFormat.format(ms)} Paris` : "Unknown";
  }

  function stale(value) {
    const ms = Date.parse(value);
    return Number.isFinite(ms) && Date.now() - ms > STALE_AFTER;
  }

  function windowInfo(window, accountTime, unavailable) {
    const isStale = stale(accountTime) || window.status === "stale";
    const known = !unavailable && !isStale && Number.isFinite(window.remaining) && window.remaining >= 0 && window.remaining <= 1;
    const pct = known ? Math.round(window.remaining * 100) : null;
    const text = isStale ? "Stale" : pct === null ? "Unknown" : `${pct}%`;
    const tone = pct === null ? (isStale ? "amber" : "quiet") : pct <= 10 ? "red" : pct <= 25 ? "amber" : "green";
    return { pct, text, tone };
  }

  function windowMarkup(window, accountTime, unavailable, detail) {
    const info = windowInfo(window, accountTime, unavailable);
    const label = escape(window.label);
    const track = `<div class="ub-track${info.pct === null ? " ub-unknown" : ""}"${detail && info.pct !== null ? ` role="meter" aria-label="${label} remaining" aria-valuemin="0" aria-valuemax="100" aria-valuenow="${info.pct}"` : ' aria-hidden="true"'}>${info.pct === null ? "" : `<div class="ub-fill" style="width:${info.pct}%"></div>`}</div>`;
    if (detail) {
      return `<div class="ub-detail-row ub-tone-${info.tone}"><div class="ub-detail-top"><span class="ub-detail-name">${label}</span><span class="ub-detail-pct">${info.text}</span></div>${track}<div class="ub-detail-meta">Reset: ${escape(timestamp(window.reset))} · Status: ${escape(window.status || "unknown")}</div></div>`;
    }
    return `<div class="ub-win ub-tone-${info.tone}"><div class="ub-win-top"><span class="ub-win-label">${label}</span><span class="ub-win-reset">${escape(timestamp(window.reset))}</span><span class="ub-win-pct">${info.text}<span class="ub-sr"> remaining</span></span></div>${track}</div>`;
  }

  function accountMarkup(provider, account, index) {
    const key = `${provider.name}:${index}`;
    const time = account.asOf || data.asOf;
    const windows = account.windows || [];
    const compact = windows.map((window) => windowMarkup(window, time, provider.unavailable, false)).join("") || '<div class="ub-empty">No window data reported</div>';
    const details = windows.map((window) => windowMarkup(window, time, provider.unavailable, true)).join("");
    return `<details class="ub-account" data-ub-account="${escape(key)}"${expanded.has(key) ? " open" : ""}><summary class="ub-summary" data-ub-key="${escape(key)}"><div class="ub-account-head"><span class="ub-account-label">${escape(account.label)}</span>${stale(time) ? '<span class="ub-chip ub-tone-amber">Stale</span>' : ""}<span class="ub-chevron" aria-hidden="true"><svg viewBox="0 0 24 24"><path d="M6 9l6 6 6-6"/></svg></span></div><div class="ub-windows">${compact}</div></summary><div class="ub-expand"><dl class="ub-kv"><dt>Account snapshot</dt><dd>${escape(timestamp(time))}</dd></dl><div class="ub-detail-list">${details}</div></div></details>`;
  }

  function providerMarkup(provider) {
    const accounts = (provider.accounts || []).map((account, index) => accountMarkup(provider, account, index)).join("");
    return `<section class="ub-provider" aria-label="${escape(provider.name)}"><div class="ub-provider-head"><h3 class="ub-provider-name">${escape(provider.name)}</h3>${provider.unavailable ? '<span class="ub-chip ub-tone-quiet">Unavailable</span>' : ""}</div>${accounts ? `<div class="ub-accounts">${accounts}</div>` : `<p class="ub-empty">${provider.unavailable ? "Usage unavailable" : "No accounts reported"}</p>`}</section>`;
  }

  function render() {
    if (!host) return;
    const currentHost = host;
    const active = global.document.activeElement;
    const focused = currentHost.contains(active) ? active.dataset.ubKey : null;
    const local = localService();
    const freshness = !local ? "Offline static export" : data ? timestamp(data.asOf) : inflight ? "Loading…" : "Unavailable";
    const notice = !local ? "Usage unavailable in offline static export." : error ? (data ? "Refresh failed — showing cached snapshot." : "Usage unavailable.") : inflight && !data ? "Loading usage…" : "";
    currentHost.innerHTML = `<section class="ub-root" aria-label="Remaining capacity"><header class="ub-head"><div class="ub-head-main"><h2 class="ub-title">Remaining capacity</h2><span class="ub-tz">Europe/Paris</span></div><div class="ub-head-actions"><span class="ub-fresh${error || (data && stale(data.asOf)) ? " ub-old" : ""}">${escape(freshness)}</span>${local ? `<button type="button" class="ub-btn" data-ub-key="refresh" aria-label="Refresh usage"${inflight ? ' aria-busy="true"' : ""}><svg class="ub-ic" viewBox="0 0 24 24" aria-hidden="true"><path d="M20 12a8 8 0 1 1-2.4-5.7"/><path d="M20 4v5h-5"/></svg><span class="ub-btn-label">Refresh</span></button>` : ""}</div></header>${notice ? `<div class="ub-notice ub-tone-quiet" role="status">${notice}</div>` : ""}${local && data ? `<div class="ub-providers">${data.providers.map(providerMarkup).join("") || '<p class="ub-empty">No providers reported</p>'}</div>` : ""}</section>`;
    currentHost.querySelectorAll("details[data-ub-account]").forEach((details) => {
      details.addEventListener("toggle", () => {
        const key = details.dataset.ubAccount;
        if (details.open) expanded.add(key); else expanded.delete(key);
      });
    });
    const button = currentHost.querySelector('[data-ub-key="refresh"]');
    if (button) button.addEventListener("click", () => fetchUsage(true));
    if (focused) {
      const target = Array.from(currentHost.querySelectorAll("[data-ub-key]")).find((element) => element.dataset.ubKey === focused);
      if (target) target.focus({ preventScroll: true });
    }
  }

  function fetchUsage(force) {
    if (!localService() || inflight || (!force && Date.now() - lastAttempt < CACHE_TTL)) return;
    lastAttempt = Date.now();
    const controller = new AbortController();
    const timeout = global.setTimeout(() => controller.abort(), 30_000);
    inflight = global.fetch("/usage", { cache: "no-store", signal: controller.signal, headers: { Accept: "application/json" } })
      .then((response) => {
        if (!response.ok) throw new Error("Usage unavailable");
        return response.json();
      })
      .then((result) => { data = result; error = null; })
      .catch(() => { error = true; })
      .finally(() => {
        global.clearTimeout(timeout);
        inflight = null;
        if (host && !host.isConnected) host = null;
        render();
      });
    render();
  }

  global.mountUsage = function (element) {
    const needsRender = host !== element || !element.querySelector(".ub-root");
    host = element;
    if (needsRender) render();
    fetchUsage(false);
  };
})(globalThis);
