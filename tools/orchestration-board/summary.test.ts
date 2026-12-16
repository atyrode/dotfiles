import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import type { Board } from "./derive.ts";
import { summarize } from "./summary.ts";

const lane = (state: "working" | "waiting on you" | "idle" | "no session", stale = false) => ({ state, stale });

test("reports nothing needs you when release is done or absent", () => {
  expect(
    summarize({
      counts: { needsYou: 0 },
      releaseChecklist: { reported: true, status: "done", remainingCount: 0, blockers: [] },
      release: { blocker: { label: "should not appear", lane: "fixes" } },
      lanes: [lane("working"), lane("working"), lane("idle")],
    }),
  ).toBe("Nothing needs you. 2 sessions working, 1 parked.");

  expect(
    summarize({
      counts: { needsYou: 0 },
      lanes: [lane("working"), lane("no session")],
    }),
  ).toBe("Nothing needs you. 1 session working, 1 parked.");
});

test("drops nothing-needs-you when release is ready for go, but keeps non-zero asks", () => {
  expect(
    summarize({
      counts: { needsYou: 0 },
      releaseChecklist: { reported: true, status: "ready-for-go", remainingCount: 1, blockers: [] },
      lanes: [lane("working"), lane("idle")],
    }),
  ).toBe("Release is ready for your go. 1 session working, 1 parked.");

  expect(
    summarize({
      counts: { needsYou: 2 },
      releaseChecklist: { reported: true, status: "ready-for-go", remainingCount: 1, blockers: [] },
      lanes: [lane("working")],
    }),
  ).toBe("2 things need you; release ready for your go. 1 session working.");

  expect(
    summarize({
      counts: { needsYou: 1 },
      releaseChecklist: { reported: true, status: "ready-for-go", remainingCount: 1, blockers: [] },
    }),
  ).toBe("1 thing needs you; release ready for your go.");
});

test("formats blockers: two, more than two, unowned, stripped refs, 6-word cap, and acronyms", () => {
  expect(
    summarize({
      counts: { needsYou: 2 },
      releaseChecklist: {
        reported: true,
        status: "blocked",
        remainingCount: 2,
        blockers: [
          { done: false, text: "The caption fix", owner: "FIXES" },
          { done: false, text: "The full check", owner: "CICD" },
        ],
      },
      lanes: [
        lane("working"),
        lane("working"),
        lane("working"),
        lane("working"),
        lane("working"),
        lane("working", true),
        lane("idle"),
        lane("no session"),
      ],
    }),
  ).toBe(
    "2 things need you; release blocked on the caption fix (FIXES) and the full check (CICD). 6 sessions working, 2 parked, 1 stale.",
  );

  expect(
    summarize({
      counts: { needsYou: 1 },
      releaseChecklist: {
        reported: true,
        status: "blocked",
        remainingCount: 3,
        blockers: [
          { done: false, text: "#6130 Empty state green", owner: "FIXES" },
          { done: false, text: "Notification badge signed off (#6097)", owner: null },
          { done: false, text: "Flaky checkout test captured", owner: "CICD" },
        ],
      },
    }),
  ).toBe("1 thing needs you; release blocked on empty state green (FIXES), notification badge signed off and 1 more.");

  expect(
    summarize({
      releaseChecklist: {
        reported: true,
        status: "blocked",
        remainingCount: 3,
        blockers: [
          { done: false, text: "CI check fails on long staging deploy verification", owner: "cicd" },
          { done: false, text: "PDF export broken", owner: null },
          { done: false, text: "iOS keyboard overlap", owner: "DESIGN" },
        ],
      },
    }),
  ).toBe("Release blocked on CI check fails on long staging… (CICD), PDF export broken and 1 more.");

  expect(
    summarize({
      releaseChecklist: {
        reported: true,
        status: "blocked",
        remainingCount: 2,
        blockers: [
          { done: false, text: "iOS layout clipped", owner: "DESIGN" },
          { done: false, text: "(#123)", owner: null },
        ],
      },
    }),
  ).toBe("Release blocked on iOS layout clipped (DESIGN) and an unnamed step.");
});

