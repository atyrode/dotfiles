import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { parisDayBounds, parseBoardReport, releasePathFor } from "./collect.ts";
import type { BoardReport, Lane, Snapshot } from "./collect.ts";
import type { StreamEntry } from "./events.ts";
import { rebase } from "./fixtures/clock.ts";
import { buildFlowView, parseGoalSteps, releaseNow } from "./flow.ts";
import type { FlowInput, FlowReleaseStep } from "./flow.ts";
import type { State } from "./refresh.ts";
import { collectReleasePath } from "./release-path-collect.ts";
import type { GhRunner, ReleasePathContext } from "./release-path-collect.ts";
import { deriveReleasePath } from "./release-path.ts";
import type { ReleasePathInput } from "./release-path.ts";

interface RecordedFixture {
  recordedAt: string;
  repo: string;
  calls: Record<string, unknown>;
}

const recorded = JSON.parse(
  readFileSync(join(import.meta.dir, "fixtures/release-path/recorded.json"), "utf8"),
) as RecordedFixture;

const REPO = recorded.repo;
const NOW_ISO = "2026-12-16T21:15:00.000Z";
const NOW_MS = Date.parse(NOW_ISO);

const RECORDED_CTX: ReleasePathContext = {
  repo: REPO,
  lastShipped: {
    name: "2026-12-15",
    at: "2026-12-16T00:02:30Z",
    url: `https://github.com/${REPO}/releases/tag/release-2026-12-15`,
  },
  boardRelease: [
    { done: true, text: "#6047 Search filters", owner: "FIXES" },
    { done: true, text: "#6154 CI routing", owner: "CICD" },
    { done: false, text: "#6168 Gate", owner: "19:40 UTC" },
    { done: false, text: "Geocoder fallback signed off", owner: "RELEASE" },
  ],
};

function replayRunner(calls: Record<string, unknown> = recorded.calls): GhRunner {
  return async (args: string[]) => {
    const key = args.join(" ");
    if (Object.prototype.hasOwnProperty.call(calls, key)) return calls[key];
    throw new Error(`unrecorded gh call: ${key}`);
  };
}

function greenReleaseInput(overrides: Partial<ReleasePathInput> = {}): ReleasePathInput {
  const pin = "1111111222222233333334444444555555566666";
  return {
    repo: REPO,
    lastShipped: {
      name: "2026-12-15",
      at: "2026-12-16T00:02:30Z",
      url: `https://github.com/${REPO}/releases/tag/release-2026-12-15`,
      sha: "abfca83784339006a77b765eb55eb45065b47af8",
    },
    mainHead: pin,
    fullGreen: { sha: pin, containsHead: true },
    qualify: {
      id: 9001,
      status: "completed",
      conclusion: "success",
      url: `https://github.com/${REPO}/actions/runs/9001`,
      createdAt: "2026-12-16T21:00:00Z",
    },
    notePr: {
      number: 7000,
      url: `https://github.com/${REPO}/pull/7000`,
      state: "merged",
      isDraft: false,
      mergedAt: "2026-12-16T20:30:00Z",
      mergeCommit: "aaaaaaa111111122222223333333444444455555",
      inFullGreen: true,
      checks: { failing: 0, pending: 0 },
      mergeState: null,
    },
    required: [
      {
        number: 6047,
        url: `https://github.com/${REPO}/pull/6047`,
        state: "merged",
        isDraft: false,
        mergeCommit: "5562eeaca092526e00d808995321a42938c517db",
        inFullGreen: true,
        owner: "FIXES",
        boardDone: true,
        inLastShipped: null,
      },
    ],
    approvals: [
      {
        runId: 9100,
        pin,
        since: "2026-12-16T21:05:00Z",
        url: `https://github.com/${REPO}/actions/runs/9100`,
      },
    ],
    deploy: null,
    unparsed: [],
    ...overrides,
  };
}

function makeLane(overrides: Partial<Lane> & { id: string; name: string }): Lane {
  return {
    tab: overrides.id,
    agent: null,
    label: `lane:${overrides.id}`,
    owns: "Owns synthetic tasks",
    doesNotOwn: "",
    now: "Working on task",
    session: {
      tab: overrides.id,
      paneId: 101,
      title: overrides.name,
      live: true,
      working: true,
      quietMs: 5_000,
      sessionKey: `key-${overrides.id}`,
    },
    manifestUpdatedAt: "2026-12-16T21:10:00.000Z",
    manifestAgeHours: 0.1,
    handoffs: [],
    counts: { prs: {}, issues: {}, prTotal: 0, issueTotal: 0 },
    ...overrides,
  };
}

function reportedBoard(overrides: Partial<BoardReport> = {}): BoardReport {
  return {
    reported: true,
    goals: { reported: true, entries: [], skipped: 0 },
    needsYou: { reported: true, entries: [], skipped: 0 },
    release: { reported: true, entries: [], skipped: 0 },
    lanes: { reported: true, entries: [], skipped: 0 },
    timeline: { reported: true, entries: [], skipped: 0 },
    ...overrides,
  };
}

