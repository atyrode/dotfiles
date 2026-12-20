/**
 * Pure builder for the orchestration board's "Flow" view model (`state.flow`).
 *
 * Composes GitHub-verified release-path state, raw operator asks, Board goals with
 * optional explicit steps, session health, and the Paris-day event stream without
 * mutating inputs, reading the clock, or performing I/O.
 */
import { backlogView } from "./backlog-drain.ts";
import type { FlowBacklog } from "./backlog-drain.ts";
import { parisDayBounds } from "./collect.ts";
import type { BoardGoalEntry, BoardReport, Lane, Snapshot } from "./collect.ts";
import { OPERATOR_OWNER_RE, matchBoardLane } from "./derive.ts";
import type { Board } from "./derive.ts";
import { buildEventStream } from "./events.ts";
import type { StreamEntry } from "./events.ts";
import type { ReleasePath } from "./release-path.ts";
import { classifySessionHealth } from "./session-health.ts";
import { summarize } from "./summary.ts";
import type { SummaryBoard } from "./summary.ts";

export type FlowStatus = "done" | "active" | "blocked" | "needs-you" | "queued" | "unknown";

/** What the operator does about a need or a release step: open `url`, or jump to the tab `paneId`; both null: do it in plain words. */
export interface FlowAction {
  label: string;
  url: string | null;
  paneId: number | null;
}

export interface FlowNeed {
  id: string;
  question: string;
  unblocks: string | null;
  askedAt: string | null;
  lane: string | null;
  paneId: number | null;
  /** The concrete thing to do about it; never absent. */
  action: FlowAction;
}

export interface FlowReleaseLink {
  label: string;
  url: string;
}

export interface FlowReleaseStep {
  id: string;
  label: string;
  status: FlowStatus;
  owner: string | null;
  since: string | null;
  detail: string | null;
  links: FlowReleaseLink[];
}

/** Who the release waits on right now, and what (if anything) the operator does about it. */
export interface FlowReleaseNow {
  stepId: string;
  step: string;
  /** you: the operator's move; lane: another lane's, nothing for the operator; stuck: a step cannot move without help. */
  waitingOn: "you" | "lane" | "stuck";
  /** The lane or owner the step waits on; "you" when it waits on the operator. */
  who: string | null;
  since: string | null;
  detail: string | null;
  /** Set only when `waitingOn` is "you". */
  action: FlowAction | null;
}

export interface FlowRelease {
  status: "blocked" | "preparing" | "ready" | "shipping" | "unknown";
  lastShipped: { pin: string; at: string | null; url: string | null } | null;
  eta: string | null;
  steps: FlowReleaseStep[];
  /** The first unfinished step; null when every step is done or the release is not reported. */
  now: FlowReleaseNow | null;
}

export interface FlowStage {
  label: string;
  status: FlowStatus;
  owner: string | null;
  since: string | null;
}

export interface FlowGoal {
  id: string;
  title: string;
  status: FlowStatus;
  since: string | null;
  stages: FlowStage[];
  lanes: string[];
}

type FlowSubagents = Pick<NonNullable<Lane["session"]>, "activeSubagents" | "subagents">;

export interface FlowLane extends FlowSubagents {
  id: string;
  name: string;
  label: string | null;
  health: string;
  reason: string;
  now: string | null;
  goalId: string | null;
  waitingOn: string | null;
  since: string | null;
  paneId: number | null;
  /** Additive, for the features the board already had: every health flag (`health` is the first), the hold key, live activity and the lane's PR/issue counts. */
  flags: string[];
  sessionKey: string | null;
  live: boolean;
  held: boolean;
  working: boolean | null;
  quietMs: number | null;
  counts: { openPrs: number; openIssues: number; mergedToday: number };
}

/** A live OMP tab that is not a charter lane. */
export interface FlowSession extends FlowSubagents {
  sessionKey: string;
  session: string;
  tab: string;
  paneId: number | null;
  health: string;
  reason: string;
  working: boolean | null;
  quietMs: number | null;
  held: boolean;
  waitingOn: string | null;
}

