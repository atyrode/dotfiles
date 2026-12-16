"use strict";

(() => {
  const reduced = matchMedia("(prefers-reduced-motion: reduce)");
  const running = new Set();
  let previous = new Map();

  function stopHighlights() {
    for (const animation of running) animation.cancel();
    running.clear();
  }
  document.addEventListener("visibilitychange", stopHighlights);
  reduced.addEventListener("change", stopHighlights);

  window.highlightChanges = (lanes) => {
    // Advance the snapshot even when hidden, so returning never replays old changes.
    const next = new Map();
    const changed = new Set();
    for (const { id, state, needsYou } of lanes) {
      const key = String(id);
      const status = `${state}:${needsYou}`;
      if (previous.has(key) && previous.get(key) !== status) changed.add(key);
      next.set(key, status);
    }
    previous = next;
    if (!changed.size || document.hidden || reduced.matches) return;

    // Measure before animating: the inactive layout and off-canvas sidebar stay mounted.
    const dots = [];
    for (const card of document.querySelectorAll("[data-lane-id]")) {
      if (!changed.has(card.dataset.laneId)) continue;
      const dot = card.querySelector(".state-dot");
      if (!dot) continue;
      const rect = dot.getBoundingClientRect();
      if (rect.right > 0 && rect.left < innerWidth && rect.bottom > 0 && rect.top < innerHeight) dots.push(dot);
    }
    for (const dot of dots) {
      const animation = dot.animate(
        { transform: ["scale(1)", "scale(1.45)", "scale(1)"], offset: [0, 0.3, 1] },
        { duration: 520, easing: "ease-out" },
      );
      running.add(animation);
      animation.onfinish = animation.oncancel = () => running.delete(animation);
    }
  };
})();