function makeSnapshot(overrides: Partial<FlowInput> = {}): FlowInput {
  return {
    generatedAt: NOW_ISO,
    repo: REPO,
    thresholds: { stalePrHours: 24, staleIssueHours: 168, staleManifestHours: 12, staleLaneMinutes: 30 },
    lanes: [makeLane({ id: "cicd", name: "CICD" })],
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
      declared: { state: "qualifying", pin: null, eta: "tonight after green CI", blocker: null },
      failedPins: [],
      freeze: false,
      freezeUntil: null,
      exempt: [],
      lastShipped: {
        name: "2026-12-15",
        at: "2026-12-16T00:02:30Z",
        url: `https://github.com/${REPO}/releases/tag/release-2026-12-15`,
      },
    },
    boardReport: reportedBoard(),
    releasePath: deriveReleasePath(greenReleaseInput()),
    releasePathError: null,
    notes: { sources: "", parsing: "", states: "" },
    ...overrides,
  };
}

describe("release status and fallback", () => {
  test("maps blocked (recorded fixture), ready, shipping, and unknown release paths and never emits shipped", async () => {
    const blockedPath = await collectReleasePath(RECORDED_CTX, replayRunner());
    const blockedView = buildFlowView(makeSnapshot({ releasePath: blockedPath }), NOW_MS);
    expect(blockedView.release.status).toBe("blocked");
    expect(blockedView.release.status as string).not.toBe("shipped");
    expect(blockedView.release.lastShipped).toEqual({
      pin: "abfca83784339006a77b765eb55eb45065b47af8",
      at: "2026-12-16T00:02:30Z",
      url: `https://github.com/${REPO}/releases/tag/release-2026-12-15`,
    });
    expect(blockedView.release.eta).toBe("tonight after green CI");
    expect(blockedView.release.steps.find((s) => s.id === "pr-6047")).toEqual({
      id: "pr-6047",
      label: "#6047 merged and in full-green",
      status: "done",
      owner: "FIXES",
      since: null,
      detail: "merged, in full-green",
      links: [{ label: "#6047", url: `https://github.com/${REPO}/pull/6047` }],
    });
    expect(blockedView.headline).toContain("release blocked on");

    const readyPath = deriveReleasePath(greenReleaseInput());
    const readyView = buildFlowView(makeSnapshot({ releasePath: readyPath }), NOW_MS);
    expect(readyView.release.status).toBe("ready");
    expect(readyView.release.steps.find((s) => s.id === "approval")?.status).toBe("needs-you");
    expect(readyView.headline).toContain("Release is ready for your go.");

    const shippingPath = deriveReleasePath(
      greenReleaseInput({
        approvals: [],
        deploy: {
          runId: 9200,
          pin: greenReleaseInput().mainHead,
          status: "in_progress",
          url: `https://github.com/${REPO}/actions/runs/9200`,
          createdAt: "2026-12-16T21:08:00Z",
        },
      }),
    );
    const shippingView = buildFlowView(makeSnapshot({ releasePath: shippingPath }), NOW_MS);
    expect(shippingView.release.status).toBe("shipping");
    expect(shippingView.headline).toContain("release in progress, 1 step left");

    const unknownView = buildFlowView(
      makeSnapshot({
        releasePath: null,
        releasePathError: "ci/main-full-green unreadable",
        boardReport: reportedBoard({
          release: {
            reported: true,
            skipped: 0,
            entries: [
              { done: true, text: "#6047 Search filters", owner: "FIXES" },
              { done: false, text: "#6168 Gate", owner: "CICD" },
            ],
          },
        }),
      }),
      NOW_MS,
    );
    expect(unknownView.release.status).toBe("unknown");
    expect(unknownView.dataGaps).toContain("release path: ci/main-full-green unreadable");
    expect(unknownView.release.lastShipped).toEqual({
      pin: "2026-12-15",
      at: "2026-12-16T00:02:30Z",
      url: `https://github.com/${REPO}/releases/tag/release-2026-12-15`,
    });
    expect(unknownView.release.steps).toEqual([
      {
        id: "board-0",
        label: "#6047 Search filters",
        status: "done",
        owner: "FIXES",
        since: null,
        detail: "Board report, not checked against GitHub",
        links: [],
      },
      {
        id: "board-1",
        label: "#6168 Gate",
        status: "unknown",
        owner: "CICD",
        since: null,
        detail: "Board report, not checked against GitHub",
        links: [],
      },
    ]);
    // Unknown release path must never claim a release status in the headline.
    expect(unknownView.headline).not.toMatch(/release/i);
  });
});

