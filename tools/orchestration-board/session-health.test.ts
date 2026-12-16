import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import type { BoardReport, Item, Lane, OtherSession, Snapshot } from "./collect.ts";
import { NO_DATA, RESTLESS_ACTIVE_MS, classifySessionHealth } from "./session-health.ts";
import type { HealthStatus } from "./session-health.ts";

const NOW_ISO = "2026-02-10T20:00:00.000Z";
const NOW_MS = Date.parse(NOW_ISO);

const EMPTY_BOARD_REPORT: BoardReport = {
  reported: false,
  goals: { reported: false },
  needsYou: { reported: false },
  release: { reported: false },
  lanes: { reported: false },
  timeline: { reported: false },
};

function makeLane(overrides: Partial<Lane> = {}): Lane {
  return {
    id: "alpha",
    name: "ALPHA",
    tab: "alpha",
    agent: null,
    label: "lane:alpha",
    owns: "Core flow",
    doesNotOwn: "",
    now: "Working on core checks",
    session: {
      tab: "alpha",
      paneId: 101,
      title: "ALPHA",
      live: true,
      working: true,
      quietMs: 5_000,
      sessionKey: "session-alpha",
    },
    manifestUpdatedAt: new Date(NOW_MS - 30 * 60_000).toISOString(),
    manifestAgeHours: 0.5,
    handoffs: [],
    counts: { prs: {}, issues: {}, prTotal: 0, issueTotal: 0 },
    ...overrides,
  };
}

function makeItem(overrides: Partial<Item> & Pick<Item, "number">): Item {
  return {
    kind: "pr",
    repo: "example/repo",
    title: `PR #${overrides.number}`,
    lane: "alpha",
    laneSource: "label",
    state: "open",
    stateSource: "github",
    draft: false,
    url: `https://github.com/example/repo/pull/${overrides.number}`,
    updatedAt: new Date(NOW_MS - 60 * 60_000).toISOString(),
    ageHours: 1,
    blocker: null,
    blockerKind: null,
    waitingOnOperator: false,
    heldBy: [],
    head: null,
    ci: null,
    mergeState: null,
    review: null,
    next: null,
    manifestLane: null,
    short: null,
    ...overrides,
  };
}

function snapshot(overrides: Partial<Snapshot> = {}): Snapshot {
  return {
    generatedAt: NOW_ISO,
    repo: "example/repo",
    thresholds: {
      stalePrHours: 24,
      staleIssueHours: 168,
      staleManifestHours: 12,
      staleLaneMinutes: 30,
    },
    lanes: [makeLane()],
    items: [],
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
    release: {
      declared: { state: "qualifying", pin: null, eta: null, blocker: null },
      failedPins: [],
      freeze: false,
      freezeUntil: null,
      exempt: [],
      lastShipped: null,
    },
    boardReport: EMPTY_BOARD_REPORT,
    releasePath: null,
    releasePathError: null,
    notes: { sources: "", parsing: "", states: "" },
    ...overrides,
  };
}

test("classifies a live active session as working", () => {
  const report = classifySessionHealth(snapshot(), NOW_MS);
  expect(report.lanes).toHaveLength(1);
  const lane = report.lanes[0];
  expect(lane.status).toBe("working");
  expect(lane.flags).toEqual(["working"]);
  expect(lane.restless.verdict).toBe("no");
  expect(lane.evidence.live).toBe(true);
  expect(lane.evidence.working).toBe(true);
  expect(lane.evidence.quietMs).toBe(5_000);
  expect(lane.evidence.held).toBe(false);
  expect(lane.evidence.wakes).toBe(NO_DATA);
  expect(report.counts).toEqual({
    contradictory: 0,
    restless: 0,
    parked: 0,
    waiting: 0,
    stale: 0,
    working: 1,
    idle: 0,
  });
});

