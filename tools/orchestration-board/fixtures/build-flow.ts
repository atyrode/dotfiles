#!/usr/bin/env bun
/**
 * Populate `releasePath`, `releasePathError`, and `flow` in `fixtures/synthetic-state.json`
 * from recorded GitHub release-path calls, deterministically and without network access.
 *
 *   bun fixtures/build-flow.ts
 */
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { buildFlowView } from "../flow.ts";
import type { FlowInput } from "../flow.ts";
import { collectReleasePathInput } from "../release-path-collect.ts";
import type { GhRunner, ReleasePathContext } from "../release-path-collect.ts";
import { deriveReleasePath } from "../release-path.ts";
import type { ReleasePath } from "../release-path.ts";
import { DATE_ONLY, DAY_MS, ISO, isoLike } from "./clock.ts";

interface RecordedFixture {
  recordedAt: string;
  note: string;
  repo: string;
  calls: Record<string, unknown>;
}

const STATE_PATH = join(import.meta.dir, "synthetic-state.json");
const RECORDED_PATH = join(import.meta.dir, "release-path/recorded.json");

const recorded = JSON.parse(readFileSync(RECORDED_PATH, "utf8")) as RecordedFixture;

const BASE_CTX: ReleasePathContext = {
  repo: recorded.repo,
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

function replayRunner(calls: Record<string, unknown>): GhRunner {
  return async (args: string[]) => {
    const key = args.join(" ");
    if (Object.prototype.hasOwnProperty.call(calls, key)) {
      return calls[key];
    }
    throw new Error(`unrecorded gh call: ${key}`);
  };
}

function shiftReleasePath(path: ReleasePath, shiftMs: number): ReleasePath {
  const dayShiftMs = Math.round(shiftMs / DAY_MS) * DAY_MS;
  const shiftDate = (dateStr: string) =>
    new Date(Date.parse(`${dateStr}T00:00:00Z`) + dayShiftMs).toISOString().slice(0, 10);

  const walk = (value: unknown): unknown => {
    if (typeof value === "string") {
      if (ISO.test(value)) return isoLike(Date.parse(value) + shiftMs, value);
      if (DATE_ONLY.test(value)) return shiftDate(value);
      return value.replace(/(?<=release-)\d{4}-\d{2}-\d{2}/g, shiftDate);
    }
    if (Array.isArray(value)) return value.map(walk);
    if (value && typeof value === "object") {
      return Object.fromEntries(Object.entries(value).map(([k, v]) => [k, walk(v)]));
    }
    return value;
  };

  return walk(path) as ReleasePath;
}

const rawState = JSON.parse(readFileSync(STATE_PATH, "utf8")) as Record<string, unknown>;
delete rawState.flow;
delete rawState.releasePath;
delete rawState.releasePathError;

const state = rawState as unknown as FlowInput & Record<string, unknown>;
const generatedMs = Date.parse(state.generatedAt);
if (!Number.isFinite(generatedMs)) {
  throw new Error("synthetic-state.json has invalid generatedAt");
}

const rawPath = deriveReleasePath(await collectReleasePathInput(BASE_CTX, replayRunner(recorded.calls)));
const shiftMs = generatedMs - Date.parse(recorded.recordedAt);
const releasePath = shiftReleasePath(rawPath, shiftMs);

// Curate three synthetic Board goals so lane mapping and explicit `steps:` are exercised.
const goalsSection = state.boardReport?.goals;
if (!goalsSection || !goalsSection.reported || goalsSection.entries.length < 5) {
  throw new Error("synthetic-state.json missing expected boardReport.goals entries");
}
goalsSection.entries[0] = {
  ...goalsSection.entries[0],
  steps: "Split the search box [done] > Bump the cache key [active] (FIXES) > Freeze check",
};
goalsSection.entries[2] = {
  ...goalsSection.entries[2],
  goal: "Motion tokens",
};
goalsSection.entries[4] = {
  ...goalsSection.entries[4],
  goal: "Crash alerts",
  steps: "Audit the alerts [done] > Wire the new thresholds [active] (RELY) > Review the copy [needs-you] (OPERATOR) > Ship",
};

state.releasePath = releasePath;
state.releasePathError = null;
const flow = buildFlowView(state, generatedMs);
state.flow = flow;

writeFileSync(STATE_PATH, JSON.stringify(state, null, 2) + "\n");
console.log(`updated ${STATE_PATH} (${flow.goals.length} goals, ${flow.lanes.length} lanes, release ${flow.release.status})`);
