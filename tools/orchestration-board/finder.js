"use strict";

function setupFinder() {
  const dialog = document.createElement("dialog");
  dialog.id = "finder";
  dialog.setAttribute("aria-label", "Quick find");
  dialog.innerHTML = `
    <div class="finder-bar">
      <input autofocus role="combobox" aria-label="Find a session or open pull request" placeholder="Session, PR title or #number"
        aria-controls="finder-list" aria-autocomplete="list" aria-expanded="true" autocomplete="off" spellcheck="false" enterkeyhint="go">
      <button type="button" class="iconbtn" aria-label="Close finder">${ic("close")}</button>
    </div>
    <div id="finder-list" role="listbox" aria-label="Sessions and open pull requests"></div>
    <div class="finder-foot"><span role="status"></span><span>↑ ↓ Navigate · Enter Open · Esc Close</span></div>`;
  document.body.append(dialog);
  const input = $("input", dialog), list = $("#finder-list"), status = $('[role="status"]', dialog);
  const openPR = (p) => p?.kind === "pr" && p.state !== "merged";
  let results = [], active = -1, opener;

  function select(index) {
    list.children[active]?.setAttribute("aria-selected", "false");
    active = index;
    const option = list.children[index];
    if (!option) return input.removeAttribute("aria-activedescendant");
    option.setAttribute("aria-selected", "true");
    input.setAttribute("aria-activedescendant", option.id);
    option.scrollIntoView({ block: "nearest" });
  }

  function render(stale = false) {
    const q = input.value.trim().toLowerCase().replace(/^pr\s*#?\s*(\d+)$/, "#$1");
    results = [];
    function add(target, tag, title, key) {
      const fields = [key, tag, title].map((s) => s.toLowerCase());
      const rank = !q ? 0 : target.number && (q === key || q === tag) ? 0 : fields.includes(q) ? 1
        : fields.some((s) => s.startsWith(q)) ? 2 : fields.some((s) => s.includes(q)) ? 3 : -1;
      if (rank >= 0) results.push({ target, tag, title, rank });
    }
    for (const l of B.lanes) {
      const tab = laneTabName(l);
      add({ id: l.id }, tab === l.name ? "Session" : l.name, tab, l.id);
    }
    for (const p of S.items) {
      if (openPR(p)) add({ number: p.number }, `#${p.number}`, cleanTokens(p.title), String(p.number));
    }
    results.sort((a, b) => a.rank - b.rank);
    list.innerHTML = results.map(({ target, tag, title }, i) => `
      <div role="option" id="finder-${i}" data-index="${i}" aria-selected="false">
        <span class="chip">${esc(tag)}</span><span class="one">${esc(title)}</span>
        ${target.number ? `${ic("out")}<span class="sr-only">Opens in a new tab</span>` : ic("arrow")}
      </div>`).join("");
    list.scrollTop = 0;
    select(!stale && results.length ? 0 : -1);
    status.textContent = stale ? "No longer available. Choose again." : results.length ? `${results.length} found` : "No matches";
  }

  function choose(index) {
    const { id, number } = results[index].target;
    const pr = number && item(number);
    if (number ? !openPR(pr) || !/^https:\/\/github\.com\//i.test(pr.url) : !lane(id)) return render(true);
    dialog.close();
    if (pr) window.open(pr.url, "_blank", "noopener,noreferrer");
    else openDrawer(`lane:${id}`, document.getElementById("finder-toggle"));
  }

  function show(event) {
    if (current || sidebarMobileOpen || isExternalModalOpen()) return;
    event.preventDefault();
    opener = getFocusDescriptor(document.activeElement);
    input.value = "";
    dialog.showModal();
    render();
  }
  document.addEventListener("click", (e) => {
    if (e.target.closest("#finder-toggle")) show(e);
  });
  document.addEventListener("keydown", (e) => {
    if (e.defaultPrevented || e.isComposing || e.altKey || e.shiftKey || !(e.ctrlKey || e.metaKey) || e.key.toLowerCase() !== "k") return;
    if (!e.target.isContentEditable && !e.target.closest('input, textarea, select, [role="textbox"]')) show(e);
  });
  $("button", dialog).onclick = () => dialog.close();
  dialog.onclose = () => {
    if (dialog.open) return;
    results = [];
    list.replaceChildren();
    if (!current && document.activeElement === document.body) (findFocusTarget(document, opener) ?? $("#finder-toggle"))?.focus();
  };
  list.onclick = (e) => {
    const option = e.target.closest('[role="option"]');
    if (option) choose(Number(option.dataset.index));
  };
  input.oninput = () => render();
  input.onkeydown = (e) => {
    const n = results.length;
    if (!n || e.isComposing) return;
    if (e.key === "ArrowDown") select((active + 1) % n);
    else if (e.key === "ArrowUp") select(active < 0 ? n - 1 : (active + n - 1) % n);
    else if (e.key === "Enter" && active >= 0) choose(active);
    else return;
    e.preventDefault();
  };
}