/** An open item-to-item or item-to-lane wait; `goalId` is set only when the waiting lane maps explicitly to a goal. */
export interface FlowDependency {
  fromNumber: number;
  fromLane: string;
  toNumber: number | null;
  toLane: string | null;
  reason: string;
  source: "parsed" | "inferred";
  goalId: string | null;
}

export interface FlowMerge {
  number: number;
  title: string;
  lane: string;
  at: string;
  url: string;
}

export interface FlowView {
  generatedAt: string;
  headline: string;
  needsYou: FlowNeed[];
  release: FlowRelease;
  goals: FlowGoal[];
  lanes: FlowLane[];
  events: StreamEntry[];
  /** Additive: non-charter live sessions, open dependencies and today's merged PRs. */
  sessions: FlowSession[];
  dependencies: FlowDependency[];
  merged: FlowMerge[];
  /** The temporary backlog-drain goal; null when there is none or its time is over. */
  backlog: FlowBacklog | null;
  fastProgress?: Snapshot["fastProgress"];
  dataGaps: string[];
}

export type FlowInput = Omit<Snapshot, "releasePath" | "releasePathError" | "boardReport"> & {
  releasePath?: ReleasePath | null;
  releasePathError?: string | null;
  boardReport?: Partial<BoardReport>;
  board?: Board;
};

const RELEASE_GOAL_RE = /\b(?:next|the)\s+release\b|\brelease\s+train\b/i;

const BOARD_SECTIONS: readonly [keyof Omit<BoardReport, "reported">, string][] = [
  ["goals", "Goals"],
  ["needsYou", "Needs you"],
  ["release", "Release"],
  ["lanes", "Lanes"],
  ["timeline", "Timeline"],
];

function shortTitle(title: string, maxLen = 60): string {
  const trimmed = title.trim();
  if (trimmed.length <= maxLen) return trimmed;
  return trimmed.slice(0, maxLen - 1).trimEnd() + "…";
}

function normQuestion(question: string): string {
  return question.toLowerCase().replace(/\s+/g, " ").trim();
}

function normTitle(title: string): string {
  return title.toLowerCase().replace(/\s+/g, " ").trim().replace(/[.;]+$/, "").trim();
}

function compareAscTime(a: string | null, b: string | null): number {
  const aMs = a ? Date.parse(a) : NaN;
  const bMs = b ? Date.parse(b) : NaN;
  const aOk = Number.isFinite(aMs);
  const bOk = Number.isFinite(bMs);
  if (aOk && bOk) return aMs - bMs;
  if (aOk) return -1;
  if (bOk) return 1;
  return 0;
}

/** Parse a Board goal's `| steps:` pipeline (`A [done] > B [active] (LANE) > C`). */
export function parseGoalSteps(raw: string): { stages: FlowStage[]; gaps: string[] } {
  const stages: FlowStage[] = [];
  const gaps: string[] = [];

  for (const segment of raw.split(">")) {
    let text = segment.trim();
    let seenStatus = false;
    let statusToken = "";
    let seenOwner = false;
    let owner: string | null = null;

    // Peel off optional trailing `[status]` and `(OWNER)` tokens in any order.
    while (true) {
      if (!seenStatus) {
        const sm = /\s*\[([^\]]*)\]\s*$/.exec(text);
        if (sm) {
          seenStatus = true;
          statusToken = sm[1].trim();
          text = text.slice(0, sm.index).trim();
          continue;
        }
      }
      if (!seenOwner) {
        const om = /\s*\(([^()]*)\)\s*$/.exec(text);
        if (om) {
          seenOwner = true;
          const trimmedOwner = om[1].trim();
          owner = trimmedOwner || null;
          text = text.slice(0, om.index).trim();
          continue;
        }
      }
      break;
    }

    if (!text) {
      gaps.push("empty step segment");
      continue;
    }

    let status: FlowStatus = "queued";
    if (seenStatus) {
      const norm = statusToken.toLowerCase().replace(/\s+/g, " ");
      if (norm === "done") status = "done";
      else if (norm === "active") status = "active";
      else if (norm === "blocked") status = "blocked";
      else if (norm === "needs-you" || norm === "needs you") status = "needs-you";
      else if (norm === "queued") status = "queued";
      else {
        status = "unknown";
        gaps.push(`unknown step status "${statusToken}"`);
      }
    }

    stages.push({ label: text, status, owner, since: null });
  }

  return { stages, gaps };
}

