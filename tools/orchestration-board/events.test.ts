import { expect, test } from "bun:test";
import type { Decision, HeldSession, Hold, Item, Lane, PendingDeploy, Release, ReleaseRun, Snapshot } from "./collect.ts";
import { buildEventStream } from "./events.ts";
import type { EventStateInput } from "./events.ts";

const WINTER_NOW = new Date("2026-01-15T10:00:00Z"); // CET (UTC+1)

function makeItem(overrides: Partial<Item> & { number: number; updatedAt: string }): Item {
  return {
    kind: "pr",
    repo: "example/repo",
    title: `PR #${overrides.number}`,
    lane: "cicd",
    laneSource: "label",
    state: "merged",
    stateSource: "github",
    draft: false,
    url: `https://github.com/example/repo/pull/${overrides.number}`,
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

function makeDecision(overrides: Partial<Decision> & { id: string }): Decision {
  return {
    lane: "DESIGN",
    question: "Should we keep the legacy export endpoint?",
    short: null,
    since: "2026-01-15T09:00:00Z",
    link: "https://myparcelle.fr/admin/feedback#42",
    status: "asked",
    items: [101],
    subjects: [101],
    tickets: [42],
    section: "decisions-waiting",
    source: "parsed",
    ...overrides,
  };
}

test("deduplicates same PR merge across items, board, and board-timeline while keeping distinct PRs and non-merge incidents", () => {
  const state: EventStateInput = {
    items: [
      makeItem({
        number: 6158,
        title: "ci: speed up shard fan-out",
        lane: "",
        url: "",
        updatedAt: "2026-01-15T09:10:00Z",
      }),
      makeItem({
        number: 6159,
        title: "fix: guard null session",
        lane: "FIXES",
        updatedAt: "2026-01-15T09:20:00Z",
      }),
    ],
    board: {
      timeline: {
        entries: [
          {
            kind: "pr-merged",
            at: "2026-01-15T09:10:05Z",
            title: "board copy of #6158",
            lane: "CICD",
            number: 6158,
            url: null,
          },
        ],
      },
    },
    boardReport: {
      reported: true,
      timeline: {
        reported: true,
        skipped: 0,
        entries: [
          {
            at: "2026-01-15T09:11:00Z",
            event: "CICD: merged #6158 https://github.com/example/repo/pull/6158",
          },
          {
            at: "2026-01-15T09:15:00Z",
            event: "CICD: #6158 failed CI after landing",
          },
        ],
      },
    },
  };

  const stream = buildEventStream(state, WINTER_NOW);
  expect(stream.events).toHaveLength(3);

  const merged6158 = stream.events.find((e) => e.id === "merge:6158");
  expect(merged6158).toEqual({
    id: "merge:6158",
    kind: "merge",
    at: "2026-01-15T09:10:00Z",
    lane: "cicd",
    title: "ci: speed up shard fan-out",
    link: "https://github.com/example/repo/pull/6158",
    source: "items",
    sources: ["items", "board", "board-timeline"],
    number: 6158,
  });

  const incident6158 = stream.events.find((e) => e.kind === "incident");
  expect(incident6158).toBeDefined();
  expect(incident6158?.number).toBe(6158);
  expect(incident6158?.lane).toBe("cicd");
  expect(incident6158?.source).toBe("board-timeline");

  const merged6159 = stream.events.find((e) => e.id === "merge:6159");
  expect(merged6159?.lane).toBe("fixes");
  expect(merged6159?.sources).toEqual(["items"]);
});

test("drops exact (source, id) duplicates and lets board beat board-timeline when items is absent", () => {
  const state: EventStateInput = {
    items: [
      makeItem({ number: 500, updatedAt: "2026-01-15T08:00:00Z", title: "first" }),
      makeItem({ number: 500, updatedAt: "2026-01-15T08:00:00Z", title: "duplicate" }),
    ],
    board: {
      timeline: {
        entries: [
          {
            kind: "pr-merged",
            at: "2026-01-15T08:30:00Z",
            title: "board merge 501",
            lane: "RELY",
            number: 501,
            url: "https://github.com/example/repo/pull/501",
          },
        ],
      },
    },
    boardReport: {
      reported: true,
      timeline: {
        reported: true,
        skipped: 0,
        entries: [
          { at: "2026-01-15T08:31:00Z", event: "RELY: landed n°501" },
        ],
      },
    },
  };

  const stream = buildEventStream(state, WINTER_NOW);
  expect(stream.events).toHaveLength(2);
  expect(stream.events.find((e) => e.id === "merge:500")?.title).toBe("first");
  const merge501 = stream.events.find((e) => e.id === "merge:501");
  expect(merge501?.source).toBe("board");
  expect(merge501?.sources).toEqual(["board", "board-timeline"]);
});

test("enforces Europe/Paris day bounds across winter, summer, midnight crossover, and 23h DST spring-forward", () => {
  // Winter (CET, UTC+1): [2026-01-14T23:00:00Z, 2026-01-15T23:00:00Z)
  const winterItems: Item[] = [
    makeItem({ number: 1, updatedAt: "2026-01-14T22:59:59Z" }), // previous Paris day
    makeItem({ number: 2, updatedAt: "2026-01-14T23:00:00Z" }), // exact Paris midnight start
    makeItem({ number: 3, updatedAt: "2026-01-15T18:00:00Z" }), // after `now` but still inside Paris day
    makeItem({ number: 4, updatedAt: "2026-01-15T22:59:59Z" }), // last second of Paris day
    makeItem({ number: 5, updatedAt: "2026-01-15T23:00:00Z" }), // next Paris day
  ];
  const winterStream = buildEventStream({ items: winterItems }, WINTER_NOW);
  expect(winterStream.dayKey).toBe("2026-01-15");
  expect(winterStream.startMs).toBe(Date.parse("2026-01-14T23:00:00Z"));
  expect(winterStream.endMs).toBe(Date.parse("2026-01-15T23:00:00Z"));
  expect(winterStream.events.map((e) => e.number)).toEqual([4, 3, 2]);

  // `now` shortly after Paris midnight while still previous UTC day
  const justAfterParisMidnight = new Date("2026-01-14T23:30:00Z");
  const midnightStream = buildEventStream({ items: winterItems }, justAfterParisMidnight);
  expect(midnightStream.dayKey).toBe("2026-01-15");
  expect(midnightStream.events.map((e) => e.number)).toEqual([4, 3, 2]);

  // Summer (CEST, UTC+2): [2026-07-14T22:00:00Z, 2026-07-15T22:00:00Z)
  const summerNow = new Date("2026-07-15T10:00:00Z");
  const summerItems: Item[] = [
    makeItem({ number: 10, updatedAt: "2026-07-14T21:59:59Z" }),
    makeItem({ number: 11, updatedAt: "2026-07-14T22:00:00Z" }),
    makeItem({ number: 12, updatedAt: "2026-07-15T21:59:59Z" }),
    makeItem({ number: 13, updatedAt: "2026-07-15T22:00:00Z" }),
  ];
  const summerStream = buildEventStream({ items: summerItems }, summerNow);
  expect(summerStream.dayKey).toBe("2026-07-15");
  expect(summerStream.startMs).toBe(Date.parse("2026-07-14T22:00:00Z"));
  expect(summerStream.endMs).toBe(Date.parse("2026-07-15T22:00:00Z"));
  expect(summerStream.events.map((e) => e.number)).toEqual([12, 11]);

  // Spring-forward DST day 2026-03-29 (23 hours long)
  const dstNow = new Date("2026-03-29T12:00:00Z");
  const dstItems: Item[] = [
    makeItem({ number: 20, updatedAt: "2026-03-28T22:59:59Z" }),
    makeItem({ number: 21, updatedAt: "2026-03-28T23:00:00Z" }),
    makeItem({ number: 22, updatedAt: "2026-03-29T21:59:59Z" }),
    makeItem({ number: 23, updatedAt: "2026-03-29T22:00:00Z" }),
  ];
  const dstStream = buildEventStream({ items: dstItems }, dstNow);
  expect(dstStream.dayKey).toBe("2026-03-29");
  expect(dstStream.startMs).toBe(Date.parse("2026-03-28T23:00:00Z"));
  expect(dstStream.endMs).toBe(Date.parse("2026-03-29T22:00:00Z"));
  expect(dstStream.endMs - dstStream.startMs).toBe(23 * 3600_000);
  expect(dstStream.events.map((e) => e.number)).toEqual([22, 21]);
});

test("collapses bursts greedily newest-first while preserving interleaving, kinds, null-lanes, and custom options", () => {
  const items: Item[] = [
    // 5 CICD merges within 10 minutes (09:20 down to 09:11)
    makeItem({ number: 1, lane: "CICD", updatedAt: "2026-01-15T09:20:00Z" }),
    makeItem({ number: 2, lane: "CICD", updatedAt: "2026-01-15T09:18:00Z" }),
    makeItem({ number: 3, lane: "CICD", updatedAt: "2026-01-15T09:15:00Z" }),
    makeItem({ number: 4, lane: "CICD", updatedAt: "2026-01-15T09:13:00Z" }),
    makeItem({ number: 5, lane: "CICD", updatedAt: "2026-01-15T09:11:00Z" }),
    // 6th CICD merge 11 minutes older than the burst head -> stays separate
    makeItem({ number: 6, lane: "CICD", updatedAt: "2026-01-15T09:09:00Z" }),
    // 2 FIXES merges -> below burstMin (3), stay individual
    makeItem({ number: 7, lane: "FIXES", updatedAt: "2026-01-15T08:50:00Z" }),
    makeItem({ number: 8, lane: "FIXES", updatedAt: "2026-01-15T08:49:00Z" }),
    // 3 null-lane merges within 1 minute -> never group
    makeItem({ number: 9, lane: "", updatedAt: "2026-01-15T08:30:30Z" }),
    makeItem({ number: 10, lane: "", updatedAt: "2026-01-15T08:30:20Z" }),
    makeItem({ number: 11, lane: "", updatedAt: "2026-01-15T08:30:10Z" }),
  ];

  // Interleaved decision from ROOF inside the CICD merge window, plus a CICD incident (different kind)
  const operatorDecisions: Decision[] = [
    makeDecision({ id: "d1", lane: "ROOF", since: "2026-01-15T09:16:00Z", short: "Approve migration" }),
  ];
  const boardReport = {
    reported: true,
    timeline: {
      reported: true as const,
      skipped: 0,
      entries: [
        { at: "2026-01-15T09:17:00Z", event: "CICD: build failed on runner-2" },
      ],
    },
  };

  const stream = buildEventStream({ items, operatorDecisions, boardReport }, WINTER_NOW);
  expect(stream.entries.map((e) => e.type)).toEqual([
    "group", // 5 merges by CICD at 09:20
    "event", // CICD incident at 09:17
    "event", // ROOF decision at 09:16
    "event", // CICD merge #6 at 09:09
    "event", // FIXES merge #7
    "event", // FIXES merge #8
    "event", // null-lane #9
    "event", // null-lane #10
    "event", // null-lane #11
  ]);

  const groupEntry = stream.entries[0];
  expect(groupEntry.type).toBe("group");
  if (groupEntry.type === "group") {
    expect(groupEntry.group.id).toBe("group:merge:1");
    expect(groupEntry.group.kind).toBe("merge");
    expect(groupEntry.group.lane).toBe("cicd");
    expect(groupEntry.group.at).toBe("2026-01-15T09:20:00Z");
    expect(groupEntry.group.from).toBe("2026-01-15T09:11:00Z");
    expect(groupEntry.group.title).toBe("5 merges by CICD");
    expect(groupEntry.group.events.map((ev) => ev.number)).toEqual([1, 2, 3, 4, 5]);
  }

  // Custom options: burstMin=2 groups the 2 FIXES merges; smaller burstWindowMs=2min splits the CICD burst
  const custom = buildEventStream({ items }, WINTER_NOW, { burstWindowMs: 2 * 60_000, burstMin: 2 });
  expect(custom.entries[0].type).toBe("group");
  if (custom.entries[0].type === "group") {
    // 09:20 and 09:18 are 2 min apart -> group of 2
    expect(custom.entries[0].group.events.map((ev) => ev.number)).toEqual([1, 2]);
  }
  const fixesGroup = custom.entries.find((e) => e.type === "group" && e.group.lane === "fixes");
  expect(fixesGroup?.type).toBe("group");
  if (fixesGroup?.type === "group") {
    expect(fixesGroup.group.title).toBe("2 merges by FIXES");
  }
});

test("reports missing sources accurately and counts undated candidates without throwing", () => {
  const empty = buildEventStream({}, WINTER_NOW);
  expect(empty.events).toEqual([]);
  expect(empty.entries).toEqual([]);
  expect(empty.undated).toBe(0);
  expect(empty.missing).toEqual([
    "items",
    "board-timeline",
    "board",
    "decisions",
    "holds",
    "held",
    "release",
    "deploys",
  ]);

  const itemsOnly = buildEventStream({ items: [] }, WINTER_NOW);
  expect(itemsOnly.missing).toEqual([
    "board-timeline",
    "board",
    "decisions",
    "holds",
    "held",
    "release",
    "deploys",
  ]);

  const allPresentEmpty = buildEventStream(
    {
      items: [],
      boardReport: { reported: true, timeline: { reported: true, entries: [], skipped: 0 } },
      board: { timeline: { entries: [] } },
      operatorDecisions: [],
      holds: [
        { by: "RELEASE", what: "freeze", until: "1 Jan", source: "parsed", affects: "all landings", ref: null },
        { by: "FIXES", what: "out of day", until: "2026-01-16T10:00:00Z", source: "parsed", affects: [], ref: null },
      ],
      held: [],
      releaseRun: null,
      pendingDeploys: [],
    },
    WINTER_NOW,
  );
  expect(allPresentEmpty.missing).toEqual([]);
  expect(allPresentEmpty.events).toEqual([]);
  expect(allPresentEmpty.undated).toBe(1); // "1 Jan" hold is undated; 2026-01-16 hold is out-of-day

  const undatedCounts = buildEventStream(
    {
      boardReport: {
        reported: true,
        timeline: {
          reported: true,
          skipped: 0,
          entries: [
            { at: null, event: "Something happened without a timestamp" },
            { at: "not-a-timestamp", event: "Corrupted timestamp" },
          ],
        },
      },
      operatorDecisions: [makeDecision({ id: "no-since", since: null })],
      holds: [{ by: "CICD", what: "hold", until: null, source: "parsed", affects: [], ref: null }],
    },
    WINTER_NOW,
  );
  expect(undatedCounts.undated).toBe(4);
  expect(undatedCounts.events).toEqual([]);
});

test("maps decisions, held, holds, release, releaseRun, pendingDeploys, boardReport classifications, and tie-breaks deterministically", () => {
  const lanes: Lane[] = [
    {
      id: "triage",
      name: "Inbox Triage",
      tab: "triage",
      agent: null,
      label: "lane:triage",
      owns: "",
      doesNotOwn: "",
      now: null,
      session: null,
      manifestUpdatedAt: null,
      manifestAgeHours: null,
      handoffs: [],
      counts: { prs: {}, issues: {}, prTotal: 0, issueTotal: 0 },
    },
  ];
  const longQuestion = "Should we migrate\n  the old webhook   payloads before Friday even though downstream consumers might still expect v1 fields in staging?";
  const operatorDecisions: Decision[] = [
    makeDecision({
      id: "dec-long",
      lane: "TRIAGE",
      short: null,
      question: longQuestion,
      since: "2026-01-15T11:00:00Z",
      items: [701, 702],
      link: "https://myparcelle.fr/admin/feedback#701",
    }),
  ];
  const held: HeldSession[] = [
    { sessionKey: "sess-1", label: "Waiting on operator signoff", heldAt: "2026-01-15T11:10:00Z" },
  ];
  const holds: Hold[] = [
    { by: "ROOF", what: "PR #88 trial", until: "2026-01-15T12:00:00Z", source: "parsed", affects: [88], ref: "#88" },
  ];
  const release: Release = {
    declared: { state: "shipped", pin: "abc1234", eta: null, blocker: null },
    failedPins: [],
    freeze: true,
    freezeUntil: "2026-01-15T15:00:00Z",
    exempt: [],
    lastShipped: {
      name: "v2026.01.15",
      at: "2026-01-15T14:00:00Z",
      url: "https://github.com/example/repo/releases/tag/v2026.01.15",
    },
  };
  const releaseRun: ReleaseRun = {
    id: 99,
    sha: "deadbeef12345678",
    date: "2026-01-15",
    status: "failed",
    url: "https://github.com/example/repo/actions/runs/99",
    changelog: null,
    notes: null,
    dispatchedAt: "2026-01-15T13:00:00Z",
    approvedBy: "alex",
    approvedAt: "2026-01-15T13:05:00Z",
    deployedAt: null,
    failedJob: "smoke-prod",
    recordedAt: "2026-01-15T13:20:00Z",
  };
  const pendingDeploys: PendingDeploy[] = [
    {
      id: 100,
      sha: "cafebabe9876543",
      since: "2026-01-15T14:30:00Z",
      url: "https://github.com/example/repo/actions/runs/100",
      changelog: null,
    },
  ];
  const boardReport = {
    reported: true,
    timeline: {
      reported: true as const,
      skipped: 0,
      entries: [
        { at: "2026-01-15T10:00:00Z", event: "Inbox Triage - operator answered n°55 https://myparcelle.fr/admin/feedback#55." },
        { at: "2026-01-15T10:00:00Z", event: "RELEASE: staging pin verified" },
        { at: "2026-01-15T09:50:00Z", event: "RELY: freeze lifted for hotfix? wait: regression in #12" }, // incident beats merge/window
        { at: "2026-01-15T09:40:00Z", event: "Window opened for canary" },
        { at: "2026-01-15T09:30:00Z", event: "General sync note" },
      ],
    },
  };

  const stream = buildEventStream(
    { lanes, operatorDecisions, held, holds, release, releaseRun, pendingDeploys, boardReport },
    WINTER_NOW,
  );

  // Verify newest-first ordering across all sources
  for (let i = 1; i < stream.events.length; i++) {
    expect(Date.parse(stream.events[i - 1].at)).toBeGreaterThanOrEqual(Date.parse(stream.events[i].at));
  }

  // Deterministic tie-breaking at 10:00:00Z by id ascending
  const tied = stream.events.filter((e) => e.at === "2026-01-15T10:00:00Z");
  expect(tied.map((e) => e.id)).toEqual(["timeline:2026-01-15T10:00:00Z:0", "timeline:2026-01-15T10:00:00Z:1"]);
  expect(tied[0]).toMatchObject({
    kind: "decision",
    lane: "triage",
    number: 55,
    link: "https://myparcelle.fr/admin/feedback#55",
  });
  expect(tied[1]).toMatchObject({ kind: "release", lane: "release" });

  // First-match classification: incident beats window ("freeze lifted")
  expect(stream.events.find((e) => e.id.endsWith(":2"))).toMatchObject({
    kind: "incident",
    lane: "rely",
    number: 12,
  });
  expect(stream.events.find((e) => e.id.endsWith(":3"))).toMatchObject({ kind: "window", lane: null });
  expect(stream.events.find((e) => e.id.endsWith(":4"))).toMatchObject({ kind: "other", lane: null });

  const dec = stream.events.find((e) => e.id === "decision:dec-long");
  expect(dec?.kind).toBe("decision");
  expect(dec?.lane).toBe("triage");
  expect(dec?.number).toBe(701);
  expect(dec?.title.length).toBeLessThanOrEqual(120);
  expect(dec?.title.endsWith("…")).toBe(true);
  expect(dec?.title.includes("\n")).toBe(false);

  expect(stream.events.find((e) => e.id === "held:sess-1:2026-01-15T11:10:00Z")).toMatchObject({
    kind: "window",
    lane: null,
    title: "Held: Waiting on operator signoff",
  });
  expect(stream.events.find((e) => e.id === "hold:0")).toMatchObject({
    kind: "window",
    lane: "roof",
    title: "Hold ends: PR #88 trial",
  });
  expect(stream.events.find((e) => e.id === "release:freeze-lifts")).toMatchObject({
    kind: "window",
    title: "Freeze lifts",
    source: "release",
  });
  expect(stream.events.find((e) => e.id === "release:shipped:v2026.01.15")).toMatchObject({
    kind: "release",
    title: "Released v2026.01.15",
    link: "https://github.com/example/repo/releases/tag/v2026.01.15",
  });
  expect(stream.events.find((e) => e.id === "run:99:dispatched")).toMatchObject({
    kind: "release",
    title: "Release run dispatched",
  });
  expect(stream.events.find((e) => e.id === "run:99:approved")).toMatchObject({
    kind: "release",
    title: "Release run approved by alex",
  });
  expect(stream.events.find((e) => e.id === "run:99:failed")).toMatchObject({
    kind: "incident",
    at: "2026-01-15T13:20:00Z",
    title: "Release run failed: smoke-prod",
  });
  expect(stream.events.find((e) => e.id === "deploy:100")).toMatchObject({
    kind: "release",
    title: "Deploy waiting: cafebab",
  });
});

test("accepts a full Snapshot as EventStateInput", () => {
  const snapshot: Snapshot = {
    generatedAt: WINTER_NOW.toISOString(),
    repo: "example/repo",
    thresholds: { stalePrHours: 24, staleIssueHours: 168, staleManifestHours: 12, staleLaneMinutes: 30 },
    lanes: [],
    items: [makeItem({ number: 301, updatedAt: "2026-01-15T07:00:00Z" })],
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
      declared: { state: null, pin: null, eta: null, blocker: null },
      failedPins: [],
      freeze: false,
      freezeUntil: null,
      exempt: [],
      lastShipped: null,
    },
    boardReport: {
      reported: false,
      goals: { reported: false },
      needsYou: { reported: false },
      release: { reported: false },
      lanes: { reported: false },
      timeline: { reported: false },
    },
    releasePath: null,
    releasePathError: null,
    notes: { sources: "", parsing: "", states: "" },
  };

  const stream = buildEventStream(snapshot, WINTER_NOW);
  expect(stream.events).toHaveLength(1);
  expect(stream.missing).toEqual(["board-timeline", "board"]);
});