describe("goals, parseGoalSteps, and parseBoardReport steps", () => {
  test("parseBoardReport preserves steps only when present", () => {
    const md = `## Board
### Goals
- Ship search v2 | since: 19:00 UTC | waiting on: review (FIXES) | steps: Split box [done] > Wire cache [active] (FIXES) > Ship
- Legacy goal | since: 18:00 UTC | waiting on: CI green
`;
    const report = parseBoardReport(md, new Date(NOW_ISO));
    expect(report.goals.reported).toBe(true);
    if (!report.goals.reported) return;
    expect(report.goals.entries[0]).toEqual({
      goal: "Ship search v2",
      waitingOn: "review",
      owner: "FIXES",
      since: "2026-12-16T19:00:00.000Z",
      steps: "Split box [done] > Wire cache [active] (FIXES) > Ship",
    });
    expect("steps" in report.goals.entries[1]).toBe(false);
    expect(report.goals.entries[1]).toEqual({
      goal: "Legacy goal",
      waitingOn: "CI green",
      owner: null,
      since: "2026-12-16T18:00:00.000Z",
    });
  });

  test("parseGoalSteps handles order-free tokens, status variants, unknown statuses, and empty segments", () => {
    const parsed = parseGoalSteps(
      "Audit (v2) [DONE] (RELY) > Wire thresholds (FIXES) [active] > Approve copy [Needs You] (OPERATOR) >  > [done] > Mystery [bogus] > Ship",
    );
    expect(parsed.stages).toEqual([
      { label: "Audit (v2)", status: "done", owner: "RELY", since: null },
      { label: "Wire thresholds", status: "active", owner: "FIXES", since: null },
      { label: "Approve copy", status: "needs-you", owner: "OPERATOR", since: null },
      { label: "Mystery", status: "unknown", owner: null, since: null },
      { label: "Ship", status: "queued", owner: null, since: null },
    ]);
    expect(parsed.gaps).toEqual([
      "empty step segment",
      "empty step segment",
      'unknown step status "bogus"',
    ]);
  });

  test("builds fallback stages, excludes release goals, applies status precedence, and truncates long gap titles", () => {
    const longTitle = "Refactor the entire parcel rendering pipeline across mobile and desktop viewports for winter";
    const state = makeSnapshot({
      lanes: [
        makeLane({ id: "cicd", name: "CICD" }), // working
        makeLane({
          id: "rely",
          name: "RELY",
          session: { tab: "rely", paneId: 102, title: "RELY", live: true, working: false, quietMs: 60_000, sessionKey: "key-rely" },
        }),
      ],
      boardReport: reportedBoard({
        goals: {
          reported: true,
          skipped: 0,
          entries: [
            { goal: "Ship the next release", waitingOn: "CI", owner: "RELEASE", since: "2026-12-16T18:00:00Z" },
            { goal: "Operator fallback", waitingOn: "copy signoff, then deploy", owner: "you", since: "2026-12-16T19:00:00Z" },
            { goal: "Done goal", waitingOn: null, owner: null, since: "2026-12-16T19:00:00Z", steps: "A [done] > B [done]" },
            { goal: "Working lane goal", waitingOn: null, owner: null, since: "2026-12-16T19:00:00Z", steps: "A > B" },
            { goal: "Queued explicit goal", waitingOn: null, owner: null, since: "2026-12-16T19:00:00Z", steps: "A > B" },
            { goal: longTitle, waitingOn: null, owner: null, since: null },
          ],
        },
        lanes: {
          reported: true,
          skipped: 0,
          entries: [
            { lane: "CICD", for: "working lane goal", waitingOn: null, since: "2026-12-16T20:00:00Z" },
            { lane: "RELY", for: "queued explicit goal", waitingOn: null, since: "2026-12-16T20:00:00Z" },
          ],
        },
      }),
    });

    const view = buildFlowView(state, NOW_MS);
    expect(view.goals.map((g) => [g.id, g.title, g.status])).toEqual([
      ["goal-2", "Operator fallback", "needs-you"],
      ["goal-3", "Done goal", "done"],
      ["goal-4", "Working lane goal", "active"],
      ["goal-5", "Queued explicit goal", "queued"],
      ["goal-6", longTitle, "unknown"],
    ]);

    expect(view.goals[0].stages).toEqual([
      { label: "Started", status: "done", owner: null, since: "2026-12-16T19:00:00Z" },
      { label: "copy signoff", status: "needs-you", owner: "you", since: "2026-12-16T19:00:00Z" },
      { label: "deploy", status: "queued", owner: null, since: null },
      { label: "Operator fallback", status: "queued", owner: null, since: null },
    ]);

    const sinceGap = view.dataGaps.find((g) => g.includes("since not reported"));
    expect(sinceGap).toBeDefined();
    const quoted = /^goal "(.+)": since not reported$/.exec(sinceGap!)?.[1];
    expect(quoted).toBeDefined();
    expect(quoted!.length).toBeLessThanOrEqual(60);
  });

  test("a goal that waits on nothing is not blocked", () => {
    const view = buildFlowView(makeSnapshot({
      boardReport: reportedBoard({
        goals: {
          reported: true,
          skipped: 0,
          entries: [
            { goal: "Finished clean-up", waitingOn: "nothing", owner: null, since: "2026-12-16T19:00:00Z" },
          ],
        },
      }),
    }), NOW_MS);
    expect(view.goals[0].stages.map((s) => s.status)).toEqual(["done", "queued"]);
    expect(view.goals[0].status).not.toBe("blocked");
  });
});