/** A goal's `waiting on` that says nothing is pending (`nothing`, `none`, `—`) is no wait at all. */
const NO_WAIT_RE = /^(?:(?:none|nothing|n\/a|tbd)\b|[-—?]\s*$)/i;

const MENTIONS_YOU_RE = /\b(?:you|your|yours|operator)\b/i;
/** Text that says the stage is stuck, not merely pending. */
const STUCK_RE = /\b(?:blocked|stuck|stalled|broken|can(?:no|')t|fail(?:s|ed|ing)?)\b/i;

/**
 * Stages from a goal's free-text `waiting on`. The first clause is the stage being waited on: it is the operator's when the
 * text or the owner says so, stuck only when the text says so, and otherwise in progress (`ordinary`; the caller turns it into
 * queued when nothing is working on it). Later clauses are queued.
 */
function fallbackGoalStages(entry: BoardGoalEntry): { stages: FlowStage[]; ordinary: FlowStage | null } {
  const stages: FlowStage[] = [];
  let ordinary: FlowStage | null = null;
  if (entry.since !== null) {
    stages.push({ label: "Started", status: "done", owner: null, since: entry.since });
  }
  if (entry.waitingOn && !NO_WAIT_RE.test(entry.waitingOn.trim())) {
    const clauses = entry.waitingOn
      .split(/,\s*then\s+/i)
      .map((c) => c.trim())
      .filter(Boolean);
    clauses.forEach((clause, idx) => {
      if (idx === 0) {
        const isOperator = (entry.owner !== null && OPERATOR_OWNER_RE.test(entry.owner.trim())) || MENTIONS_YOU_RE.test(clause);
        const stage: FlowStage = {
          label: clause,
          status: isOperator ? "needs-you" : STUCK_RE.test(clause) ? "blocked" : "active",
          owner: entry.owner,
          since: entry.since,
        };
        if (stage.status === "active") ordinary = stage;
        stages.push(stage);
      } else {
        stages.push({ label: clause, status: "queued", owner: null, since: null });
      }
    });
  }
  stages.push({ label: entry.goal, status: "queued", owner: null, since: null });
  return { stages, ordinary };
}

function deriveGoalStatus(
  stages: FlowStage[],
  hasWorkingLane: boolean,
  hasExplicitSteps: boolean,
): FlowStatus {
  if (stages.some((s) => s.status === "needs-you")) return "needs-you";
  if (stages.some((s) => s.status === "blocked")) return "blocked";
  if (stages.some((s) => s.status === "active")) return "active";
  if (stages.length > 0 && stages.every((s) => s.status === "done")) return "done";
  if (hasWorkingLane) return "active";
  // Started and now waiting in line for pickup: queued, not unknown.
  if (stages.some((s) => s.status === "done") && stages.some((s) => s.status === "queued")) return "queued";
  if (hasExplicitSteps) return "queued";
  return "unknown";
}

const URL_RE = /https?:\/\/[^\s)>\]]+/i;
const firstUrl = (...texts: (string | null | undefined)[]): string | null => {
  for (const text of texts) {
    const match = text ? URL_RE.exec(text) : null;
    if (match) return match[0].replace(/[.,;:!?]+$/, "");
  }
  return null;
};
const GENERIC_STEP_LANE: Record<string, string> = { qualify: "CI", "full-green": "CI", note: "RELEASE", approval: "RELEASE", deploy: "RELEASE" };

