import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import {
  collectReleasePath,
  collectReleasePathInput,
  ghCalls,
} from "./release-path-collect.ts";
import type { GhRunner, ReleasePathContext } from "./release-path-collect.ts";
import { deriveReleasePath, requiredFromBoard } from "./release-path.ts";
import type { ReleasePathInput } from "./release-path.ts";

interface RecordedFixture {
  recordedAt: string;
  note: string;
  repo: string;
  calls: Record<string, unknown>;
}

const recorded = JSON.parse(
  readFileSync(join(import.meta.dir, "fixtures/release-path/recorded.json"), "utf8"),
) as RecordedFixture;

const REPO = recorded.repo;
const MAIN_HEAD = "b4ccfdfa79d3c2b2fa86a6467bf807f35c89c9f6";
const FULL_GREEN_SHA = "e394fdb00482f8a3b66f87fb742ca62af0957105";
const LAST_SHIPPED_SHA = "abfca83784339006a77b765eb55eb45065b47af8";

const baseCtx: ReleasePathContext = {
  repo: REPO,
  lastShipped: {
    name: "2026-12-15",
    at: "2026-12-16T00:02:30Z",
    url: "https://github.com/tyrode-dev/myParcelle/releases/tag/release-2026-12-15",
  },
  boardRelease: [
    { done: true, text: "#6047 Search filters", owner: "FIXES" },
    { done: true, text: "#6154 CI routing", owner: "CICD" },
    { done: false, text: "#6168 Gate", owner: "19:40 UTC" },
    { done: false, text: "Geocoder fallback signed off", owner: "RELEASE" },
  ],
};

const keyOf = (args: string[]) => args.join(" ");

function isErrorOverride(value: unknown): value is { error: string } {
  return (
    typeof value === "object"
    && value !== null
    && "error" in value
    && typeof (value as { error: unknown }).error === "string"
    && Object.keys(value).length === 1
  );
}

function replayRunner(
  overrides: Map<string, unknown> = new Map(),
  baseCalls: Record<string, unknown> = recorded.calls,
): GhRunner {
  return async (args: string[]) => {
    const key = keyOf(args);
    if (overrides.has(key)) {
      const value = overrides.get(key);
      if (isErrorOverride(value)) throw new Error("gh failed: " + value.error);
      return value;
    }
    if (Object.prototype.hasOwnProperty.call(baseCalls, key)) {
      return baseCalls[key];
    }
    throw new Error("unrecorded gh call: " + key);
  };
}