test("classifies a lane with a live ask as waiting on operator even while marked working", () => {
  const state = snapshot({
    liveAsks: [
      {
        id: "ask-1",
        paneId: 101,
        sessionKey: "session-alpha",
        lane: "alpha",
        session: "main",
        tab: "alpha",
        title: "ALPHA",
        since: "2026-02-10T19:50:00.000Z",
        question: "Ship with fallback enabled?",
        tickets: [],
        more: 0,
        url: null,
      },
    ],
  });
  const report = classifySessionHealth(state, NOW_MS);
  const lane = report.lanes[0];
  expect(lane.status).toBe("waiting");
  expect(lane.flags).toEqual(["waiting", "working"]);
  expect(lane.evidence.waitingOn).toEqual([
    { on: "operator", via: "live ask", detail: "Ship with fallback enabled?" },
  ]);
  expect(lane.reason).toContain("operator");
  expect(lane.reason).toContain("Ship with fallback enabled?");
});

test("classifies dependency waiting only when not working, while a working session with the same blocked PR is not waiting", () => {
  const laneIdle = makeLane({
    id: "alpha",
    name: "ALPHA",
    session: {
      tab: "alpha",
      paneId: 101,
      title: "ALPHA",
      live: true,
      working: false,
      quietMs: 60_000,
      sessionKey: "session-alpha",
    },
  });
  const laneWorking = makeLane({
    id: "beta",
    name: "BETA",
    session: {
      tab: "beta",
      paneId: 102,
      title: "BETA",
      live: true,
      working: true,
      quietMs: 5_000,
      sessionKey: "session-beta",
    },
  });
  const state = snapshot({
    lanes: [laneIdle, laneWorking],
    items: [
      makeItem({ number: 501, lane: "alpha", state: "blocked" }),
      makeItem({ number: 502, lane: "beta", state: "blocked" }),
      makeItem({ number: 600, lane: "fixes", state: "open" }),
      makeItem({ number: 601, lane: "fixes", state: "merged" }),
    ],
    dependencies: [
      { from: "alpha:#501", to: "fixes:#600", reason: "needs #600", source: "parsed", fromNumber: 501, toNumber: 600, toLane: "fixes" },
      // Duplicate should be de-duplicated, and dependency on merged #601 should be ignored.
      { from: "alpha:#501", to: "fixes:#600", reason: "needs #600", source: "parsed", fromNumber: 501, toNumber: 600, toLane: "fixes" },
      { from: "alpha:#501", to: "fixes:#601", reason: "already merged", source: "parsed", fromNumber: 501, toNumber: 601, toLane: "fixes" },
      { from: "beta:#502", to: "fixes:#600", reason: "needs #600", source: "parsed", fromNumber: 502, toNumber: 600, toLane: "fixes" },
    ],
  });

  const report = classifySessionHealth(state, NOW_MS);
  const alpha = report.lanes.find((l) => l.id === "alpha")!;
  const beta = report.lanes.find((l) => l.id === "beta")!;

  expect(alpha.status).toBe("waiting");
  expect(alpha.flags).toEqual(["waiting"]);
  expect(alpha.evidence.waitingOn).toEqual([
    { on: "fixes", via: "dependency", detail: "#501 waits on #600" },
  ]);
  expect(alpha.reason).toContain("fixes");
  expect(alpha.reason).toContain("#501 waits on #600");

  expect(beta.status).toBe("working");
  expect(beta.flags).toEqual(["working"]);
  expect(beta.evidence.waitingOn).toEqual([
    { on: "fixes", via: "dependency", detail: "#502 waits on #600" },
  ]);
});

test("classifies quiet non-working and missing/non-live sessions as idle", () => {
  const state = snapshot({
    lanes: [
      makeLane({
        id: "alpha",
        name: "ALPHA",
        session: { tab: "alpha", paneId: 101, title: "ALPHA", live: true, working: false, quietMs: 120_000, sessionKey: "s-1" },
      }),
      makeLane({
        id: "no-session",
        name: "NO-SESSION",
        session: null,
      }),
      makeLane({
        id: "dead",
        name: "DEAD",
        session: { tab: "dead", paneId: null, title: null, live: false },
      }),
    ],
  });
  const report = classifySessionHealth(state, NOW_MS);

  const alpha = report.lanes.find((l) => l.id === "alpha")!;
  expect(alpha.status).toBe("idle");
  expect(alpha.flags).toEqual(["idle"]);
  expect(alpha.evidence.live).toBe(true);

  const noSession = report.lanes.find((l) => l.id === "no-session")!;
  expect(noSession.status).toBe("idle");
  expect(noSession.flags).toEqual(["idle"]);
  expect(noSession.evidence.live).toBe(false);
  expect(noSession.reason.toLowerCase()).toContain("no live session");

  const dead = report.lanes.find((l) => l.id === "dead")!;
  expect(dead.status).toBe("idle");
  expect(dead.flags).toEqual(["idle"]);
  expect(dead.evidence.live).toBe(false);
  expect(dead.reason.toLowerCase()).toContain("session not live");
});