describe("goal waiting stages", () => {
  const view = buildFlowView(makeSnapshot({
    lanes: [
      makeLane({ id: "cicd", name: "CICD" }), // working
      makeLane({
        id: "rely",
        name: "RELY",
        session: { tab: "rely", paneId: 102, title: "RELY", live: true, working: false, quietMs: 60_000, sessionKey: "key-rely" },
      }),
    ],
    boardReport: reportedBoard({
      goals: {
        reported: true,
        skipped: 0,
        entries: [
          { goal: "Plain wait", waitingOn: "CICD's build and its token privacy check, then one token step from you", owner: "CICD", since: "2026-12-16T19:00:00Z" },
          { goal: "Idle lane", waitingOn: "the visual baseline update", owner: "RELY", since: "2026-12-16T19:00:00Z" },
          { goal: "Stuck", waitingOn: "the runner is blocked on a full disk", owner: "CICD", since: "2026-12-16T19:00:00Z" },
          { goal: "Your call", waitingOn: "your decision on the copy", owner: "CICD", since: "2026-12-16T19:00:00Z" },
        ],
      },
    }),
  }), NOW_MS);
  const stage = (goal: string, i: number) => view.goals.find((g) => g.title === goal)!.stages[i];

  test("a wait on a working lane is in progress and a later clause is queued, not blocked", () => {
    expect(stage("Plain wait", 1)).toMatchObject({ status: "active", owner: "CICD" });
    expect(stage("Plain wait", 2)).toMatchObject({ label: "one token step from you", status: "queued" });
    expect(view.goals.find((g) => g.title === "Plain wait")!.status).toBe("active");
  });

  test("a wait on a lane nobody is working in is queued", () => {
    expect(stage("Idle lane", 1).status).toBe("queued");
  });

  test("only text that says stuck makes a stage blocked, and the text is the reason", () => {
    expect(stage("Stuck", 1)).toMatchObject({ status: "blocked", label: "the runner is blocked on a full disk" });
    expect(view.goals.find((g) => g.title === "Stuck")!.status).toBe("blocked");
  });

  test("a wait that names the operator is the operator's, whoever the owner is", () => {
    expect(stage("Your call", 1).status).toBe("needs-you");
    expect(view.goals.find((g) => g.title === "Your call")!.status).toBe("needs-you");
  });
});

describe("lane to goal mapping", () => {
  test("matches only exact normalized titles, refuses fuzzy/PR guesses, and flags ambiguity", () => {
    const state = makeSnapshot({
      lanes: [
        makeLane({ id: "cicd", name: "CICD", session: { tab: "cicd", paneId: 11, title: "CICD", live: true, working: true, quietMs: 1000, sessionKey: "k1" } }),
        makeLane({ id: "fixes", name: "FIXES", session: { tab: "fixes", paneId: 12, title: "FIXES", live: true, working: true, quietMs: 1000, sessionKey: "k2" } }),
        makeLane({ id: "rely", name: "RELY", session: { tab: "rely", paneId: 13, title: "RELY", live: true, working: false, quietMs: 1000, sessionKey: "k3" } }),
        makeLane({ id: "roof", name: "ROOF", session: { tab: "roof", paneId: 14, title: "ROOF", live: true, working: false, quietMs: 1000, sessionKey: "k4" } }),
      ],
      liveAsks: [
        {
          id: "ask-1",
          paneId: 13,
          sessionKey: "k3",
          lane: "rely",
          session: "myParcelle",
          tab: "rely",
          title: "RELY",
          since: "2026-12-16T20:00:00Z",
          question: "Approve alert threshold?",
          tickets: [],
          more: 0,
          url: null,
        },
      ],
      boardReport: reportedBoard({
        goals: {
          reported: true,
          skipped: 0,
          entries: [
            { goal: "Motion tokens", waitingOn: "CI", owner: "CICD", since: "2026-12-16T19:00:00Z" },
            { goal: "Fix #6101 parser", waitingOn: "review", owner: "FIXES", since: "2026-12-16T19:00:00Z" },
            { goal: "Duplicate target", waitingOn: "review", owner: "ROOF", since: "2026-12-16T19:00:00Z" },
            { goal: "duplicate   target.", waitingOn: "review", owner: "ROOF", since: "2026-12-16T19:05:00Z" },
          ],
        },
        lanes: {
          reported: true,
          skipped: 0,
          entries: [
            { lane: "CICD", for: "  motion   tokens.; ", waitingOn: null, since: "2026-12-16T20:00:00Z" },
            { lane: "FIXES", for: "#6101", waitingOn: null, since: "2026-12-16T20:01:00Z" },
            { lane: "RELY", for: "motion tokens follow-up", waitingOn: null, since: "2026-12-16T20:02:00Z" },
            { lane: "ROOF", for: "Duplicate target", waitingOn: null, since: "2026-12-16T20:03:00Z" },
          ],
        },
      }),
    });

    const view = buildFlowView(state, NOW_MS);
    const laneById = new Map(view.lanes.map((l) => [l.id, l]));

    expect(laneById.get("cicd")?.goalId).toBe("goal-1");
    expect(laneById.get("fixes")?.goalId).toBeNull();
    expect(laneById.get("rely")?.goalId).toBeNull();
    expect(laneById.get("roof")?.goalId).toBeNull();

    // Operator wait target maps to "you".
    expect(laneById.get("rely")?.waitingOn).toBe("you");
    expect(laneById.get("cicd")?.since).toBe("2026-12-16T20:00:00Z");
    expect(laneById.get("cicd")?.paneId).toBe(11);

    expect(view.goals.find((g) => g.id === "goal-1")?.lanes).toEqual(["cicd"]);
    expect(view.goals.find((g) => g.id === "goal-2")?.lanes).toEqual([]);
    expect(view.dataGaps).toContain('lane roof: "for" matches 2 goals');
  });
});