/** The first unfinished step in order (a queued one only when nothing else is open), who it waits on and what the operator does. */
export function releaseNow(steps: FlowReleaseStep[], pendingDeployUrl: string | null): FlowReleaseNow | null {
  const open = steps.filter((s) => s.status !== "done");
  const step = open.find((s) => s.status === "needs-you")
    ?? open.find((s) => s.status === "blocked" || s.status === "active" || s.status === "unknown")
    ?? open[0];
  if (!step) return null;
  const owner = step.owner?.split(",")[0]?.trim() || null;
  const common = { stepId: step.id, step: step.label, since: step.since, detail: step.detail };
  const operatorOwned = step.status === "needs-you" || (owner !== null && OPERATOR_OWNER_RE.test(owner));
  if (operatorOwned) {
    const url = step.links[0]?.url ?? firstUrl(step.detail, step.label) ?? (step.id === "approval" ? pendingDeployUrl : null);
    const approval = step.id === "approval";
    return {
      ...common,
      waitingOn: "you",
      who: "you",
      action: {
        label: approval ? "Approve on GitHub" : url ? "Open on GitHub" : "Do this step",
        url,
        paneId: null,
      },
    };
  }
  const who = owner ?? GENERIC_STEP_LANE[step.id] ?? null;
  return { ...common, waitingOn: step.status === "blocked" ? "stuck" : "lane", who, action: null };
}