function greenInput(overrides: Partial<ReleasePathInput> = {}): ReleasePathInput {
  const pin = "1111111222222233333334444444555555566666";
  return {
    repo: REPO,
    lastShipped: {
      name: "2026-12-15",
      at: "2026-12-16T00:02:30Z",
      url: `https://github.com/${REPO}/releases/tag/release-2026-12-15`,
      sha: LAST_SHIPPED_SHA,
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

// ---------------------------------------------------------------- collector tests

test("collectReleasePathInput builds full input from recorded gh responses", async () => {
  const input = await collectReleasePathInput(baseCtx, replayRunner());

  expect(input.repo).toBe(REPO);
  expect(input.mainHead).toBe(MAIN_HEAD);
  expect(input.fullGreen).toEqual({ sha: FULL_GREEN_SHA, containsHead: false });
  expect(input.qualify).toEqual({
    id: 49904645493,
    status: "completed",
    conclusion: "success",
    url: `https://github.com/${REPO}/actions/runs/49904645493`,
    createdAt: "2026-12-16T21:05:19Z",
  });
  expect(input.notePr).toEqual({
    number: 6167,
    url: `https://github.com/${REPO}/pull/6167`,
    state: "open",
    isDraft: true,
    mergedAt: null,
    mergeCommit: null,
    inFullGreen: null,
    checks: { failing: 0, pending: 0 },
    mergeState: "BLOCKED",
  });
  expect(input.required).toEqual([
    {
      number: 6047,
      url: `https://github.com/${REPO}/pull/6047`,
      state: "merged",
      isDraft: false,
      mergeCommit: "5562eeaca092526e00d808995321a42938c517db",
      inFullGreen: true,
      owner: "FIXES",
      boardDone: true,
      inLastShipped: false,
    },
    {
      number: 6154,
      url: `https://github.com/${REPO}/pull/6154`,
      state: "merged",
      isDraft: false,
      mergeCommit: "3c9644a8f10c5208c920d622b4b4644413eeb2e7",
      inFullGreen: false,
      owner: "CICD",
      boardDone: true,
      inLastShipped: false,
    },
    {
      number: 6168,
      url: `https://github.com/${REPO}/pull/6168`,
      state: "open",
      isDraft: false,
      mergeCommit: null,
      inFullGreen: null,
      owner: null,
      boardDone: false,
      inLastShipped: null,
    },
  ]);
  expect(input.unparsed).toEqual(["Geocoder fallback signed off"]);
  expect(input.lastShipped).toEqual({
    ...baseCtx.lastShipped!,
    sha: LAST_SHIPPED_SHA,
  });
  expect(input.approvals).toEqual([]);
  expect(input.deploy).toBeNull();
});

test("missing ci/main-full-green ref sets fullGreen and inFullGreen to null without issuing compare calls", async () => {
  const withoutCompares = Object.fromEntries(
    Object.entries(recorded.calls).filter(([k]) => !k.includes(`/compare/`) || k.includes(`...${LAST_SHIPPED_SHA} `)),
  );
  const overrides = new Map<string, unknown>([
    [keyOf(ghCalls.fullGreen(REPO)), { error: "HTTP 404 Not Found" }],
  ]);

  const input = await collectReleasePathInput(baseCtx, replayRunner(overrides, withoutCompares));

  expect(input.fullGreen).toBeNull();
  expect(input.required.every((pr) => pr.inFullGreen === null)).toBe(true);
});

test("note PR merged before lastShipped is ignored while one merged after is picked", async () => {
  const oldNote = {
    number: 6001,
    state: "MERGED",
    isDraft: false,
    createdAt: "2026-12-15T18:00:00Z",
    mergedAt: "2026-12-15T23:55:00Z",
    url: `https://github.com/${REPO}/pull/6001`,
    mergeCommit: "1111111111111111111111111111111111111111",
    mergeState: null,
    checks: { failing: 0, pending: 0 },
  };
  const closedNote = {
    number: 6002,
    state: "CLOSED",
    isDraft: false,
    createdAt: "2026-12-16T05:00:00Z",
    mergedAt: null,
    url: `https://github.com/${REPO}/pull/6002`,
    mergeCommit: null,
    mergeState: null,
    checks: { failing: 0, pending: 0 },
  };

  const beforeOnly = await collectReleasePathInput(
    baseCtx,
    replayRunner(new Map([[keyOf(ghCalls.notePrs(REPO)), [closedNote, oldNote]]])),
  );
  expect(beforeOnly.notePr).toBeNull();

  const newMergeSha = "2222222222222222222222222222222222222222";
  const newNote = {
    number: 6170,
    state: "MERGED",
    isDraft: false,
    createdAt: "2026-12-16T10:00:00Z",
    mergedAt: "2026-12-16T12:00:00Z",
    url: `https://github.com/${REPO}/pull/6170`,
    mergeCommit: newMergeSha,
    mergeState: null,
    checks: { failing: 0, pending: 0 },
  };
  const afterPicked = await collectReleasePathInput(
    baseCtx,
    replayRunner(
      new Map<string, unknown>([
        [keyOf(ghCalls.notePrs(REPO)), [newNote, oldNote]],
        [keyOf(ghCalls.compare(REPO, newMergeSha, FULL_GREEN_SHA)), { status: "ahead", ahead_by: 3, behind_by: 0 }],
      ]),
    ),
  );
  expect(afterPicked.notePr).toEqual({
    number: 6170,
    url: `https://github.com/${REPO}/pull/6170`,
    state: "merged",
    isDraft: false,
    mergedAt: "2026-12-16T12:00:00Z",
    mergeCommit: newMergeSha,
    inFullGreen: true,
    checks: { failing: 0, pending: 0 },
    mergeState: null,
  });
});

test("deploys classify production waiting runs as approvals and queued or non-production waiting runs as running", async () => {
  const pinA = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
  const pinB = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
  const pinC = "cccccccccccccccccccccccccccccccccccccccc";

  const withQueued = await collectReleasePathInput(
    baseCtx,
    replayRunner(
      new Map<string, unknown>([
        [
          keyOf(ghCalls.deploys(REPO)),
          [
            {
              id: 501,
              status: "waiting",
              createdAt: "2026-12-16T20:00:00Z",
              url: `https://github.com/${REPO}/actions/runs/501`,
              pin: pinA,
            },
            {
              id: 502,
              status: "queued",
              createdAt: "2026-12-16T20:10:00Z",
              url: `https://github.com/${REPO}/actions/runs/502`,
              pin: pinB,
            },
          ],
        ],
        [
          keyOf(ghCalls.pending(REPO, 501)),
          [{ environment: "production", since: "2026-12-16T20:01:00Z" }],
        ],
      ]),
    ),
  );
  expect(withQueued.approvals).toEqual([
    {
      runId: 501,
      pin: pinA,
      since: "2026-12-16T20:01:00Z",
      url: `https://github.com/${REPO}/actions/runs/501`,
    },
  ]);
  expect(withQueued.deploy).toEqual({
    runId: 502,
    pin: pinB,
    status: "queued",
    url: `https://github.com/${REPO}/actions/runs/502`,
    createdAt: "2026-12-16T20:10:00Z",
  });

  const withNonProdWaiting = await collectReleasePathInput(
    baseCtx,
    replayRunner(
      new Map<string, unknown>([
        [
          keyOf(ghCalls.deploys(REPO)),
          [
            {
              id: 503,
              status: "waiting",
              createdAt: "2026-12-16T20:20:00Z",
              url: `https://github.com/${REPO}/actions/runs/503`,
              pin: pinC,
            },
          ],
        ],
        [
          keyOf(ghCalls.pending(REPO, 503)),
          [{ environment: "staging", since: "2026-12-16T20:21:00Z" }],
        ],
      ]),
    ),
  );
  expect(withNonProdWaiting.approvals).toEqual([]);
  expect(withNonProdWaiting.deploy).toEqual({
    runId: 503,
    pin: pinC,
    status: "waiting",
    url: `https://github.com/${REPO}/actions/runs/503`,
    createdAt: "2026-12-16T20:20:00Z",
  });
});

test("unresolvable PR becomes state missing", async () => {
  const overrides = new Map<string, unknown>([
    [keyOf(ghCalls.pr(REPO, 6168)), { error: "Could not resolve to a PullRequest" }],
  ]);

  const input = await collectReleasePathInput(baseCtx, replayRunner(overrides));
  const missingPr = input.required.find((pr) => pr.number === 6168);

  expect(missingPr).toEqual({
    number: 6168,
    url: `https://github.com/${REPO}/pull/6168`,
    state: "missing",
    isDraft: false,
    mergeCommit: null,
    inFullGreen: null,
    owner: null,
    boardDone: false,
    inLastShipped: null,
  });
});

// ---------------------------------------------------------------- derive tests

test("blocked on required PR not merged: draft is blocked, non-draft open is active", () => {
  const draftPath = deriveReleasePath(
    greenInput({
      required: [
        {
          number: 6200,
          url: `https://github.com/${REPO}/pull/6200`,
          state: "open",
          isDraft: true,
          mergeCommit: null,
          inFullGreen: null,
          owner: "TABS",
          boardDone: false,
          inLastShipped: null,
        },
      ],
    }),
  );
  expect(draftPath.status).toBe("blocked");
  expect(draftPath.blockedBy).toEqual(["pr-6200", "qualify", "full-green"]);
  expect(draftPath.steps.find((s) => s.id === "qualify")!.status).toBe("queued");
  const draftStep = draftPath.steps.find((s) => s.id === "pr-6200")!;
  expect(draftStep.status).toBe("blocked");
  expect(draftStep.detail).toBe("draft, not ready to merge");

  const openPath = deriveReleasePath(
    greenInput({
      required: [
        {
          number: 6201,
          url: `https://github.com/${REPO}/pull/6201`,
          state: "open",
          isDraft: false,
          mergeCommit: null,
          inFullGreen: null,
          owner: "ROOF",
          boardDone: true,
          inLastShipped: null,
        },
      ],
    }),
  );
  expect(openPath.status).toBe("preparing");
  expect(openPath.blockedBy).toEqual(["pr-6201", "qualify", "full-green"]);
  const openStep = openPath.steps.find((s) => s.id === "pr-6201")!;
  expect(openStep.status).toBe("active");
  expect(openStep.detail).toBe("open, waiting to merge (the Board says done)");
});

test("required PR merged but not in full-green is active with merge commit evidence", () => {
  const mergeSha = "3c9644a8f10c5208c920d622b4b4644413eeb2e7";
  const path = deriveReleasePath(
    greenInput({
      required: [
        {
          number: 6154,
          url: `https://github.com/${REPO}/pull/6154`,
          state: "merged",
          isDraft: false,
          mergeCommit: mergeSha,
          inFullGreen: false,
          owner: "CICD",
          boardDone: false,
          inLastShipped: null,
        },
      ],
    }),
  );

  expect(path.status).toBe("preparing");
  expect(path.blockedBy).toEqual(["pr-6154"]);
  const step = path.steps.find((s) => s.id === "pr-6154")!;
  expect(step.status).toBe("active");
  expect(step.detail).toContain("full-green");
  expect(step.evidence).toContainEqual({
    label: mergeSha.slice(0, 7),
    url: `https://github.com/${REPO}/commit/${mergeSha}`,
  });
  expect(path.steps.find((s) => s.id === "qualify")!.status).toBe("done");
  expect(path.steps.find((s) => s.id === "full-green")!.status).toBe("done");
  expect(path.steps.find((s) => s.id === "note")!.status).toBe("done");
});

test("red qualification blocks qualify and full-green; running qualification keeps both active", () => {
  const redPath = deriveReleasePath(
    greenInput({
      fullGreen: { sha: FULL_GREEN_SHA, containsHead: false },
      qualify: {
        id: 9002,
        status: "completed",
        conclusion: "failure",
        url: `https://github.com/${REPO}/actions/runs/9002`,
        createdAt: "2026-12-16T21:00:00Z",
      },
    }),
  );
  expect(redPath.status).toBe("blocked");
  const redQualify = redPath.steps.find((s) => s.id === "qualify")!;
  const redFullGreen = redPath.steps.find((s) => s.id === "full-green")!;
  expect(redQualify.status).toBe("blocked");
  expect(redQualify.detail).toBe("failed: failure");
  expect(redFullGreen.status).toBe("blocked");
  expect(redFullGreen.detail).toBe("waits for a green qualification");

  const runningPath = deriveReleasePath(
    greenInput({
      fullGreen: { sha: FULL_GREEN_SHA, containsHead: false },
      qualify: {
        id: 9003,
        status: "in_progress",
        conclusion: null,
        url: `https://github.com/${REPO}/actions/runs/9003`,
        createdAt: "2026-12-16T21:01:00Z",
      },
    }),
  );
  expect(runningPath.status).toBe("preparing");
  expect(runningPath.steps.find((s) => s.id === "qualify")!.status).toBe("active");
  expect(runningPath.steps.find((s) => s.id === "full-green")!.status).toBe("active");
});

test("release-note PR states cover draft, open, failing checks, merged containment, and missing", () => {
  const baseNote = greenInput().notePr!;

  const draft = deriveReleasePath(
    greenInput({ notePr: { ...baseNote, state: "open", isDraft: true, mergedAt: null, mergeCommit: null, inFullGreen: null } }),
  );
  expect(draft.status).toBe("blocked");
  expect(draft.steps.find((s) => s.id === "note")!.status).toBe("blocked");

  const open = deriveReleasePath(
    greenInput({ notePr: { ...baseNote, state: "open", isDraft: false, mergedAt: null, mergeCommit: null, inFullGreen: null } }),
  );
  expect(open.status).toBe("preparing");
  expect(open.steps.find((s) => s.id === "note")!.status).toBe("active");

  const failing = deriveReleasePath(
    greenInput({
      notePr: {
        ...baseNote,
        state: "open",
        isDraft: false,
        mergedAt: null,
        mergeCommit: null,
        inFullGreen: null,
        checks: { failing: 2, pending: 0 },
      },
    }),
  );
  expect(failing.status).toBe("blocked");
  expect(failing.steps.find((s) => s.id === "note")!.status).toBe("blocked");
  expect(failing.steps.find((s) => s.id === "note")!.detail).toBe("checks failing");

  const mergedNotContained = deriveReleasePath(
    greenInput({ notePr: { ...baseNote, state: "merged", inFullGreen: false } }),
  );
  expect(mergedNotContained.status).toBe("preparing");
  expect(mergedNotContained.steps.find((s) => s.id === "note")!.status).toBe("active");

  const mergedContained = deriveReleasePath(
    greenInput({ notePr: { ...baseNote, state: "merged", inFullGreen: true } }),
  );
  expect(mergedContained.steps.find((s) => s.id === "note")!.status).toBe("done");

  const none = deriveReleasePath(greenInput({ notePr: null }));
  expect(none.status).toBe("preparing");
  expect(none.steps.find((s) => s.id === "note")!.status).toBe("active");
});

test("ready for your go handles matching approval, no approval, and mismatched-pin approval", () => {
  const base = greenInput();
  const ready = deriveReleasePath(base);
  expect(ready.status).toBe("ready");
  expect(ready.label).toBe("Ready for your go");
  expect(ready.tone).toBe("you");
  expect(ready.blockedBy).toEqual([]);
  const approval = ready.steps.find((s) => s.id === "approval")!;
  expect(approval.status).toBe("needs-you");
  expect(approval.owner).toBe("you");
  expect(approval.evidence).toEqual([{ label: "run #9100", url: base.approvals[0].url }]);
  expect(ready.steps.find((s) => s.id === "deploy")!.status).toBe("queued");

  const noApproval = deriveReleasePath(greenInput({ approvals: [] }));
  expect(noApproval.status).toBe("preparing");
  expect(noApproval.label).toBe("Preparing");
  expect(noApproval.blockedBy).toEqual([]);
  const noApprovalStep = noApproval.steps.find((s) => s.id === "approval")!;
  expect(noApprovalStep.status).toBe("active");
  expect(noApprovalStep.owner).toBe("RELEASE");
  expect(noApprovalStep.detail).toBe("ready to dispatch; no deploy waiting for approval");

  const otherPin = "9999999888888877777776666666555555544444";
  const mismatched = deriveReleasePath(
    greenInput({
      approvals: [
        {
          runId: 9101,
          pin: otherPin,
          since: "2026-12-16T21:06:00Z",
          url: `https://github.com/${REPO}/actions/runs/9101`,
        },
      ],
    }),
  );
  expect(mismatched.status).toBe("preparing");
  const mismatchedStep = mismatched.steps.find((s) => s.id === "approval")!;
  expect(mismatchedStep.status).toBe("active");
  expect(mismatchedStep.owner).toBe("RELEASE");
  expect(mismatchedStep.detail).toBe(`a pending approval targets ${otherPin.slice(0, 7)} instead of ${base.mainHead.slice(0, 7)}`);
  expect(mismatchedStep.evidence).toEqual([{ label: "run #9101", url: `https://github.com/${REPO}/actions/runs/9101` }]);
});

test("shipping status takes precedence even when prerequisites are unfinished", () => {
  const deployRun = {
    runId: 9200,
    pin: greenInput().mainHead,
    status: "in_progress",
    url: `https://github.com/${REPO}/actions/runs/9200`,
    createdAt: "2026-12-16T21:08:00Z",
  };

  const cleanShipping = deriveReleasePath(greenInput({ approvals: [], deploy: deployRun }));
  expect(cleanShipping.status).toBe("shipping");
  expect(cleanShipping.label).toBe("Shipping");
  expect(cleanShipping.tone).toBe("teal");
  expect(cleanShipping.blockedBy).toEqual([]);
  expect(cleanShipping.steps.find((s) => s.id === "approval")!.status).toBe("done");
  const deployStep = cleanShipping.steps.find((s) => s.id === "deploy")!;
  expect(deployStep.status).toBe("active");
  expect(deployStep.evidence).toEqual([{ label: "run #9200", url: deployRun.url }]);

  const dirtyShipping = deriveReleasePath(
    greenInput({
      approvals: [],
      deploy: deployRun,
      notePr: null,
      fullGreen: { sha: FULL_GREEN_SHA, containsHead: false },
    }),
  );
  expect(dirtyShipping.status).toBe("shipping");
  expect(dirtyShipping.blockedBy).toEqual(["note", "qualify", "full-green"]);
  expect(dirtyShipping.steps.find((s) => s.id === "approval")!.status).toBe("done");
  expect(dirtyShipping.steps.find((s) => s.id === "deploy")!.status).toBe("active");
});

test("requiredFromBoard extracts multiple PRs per line, deduplicates first owner, drops clock owners, and keeps unparsed", () => {
  const result = requiredFromBoard([
    { done: true, text: "Land #101 and #102 together", owner: "FIXES" },
    { done: false, text: "Follow-up on #102 and #103", owner: "CICD" },
    { done: false, text: "#104 gate check", owner: "19:40 UTC" },
    { done: false, text: "#105 quick fix", owner: "9:05" },
    { done: false, text: "  Manual sign-off required  ", owner: "RELEASE" },
  ]);

  expect(result).toEqual({
    required: [
      { number: 101, owner: "FIXES", boardDone: true },
      { number: 102, owner: "FIXES", boardDone: true },
      { number: 103, owner: "CICD", boardDone: false },
      { number: 104, owner: null, boardDone: false },
      { number: 105, owner: null, boardDone: false },
    ],
    unparsed: ["Manual sign-off required"],
  });
});

// ---------------------------------------------------------------- full pipeline test

test("collectReleasePath derives the expected blocked checklist over the recorded fixture", async () => {
  const path = await collectReleasePath(baseCtx, replayRunner());

  expect(path.status).toBe("blocked");
  expect(path.label).toBe("Blocked");
  expect(path.tone).toBe("red");
  expect(path.pin).toBeNull();
  expect(path.blockedBy).toEqual(["pr-6154", "pr-6168", "note", "qualify", "full-green"]);
  expect(path.unparsed).toEqual(["Geocoder fallback signed off"]);

  const statuses = Object.fromEntries(path.steps.map((s) => [s.id, s.status]));
  expect(statuses).toEqual({
    "pr-6047": "done",
    "pr-6154": "active",
    "pr-6168": "active",
    "note": "blocked",
    "qualify": "queued",
    "full-green": "queued",
    "approval": "queued",
    "deploy": "queued",
  });
});

// ---------------------------------------------------------------- release truth

const approvalOf = (path: ReturnType<typeof deriveReleasePath>) => path.steps.find((s) => s.id === "approval")!;

test("steps behind an unfinished one are queued, never blocked; blocked keeps its reason", () => {
  const baseNote = greenInput().notePr!;
  const waiting = deriveReleasePath(
    greenInput({ notePr: { ...baseNote, state: "open", isDraft: false, mergedAt: null, mergeCommit: null, inFullGreen: null } }),
  );
  expect(waiting.steps.map((s) => [s.id, s.status])).toEqual([
    ["pr-6047", "done"],
    ["note", "active"],
    ["qualify", "queued"],
    ["full-green", "queued"],
    ["approval", "queued"],
    ["deploy", "queued"],
  ]);
  expect(waiting.status).toBe("preparing");
  expect(waiting.steps.some((s) => s.status === "blocked")).toBe(false);

  const stuck = deriveReleasePath(
    greenInput({ notePr: { ...baseNote, state: "open", isDraft: true, mergedAt: null, mergeCommit: null, inFullGreen: null } }),
  );
  expect(stuck.status).toBe("blocked");
  const blocked = stuck.steps.filter((s) => s.status === "blocked");
  expect(blocked.map((s) => [s.id, s.detail])).toEqual([["note", "draft, not ready to merge"]]);
});

test("the release note comes before qualification, and the note PR is not listed twice", () => {
  const baseNote = greenInput().notePr!;
  const path = deriveReleasePath(
    greenInput({
      required: [
        { number: baseNote.number, url: baseNote.url, state: "merged", isDraft: false, mergeCommit: null, inFullGreen: true, owner: "RELEASE", boardDone: false, inLastShipped: false },
        { number: 6300, url: `https://github.com/${REPO}/pull/6300`, state: "merged", isDraft: false, mergeCommit: null, inFullGreen: true, owner: null, boardDone: true, inLastShipped: false },
      ],
    }),
  );
  expect(path.steps.map((s) => s.id)).toEqual(["pr-6300", "note", "qualify", "full-green", "approval", "deploy"]);
});

test("a PR already in the last shipped release is no step of the next one", () => {
  const shipped = { number: 6123, url: `https://github.com/${REPO}/pull/6123`, state: "merged" as const, isDraft: false, mergeCommit: "f".repeat(40), inFullGreen: true, owner: "CICD", boardDone: true, inLastShipped: true };
  const path = deriveReleasePath(greenInput({ required: [shipped, { ...shipped, number: 6124, inLastShipped: false }] }));
  expect(path.steps.map((s) => s.id)).toEqual(["pr-6124", "note", "qualify", "full-green", "approval", "deploy"]);
});

test("the approval waits for the operator only while a production deployment is pending approval", () => {
  const pin = greenInput().fullGreen!.sha;
  const pending = { runId: 9300, pin, since: "2026-12-16T21:05:00Z", url: `https://github.com/${REPO}/actions/runs/9300` };

  const waiting = approvalOf(deriveReleasePath(greenInput({ approvals: [pending] })));
  expect(waiting.status).toBe("needs-you");
  expect(waiting.since).toBe(pending.since);
  expect(waiting.evidence).toEqual([{ label: "run #9300", url: pending.url }]);

  const none = deriveReleasePath(greenInput({ approvals: [] }));
  expect(approvalOf(none).status).toBe("active");
  expect(approvalOf(none).owner).toBe("RELEASE");
  expect(none.steps.some((s) => s.status === "needs-you")).toBe(false);
  expect(none.status).toBe("preparing");

  const early = deriveReleasePath(greenInput({ approvals: [pending], fullGreen: { sha: pin, containsHead: false } }));
  expect(approvalOf(early).status).toBe("queued");
  expect(early.steps.some((s) => s.status === "needs-you")).toBe(false);
});