test("classifies held sessions as parked and names the label and heldAt in reason", () => {
  const state = snapshot({
    lanes: [makeLane({ id: "alpha", name: "ALPHA" })],
    otherSessions: [
      {
        session: "ops-tools",
        tab: "notes",
        paneId: 202,
        working: false,
        quietMs: 30_000,
        sessionKey: "session-held-other",
      },
    ],
    held: [
      { sessionKey: "session-alpha", label: "main › alpha", heldAt: "2026-02-10T18:00:00.000Z" },
      { sessionKey: "session-held-other", label: "ops-tools › notes", heldAt: "2026-02-10T17:30:00.000Z" },
    ],
  });
  const report = classifySessionHealth(state, NOW_MS);
  const lane = report.lanes[0];
  expect(lane.status).toBe("parked");
  expect(lane.flags).toEqual(["parked", "working"]);
  expect(lane.evidence.held).toBe(true);
  expect(lane.reason).toContain("main › alpha");
  expect(lane.reason).toContain("2026-02-10T18:00:00.000Z");

  const other = report.sessions[0];
  expect(other.status).toBe("parked");
  expect(other.flags).toEqual(["parked"]);
  expect(other.evidence.held).toBe(true);
  expect(other.reason).toContain("ops-tools › notes");
  expect(other.reason).toContain("2026-02-10T17:30:00.000Z");
});

test("classifies stale lanes for silent manifests and for working-but-quiet sessions", () => {
  const manifestSilentLane = makeLane({
    id: "silent-manifest",
    name: "SILENT-MANIFEST",
    manifestUpdatedAt: new Date(NOW_MS - 15 * 3_600_000).toISOString(),
    manifestAgeHours: 15,
    session: {
      tab: "silent",
      paneId: 101,
      title: "SILENT",
      live: true,
      working: false,
      quietMs: 20 * 60_000,
      sessionKey: "s-manifest",
    },
  });
  const workingQuietLane = makeLane({
    id: "working-quiet",
    name: "WORKING-QUIET",
    manifestUpdatedAt: new Date(NOW_MS - 30 * 60_000).toISOString(),
    manifestAgeHours: 0.5,
    session: {
      tab: "quiet",
      paneId: 102,
      title: "QUIET",
      live: true,
      working: true,
      quietMs: 45 * 60_000,
      sessionKey: "s-quiet",
    },
  });
  const state = snapshot({
    lanes: [manifestSilentLane, workingQuietLane],
    otherSessions: [
      {
        session: "other",
        tab: "hung",
        paneId: 203,
        working: true,
        quietMs: 35 * 60_000,
        sessionKey: "s-other-hung",
      },
    ],
  });

  const report = classifySessionHealth(state, NOW_MS);
  const manifestSilent = report.lanes.find((l) => l.id === "silent-manifest")!;
  expect(manifestSilent.status).toBe("stale");
  expect(manifestSilent.flags).toEqual(["stale"]);
  expect(manifestSilent.reason.toLowerCase()).toContain("manifest");
  expect(manifestSilent.reason).toContain("15");

  const workingQuiet = report.lanes.find((l) => l.id === "working-quiet")!;
  expect(workingQuiet.status).toBe("stale");
  expect(workingQuiet.flags).toEqual(["stale", "working"]);
  expect(workingQuiet.reason.toLowerCase()).toContain("working");
  expect(workingQuiet.reason).toContain("45");

  const otherHung = report.sessions[0];
  expect(otherHung.status).toBe("stale");
  expect(otherHung.flags).toEqual(["stale", "working"]);
  expect(otherHung.reason).toContain("35");
});