test("counts stale lanes in their own group, handles singular/zero wording, and omits parked/stale when zero", () => {
  expect(
    summarize({
      lanes: [lane("working", true)],
    }),
  ).toBe("1 session working, 1 stale.");

  expect(
    summarize({
      lanes: [lane("working"), lane("working")],
    }),
  ).toBe("2 sessions working.");

  expect(
    summarize({
      lanes: [lane("idle"), lane("no session", true), lane("waiting on you")],
    }),
  ).toBe("No sessions working, 2 parked, 1 stale.");

  expect(
    summarize({
      lanes: [lane("waiting on you", true)],
    }),
  ).toBe("No sessions working, 1 stale.");

  expect(
    summarize({
      counts: { needsYou: 1 },
      lanes: [lane("waiting on you")],
    }),
  ).toBe("1 thing needs you.");
});

test("handles empty, partial, release.blocker fallback, and in-progress states", () => {
  expect(summarize({})).toBe("");
  expect(summarize(null)).toBe("");
  expect(summarize(undefined)).toBe("");
  expect(summarize({ lanes: [] })).toBe("");

  expect(summarize({ counts: { needsYou: 3 } })).toBe("3 things need you.");
  expect(summarize({ lanes: [lane("idle")] })).toBe("No sessions working, 1 parked.");

  expect(
    summarize({
      counts: { needsYou: 0 },
      releaseChecklist: { reported: false, status: "not-reported", remainingCount: 0, blockers: [] },
      release: { blocker: { label: "staging deploy failed", lane: "fixes" } },
    }),
  ).toBe("Nothing needs you; release blocked on staging deploy failed (FIXES).");

  expect(
    summarize({
      release: { blocker: { label: "smoke check pending", lane: null } },
    }),
  ).toBe("Release blocked on smoke check pending.");

  expect(
    summarize({
      counts: { needsYou: 0 },
      releaseChecklist: { reported: true, status: "in-progress", remainingCount: 1, blockers: [] },
    }),
  ).toBe("Nothing needs you; release in progress, 1 step left.");

  expect(
    summarize({
      releaseChecklist: { reported: true, status: "in-progress", remainingCount: 3, blockers: [] },
    }),
  ).toBe("Release in progress, 3 steps left.");
});

test("summarizes the synthetic board fixture accurately with no jargon or leaked literals", () => {
  const fixture = JSON.parse(readFileSync(join(import.meta.dir, "fixtures/synthetic-state.json"), "utf8")) as {
    board: Board;
  };
  const board: Board = fixture.board;
  const headline = summarize(board);

  expect(headline.length).toBeGreaterThan(0);
  const sentences = headline.split(/(?<=\.)\s+/).filter(Boolean);
  expect(sentences.length).toBeLessThanOrEqual(2);
  for (const s of sentences) expect(s.endsWith(".")).toBe(true);

  const working = board.lanes.filter((l) => l.state === "working").length;
  const parked = board.lanes.filter((l) => l.state === "idle" || l.state === "no session").length;
  const stale = board.lanes.filter((l) => l.stale).length;
  const extraBlockers = Math.max(0, board.releaseChecklist.blockers.length - 2);

  expect(headline).toContain(`${working} sessions working`);
  expect(headline).toContain(`${parked} parked`);
  expect(headline).toContain(`${stale} stale`);
  if (extraBlockers > 0) expect(headline).toContain(`and ${extraBlockers} more`);

  for (const forbidden of ["undefined", "null", "NaN", "manifest", "PR", "lane", "freeze", "pin", "CI slot"]) {
    expect(headline).not.toContain(forbidden);
  }

  expect(headline).toBe(
    "Nothing needs you; release blocked on empty state green (FIXES), geocoder fallback signed off (RELEASE) and 3 more. 6 sessions working, 3 parked, 2 stale.",
  );
});
