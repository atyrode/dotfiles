"use strict";

(() => {
  let busy = false;
  let dialog = null;
  const escapeHTML = (value) => String(value ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]);

  function recipients(state) {
    const agents = new Map();
    for (const { id, name, agent } of state.lanes) {
      if (agent) agents.set(id, { name: name ?? id, status: "missing" });
    }
    return agents;
  }

  window.confirmPresence = (state, onSuccess) => {
    if (busy || dialog?.open) return;
    const away = state.presence?.mode !== "away";
    const agents = recipients(state);
    let active = 0, waiting = 0;
    for (const lane of state.board.lanes) {
      if (!agents.has(lane.id)) continue;
      if (lane.state === "working") active++;
      if (lane.state === "waiting on you") waiting++;
    }
    const impact = agents.size
      ? `${active} working · ${waiting} waiting · ${agents.size - active - waiting} idle or offline. Check Relay for receipts.`
      : "No agents to notify.";
    dialog = document.createElement("dialog");
    dialog.className = "presence-dialog";
    dialog.setAttribute("aria-labelledby", "presence-dialog-title");
    dialog.setAttribute("aria-describedby", "presence-dialog-description");
    dialog.innerHTML = `
      <h2 id="presence-dialog-title">${away ? "Switch to away?" : "Switch to available?"}</h2>
      <div id="presence-dialog-description">
        <p>${away ? "Agents will be asked to work independently, queue decisions and ask once when blocked." : "Agents will be asked to raise unresolved decisions once, without repeating open questions."}</p>
        <p>${impact}</p>
        <p>Open forms stay open. To defer a question, message that session in Tern.</p>
        <p>Switching never answers questions, approves or cancels work, or changes manual holds.</p>
      </div>
      <p class="presence-dialog-error" role="alert" hidden></p>
      <div class="presence-dialog-actions"><button type="button" data-cancel>Cancel</button><button type="button" class="presence-dialog-confirm" data-confirm>${away ? "Switch to away" : "Switch to available"}</button></div>`;
    const currentDialog = dialog;
    const cancel = currentDialog.querySelector("[data-cancel]");
    const confirm = currentDialog.querySelector("[data-confirm]");
    const error = currentDialog.querySelector(".presence-dialog-error");
    currentDialog.addEventListener("cancel", (event) => { if (busy) event.preventDefault(); });
    currentDialog.addEventListener("close", () => {
      currentDialog.remove();
      if (dialog === currentDialog) dialog = null;
      document.getElementById("presence")?.focus();
    });
    cancel.addEventListener("click", () => currentDialog.close());
    confirm.addEventListener("click", async () => {
      if (busy) return;
      busy = true;
      cancel.disabled = confirm.disabled = true;
      confirm.textContent = "Switching…";
      error.hidden = true;
      try {
        const response = await fetch("/presence", {
          method: "POST",
          headers: { "X-Presence-Since": state.presence?.since ?? "" },
          body: away ? "away" : "available",
        });
        if (response.status === 409 || response.status === 412) {
          error.textContent = "Presence changed elsewhere. Cancel and refresh before trying again.";
          confirm.hidden = true;
        } else if (!response.ok) {
          error.textContent = "Could not change presence. Please try again.";
        } else {
          const next = await response.json();
          currentDialog.close();
          onSuccess(next);
          return;
        }
      } catch {
        error.textContent = "Could not confirm the change. Refresh before trying again; the request may have been received.";
        confirm.hidden = true;
      } finally {
        busy = false;
        cancel.disabled = confirm.disabled = false;
        confirm.textContent = away ? "Switch to away" : "Switch to available";
        if (currentDialog.open) { error.hidden = false; (confirm.hidden ? cancel : confirm).focus(); }
      }
    });
    document.body.append(currentDialog);
    currentDialog.showModal();
    cancel.focus();
  };

  const receiptLabels = {
    conflicting: "Conflicting receipts",
    missing: "Missing receipt",
    unreachable: "Agent unavailable",
    paused: "Paused · open form",
    held: "On hold",
    pending: "Pending · not sent",
    sent: "Sent · not confirmed",
    acknowledged: "Acknowledged",
  };

  window.deliveryHTML = (state) => {
    const agents = recipients(state);
    const { presence, delivery } = state;
    const saved = presence?.since ? `${presence.mode === "away" ? "Away" : "Available"} saved` : "No saved availability";
    const title = `<strong>Relay: ${saved}</strong>`;
    const notice = (text) => `<div class="presence-delivery" role="status">${title}${text ? ` · ${text}` : ""}</div>`;
    if (!agents.size) return notice("No agents to notify");
    if (!presence?.since) return notice();
    if (!delivery) return notice("No current report");
    if (delivery.since !== presence.since) return notice("Report for a different revision");
    if (!Array.isArray(delivery.lanes)) return notice("Report unavailable");

    for (const { id, status } of delivery.lanes) {
      const lane = agents.get(id);
      if (!lane) continue;
      if (lane.status === "missing") lane.status = status;
      else if (lane.status === status) lane.duplicate = true;
      else {
        lane.status = "conflicting";
        lane.duplicate = false;
      }
    }

    const groups = Object.create(null);
    let duplicates = false;
    for (const [id, { name, status, duplicate }] of agents) {
      const button = `<button type="button" data-open="lane:${escapeHTML(id)}">${escapeHTML(name)}</button>`;
      (groups[status] ??= []).push(duplicate ? `${button} (duplicate counted once)` : button);
      if (duplicate) duplicates = true;
    }
    const counts = [`${groups.acknowledged?.length ?? 0}/${agents.size} confirmed`];
    let details = "";
    for (const [status, label] of Object.entries(receiptLabels)) {
      const group = groups[status];
      if (!group) continue;
      if (status !== "acknowledged") counts.push(`${group.length} ${status}`);
      details += `<li><strong>${label}</strong>${group.join(", ")}</li>`;
    }
    if (duplicates) counts.push("duplicates ignored");
    const help = groups.paused ? "<p>Open forms stay open. To defer one, message that session in Tern instead of submitting.</p>" : "";
    const open = document.getElementById("presence-relay")?.open ? " open" : "";
    return `<details class="presence-delivery" id="presence-relay"${open}>
      <summary id="presence-summary"><span role="status">${title} · ${counts.join(" · ")}</span></summary>
      <ul>${details}</ul>${help}
    </details>`;
  };
})();