test("classifies contradictory lanes from collector stale entries and now lines while ignoring GitHub unknown", () => {
  const fromCollector = makeLane({
    id: "cicd",
    name: "CICD",
    now: "Watching pipeline health",
  });
  const fromNowLine = makeLane({
    id: "tabs",
    name: "TABS",
    now: "PR #6101 in review; #6102 merged already - #6103 draft",
  });
  const unknownOnly = makeLane({
    id: "design",
    name: "DESIGN",
    now: "Polishing layout",
  });
  const state = snapshot({
    lanes: [fromCollector, fromNowLine, unknownOnly],
    items: [
      makeItem({ number: 6101, kind: "pr", lane: "tabs", state: "merged" }),
      makeItem({ number: 6102, kind: "pr", lane: "tabs", state: "merged" }),
      makeItem({ number: 6103, kind: "pr", lane: "tabs", state: "open" }),
    ],
    stale: [
      { item: "manifest-entry:#5939", reason: "cicd manifest lists #5939 as open; GitHub says merged", lane: "cicd", ageHours: null, source: "parsed" },
      { item: "manifest-entry:#5940", reason: "design manifest lists #5940 as open; GitHub says unknown", lane: "design", ageHours: null, source: "parsed" },
    ],
  });

  const report = classifySessionHealth(state, NOW_MS);
  const cicd = report.lanes.find((l) => l.id === "cicd")!;
  expect(cicd.status).toBe("contradictory");
  expect(cicd.flags).toContain("contradictory");
  expect(cicd.evidence.contradictions).toEqual([
    "manifest lists #5939 as open; GitHub says merged",
  ]);
  expect(cicd.reason).toContain("#5939");

  const tabs = report.lanes.find((l) => l.id === "tabs")!;
  expect(tabs.status).toBe("contradictory");
  expect(tabs.evidence.contradictions).toEqual([
    "now line lists #6101 as in review; GitHub says merged",
  ]);
  expect(tabs.reason).toContain("#6101");

  const design = report.lanes.find((l) => l.id === "design")!;
  expect(design.status).toBe("working");
  expect(design.evidence.contradictions).toEqual([]);
});

test("classifies restless yes when recently active with silent manifest and no newer item, and no when an item moved since", () => {
  const manifestTime = new Date(NOW_MS - 20 * 3_600_000).toISOString();
  const olderItemTime = new Date(NOW_MS - 25 * 3_600_000).toISOString();
  const newerItemTime = new Date(NOW_MS - 2 * 3_600_000).toISOString();

  const restlessLane = makeLane({
    id: "churn",
    name: "CHURN",
    manifestUpdatedAt: manifestTime,
    manifestAgeHours: 20,
    session: {
      tab: "churn",
      paneId: 101,
      title: "CHURN",
      live: true,
      working: false,
      quietMs: RESTLESS_ACTIVE_MS - 60_000,
      sessionKey: "s-churn",
    },
  });
  const activeItemLane = makeLane({
    id: "progress",
    name: "PROGRESS",
    manifestUpdatedAt: manifestTime,
    manifestAgeHours: 20,
    session: {
      tab: "progress",
      paneId: 102,
      title: "PROGRESS",
      live: true,
      working: false,
      quietMs: 60_000,
      sessionKey: "s-progress",
    },
  });

  const state = snapshot({
    lanes: [restlessLane, activeItemLane],
    items: [
      makeItem({ number: 701, lane: "churn", updatedAt: olderItemTime }),
      makeItem({ number: 702, lane: "progress", updatedAt: newerItemTime }),
    ],
  });

  const report = classifySessionHealth(state, NOW_MS);
  const churn = report.lanes.find((l) => l.id === "churn")!;
  expect(churn.status).toBe("restless");
  expect(churn.flags).toEqual(["restless", "stale"]);
  expect(churn.restless.verdict).toBe("yes");
  expect(churn.restless.reason.toLowerCase()).toContain("proxy");
  expect(churn.evidence.wakes).toBe(NO_DATA);
  expect(churn.evidence.newestItemUpdateAt).toBe(olderItemTime);

  const progress = report.lanes.find((l) => l.id === "progress")!;
  expect(progress.restless.verdict).toBe("no");
  expect(progress.flags).not.toContain("restless");
  expect(progress.status).toBe("stale");
  expect(progress.evidence.newestItemUpdateAt).toBe(newerItemTime);
});

