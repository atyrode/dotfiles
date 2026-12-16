import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import {
  STALE_LANE_HOURS,
  STALE_LANE_MINUTES,
  formatParisClock,
  parseBoardReport,
  parseBoardUtcTime,
} from "./collect.ts";
import type { BoardReport, Item, Lane, Snapshot } from "./collect.ts";
import {
  OPERATOR_OWNER_RE,
  buildTimeline,
  derive,
  deriveReleaseStatus,
  isLaneManifestStale,
  matchBoardLane,
} from "./derive.ts";

const WINTER_NOW = new Date("2026-01-15T14:00:00Z"); // CET (UTC+1)
const SUMMER_NOW = new Date("2026-07-15T14:00:00Z"); // CEST (UTC+2)

const FULL_HIST_MD = `# HIST
now: Coordinating synthetic lanes

## Notes
Unrelated section before Board.

## Board
### Goals
- Ship invoice export v2 | waiting on: staging check (LANE-B) | since: 09:30 UTC
- Close ticket 42 cleanup | WAITING ON: review | SINCE: 11:45 UTC
### Needs you
- Keep legacy CSV column order? | unblocks: PR #101 and LANE-A | asked: 10:15 UTC
### Release
- [x] Freeze candidate commit (LANE-A)
- [x] Run staging smoke suite
- [ ] Fix flaky export check (LANE-B)
- [ ] Approve production deploy (you)
### Lanes
- LANE-A | for: ticket 42 | waiting on: CI green | since: 12:00 UTC
- lane-b | FOR: release staging | WAITING ON: none | SINCE: 13:10 UTC
### Timeline
- 08:45 UTC Maintenance window opened
- 11:20 UTC Decision recorded on ticket 42

## Later
Trailing section after Board.
`;

test("parses all five ## Board subsections accurately", () => {
  const report = parseBoardReport(FULL_HIST_MD, WINTER_NOW);
  expect(report.reported).toBe(true);

  expect(report.goals).toEqual({
    reported: true,
    skipped: 0,
    entries: [
      {
        goal: "Ship invoice export v2",
        waitingOn: "staging check",
        owner: "LANE-B",
        since: "2026-01-15T09:30:00.000Z",
      },
      {
        goal: "Close ticket 42 cleanup",
        waitingOn: "review",
        owner: null,
        since: "2026-01-15T11:45:00.000Z",
      },
    ],
  });

  expect(report.needsYou).toEqual({
    reported: true,
    skipped: 0,
    entries: [
      {
        question: "Keep legacy CSV column order?",
        unblocks: "PR #101 and LANE-A",
        asked: "2026-01-15T10:15:00.000Z",
      },
    ],
  });

  expect(report.release).toEqual({
    reported: true,
    skipped: 0,
    entries: [
      { done: true, text: "Freeze candidate commit", owner: "LANE-A" },
      { done: true, text: "Run staging smoke suite", owner: null },
      { done: false, text: "Fix flaky export check", owner: "LANE-B" },
      { done: false, text: "Approve production deploy", owner: "you" },
    ],
  });

  expect(report.lanes).toEqual({
    reported: true,
    skipped: 0,
    entries: [
      { lane: "LANE-A", for: "ticket 42", waitingOn: "CI green", since: "2026-01-15T12:00:00.000Z" },
      { lane: "lane-b", for: "release staging", waitingOn: "none", since: "2026-01-15T13:10:00.000Z" },
    ],
  });

  expect(report.timeline).toEqual({
    reported: true,
    skipped: 0,
    entries: [
      { at: "2026-01-15T08:45:00.000Z", event: "Maintenance window opened" },
      { at: "2026-01-15T11:20:00.000Z", event: "Decision recorded on ticket 42" },
    ],
  });
});