function buildSummaryReleaseChecklist(
  path: ReleasePath | null,
): SummaryBoard["releaseChecklist"] {
  if (!path) return undefined;
  const remainingCount = path.steps.filter((s) => s.status !== "done").length;
  if (path.status === "blocked") {
    const blockedSet = new Set(path.blockedBy);
    const blockers = path.steps
      .filter((s) => blockedSet.has(s.id) && s.status === "blocked")
      .map((s) => ({ done: false, text: s.title.replace(/#(\d+)/g, "PR $1"), owner: s.owner })); // summary.ts strips #N, which would leave a bare status phrase
    if (blockers.length === 0) return undefined;
    return { reported: true, status: "blocked", remainingCount, blockers };
  }
  if (path.status === "ready") {
    return { reported: true, status: "ready-for-go", remainingCount, blockers: [] };
  }
  return { reported: true, status: "in-progress", remainingCount, blockers: [] };
}

/** The count is authoritative even when only some active workers have displayable labels. */
function projectSubagents(session: FlowSubagents | undefined): FlowSubagents | undefined {
  if (session?.activeSubagents == null) return;
  const { activeSubagents, subagents } = session;
  if (!activeSubagents || !subagents?.length) return { activeSubagents };
  return {
    activeSubagents,
    subagents: subagents.map(({ name, model }) => model ? { name, model } : { name }),
  };
}

/** Build the pure Flow view model from a dashboard Snapshot (and optional Board for timeline). */
export function buildFlowView(state: FlowInput, now: number): FlowView {
  const dataGaps: string[] = [];
  const seenGaps = new Set<string>();
  const addGap = (gap: string) => {
    if (gap && !seenGaps.has(gap)) {
      seenGaps.add(gap);
      dataGaps.push(gap);
    }
  };

  const boardReport = state.boardReport;

  // ---- release
  const path = state.releasePath ?? null;
  let release: FlowRelease;
  if (path) {
    release = {
      status: path.status,
      lastShipped: path.lastShipped
        ? {
            pin: path.lastShipped.sha ?? path.lastShipped.name,
            at: path.lastShipped.at ?? null,
            url: path.lastShipped.url ?? null,
          }
        : null,
      eta: state.release?.declared?.eta ?? null,
      steps: path.steps.map((s) => ({
        id: s.id,
        label: s.title,
        status: s.status,
        owner: s.owner,
        since: s.since,
        detail: s.detail || null,
        links: s.evidence.map((e) => ({ label: e.label, url: e.url })),
      })),
      now: null,
    };
    release.now = releaseNow(release.steps, state.pendingDeploys?.[0]?.url ?? null);
  } else {
    const errText = state.releasePathError?.trim();
    addGap(errText ? `release path: ${errText}` : "release path: not collected");
    const ghShipped = state.release?.lastShipped ?? null;
    const boardSteps: FlowReleaseStep[] = boardReport?.release?.reported
      ? boardReport.release.entries.map((entry, i) => ({
          id: `board-${i}`,
          label: entry.text,
          status: entry.done ? "done" : "unknown",
          owner: entry.owner,
          since: null,
          detail: "Board report, not checked against GitHub",
          links: [],
        }))
      : [];
    release = {
      status: "unknown",
      lastShipped: ghShipped
        ? { pin: ghShipped.name, at: ghShipped.at ?? null, url: ghShipped.url ?? null }
        : null,
      eta: state.release?.declared?.eta ?? null,
      steps: boardSteps,
      now: null,
    };
  }

  // ---- board report section gaps
  if (!boardReport || !boardReport.reported) {
    addGap("board report: HIST.md ## Board is not reported");
  } else {
    for (const [key, label] of BOARD_SECTIONS) {
      const sec = boardReport[key];
      if (!sec || !sec.reported) {
        addGap(`board report: ### ${label} not reported`);
      } else if (sec.skipped > 0) {
        addGap(`board report: ${sec.skipped} unreadable line(s) in ### ${label}`);
      }
    }
  }

  // ---- needsYou (raw sources, deduplicated by normalized question; first wins)
  const needsYou: FlowNeed[] = [];
  const seenQuestions = new Set<string>();
  const addNeed = (need: FlowNeed) => {
    const key = normQuestion(need.question);
    if (!key || seenQuestions.has(key)) return;
    seenQuestions.add(key);
    needsYou.push(need);
  };

  const completedRunId = state.releaseRun
    && (state.releaseRun.status === "deployed" || state.releaseRun.status === "failed")
    ? state.releaseRun.id
    : null;
  for (const deploy of state.pendingDeploys ?? []) {
    if (completedRunId !== null && deploy.id === completedRunId) continue;
    addNeed({
      id: `deploy:${deploy.id}`,
      question: deploy.sha ? `Approve release ${deploy.sha.slice(0, 8)}` : `Review deployment #${deploy.id}`,
      unblocks: "the production deploy",
      askedAt: deploy.since ?? null,
      lane: "release",
      paneId: null,
      action: { label: "Approve on GitHub", url: deploy.url, paneId: null },
    });
  }

  const heldKeys = new Set((state.held ?? []).map((h) => h.sessionKey));
  const activeLiveAsks = (state.liveAsks ?? [])
    .filter((ask) => !heldKeys.has(ask.sessionKey))
    .sort((a, b) => compareAscTime(a.since, b.since));
  for (const ask of activeLiveAsks) {
    addNeed({
      id: `live:${ask.paneId}:${ask.id}`,
      question: ask.question,
      unblocks: null,
      askedAt: ask.since ?? null,
      lane: ask.lane ?? null,
      paneId: ask.paneId,
      action: { label: "Answer in Tern", url: null, paneId: ask.paneId },
    });
  }

  if (boardReport?.needsYou?.reported) {
    const boardNeeds = boardReport.needsYou.entries
      .map((entry, index) => ({ entry, index }))
      .sort((a, b) => compareAscTime(a.entry.asked, b.entry.asked) || a.index - b.index);
    for (const { entry, index } of boardNeeds) {
      addNeed({
        id: `board:${index}`,
        question: entry.question,
        unblocks: entry.unblocks ?? null,
        askedAt: entry.asked ?? null,
        lane: null,
        paneId: null,
        action: firstUrl(entry.question, entry.unblocks)
          ? { label: "Open the link", url: firstUrl(entry.question, entry.unblocks), paneId: null }
          : { label: "Answer the orchestrator", url: null, paneId: null },
      });
    }
  }

  // ---- goals (drafts; lane mapping and status follow session health)
  interface GoalDraft {
    id: string;
    title: string;
    since: string | null;
    stages: FlowStage[];
    hasExplicitSteps: boolean;
    lanes: string[];
    hasWorkingLane: boolean;
    /** The ordinary wait stage (not the operator's, not stuck): in progress while a lane works on it, else queued. */
    ordinary: FlowStage | null;
  }

  const goalDrafts: GoalDraft[] = [];
  if (boardReport?.goals?.reported) {
    boardReport.goals.entries.forEach((entry, idx) => {
      if (RELEASE_GOAL_RE.test(entry.goal)) return;
      const id = `goal-${idx + 1}`;
      const title = entry.goal;
      const since = entry.since ?? null;
      if (since === null) {
        addGap(`goal "${shortTitle(title)}": since not reported`);
      }

      let stages: FlowStage[];
      let ordinary: FlowStage | null = null;
      let hasExplicitSteps = false;
      if (entry.steps !== undefined) {
        const parsed = parseGoalSteps(entry.steps);
        for (const gap of parsed.gaps) {
          addGap(`goal "${shortTitle(title)}": ${gap}`);
        }
        if (parsed.stages.length > 0) {
          stages = parsed.stages;
          hasExplicitSteps = true;
        } else {
          ({ stages, ordinary } = fallbackGoalStages(entry));
        }
      } else {
        ({ stages, ordinary } = fallbackGoalStages(entry));
      }

      goalDrafts.push({
        id,
        title,
        since,
        stages,
        hasExplicitSteps,
        lanes: [],
        hasWorkingLane: false,
        ordinary,
      });
    });
  }

  const goalsByNormTitle = new Map<string, GoalDraft[]>();
  for (const draft of goalDrafts) {
    const key = normTitle(draft.title);
    if (!key) continue;
    const list = goalsByNormTitle.get(key);
    if (list) list.push(draft);
    else goalsByNormTitle.set(key, [draft]);
  }

  // ---- lanes & lane -> goal mapping
  const health = classifySessionHealth(state as Snapshot, now);
  const laneById = new Map<string, Lane>();
  for (const lane of state.lanes ?? []) laneById.set(lane.id, lane);

  const lanes: FlowLane[] = health.lanes.map((lh) => {
    const lane = laneById.get(lh.id)!;
    const boardLane = matchBoardLane(lane, boardReport?.lanes);
    let goalId: string | null = null;
    if (boardLane.reported && boardLane.for) {
      const key = normTitle(boardLane.for);
      const matches = key ? (goalsByNormTitle.get(key) ?? []) : [];
      if (matches.length === 1) {
        const target = matches[0];
        goalId = target.id;
        target.lanes.push(lh.id);
        if (lh.flags.includes("working")) target.hasWorkingLane = true;
      } else if (matches.length > 1) {
        addGap(`lane ${lh.id}: "for" matches ${matches.length} goals`);
      }
    }

    const firstWait = lh.evidence.waitingOn[0];
    const waitingOn = firstWait ? (firstWait.on === "operator" ? "you" : firstWait.on) : null;

    const counts = lane.counts;
    return {
      id: lh.id,
      name: lh.name,
      label: lane.label,
      health: lh.status,
      flags: lh.flags,
      reason: lh.reason,
      now: lane.now ?? null,
      goalId,
      waitingOn,
      since: boardLane.reported ? boardLane.since : null,
      paneId: lane.session?.paneId ?? null,
      sessionKey: lane.session?.sessionKey ?? null,
      live: lane.session?.live === true,
      held: lh.evidence.held === true,
      working: lane.session?.live ? lane.session.working ?? null : null,
      ...projectSubagents(lane.session?.live ? lane.session : undefined),
      quietMs: lane.session?.quietMs ?? null,
      counts: { openPrs: counts?.prTotal ?? 0, openIssues: counts?.issueTotal ?? 0, mergedToday: counts?.prs?.merged ?? 0 },
    };
  });

  if (boardReport?.lanes?.reported) {
    const charterKeys = new Set<string>();
    for (const lane of state.lanes ?? []) {
      if (lane.id === "unlabelled") continue;
      charterKeys.add(lane.id.trim().toLowerCase());
      charterKeys.add(lane.name.trim().toLowerCase());
    }
    for (const entry of boardReport.lanes.entries) {
      if (!charterKeys.has(entry.lane.trim().toLowerCase())) {
        addGap(`board report: lane "${entry.lane}" is not a charter lane`);
      }
    }
  }

  // A plain wait is in progress only while the lane it waits on (or the goal's lane) is working.
  const workingLanes = new Set<string>();
  for (const lh of health.lanes) {
    if (lh.flags.includes("working")) {
      workingLanes.add(lh.id.toLowerCase());
      workingLanes.add(lh.name.toLowerCase());
    }
  }
  for (const draft of goalDrafts) {
    const stage = draft.ordinary;
    if (!stage) continue;
    const ownerWorks = stage.owner !== null && workingLanes.has(stage.owner.trim().toLowerCase());
    if (!draft.hasWorkingLane && !ownerWorks) stage.status = "queued";
  }

  const goals: FlowGoal[] = goalDrafts.map((draft) => ({
    id: draft.id,
    title: draft.title,
    status: deriveGoalStatus(draft.stages, draft.hasWorkingLane, draft.hasExplicitSteps),
    since: draft.since,
    stages: draft.stages,
    lanes: draft.lanes,
  }));

  // ---- other sessions (non-charter OMP tabs), health from session-health.ts
  const sessions: FlowSession[] = health.sessions.map((sh, i) => {
    const other = (state.otherSessions ?? [])[i];
    const firstWait = sh.evidence.waitingOn[0];
    return {
      sessionKey: sh.sessionKey,
      session: sh.session,
      tab: sh.tab,
      paneId: other?.paneId ?? null,
      health: sh.status,
      reason: sh.reason,
      working: other?.working ?? null,
      ...projectSubagents(other),
      quietMs: other?.quietMs ?? null,
      held: sh.evidence.held === true,
      waitingOn: firstWait ? (firstWait.on === "operator" ? "you" : firstWait.on) : null,
    };
  });

  // ---- open dependencies; a dependency belongs to a goal through its waiting lane's explicit mapping
  const itemByNumber = new Map((state.items ?? []).map((item) => [item.number, item]));
  const goalOfLane = new Map(lanes.map((lane) => [lane.id, lane.goalId]));
  const dependencies: FlowDependency[] = [];
  for (const dep of state.dependencies ?? []) {
    const from = itemByNumber.get(dep.fromNumber);
    const to = dep.toNumber != null ? itemByNumber.get(dep.toNumber) : undefined;
    if (!from || from.state === "merged" || (to && to.state === "merged")) continue;
    dependencies.push({
      fromNumber: dep.fromNumber,
      fromLane: from.lane,
      toNumber: dep.toNumber,
      toLane: dep.toLane ?? to?.lane ?? null,
      reason: dep.reason,
      source: dep.source,
      goalId: goalOfLane.get(from.lane) ?? null,
    });
  }

  // ---- today's merges (Europe/Paris day), newest first
  const day = parisDayBounds(now);
  const merged: FlowMerge[] = (state.items ?? [])
    .filter((item) => item.kind === "pr" && item.state === "merged" && Date.parse(item.updatedAt) >= day.startMs && Date.parse(item.updatedAt) < day.endMs)
    .sort((a, b) => Date.parse(b.updatedAt) - Date.parse(a.updatedAt) || b.number - a.number)
    .map((item) => ({ number: item.number, title: item.title, lane: item.lane, at: item.updatedAt, url: item.url }));

  // ---- headline
  const releaseChecklist = buildSummaryReleaseChecklist(path);
  const summaryBoard: SummaryBoard = {
    counts: { needsYou: needsYou.length },
    ...(releaseChecklist ? { releaseChecklist } : {}),
    lanes: health.lanes.map((lh) => ({
      state: lh.flags.includes("working")
        ? "working"
        : lh.status === "idle" || lh.status === "parked"
          ? "idle"
          : "waiting on you",
      stale: lh.flags.includes("stale"),
    })),
  };
  const headline = summarize(summaryBoard);

  // ---- events & stream gaps
  const stream = buildEventStream(state, now);
  for (const source of stream.missing) {
    addGap(`events: no data from ${source}`);
  }
  if (stream.undated > 0) {
    addGap(`events: ${stream.undated} undated entries left out`);
  }

  return {
    generatedAt: new Date(now).toISOString(),
    headline,
    needsYou,
    release,
    goals,
    lanes,
    events: stream.entries,
    sessions,
    dependencies,
    merged,
    backlog: backlogView(state.backlogDrain, now),
    ...(state.fastProgress && { fastProgress: state.fastProgress }),
    dataGaps,
  };
}