test("reports missing signals explicitly as no data and never turns missing data into restless", () => {
  const partialLane = makeLane({
    id: "partial",
    name: "PARTIAL",
    manifestUpdatedAt: null,
    manifestAgeHours: null,
    session: {
      tab: "partial",
      paneId: 101,
      title: "PARTIAL",
      live: true,
    },
  });
  const partialOther = {
    session: "other",
    tab: "minimal",
    paneId: 205,
    working: false,
    quietMs: null,
    sessionKey: "",
  } as OtherSession;

  const report = classifySessionHealth(
    snapshot({ lanes: [partialLane], otherSessions: [partialOther] }),
    NOW_MS,
  );

  const lane = report.lanes[0];
  expect(lane.status).toBe("idle");
  expect(lane.status).not.toBe("restless");
  expect(lane.flags).toEqual(["idle"]);
  expect(lane.reason.toLowerCase()).toContain("no data");
  expect(lane.restless.verdict).toBe(NO_DATA);
  expect(lane.evidence).toEqual({
    live: true,
    working: NO_DATA,
    quietMs: NO_DATA,
    manifestAgeHours: NO_DATA,
    newestItemUpdateAt: NO_DATA,
    held: NO_DATA,
    wakes: NO_DATA,
    waitingOn: [],
    contradictions: [],
  });

  const other = report.sessions[0];
  expect(other.status).toBe("idle");
  expect(other.status).not.toBe("restless");
  expect(other.restless.verdict).toBe(NO_DATA);
  expect(other.evidence).toEqual({
    live: true,
    working: false,
    quietMs: NO_DATA,
    manifestAgeHours: NO_DATA,
    newestItemUpdateAt: NO_DATA,
    held: NO_DATA,
    wakes: NO_DATA,
    waitingOn: [],
    contradictions: [],
  });
});

test("applies priority order when multiple health flags apply (contradictory before parked)", () => {
  const state = snapshot({
    lanes: [makeLane({ id: "cicd", name: "CICD" })],
    held: [
      { sessionKey: "session-alpha", label: "main › cicd", heldAt: "2026-02-10T18:00:00.000Z" },
    ],
    stale: [
      { item: "manifest-entry:#5939", reason: "cicd manifest lists #5939 as open; GitHub says merged", lane: "cicd", ageHours: null, source: "parsed" },
    ],
  });

  const report = classifySessionHealth(state, NOW_MS);
  const lane = report.lanes[0];
  expect(lane.status).toBe("contradictory");
  expect(lane.flags).toContain("contradictory");
  expect(lane.flags).toContain("parked");
  expect(lane.flags[0]).toBe("contradictory");
  expect(lane.flags.indexOf("contradictory")).toBeLessThan(lane.flags.indexOf("parked"));
});

test("classifies tools/orchestration-board/fixtures/synthetic-state.json consistently", () => {
  const fixturePath = join(import.meta.dir, "fixtures", "synthetic-state.json");
  const fixture = JSON.parse(readFileSync(fixturePath, "utf8")) as Snapshot;
  const fixtureNow = Date.parse(fixture.generatedAt);

  const report = classifySessionHealth(fixture, fixtureNow);

  const expectedLaneIds = fixture.lanes.filter((l) => l.id !== "unlabelled").map((l) => l.id);
  expect(report.lanes.map((l) => l.id)).toEqual(expectedLaneIds);
  expect(report.lanes.some((l) => l.id === "unlabelled")).toBe(false);
  expect(report.sessions).toHaveLength(fixture.otherSessions.length);

  const allStatuses: HealthStatus[] = ["contradictory", "restless", "parked", "waiting", "stale", "working", "idle"];
  for (const status of allStatuses) {
    expect(typeof report.counts[status]).toBe("number");
  }
  const totalCounts = Object.values(report.counts).reduce((sum, n) => sum + n, 0);
  expect(totalCounts).toBe(report.lanes.length + report.sessions.length);

  const heldKeys = new Set(fixture.held.map((h) => h.sessionKey));
  for (const session of report.sessions) {
    if (heldKeys.has(session.sessionKey)) {
      expect(session.status).toBe("parked");
      expect(session.evidence.held).toBe(true);
    }
  }

  for (const entry of [...report.lanes, ...report.sessions]) {
    expect(entry.status).toBe(entry.flags[0]);
    expect(entry.evidence.wakes).toBe(NO_DATA);
    if (entry.restless.verdict === NO_DATA) {
      expect(entry.status).not.toBe("restless");
      expect(entry.flags).not.toContain("restless");
    }
  }
});
