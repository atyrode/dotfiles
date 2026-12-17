/**
 * Pure derivation of the release path checklist from GitHub facts and the Board's required PR list.
 *
 * Nothing here reads files or runs commands. The Board only declares which PRs are required;
 * every step status and the overall path status come from GitHub state.
 */

/** `queued`: not blocked itself, it only waits for the steps before it. */
export type StepStatus = "done" | "active" | "blocked" | "needs-you" | "queued";
export type StepKind = "pr" | "qualify" | "full-green" | "note" | "approval" | "deploy";
export interface Evidence { label: string; url: string }
export interface ReleaseStep {
  id: string;
  kind: StepKind;
  title: string;
  status: StepStatus;
  owner: string | null;
  /** When the step began waiting, when the facts say so (a production approval waiting since). */
  since: string | null;
  detail: string;
  evidence: Evidence[];
}
/** blocked: a step is stuck; preparing: nothing is stuck, nothing waits for you; ready: a production deployment waits for you. */
export type PathStatus = "blocked" | "preparing" | "ready" | "shipping";
export interface ReleasePath {
  status: PathStatus;
  label: "Blocked" | "Preparing" | "Ready for your go" | "Shipping";
  tone: "red" | "you" | "teal";
  /** The commit the release would ship: full-green's tip when it contains main's head, else null. */
  pin: string | null;
  lastShipped: ReleasePathInput["lastShipped"];
  steps: ReleaseStep[];
  /** Ids of the prerequisite steps that are not done. */
  blockedBy: string[];
  /** Board `### Release` lines that name no PR number: shown, never used to decide. */
  unparsed: string[];
}

export interface RequiredPr {
  number: number;
  url: string;
  state: "open" | "merged" | "closed" | "missing";
  isDraft: boolean;
  mergeCommit: string | null;
  /** null: unknown (not merged, or no full-green ref). */
  inFullGreen: boolean | null;
  owner: string | null;
  boardDone: boolean;
  /** true: merged into the last shipped release, so it is no step of the next one. null: unknown. */
  inLastShipped: boolean | null;
}
export interface NotePr {
  number: number;
  url: string;
  state: "open" | "merged" | "closed";
  isDraft: boolean;
  mergedAt: string | null;
  mergeCommit: string | null;
  inFullGreen: boolean | null;
  checks: { failing: number; pending: number };
  mergeState: string | null;
}
export interface ReleasePathInput {
  repo: string;
  lastShipped: { name: string; at: string; url: string; sha: string | null } | null;
  mainHead: string;
  /** null: the ref does not exist. */
  fullGreen: { sha: string; containsHead: boolean } | null;
  /** Latest main-qualify run for mainHead; null when none exists yet. */
  qualify: { id: number; status: string; conclusion: string | null; url: string; createdAt: string } | null;
  notePr: NotePr | null;
  required: RequiredPr[];
  /** Deploy runs waiting for a production approval. */
  approvals: { runId: number; pin: string | null; since: string | null; url: string }[];
  /** A deploy run that is queued/running (approved). */
  deploy: { runId: number; pin: string | null; status: string; url: string; createdAt: string } | null;
  unparsed: string[];
}

const CLOCK_OWNER_RE = /^\d{1,2}:\d{2}/;