describe("needsYou ordering, held filtering, and deduplication", () => {
  test("puts pending deploys first, excludes held live asks and finished deploys, and deduplicates first-wins", () => {
    const state = makeSnapshot({
      releaseRun: {
        id: 200,
        sha: "deadbeef1234567890",
        date: "2026-12-16",
        status: "deployed",
        url: `https://github.com/${REPO}/actions/runs/200`,
        changelog: null,
        notes: null,
        dispatchedAt: "2026-12-16T19:00:00Z",
        approvedBy: "alex",
        approvedAt: "2026-12-16T19:05:00Z",
        deployedAt: "2026-12-16T19:10:00Z",
        failedJob: null,
        recordedAt: null,
      },
      pendingDeploys: [
        { id: 200, sha: "deadbeef1234567890", since: "2026-12-16T19:01:00Z", url: `https://github.com/${REPO}/actions/runs/200`, changelog: null },
        { id: 201, sha: "abcdef1299999999", since: "2026-12-16T20:30:00Z", url: `https://github.com/${REPO}/actions/runs/201`, changelog: null },
        { id: 202, sha: "", since: "2026-12-16T20:31:00Z", url: `https://github.com/${REPO}/actions/runs/202`, changelog: null },
      ],
      held: [{ sessionKey: "held-key", label: "self › held", heldAt: "2026-12-16T20:00:00Z" }],
      liveAsks: [
        {
          id: "late",
          paneId: 2,
          sessionKey: "active-2",
          lane: "fixes",
          session: "myParcelle",
          tab: "fixes",
          title: "FIXES",
          since: "2026-12-16T20:20:00Z",
          question: "Ship cache key change?",
          tickets: [],
          more: 0,
          url: null,
        },
        {
          id: "early",
          paneId: 1,
          sessionKey: "active-1",
          lane: "cicd",
          session: "myParcelle",
          tab: "cicd",
          title: "CICD",
          since: "2026-12-16T19:50:00Z",
          question: "Keep retry budget at 3?",
          tickets: [],
          more: 0,
          url: null,
        },
        {
          id: "held",
          paneId: 3,
          sessionKey: "held-key",
          lane: "rely",
          session: "myParcelle",
          tab: "rely",
          title: "RELY",
          since: "2026-12-16T18:00:00Z",
          question: "Should be hidden while held",
          tickets: [],
          more: 0,
          url: null,
        },
      ],
      boardReport: reportedBoard({
        needsYou: {
          reported: true,
          skipped: 0,
          entries: [
            { question: "  ship   cache key change? ", unblocks: "duplicate of live ask", asked: "2026-12-16T18:00:00Z" },
            { question: "Null asked goes last", unblocks: "cleanup", asked: null },
            { question: "Earlier board question", unblocks: "docs", asked: "2026-12-16T19:00:00Z" },
            { question: "APPROVE RELEASE abcdef12", unblocks: "duplicate of deploy", asked: "2026-12-16T18:30:00Z" },
          ],
        },
      }),
    });

    const view = buildFlowView(state, NOW_MS);
    expect(view.needsYou).toEqual([
      {
        id: "deploy:201",
        question: "Approve release abcdef12",
        unblocks: "the production deploy",
        askedAt: "2026-12-16T20:30:00Z",
        lane: "release",
        paneId: null,
        action: { label: "Approve on GitHub", url: `https://github.com/${REPO}/actions/runs/201`, paneId: null },
      },
      {
        id: "deploy:202",
        question: "Review deployment #202",
        unblocks: "the production deploy",
        askedAt: "2026-12-16T20:31:00Z",
        lane: "release",
        paneId: null,
        action: { label: "Approve on GitHub", url: `https://github.com/${REPO}/actions/runs/202`, paneId: null },
      },
      {
        id: "live:1:early",
        question: "Keep retry budget at 3?",
        unblocks: null,
        askedAt: "2026-12-16T19:50:00Z",
        lane: "cicd",
        paneId: 1,
        action: { label: "Answer in Tern", url: null, paneId: 1 },
      },
      {
        id: "live:2:late",
        question: "Ship cache key change?",
        unblocks: null,
        askedAt: "2026-12-16T20:20:00Z",
        lane: "fixes",
        paneId: 2,
        action: { label: "Answer in Tern", url: null, paneId: 2 },
      },
      {
        id: "board:2",
        question: "Earlier board question",
        unblocks: "docs",
        askedAt: "2026-12-16T19:00:00Z",
        lane: null,
        paneId: null,
        action: { label: "Answer the orchestrator", url: null, paneId: null },
      },
      {
        id: "board:1",
        question: "Null asked goes last",
        unblocks: "cleanup",
        askedAt: null,
        lane: null,
        paneId: null,
        action: { label: "Answer the orchestrator", url: null, paneId: null },
      },
    ]);
  });
});