test("marks missing subsections as reported: false without affecting present ones", () => {
  const md = `## Board
### Goals
- Keep CI green | waiting on: nightly run | since: 10:00 UTC
### Needs you
`;
  const report = parseBoardReport(md, WINTER_NOW);
  expect(report.reported).toBe(true);
  expect(report.goals.reported).toBe(true);
  expect(report.needsYou).toEqual({ reported: true, entries: [], skipped: 0 });
  expect(report.release).toEqual({ reported: false });
  expect(report.lanes).toEqual({ reported: false });
  expect(report.timeline).toEqual({ reported: false });
});

test("handles missing ## Board section and null/empty manifest cleanly", () => {
  const expected: BoardReport = {
    reported: false,
    goals: { reported: false },
    needsYou: { reported: false },
    release: { reported: false },
    lanes: { reported: false },
    timeline: { reported: false },
  };
  expect(parseBoardReport(null, WINTER_NOW)).toEqual(expected);
  expect(parseBoardReport("", WINTER_NOW)).toEqual(expected);
  expect(parseBoardReport("# HIST\n\n## Log\n- something\n", WINTER_NOW)).toEqual(expected);
});

test("preserves malformed lines with usable main text and counts unusable lines as skipped", () => {
  const md = `## Board
### Goals
- Partial goal | bogus: field | since: 99:99 UTC
-  | waiting on: orphan | since: 10:00 UTC
not a bullet line
### Needs you
- Confirm timeout value? | unblocks: ticket 7 | asked: soon
- unblocks: missing question | asked: 10:00 UTC
### Release
- [ ] Unowned step
- [ ]
- missing checkbox marker
### Lanes
- LANE-A | unknown: x | since: 25:00 UTC
- for: missing lane name
### Timeline
- 25:99 UTC Event with invalid clock
- Event without a clock
- 10:00 UTC
`;
  const report = parseBoardReport(md, WINTER_NOW);
  expect(report.goals).toEqual({
    reported: true,
    skipped: 2,
    entries: [{ goal: "Partial goal", waitingOn: null, owner: null, since: null }],
  });
  expect(report.needsYou).toEqual({
    reported: true,
    skipped: 1,
    entries: [{ question: "Confirm timeout value?", unblocks: "ticket 7", asked: null }],
  });
  expect(report.release).toEqual({
    reported: true,
    skipped: 2,
    entries: [{ done: false, text: "Unowned step", owner: null }],
  });
  expect(report.lanes).toEqual({
    reported: true,
    skipped: 1,
    entries: [{ lane: "LANE-A", for: null, waitingOn: null, since: null }],
  });
  expect(report.timeline).toEqual({
    reported: true,
    skipped: 1,
    entries: [
      { at: null, event: "Event with invalid clock" },
      { at: null, event: "Event without a clock" },
    ],
  });
});

test("converts HH:MM UTC to Europe/Paris clock across winter (CET) and summer (CEST) and rolls future times back a day", () => {
  const winterIso = parseBoardUtcTime("13:30 UTC", WINTER_NOW);
  expect(winterIso).toBe("2026-01-15T13:30:00.000Z");
  expect(formatParisClock(winterIso!)).toBe("14:30");

  const summerIso = parseBoardUtcTime("13:30 UTC", SUMMER_NOW);
  expect(summerIso).toBe("2026-07-15T13:30:00.000Z");
  expect(formatParisClock(summerIso!)).toBe("15:30");

  // Slight forward skew (<= 5 min) stays on the current UTC day.
  expect(parseBoardUtcTime("14:04 UTC", WINTER_NOW)).toBe("2026-01-15T14:04:00.000Z");

  // Clearly in the future (> 5 min) resolves to the previous UTC day.
  expect(parseBoardUtcTime("14:20 UTC", WINTER_NOW)).toBe("2026-01-14T14:20:00.000Z");
  const earlyMorning = new Date("2026-01-15T00:10:00Z");
  const rolled = parseBoardUtcTime("23:50 UTC", earlyMorning);
  expect(rolled).toBe("2026-01-14T23:50:00.000Z");
  expect(formatParisClock(rolled!)).toBe("00:50");
});