/** Extract required PR numbers from Board `### Release` entries, keeping first occurrence and dropping time-like owners. */
export function requiredFromBoard(
  entries: { done: boolean; text: string; owner: string | null }[],
): { required: { number: number; owner: string | null; boardDone: boolean }[]; unparsed: string[] } {
  const required: { number: number; owner: string | null; boardDone: boolean }[] = [];
  const unparsed: string[] = [];
  const seen = new Set<number>();

  for (const entry of entries) {
    const matches = [...entry.text.matchAll(/#(\d+)\b/g)];
    if (matches.length === 0) {
      unparsed.push(entry.text.trim());
      continue;
    }
    const trimmedOwner = entry.owner?.trim() ?? "";
    const owner = trimmedOwner && !CLOCK_OWNER_RE.test(trimmedOwner) ? trimmedOwner : null;
    for (const match of matches) {
      const number = Number(match[1]);
      if (seen.has(number)) continue;
      seen.add(number);
      required.push({ number, owner, boardDone: entry.done });
    }
  }

  return { required, unparsed };
}

const shortSha = (sha: string) => sha.slice(0, 7);
const commitUrl = (repo: string, sha: string) => `https://github.com/${repo}/commit/${sha}`;
const fullGreenUrl = (repo: string) => `https://github.com/${repo}/tree/ci/main-full-green`;

function prStep(repo: string, pr: RequiredPr): ReleaseStep {
  const evidence: Evidence[] = [{ label: `#${pr.number}`, url: pr.url }];
  let status: StepStatus;
  let detail: string;

  if (pr.state === "missing") {
    status = "blocked";
    detail = "not a pull request, or not found";
  } else if (pr.state === "closed") {
    status = "blocked";
    detail = "closed without merging";
  } else if (pr.state === "open") {
    if (pr.isDraft) {
      status = "blocked";
      detail = "draft, not ready to merge";
    } else {
      status = "active";
      detail = "open, waiting to merge";
    }
  } else if (pr.inFullGreen === true) {
    status = "done";
    detail = "merged, in full-green";
  } else if (pr.inFullGreen === false) {
    status = "active";
    detail = "merged; full-green has not reached it yet";
    if (pr.mergeCommit) {
      evidence.push({ label: shortSha(pr.mergeCommit), url: commitUrl(repo, pr.mergeCommit) });
    }
  } else {
    status = "blocked";
    detail = "merged; the full-green ref is missing";
  }

  if (pr.boardDone && status !== "done") {
    detail += " (the Board says done)";
  }

  return {
    id: `pr-${pr.number}`,
    kind: "pr",
    title: `#${pr.number} merged and in full-green`,
    status,
    owner: pr.owner,
    since: null,
    detail,
    evidence,
  };
}

function qualifyStep(input: ReleasePathInput): ReleaseStep {
  const head7 = shortSha(input.mainHead);
  const headEvidence: Evidence = { label: head7, url: commitUrl(input.repo, input.mainHead) };

  if (!input.qualify) {
    return {
      id: "qualify",
      kind: "qualify",
      title: "Main qualification",
      status: "active",
      owner: null,
      since: null,
      detail: `no main-qualify run for ${head7} yet`,
      evidence: [headEvidence],
    };
  }

  const evidence: Evidence[] = [
    { label: `run #${input.qualify.id}`, url: input.qualify.url },
    headEvidence,
  ];
  let status: StepStatus;
  let detail: string;

  if (input.qualify.status === "completed") {
    if (input.qualify.conclusion === "success") {
      status = "done";
      detail = `passed for ${head7}`;
    } else {
      status = "blocked";
      detail = `failed: ${input.qualify.conclusion ?? "unknown"}`;
    }
  } else {
    status = "active";
    detail = "running";
  }

  return {
    id: "qualify",
    kind: "qualify",
    title: "Main qualification",
    status,
    owner: null,
    since: null,
    detail,
    evidence,
  };
}

function fullGreenStep(input: ReleasePathInput, qualifyBlocked: boolean): ReleaseStep {
  const branchEvidence: Evidence = { label: "ci/main-full-green", url: fullGreenUrl(input.repo) };

  if (!input.fullGreen) {
    return {
      id: "full-green",
      kind: "full-green",
      title: "Full-green reaches main",
      status: "blocked",
      owner: null,
      since: null,
      detail: "ref ci/main-full-green not found",
      evidence: [],
    };
  }

  if (input.fullGreen.containsHead) {
    return {
      id: "full-green",
      kind: "full-green",
      title: "Full-green reaches main",
      status: "done",
      owner: null,
      since: null,
      detail: `at ${shortSha(input.fullGreen.sha)}`,
      evidence: [branchEvidence],
    };
  }

  return {
    id: "full-green",
    kind: "full-green",
    title: "Full-green reaches main",
    status: qualifyBlocked ? "blocked" : "active",
    owner: null,
    since: null,
    detail: qualifyBlocked ? "waits for a green qualification" : "behind main, waiting for CI",
    evidence: [branchEvidence],
  };
}

function noteStep(notePr: NotePr | null): ReleaseStep {
  if (!notePr) {
    return {
      id: "note",
      kind: "note",
      title: "Release note merged",
      status: "active",
      owner: "RELEASE",
      since: null,
      detail: "no release-note PR yet",
      evidence: [],
    };
  }

  const evidence: Evidence[] = [{ label: `#${notePr.number}`, url: notePr.url }];
  let status: StepStatus;
  let detail: string;

  if (notePr.state === "open") {
    if (notePr.checks.failing > 0) {
      status = "blocked";
      detail = "checks failing";
    } else if (notePr.isDraft) {
      status = "blocked";
      detail = "draft, not ready to merge";
    } else {
      status = "active";
      detail = "open, waiting to merge";
    }
  } else if (notePr.state === "closed") {
    status = "blocked";
    detail = "closed without merging";
  } else if (notePr.inFullGreen === true) {
    status = "done";
    detail = "merged, in full-green";
  } else {
    status = "active";
    detail = "merged; full-green has not reached it yet";
  }

  return {
    id: "note",
    kind: "note",
    title: "Release note merged",
    status,
    owner: "RELEASE",
    since: null,
    detail,
    evidence,
  };
}

function approvalStep(input: ReleasePathInput, prereqsDone: boolean, pin: string | null): ReleaseStep {
  if (input.deploy) {
    return {
      id: "approval",
      kind: "approval",
      title: "Production approval",
      status: "done",
      owner: null,
      since: null,
      detail: "approved, deploy running",
      evidence: [{ label: `run #${input.deploy.runId}`, url: input.deploy.url }],
    };
  }

  if (prereqsDone && pin) {
    const matching = input.approvals.find((a) => a.pin === pin);
    if (matching) {
      return {
        id: "approval",
        kind: "approval",
        title: "Production approval",
        status: "needs-you",
        owner: "you",
        since: matching.since,
        detail: "a production deployment is waiting for your approval",
        evidence: [{ label: `run #${matching.runId}`, url: matching.url }],
      };
    }

    const other = input.approvals[0];
    if (other) {
      const otherPin = other.pin ? shortSha(other.pin) : "unknown";
      return {
        id: "approval",
        kind: "approval",
        title: "Production approval",
        status: "active",
        owner: "RELEASE",
        since: null,
        detail: `a pending approval targets ${otherPin} instead of ${shortSha(pin)}`,
        evidence: [{ label: `run #${other.runId}`, url: other.url }],
      };
    }

    return {
      id: "approval",
      kind: "approval",
      title: "Production approval",
      status: "active",
      owner: "RELEASE",
      since: null,
      detail: "ready to dispatch; no deploy waiting for approval",
      evidence: [],
    };
  }

  return {
    id: "approval",
    kind: "approval",
    title: "Production approval",
    status: "queued",
    owner: null,
    since: null,
    detail: "waits for the steps above",
    evidence: [],
  };
}

function deployStep(input: ReleasePathInput): ReleaseStep {
  if (input.deploy) {
    return {
      id: "deploy",
      kind: "deploy",
      title: "Production deploy",
      status: "active",
      owner: "RELEASE",
      since: null,
      detail: "running",
      evidence: [{ label: `run #${input.deploy.runId}`, url: input.deploy.url }],
    };
  }

  return {
    id: "deploy",
    kind: "deploy",
    title: "Production deploy",
    status: "queued",
    owner: "RELEASE",
    since: null,
    detail: "waits for approval",
    evidence: [],
  };
}

/** A step that only waits for the ones before it: never "blocked", which is reserved for a step that is stuck. */
function queued(step: ReleaseStep): ReleaseStep {
  return { ...step, status: "queued", since: null, detail: "waits for the steps above" };
}

/**
 * Derive the full release checklist and overall release-path state from GitHub facts.
 *
 * Order: the required PRs (in any order) and the release note first, because the note changes main;
 * then qualification and full-green of the resulting head, the production approval, the deploy.
 * Everything after the note describes the head the note produces, so it stays queued until the note
 * and the PRs have landed.
 */
export function deriveReleasePath(input: ReleasePathInput): ReleasePath {
  const pin = input.fullGreen && input.fullGreen.containsHead ? input.fullGreen.sha : null;

  // A PR already in the last shipped release belongs to that release: after it is recorded, the ring starts over.
  // The note PR is the "Release note merged" step, not a second one.
  const required = input.required.filter((pr) => pr.inLastShipped !== true && pr.number !== input.notePr?.number);
  const prSteps = required.map((pr) => prStep(input.repo, pr));
  const note = noteStep(input.notePr);
  // Merged is enough to move on: a merge reaches full-green only through the steps below.
  const landed = required.every((pr) => pr.state === "merged") && input.notePr?.state === "merged";
  const rawQualify = qualifyStep(input);
  const qualify = landed ? rawQualify : queued(rawQualify);
  const fullGreenRaw = fullGreenStep(input, rawQualify.status === "blocked");
  const fullGreen = landed ? fullGreenRaw : queued(fullGreenRaw);
  const prereqs: ReleaseStep[] = [...prSteps, note, qualify, fullGreen];
  const blockedBy = prereqs.filter((s) => s.status !== "done").map((s) => s.id);
  const prereqsDone = blockedBy.length === 0;

  const approval = approvalStep(input, prereqsDone, pin);
  const deploy = deployStep(input);
  const steps: ReleaseStep[] = [...prereqs, approval, deploy];

  let status: PathStatus;
  let label: ReleasePath["label"];
  let tone: ReleasePath["tone"];

  if (input.deploy) {
    status = "shipping";
    label = "Shipping";
    tone = "teal";
  } else if (steps.some((s) => s.status === "blocked")) {
    status = "blocked";
    label = "Blocked";
    tone = "red";
  } else if (steps.some((s) => s.status === "needs-you")) {
    status = "ready";
    label = "Ready for your go";
    tone = "you";
  } else {
    status = "preparing";
    label = "Preparing";
    tone = "teal";
  }

  return {
    status,
    label,
    tone,
    pin,
    lastShipped: input.lastShipped,
    steps,
    blockedBy,
    unparsed: input.unparsed,
  };
}