describe("data gaps and old-shaped snapshot tolerance", () => {
  test("tolerates old-shaped snapshots missing releasePath and boardReport without throwing or mutating", () => {
    const oldState = makeSnapshot();
    delete oldState.releasePath;
    delete oldState.releasePathError;
    delete oldState.boardReport;
    const before = structuredClone(oldState);

    const view = buildFlowView(oldState, NOW_MS);
    expect(oldState).toEqual(before);
    expect(view.release.status).toBe("unknown");
    expect(view.dataGaps).toContain("release path: not collected");
    expect(view.dataGaps).toContain("board report: HIST.md ## Board is not reported");
    expect(view.dataGaps).toContain("events: no data from board-timeline");
    expect(view.dataGaps).toContain("events: no data from board");
    // Unreported Board skips individual ### section gaps.
    expect(view.dataGaps.some((g) => g.includes("### Goals not reported"))).toBe(false);
  });

  test("reports unreported Board sections, skipped lines, non-charter lanes, and undated events without timestamps", () => {
    const state = makeSnapshot({
      holds: [{ by: "RELEASE", what: "freeze", until: "soon", source: "parsed", affects: "all landings", ref: null }],
      boardReport: {
        reported: true,
        goals: { reported: true, entries: [], skipped: 2 },
        needsYou: { reported: false },
        release: { reported: true, entries: [], skipped: 0 },
        lanes: {
          reported: true,
          skipped: 1,
          entries: [{ lane: "GHOST", for: null, waitingOn: null, since: null }],
        },
        timeline: { reported: false },
      },
    });

    const view = buildFlowView(state, NOW_MS);
    expect(view.dataGaps).toContain("board report: 2 unreadable line(s) in ### Goals");
    expect(view.dataGaps).toContain("board report: ### Needs you not reported");
    expect(view.dataGaps).toContain("board report: 1 unreadable line(s) in ### Lanes");
    expect(view.dataGaps).toContain("board report: ### Timeline not reported");
    expect(view.dataGaps).toContain('board report: lane "GHOST" is not a charter lane');
    expect(view.dataGaps).toContain("events: no data from board-timeline");
    expect(view.dataGaps).toContain("events: 1 undated entries left out");

    // Deduplicated and free of ISO timestamps.
    expect(new Set(view.dataGaps).size).toBe(view.dataGaps.length);
    for (const gap of view.dataGaps) {
      expect(gap).not.toMatch(/\d{4}-\d{2}-\d{2}T\d{2}:\d{2}/);
    }
  });
});

describe("releasePathFor (collect.ts)", () => {
  test("returns error with zero runner calls when ### Release is not reported", async () => {
    let called = 0;
    const res = await releasePathFor(
      { reported: false },
      RECORDED_CTX.lastShipped,
      async () => {
        called++;
        return {};
      },
    );
    expect(called).toBe(0);
    expect(res).toEqual({
      releasePath: null,
      releasePathError: "### Release is not reported",
    });
  });

  test("catches runner errors, collapses whitespace, takes first line, and caps at 200 chars", async () => {
    const longFirstLine = `gh api failed:   ${"x".repeat(250)}\nsecond line ignored`;
    const res = await releasePathFor(
      { reported: true, entries: RECORDED_CTX.boardRelease, skipped: 0 },
      RECORDED_CTX.lastShipped,
      async () => {
        throw new Error(longFirstLine);
      },
    );
    expect(res.releasePath).toBeNull();
    expect(res.releasePathError).not.toBeNull();
    expect(res.releasePathError!.length).toBeLessThanOrEqual(200);
    expect(res.releasePathError).not.toContain("\n");
    expect(res.releasePathError).not.toContain("second line");
    expect(res.releasePathError!.startsWith("gh api failed: x")).toBe(true);
  });

  test("returns timeout error when runner never resolves within timeoutMs", async () => {
    const res = await releasePathFor(
      { reported: true, entries: RECORDED_CTX.boardRelease, skipped: 0 },
      RECORDED_CTX.lastShipped,
      () => new Promise(() => {}),
      20,
    );
    expect(res.releasePath).toBeNull();
    expect(res.releasePathError).toMatch(/^timed out after \d+(?:\.\d+)?s$/);
  });

  test("succeeds and returns derived releasePath over recorded gh responses", async () => {
    const res = await releasePathFor(
      { reported: true, entries: RECORDED_CTX.boardRelease, skipped: 0 },
      RECORDED_CTX.lastShipped,
      replayRunner(),
    );
    expect(res.releasePathError).toBeNull();
    expect(res.releasePath).not.toBeNull();
    expect(res.releasePath!.status).toBe("blocked");
    expect(res.releasePath!.blockedBy).toEqual(["pr-6154", "pr-6168", "note", "qualify", "full-green"]);
  });
});