test("derives release status accurately across blocked, ready-for-go, done, in-progress, and not-reported", () => {
  expect(OPERATOR_OWNER_RE.test("operator")).toBe(true);
  expect(OPERATOR_OWNER_RE.test("You")).toBe(true);
  expect(OPERATOR_OWNER_RE.test("ALEX")).toBe(true);
  expect(OPERATOR_OWNER_RE.test("LANE-A")).toBe(false);

  const blocked = deriveReleaseStatus({
    reported: true,
    skipped: 0,
    entries: [
      { done: true, text: "Cut candidate", owner: "LANE-A" },
      { done: false, text: "Fix flaky check", owner: "LANE-B" },
      { done: false, text: "Approve deploy", owner: "you" },
    ],
  });
  expect(blocked.status).toBe("blocked");
  expect(blocked.label).toBe("Blocked");
  expect(blocked.doneCount).toBe(1);
  expect(blocked.remainingCount).toBe(2);
  expect(blocked.blockers.map((b) => b.owner)).toEqual(["LANE-B"]);

  const readyForGo = deriveReleaseStatus({
    reported: true,
    skipped: 0,
    entries: [
      { done: true, text: "Fix flaky check", owner: "LANE-B" },
      { done: false, text: "Approve production deploy", owner: "Alex" },
      { done: false, text: "Confirm smoke test", owner: "operator" },
    ],
  });
  expect(readyForGo.status).toBe("ready-for-go");
  expect(readyForGo.label).toBe("Ready for your go");
  expect(readyForGo.remainingCount).toBe(2);

  const done = deriveReleaseStatus({
    reported: true,
    skipped: 0,
    entries: [{ done: true, text: "Deployed", owner: "you" }],
  });
  expect(done.status).toBe("done");
  expect(done.label).toBe("Done");
  expect(done.remainingCount).toBe(0);

  const unownedRemaining = deriveReleaseStatus({
    reported: true,
    skipped: 0,
    entries: [{ done: false, text: "Wait for migration job", owner: null }],
  });
  expect(unownedRemaining.status).toBe("in-progress");
  expect(unownedRemaining.remainingCount).toBe(1);

  const notReported = deriveReleaseStatus({ reported: false });
  expect(notReported.reported).toBe(false);
  expect(notReported.status).toBe("not-reported");
  expect(notReported.label).toBe("Not reported");
});

test("matches lanes case-insensitively and marks manifests stale at 30 minutes", () => {
  expect(STALE_LANE_MINUTES).toBe(30);
  expect(STALE_LANE_HOURS).toBe(0.5);

  const report = parseBoardReport(FULL_HIST_MD, WINTER_NOW);
  expect(matchBoardLane({ id: "lane-a", name: "Alpha" }, report.lanes)).toEqual({
    reported: true,
    for: "ticket 42",
    waitingOn: "CI green",
    since: "2026-01-15T12:00:00.000Z",
  });
  expect(matchBoardLane({ id: "ops", name: "LANE-B" }, report.lanes)).toEqual({
    reported: true,
    for: "release staging",
    waitingOn: "none",
    since: "2026-01-15T13:10:00.000Z",
  });
  expect(matchBoardLane({ id: "lane-c", name: "LANE-C" }, report.lanes)).toEqual({
    reported: false,
    for: null,
    waitingOn: null,
    since: null,
  });

  const nowMs = WINTER_NOW.getTime();
  expect(isLaneManifestStale({ manifestAgeHours: 0.5, manifestUpdatedAt: new Date(nowMs - 29 * 60_000).toISOString() }, nowMs)).toBe(false);
  expect(isLaneManifestStale({ manifestAgeHours: 0.5, manifestUpdatedAt: new Date(nowMs - 30 * 60_000).toISOString() }, nowMs)).toBe(true);
  expect(isLaneManifestStale({ manifestAgeHours: 0.4, manifestUpdatedAt: null }, nowMs)).toBe(false);
  expect(isLaneManifestStale({ manifestAgeHours: 0.6, manifestUpdatedAt: null }, nowMs)).toBe(true);
  expect(isLaneManifestStale({ manifestAgeHours: null, manifestUpdatedAt: null }, nowMs)).toBe(false);
});