describe("synthetic snapshot and rebase", () => {
  const syntheticState = JSON.parse(
    readFileSync(join(import.meta.dir, "fixtures/synthetic-state.json"), "utf8"),
  ) as State;

  test("synthetic-state.json builds cleanly, matches stored state.flow, and exercises goals/lanes/release", () => {
    const built = buildFlowView(syntheticState, Date.parse(syntheticState.generatedAt));

    expect(built.headline.length).toBeGreaterThan(0);
    const sentences = built.headline.split(/(?<=\.)\s+/).filter(Boolean);
    expect(sentences.length).toBeLessThanOrEqual(2);
    expect(built.release.status).toBe("blocked");

    const motionGoal = built.goals.find((g) => g.title === "Motion tokens");
    expect(motionGoal).toBeDefined();
    expect(motionGoal!.lanes).toEqual(["cicd", "suivi"]);

    const crashGoal = built.goals.find((g) => g.title === "Crash alerts");
    expect(crashGoal).toBeDefined();
    expect(crashGoal!.lanes).toEqual(["rely"]);
    expect(crashGoal!.status).toBe("needs-you");

    expect(
      built,
      "stored fixtures/synthetic-state.json state.flow is stale — run `bun fixtures/build-flow.ts`",
    ).toEqual(syntheticState.flow);
  });

  test("rebased synthetic state builds without throwing and keeps all Paris-day events on today", () => {
    const targetNow = Date.parse("2026-07-01T16:30:00Z");
    const rebased = rebase(syntheticState, targetNow);
    const view = buildFlowView(rebased, targetNow);
    const { startMs, endMs } = parisDayBounds(targetNow);

    expect(view.generatedAt).toBe(new Date(targetNow).toISOString());
    expect(view.events.length).toBeGreaterThan(0);

    const checkEntry = (entry: StreamEntry) => {
      if (entry.type === "event") {
        const ms = Date.parse(entry.event.at);
        expect(ms >= startMs && ms < endMs).toBe(true);
      } else {
        for (const ev of entry.group.events) {
          const ms = Date.parse(ev.at);
          expect(ms >= startMs && ms < endMs).toBe(true);
        }
      }
    };
    for (const entry of view.events) checkEntry(entry);
  });
});

describe("additive fields that carry the existing board's features", () => {
  const synthetic = JSON.parse(
    readFileSync(join(import.meta.dir, "fixtures/synthetic-state.json"), "utf8"),
  ) as State;
  const at = Date.parse(synthetic.generatedAt);

  test("today's merges equal the board's shipped count, newest first, and every lane carries its PR and issue counts", () => {
    const view = buildFlowView(synthetic, at);
    expect(view.merged.length).toBe(synthetic.board.shipped.total);
    expect(view.merged.length).toBeGreaterThan(0);
    for (let i = 1; i < view.merged.length; i++) {
      expect(Date.parse(view.merged[i - 1].at)).toBeGreaterThanOrEqual(Date.parse(view.merged[i].at));
    }
    for (const lane of view.lanes) {
      const source = synthetic.lanes.find((l) => l.id === lane.id)!;
      expect(lane.counts).toEqual({ openPrs: source.counts.prTotal, openIssues: source.counts.issueTotal, mergedToday: source.counts.prs.merged ?? 0 });
    }
  });

  test("other sessions keep their pane and hold state, and holding a lane session flips its flow lane", () => {
    const view = buildFlowView(synthetic, at);
    expect(view.sessions.map((s) => s.sessionKey)).toEqual(synthetic.otherSessions.map((s) => s.sessionKey));
    expect(view.sessions.map((s) => s.paneId)).toEqual(synthetic.otherSessions.map((s) => s.paneId));
    const target = synthetic.lanes.find((l) => l.session?.sessionKey && !synthetic.held.some((h) => h.sessionKey === l.session!.sessionKey))!;
    const key = target.session!.sessionKey!;
    expect(view.lanes.find((l) => l.id === target.id)!.held).toBe(false);
    const held = buildFlowView({ ...synthetic, held: [...synthetic.held, { sessionKey: key, label: "x", heldAt: synthetic.generatedAt }] }, at);
    const lane = held.lanes.find((l) => l.id === target.id)!;
    expect(lane.held).toBe(true);
    expect(lane.sessionKey).toBe(key);
    expect(lane.health).toBe("parked");
  });

  test("distinguishes known zero from missing worker data and keeps a partial roster separate from its total", () => {
    const lane = makeLane({ id: "build", name: "Build" });
    const workers = [{ name: "Review", model: "small", id: "not-for-display" }, { name: "Check" }];
    lane.session!.activeSubagents = 3;
    lane.session!.subagents = workers;
    const view = buildFlowView(makeSnapshot({
      lanes: [lane],
      otherSessions: [
        { session: "work", tab: "One", paneId: 201, sessionKey: "one", working: true, quietMs: 0, activeSubagents: 0 },
        { session: "work", tab: "Two", paneId: 202, sessionKey: "two", working: true, quietMs: 0 },
      ],
    }), NOW_MS);

    expect(view.lanes[0].activeSubagents).toBe(3);
    expect(view.lanes[0].subagents).toEqual([{ name: "Review", model: "small" }, { name: "Check" }]);
    expect(view.sessions[0].activeSubagents).toBe(0);
    expect(view.sessions[1]).not.toHaveProperty("activeSubagents");
    expect(view.sessions[1]).not.toHaveProperty("subagents");
  });

  test("an exited lane cannot report obsolete workers alongside the same session reconnected in another pane", () => {
    const lane = makeLane({ id: "build", name: "Build" });
    lane.session = { ...lane.session!, live: false, activeSubagents: 4, subagents: [{ name: "Previous" }] };
    const view = buildFlowView(makeSnapshot({
      lanes: [lane],
      otherSessions: [{
        session: "work", tab: "Reconnected", paneId: 202, sessionKey: "key-build", working: true, quietMs: 0,
        activeSubagents: 1, subagents: [{ name: "Current" }],
      }],
    }), NOW_MS);

    expect(view.lanes[0].live).toBe(false);
    expect(view.lanes[0].working).not.toBe(true);
    expect(view.lanes[0]).not.toHaveProperty("activeSubagents");
    expect(view.lanes[0]).not.toHaveProperty("subagents");
    expect(view.sessions[0]).toMatchObject({
      sessionKey: view.lanes[0].sessionKey, paneId: 202, activeSubagents: 1, subagents: [{ name: "Current" }],
    });
  });

  test("dependencies list only open waits and attach to a goal only through an explicit lane mapping", () => {
    const base = synthetic;
    const [dep] = base.dependencies;
    expect(dep).toBeDefined();
    const view = buildFlowView(base, at);
    expect(view.dependencies.length).toBeLessThanOrEqual(base.dependencies.length);
    const fromLane = base.items.find((i) => i.number === dep.fromNumber)!.lane;
    const lane = view.lanes.find((l) => l.id === fromLane);
    const entry = view.dependencies.find((d) => d.fromNumber === dep.fromNumber && d.toNumber === dep.toNumber);
    if (entry) expect(entry.goalId).toBe(lane?.goalId ?? null);
    // Once its waiting PR has merged, the wait is gone.
    const merged = buildFlowView({ ...base, items: base.items.map((i) => (i.number === dep.fromNumber ? { ...i, state: "merged" as const } : i)) }, at);
    expect(merged.dependencies.some((d) => d.fromNumber === dep.fromNumber)).toBe(false);
  });
});

describe("releaseNow", () => {
  const step = (id: string, status: FlowReleaseStep["status"], over: Partial<FlowReleaseStep> = {}): FlowReleaseStep => ({
    id, label: id, status, owner: null, since: null, detail: null, links: [], ...over,
  });

  test("a pending production approval is the operator's move and carries the run link", () => {
    const run = "https://github.com/x/y/actions/runs/9";
    const now = releaseNow(
      [step("note", "done"), step("approval", "needs-you", { owner: "you", since: "2026-12-17T10:00:00Z", links: [{ label: "run #9", url: run }] }), step("deploy", "queued")],
      null,
    );
    expect(now).toMatchObject({ stepId: "approval", waitingOn: "you", since: "2026-12-17T10:00:00Z", action: { label: "Approve on GitHub", url: run } });
  });

  test("an unfinished step owned by a lane is nothing for the operator, and queued steps never win", () => {
    const now = releaseNow(
      [step("note", "active", { owner: "RELEASE, af706426, 22:35 UTC", detail: "open, waiting to merge" }), step("approval", "queued"), step("deploy", "queued")],
      null,
    );
    expect(now).toMatchObject({ stepId: "note", waitingOn: "lane", who: "RELEASE", action: null });
  });

  test("a stuck step is reported as stuck with its reason, and a finished release has no next step", () => {
    expect(releaseNow([step("pr-1", "blocked", { owner: "FIXES", detail: "closed without merging" })], null))
      .toMatchObject({ waitingOn: "stuck", who: "FIXES", detail: "closed without merging", action: null });
    expect(releaseNow([step("note", "done"), step("deploy", "done")], null)).toBeNull();
  });

  test("an approval without a link falls back to the pending deployment the collector sees, else to plain words", () => {
    const steps = [step("approval", "needs-you", { owner: "you" })];
    expect(releaseNow(steps, "https://github.com/x/y/actions/runs/7")!.action).toEqual({ label: "Approve on GitHub", url: "https://github.com/x/y/actions/runs/7", paneId: null });
    expect(releaseNow(steps, null)!.action!.url).toBeNull();
  });
});