test("interleaves today's merged PRs with Board timeline events newest first and drops lane pills", () => {
  const makeItem = (number: number, title: string, updatedAt: string, lane = "lane-a"): Item => ({
    kind: "pr", repo: "example/repo", number, title, lane, laneSource: "label", state: "merged", stateSource: "github",
    draft: false, url: `https://github.com/example/repo/pull/${number}`, updatedAt, ageHours: 1,
    blocker: null, blockerKind: null, waitingOnOperator: false, heldBy: [], head: null,
    ci: null, mergeState: null, review: null, next: null, manifestLane: null, short: null,
  });

  const items: Item[] = [
    makeItem(10, "feat: add invoice export", "2026-01-15T10:00:00Z", "lane-a"),
    makeItem(11, "fix: guard empty totals", "2026-01-15T12:30:00Z", "lane-b"),
    makeItem(9, "chore: yesterday PR", "2026-01-14T15:00:00Z", "lane-a"),
  ];
  const boardReport = parseBoardReport(FULL_HIST_MD, WINTER_NOW);
  const timeline = buildTimeline(items, boardReport.timeline, WINTER_NOW.getTime());

  expect(timeline.eventsReported).toBe(true);
  expect(timeline.entries.map((e) => [e.kind, e.title, e.at ? formatParisClock(e.at) : null])).toEqual([
    ["pr-merged", "fix: guard empty totals", "13:30"],
    ["event", "Decision recorded on ticket 42", "12:20"],
    ["pr-merged", "feat: add invoice export", "11:00"],
    ["event", "Maintenance window opened", "09:45"],
  ]);

  const lane: Lane = {
    id: "lane-a", name: "LANE-A", tab: "lane-a", agent: null, label: "lane:lane-a",
    owns: "Exports", doesNotOwn: "", now: "Running export suite",
    session: { tab: "lane-a", paneId: 1, title: "LANE-A", live: true, working: true, quietMs: 5000 },
    manifestUpdatedAt: new Date(WINTER_NOW.getTime() - 45 * 60_000).toISOString(),
    manifestAgeHours: 0.8,
    handoffs: [],
    counts: { prs: {}, issues: {}, prTotal: 0, issueTotal: 0 },
  };
  const snapshot: Snapshot = {
    generatedAt: WINTER_NOW.toISOString(),
    repo: "example/repo",
    thresholds: { stalePrHours: 24, staleIssueHours: 168, staleManifestHours: 12, staleLaneMinutes: 30 },
    lanes: [lane],
    items,
    dependencies: [],
    holds: [],
    operatorDecisions: [],
    liveAsks: [],
    otherSessions: [],
    pendingDeploys: [],
    releaseRun: null,
    held: [],
    promises: [],
    stale: [],
    release: { declared: { state: "shipped", pin: "abcdef12", eta: null, blocker: null }, failedPins: [], freeze: false, freezeUntil: null, exempt: [], lastShipped: null },
    boardReport,
    releasePath: null,
    releasePathError: null,
    notes: { sources: "", parsing: "", states: "" },
  };
  const board = derive(snapshot, WINTER_NOW.getTime());
  expect(board.lanes[0].stale).toBe(true);
  expect(board.lanes[0].board.for).toBe("ticket 42");
  expect("pills" in board.lanes[0]).toBe(false);
  expect(board.releaseChecklist.status).toBe("blocked");
  expect(board.timeline.entries).toHaveLength(4);
});

test("dashboard.js is syntactically valid", () => {
  const src = readFileSync(join(import.meta.dir, "dashboard.js"), "utf8");
  expect(() => new Function(src)).not.toThrow();
});
