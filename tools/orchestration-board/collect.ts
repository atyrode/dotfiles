/**
 * Collector for the orchestration dashboard.
 *
 * Reads GitHub (lane:* labels on open PRs and issues, PRs merged today in Europe/Paris, the latest
 * release), the charters, the per-lane manifests and `tern inspect`, and returns one snapshot.
 * derive.ts turns that snapshot into what the dashboard shows.
 *
 * Everything taken from GitHub is fact. Everything taken from the manifests is parsed from
 * free text and marked `source: "parsed"`; anything we conclude ourselves is `source: "inferred"`.
 *
 * Optional structured lines a lane may write in its manifest (all are plain text lines):
 *   now: <what the lane is doing, 8 words at most>          above the first `##`
 *   short: <plain phrase, 6 words at most>.                 in any item or decision bullet
 *   release: frozen | qualifying | waiting on go | shipped  above the first `##`, RELEASE only
 *   pin: <sha>   eta: <when>   blocker: <what>              above the first `##`, RELEASE only
 *
 * Private terms to hide are read at run time from DIR/redact.txt (one per line); none live here.
 *
 * Run through refresh.ts (once) or serve.ts (live).
 * Environment: ORCH_REPO (owner/name), ORCH_DIR (charters, manifests, redact.txt), ORCH_SUIVI_URL (the ticket list).
 */
import { readWorkers, sessionKey, type Workers } from "./worker-roster.ts";
import { readFileSync, readdirSync, statSync, existsSync, openSync, readSync, closeSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { collectBacklogDrain } from "./backlog-drain.ts";
import type { BacklogDrainFact } from "./backlog-drain.ts";
import { collectFastProgress, type FastProgress } from "./fast-progress.ts";
import { collectReleasePath } from "./release-path-collect.ts";
import type { GhRunner } from "./release-path-collect.ts";
import type { ReleasePath } from "./release-path.ts";

export const REPO = process.env.ORCH_REPO ?? "tyrode-dev/myParcelle";
const HOME = homedir();
export const ORCH = process.env.ORCH_DIR ?? join(HOME, ".local/state/myparcelle/orchestration");
export const DEFAULT_OUT = join(ORCH, "proto");
export const TERN = join(HOME, ".local/share/tern/build/tern");
/** The Suivi ticket list; a ticket's own page is this URL plus `#<id>`. */
export const SUIVI_URL = process.env.ORCH_SUIVI_URL ?? "https://myparcelle.fr/admin/feedback";

export const STALE_PR_HOURS = 24;
export const STALE_ISSUE_HOURS = 24 * 7;
export const STALE_MANIFEST_HOURS = 12;
export const STALE_LANE_MINUTES = 30;
export const STALE_LANE_HOURS = STALE_LANE_MINUTES / 60;

// ---------------------------------------------------------------- types
export type State = "draft" | "ready" | "approved" | "changes" | "blocked" | "merged" | "open";
export interface Lane {
  id: string; name: string; tab: string | null; agent: string | null; label: string | null; owns: string;
  /** The manifest's `now:` line, when the lane wrote one. */
  now: string | null;
  doesNotOwn: string;
  session: ({ tab: string; paneId: number | null; title: string | null; live: boolean; working?: boolean; quietMs?: number; sessionKey?: string } & Workers) | null;
  manifestUpdatedAt: string | null; manifestAgeHours: number | null;
  handoffs: string[];
  counts: { prs: Record<string, number>; issues: Record<string, number>; prTotal: number; issueTotal: number };
}
export interface Item {
  kind: "pr" | "issue"; repo: string; number: number; title: string; lane: string; laneSource: "label" | "manifest" | "none"; state: State;
  stateSource: string; draft: boolean; url: string; updatedAt: string; ageHours: number;
  blocker: string | null; blockerKind: "item" | "freeze" | "ci-capacity" | "lane" | "other" | null;
  waitingOnOperator: boolean; heldBy: string[]; head: string | null;
  ci: "green" | "red" | "running" | "none" | null; mergeState: string | null; review: string | null;
  next: string | null; manifestLane: string | null;
  /** The manifest's `short:` phrase for this item, when the lane wrote one. */
  short: string | null;
}
export interface Dependency { from: string; to: string; reason: string; source: "parsed" | "inferred"; fromNumber: number; toNumber: number | null; toLane: string | null }
export interface Hold { by: string; what: string; until: string | null; source: "parsed" | "inferred"; affects: number[] | "all landings"; ref: string | null }
export interface Decision {
  id: string; lane: string; question: string; short: string | null; since: string | null;
  /** The first URL the bullet gives: for a flag, the Suivi ticket where he decides. */
  link: string | null;
  /** asked/flagged: the operator has it. replied: he answered and the lane owes the follow-up. The rest: not put to him yet. */
  status: "asked" | "flagged" | "replied" | "not-asked" | "not-due" | "delegated" | "unspecified";
  items: number[]; subjects: number[]; tickets: number[]; section: string; source: "parsed";
}
export interface Release {
  /** Structured lines of the RELEASE manifest; null where the lane wrote none. */
  declared: { state: string | null; pin: string | null; eta: string | null; blocker: string | null };
  /** Pins the manifest prose reports as failed, oldest first. */
  failedPins: { pin: string; why: string }[];
  freeze: boolean; freezeUntil: string | null;
  /** PRs allowed to land during the freeze: what the next pin waits for. */
  exempt: number[];
  /** Latest GitHub release (fact). */
  lastShipped: { name: string; at: string; url: string } | null;
}
export interface Promise_ { lane: string; text: string; done: boolean; items: number[] }
export interface Stale { item: string; reason: string; lane: string | null; ageHours: number | null; source: "parsed" | "inferred" }
export interface LiveAsk { id: string; paneId: number; sessionKey: string; lane: string | null; session: string; tab: string; title: string; since: string; question: string; tickets: number[]; more: number; url: string | null }
export interface PendingDeploy { id: number; sha: string; since: string; url: string; changelog: string | null }
export interface ReleaseRun { id: number; sha: string; date: string | null; status: "waiting" | "deploying" | "deployed" | "failed"; url: string; changelog: string | null; notes: string | null; dispatchedAt: string; approvedBy: string | null; approvedAt: string | null; deployedAt: string | null; failedJob: string | null; recordedAt: string | null }
export interface HeldSession { sessionKey: string; label: string; heldAt: string }
export interface OtherSession extends Workers { session: string; tab: string; paneId: number; working: boolean; quietMs: number | null; sessionKey: string }

export type BoardSection<T> =
  | { reported: false }
  | { reported: true; entries: T[]; skipped: number };
export interface BoardGoalEntry { goal: string; waitingOn: string | null; owner: string | null; since: string | null; steps?: string }
export interface BoardNeedsYouEntry { question: string; unblocks: string | null; asked: string | null }
export interface BoardReleaseStep { done: boolean; text: string; owner: string | null }
export interface BoardLaneEntry { lane: string; for: string | null; waitingOn: string | null; since: string | null }
export interface BoardTimelineEntry { at: string | null; event: string }
export interface BoardReport {
  reported: boolean;
  goals: BoardSection<BoardGoalEntry>;
  needsYou: BoardSection<BoardNeedsYouEntry>;
  release: BoardSection<BoardReleaseStep>;
  lanes: BoardSection<BoardLaneEntry>;
  timeline: BoardSection<BoardTimelineEntry>;
}

export interface Snapshot {
  generatedAt: string; repo: string;
  thresholds: { stalePrHours: number; staleIssueHours: number; staleManifestHours: number; staleLaneMinutes?: number };
  lanes: Lane[]; items: Item[]; dependencies: Dependency[]; holds: Hold[];
  operatorDecisions: Decision[]; liveAsks: LiveAsk[]; otherSessions: OtherSession[]; pendingDeploys: PendingDeploy[]; releaseRun: ReleaseRun | null; held: HeldSession[]; promises: Promise_[]; stale: Stale[]; release: Release;
  boardReport: BoardReport;
  releasePath: ReleasePath | null;
  releasePathError: string | null;
  /** The temporary backlog-drain tracker; absent once its time is over. */
  backlogDrain?: BacklogDrainFact | null;
  fastProgress?: FastProgress | null;
  notes: { sources: string; parsing: string; states: string };
}

// ---------------------------------------------------------------- helpers
/** Private terms (people named in manifest text) that must not reach a screen: one per line in DIR/redact.txt. */
function loadRedactions(): RegExp | null {
  const p = join(ORCH, "redact.txt");
  if (!existsSync(p)) return null;
  const terms = readFileSync(p, "utf8").split("\n").map((t) => t.trim()).filter(Boolean);
  return terms.length ? new RegExp(`\\b(${terms.map((t) => t.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")).join("|")})\\b`, "g") : null;
}
const REDACT = loadRedactions();
const clean = (s: string) => (REDACT ? s.replace(REDACT, "[name]") : s).replace(/\*\*/g, "").replace(/`/g, "").replace(/\s+/g, " ").trim();
const FS_PATH_RE = /(?:~\/|\/(?:home|Users|tmp|var|etc|nix|run|opt|srv|root|mnt|media)\/)[^\s"'<>|]*/g;
const cleanTernLabel = (s: string) => clean(s.replace(/\p{Co}/gu, "").replace(FS_PATH_RE, "[path]"));
/** Lane name -> id map as the charters spell them; set by parseCharters, used to spot a lane named in free text. */
let laneNameToId = new Map<string, string>();
function namedLane(s: string): string | null {
  if (!laneNameToId.size) return null;
  const pattern = [...laneNameToId.keys()].map((k) => k.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")).join("|");
  const m = new RegExp(`\\b(${pattern})\\b`).exec(s);
  return m ? laneNameToId.get(m[1]) ?? null : null;
}
const cap = (s: string, n = 260) => (s.length > n ? s.slice(0, n - 1).trimEnd() + "…" : s);
const nums = (s: string) => [...new Set([...s.matchAll(/#(\d{2,5})\b/g)].map((m) => +m[1]))];
const tickets = (s: string) => [...new Set([...s.matchAll(/n°\s*(\d{1,4})/g)].map((m) => +m[1]))];

// ---------------------------------------------------------------- Europe/Paris calendar helpers (DST-safe)
const PARIS_TZ = "Europe/Paris";
const PARIS_PARTS_FMT = new Intl.DateTimeFormat("en-US", {
  timeZone: PARIS_TZ,
  year: "numeric",
  month: "2-digit",
  day: "2-digit",
  hour: "2-digit",
  minute: "2-digit",
  second: "2-digit",
  hourCycle: "h23",
});

interface WallTime { year: number; month: number; day: number; hour: number; minute: number; second: number }

function parisParts(date: Date | number): WallTime {
  const parts = PARIS_PARTS_FMT.formatToParts(date);
  const get = (t: Intl.DateTimeFormatPartTypes) => Number(parts.find((p) => p.type === t)?.value ?? 0);
  let hour = get("hour");
  if (hour === 24) hour = 0;
  return { year: get("year"), month: get("month"), day: get("day"), hour, minute: get("minute"), second: get("second") };
}

function parisWallTimeToUtc(year: number, month: number, day: number, hour = 0, minute = 0, second = 0): Date {
  const guess = Date.UTC(year, month - 1, day, hour, minute, second);
  const offsetAt = (ms: number) => {
    const p = parisParts(ms);
    return Date.UTC(p.year, p.month - 1, p.day, p.hour, p.minute, p.second) - ms;
  };
  let utc = guess - offsetAt(guess);
  const refined = guess - offsetAt(utc);
  if (refined !== utc) utc = refined;
  return new Date(utc);
}

/** Exact UTC [startMs, endMs) bounds for the Europe/Paris calendar day containing `now`, handling DST midnights. */
export function parisDayBounds(now: Date | number): { dateKey: string; startMs: number; endMs: number } {
  const p = parisParts(now);
  const startMs = parisWallTimeToUtc(p.year, p.month, p.day, 0, 0, 0).getTime();
  const next = new Date(Date.UTC(p.year, p.month - 1, p.day + 1));
  const endMs = parisWallTimeToUtc(next.getUTCFullYear(), next.getUTCMonth() + 1, next.getUTCDate(), 0, 0, 0).getTime();
  return {
    dateKey: `${p.year}-${String(p.month).padStart(2, "0")}-${String(p.day).padStart(2, "0")}`,
    startMs,
    endMs,
  };
}

/** Format an ISO timestamp as `HH:MM` in Europe/Paris (DST-safe). */
export function formatParisClock(iso: string): string {
  const ms = Date.parse(iso);
  if (!Number.isFinite(ms)) return "";
  const p = parisParts(ms);
  return `${String(p.hour).padStart(2, "0")}:${String(p.minute).padStart(2, "0")}`;
}

const BOARD_UTC_FUTURE_TOLERANCE_MS = 5 * 60_000;

/** Convert `HH:MM UTC` to an ISO timestamp on `now`'s UTC day (or the previous UTC day if >5 min in the future). */
export function parseBoardUtcTime(raw: string, now: Date): string | null {
  const m = /^\s*(\d{1,2}):(\d{2})\s*UTC\s*$/i.exec(raw);
  if (!m) return null;
  const hour = Number(m[1]);
  const minute = Number(m[2]);
  if (hour < 0 || hour > 23 || minute < 0 || minute > 59) return null;
  let ms = Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), now.getUTCDate(), hour, minute, 0, 0);
  if (ms - now.getTime() > BOARD_UTC_FUTURE_TOLERANCE_MS) ms -= 24 * 60 * 60 * 1000;
  return new Date(ms).toISOString();
}

async function gh<T>(args: string[]): Promise<T> {
  // GraphQL has no repository in its URL. Route gh to the board's project, not the dashboard checkout.
  const p = Bun.spawn(["gh", ...args], { stdout: "pipe", stderr: "pipe", env: { ...process.env, GH_REPO: REPO } });
  const [out, err] = await Promise.all([new Response(p.stdout).text(), new Response(p.stderr).text()]);
  if ((await p.exited) !== 0) throw new Error(`gh ${args.slice(0, 3).join(" ")} failed: ${err.trim()}`);
  return JSON.parse(out) as T; // output of our own `--json` field list
}

function releasePathTimeoutMessage(timeoutMs: number): string {
  return `timed out after ${Number((timeoutMs / 1000).toFixed(3))}s`;
}

function formatReleasePathError(err: unknown): string {
  const raw = err instanceof Error ? err.message : String(err);
  const firstLine = raw.split(/\r?\n/, 1)[0] ?? "";
  const collapsed = firstLine.replace(/\s+/g, " ").trim();
  return cap(collapsed || "unknown error", 200);
}

/** Local gh runner bound to one deadline so hung children are killed when the budget expires. */
function makeDeadlineGhRunner(deadlineMs: number, timeoutMessage: string): GhRunner {
  return async (args: string[]) => {
    const remainingMs = deadlineMs - Date.now();
    if (remainingMs <= 0) throw new Error(timeoutMessage);
    const p = Bun.spawn(["gh", ...args], {
      stdout: "pipe",
      stderr: "pipe",
      timeout: Math.max(1, remainingMs),
    });
    const [out, err, code] = await Promise.all([
      new Response(p.stdout).text(),
      new Response(p.stderr).text(),
      p.exited,
    ]);
    if (p.signalCode === "SIGTERM" || p.signalCode === "SIGKILL") { // `p.killed` is also true after a normal exit when a timeout is set
      throw new Error(timeoutMessage);
    }
    if (code !== 0) {
      throw new Error(`gh ${args.slice(0, 3).join(" ")} failed: ${err.trim()}`);
    }
    return JSON.parse(out);
  };
}

/** Collect the GitHub-verified release path with a hard timeout; never throws. */
export async function releasePathFor(
  boardRelease: BoardSection<BoardReleaseStep>,
  lastShipped: Release["lastShipped"],
  run?: GhRunner,
  timeoutMs = 30_000,
): Promise<{ releasePath: ReleasePath | null; releasePathError: string | null }> {
  if (!boardRelease.reported) {
    return { releasePath: null, releasePathError: "### Release is not reported" };
  }
  const timeoutMessage = releasePathTimeoutMessage(timeoutMs);
  const runner = run ?? makeDeadlineGhRunner(Date.now() + timeoutMs, timeoutMessage);
  let timer: ReturnType<typeof setTimeout> | undefined;
  const timeoutPromise = new Promise<never>((_, reject) => {
    timer = setTimeout(() => reject(new Error(timeoutMessage)), timeoutMs);
  });
  try {
    const work = collectReleasePath(
      { repo: REPO, lastShipped, boardRelease: boardRelease.entries },
      runner,
    );
    work.catch(() => {});
    const releasePath = await Promise.race([work, timeoutPromise]);
    return { releasePath, releasePathError: null };
  } catch (err) {
    return { releasePath: null, releasePathError: formatReleasePathError(err) };
  } finally {
    if (timer !== undefined) clearTimeout(timer);
  }
}

interface WaitingRun { id: number; path: string; display_title: string; head_sha: string; created_at: string; updated_at: string; html_url: string; status: string; conclusion: string | null }
interface RelayRun { repo: string; id: number; path: string; title: string; sha: string; createdAt: string; updatedAt: string; url: string; event: string; status: string; conclusion: string | null }
interface RelaySnapshot { lastSuccessAt: string; repos: string[]; truncatedRuns?: string[]; runs: RelayRun[] }
interface Approval { state: string; user: { login: string }; submitted_at?: string | null }
interface RunJob { name: string; conclusion: string | null; started_at: string | null; completed_at: string | null }
const noteCache = new Map<string, { date: string | null; url: string | null; text: string | null }>();
const deploymentCache = new Map<number, { at: number; data: { environment: { name: string }; wait_timer_started_at: string | null }[] }>();
const approvalCache = new Map<number, { at: number; completed: boolean; data: Approval[] }>();
const jobsCache = new Map<number, RunJob[]>();
let recordedCache: { at: number; data: Record<string, string> } | null = null;
let fallbackAt = 0, fallbackRuns: WaitingRun[] | null = null, fallbackError: unknown;
let fallbackInflight: Promise<WaitingRun[]> | null = null;
let deployInflight: Promise<{ pendingDeploys: PendingDeploy[]; releaseRun: ReleaseRun | null }> | null = null;

/** The relay tracks workflow_dispatch runs locally; deploy.yml uses only that event. */
async function deployRuns(): Promise<WaitingRun[]> {
  const path = join(process.env.XDG_STATE_HOME ?? join(HOME, ".local/state"), "myparcelle/ci-status/status.json");
  if (existsSync(path)) {
    const relay = JSON.parse(readFileSync(path, "utf8")) as RelaySnapshot;
    if (Date.now() - Date.parse(relay.lastSuccessAt) < 120_000 && relay.repos.includes(REPO) && !relay.truncatedRuns?.includes(`${REPO} workflow_dispatch`)) {
      return relay.runs.filter((r) => r.repo === REPO && r.event === "workflow_dispatch" && r.path === ".github/workflows/deploy.yml")
        .map((r) => ({ id: r.id, path: r.path, display_title: r.title, head_sha: r.sha, created_at: r.createdAt, updated_at: r.updatedAt, html_url: r.url, status: r.status, conclusion: r.conclusion }));
    }
  }
  if (fallbackInflight) return fallbackInflight;
  if (Date.now() - fallbackAt < 60_000) {
    if (fallbackRuns) return fallbackRuns;
    throw fallbackError;
  }
  fallbackAt = Date.now();
  fallbackInflight = gh<{ workflow_runs: WaitingRun[] }>(["api", `repos/${REPO}/actions/workflows/deploy.yml/runs?per_page=100`])
    .then((r) => fallbackRuns = r.workflow_runs).catch((e) => { fallbackError = e; if (fallbackRuns) return fallbackRuns; throw e; })
    .finally(() => { fallbackInflight = null; });
  return fallbackInflight;
}

async function contents(path: string, ref?: string): Promise<string | null> {
  try {
    const file = await gh<{ content: string }>(["api", `repos/${REPO}/contents/${path}${ref ? `?ref=${ref}` : ""}`]);
    return Buffer.from(file.content, "base64").toString("utf8");
  } catch (e) { if (String(e).includes("HTTP 404")) return null; throw e; }
}

export function releaseStatus(): Promise<{ pendingDeploys: PendingDeploy[]; releaseRun: ReleaseRun | null }> {
  if (!deployInflight) deployInflight = collectReleaseStatus().finally(() => { deployInflight = null; });
  return deployInflight;
}

async function collectReleaseStatus(): Promise<{ pendingDeploys: PendingDeploy[]; releaseRun: ReleaseRun | null }> {
  const isCompletedRun = (r: WaitingRun) => r.status === "completed" || r.conclusion != null;
  const runs = (await deployRuns())
    .filter((r) => r.path.split("@")[0] === ".github/workflows/deploy.yml"
      && r.conclusion !== "cancelled" && r.conclusion !== "skipped")
    .sort((a, b) => Number(isCompletedRun(a)) - Number(isCompletedRun(b)) || b.created_at.localeCompare(a.created_at));
  const run = runs[0];
  if (!run) return { pendingDeploys: [], releaseRun: null };
  const completed = isCompletedRun(run);
  const sha = /^(?:deploy|rollback) ([0-9a-f]{40})$/i.exec(run.display_title)?.[1] ?? "";
  if (sha && !noteCache.has(sha)) {
    let files: { name: string }[];
    try { files = await gh<{ name: string }[]>(["api", `repos/${REPO}/contents/release-notes?ref=${sha}`]); }
    catch (e) { if (!String(e).includes("HTTP 404")) throw e; files = []; }
    const latest = files.map((f) => f.name).filter((n) => /^\d{4}-\d{2}-\d{2}\.md$/.test(n)).sort().at(-1);
    const raw = latest ? await contents(`release-notes/${latest}`, sha) : null;
    noteCache.set(sha, { date: latest?.slice(0, -3) ?? null, url: latest ? `https://github.com/${REPO}/blob/${sha}/release-notes/${latest}` : null, text: raw && REDACT ? raw.replace(REDACT, "[name]") : raw });
  }
  const note = noteCache.get(sha) ?? { date: null, url: null, text: null };
  let pending: { environment: { name: string }; wait_timer_started_at: string | null }[] | undefined;
  if (!completed && run.status === "waiting") {
    const cached = deploymentCache.get(run.id);
    if (!cached || Date.now() - cached.at >= 15_000) {
      const data = await gh<{ environment: { name: string }; wait_timer_started_at: string | null }[]>(["api", `repos/${REPO}/actions/runs/${run.id}/pending_deployments`]);
      deploymentCache.set(run.id, { at: Date.now(), data });
    }
    pending = deploymentCache.get(run.id)!.data;
  }
  const production = !completed && run.status === "waiting"
    ? pending?.find((p) => p.environment.name === "production")
    : undefined;
  const cachedApproval = approvalCache.get(run.id);
  if (!cachedApproval || (!cachedApproval.data.some((a) => a.state === "approved") && (completed ? !cachedApproval.completed : Date.now() - cachedApproval.at >= 60_000))) {
    approvalCache.set(run.id, { at: Date.now(), completed, data: await gh<Approval[]>(["api", `repos/${REPO}/actions/runs/${run.id}/approvals`]) });
  }
  const approval = approvalCache.get(run.id)!.data.find((a) => a.state === "approved");
  if (completed && !jobsCache.has(run.id)) {
    const jobs = await gh<{ jobs: RunJob[] }>(["api", `repos/${REPO}/actions/runs/${run.id}/jobs?per_page=100`]);
    jobsCache.set(run.id, jobs.jobs);
  }
  if (!recordedCache || Date.now() - recordedCache.at >= 300_000) {
    const raw = await contents("release-notes/released.json");
    recordedCache = { at: Date.now(), data: raw ? JSON.parse(raw) as Record<string, string> : {} };
  }
  const jobs = jobsCache.get(run.id) ?? [];
  const status: ReleaseRun["status"] = completed
    ? (run.conclusion === "success" ? "deployed" : "failed")
    : production ? "waiting" : "deploying";
  const releaseRun: ReleaseRun = {
    id: run.id, sha, date: note.date, status, url: run.html_url, changelog: note.url, notes: note.text,
    dispatchedAt: run.created_at, approvedBy: approval ? clean(approval.user.login) : null, approvedAt: approval?.submitted_at ?? null,
    deployedAt: status === "deployed" ? jobs.find((j) => j.name === "deploy")?.completed_at ?? run.updated_at : null,
    failedJob: status === "failed" ? jobs.find((j) => j.conclusion === "failure")?.name ?? null : null,
    recordedAt: note.date ? recordedCache.data[note.date] ?? null : null,
  };
  const pendingDeploys = !completed && production
    ? [{ id: run.id, sha, since: production.wait_timer_started_at ?? run.updated_at ?? run.created_at, url: run.html_url, changelog: note.url }]
    : [];
  return { pendingDeploys, releaseRun };
}

interface GhLabel { name: string }
interface GhCheck { conclusion?: string | null; status?: string | null; state?: string | null }
interface GhPr {
  number: number; title: string; labels: GhLabel[]; isDraft: boolean; reviewDecision: string; mergeStateStatus: string;
  updatedAt: string; url: string; headRefOid: string; statusCheckRollup: GhCheck[] | null;
}
interface GhIssue { number: number; title: string; labels: GhLabel[]; updatedAt: string; url: string }
interface GhMerged { number: number; title: string; labels: GhLabel[]; mergedAt: string | null; url: string; headRefOid: string }
interface GhRestPull { number: number; title: string; labels?: GhLabel[]; merged_at: string | null; updated_at: string; html_url: string; head?: { sha?: string | null } | null }
interface GhRelease { name: string; tagName: string; publishedAt: string }
interface TernBlock { id: number; title: string; browser: string; exited: unknown }
interface TernLs { sessions?: { name: string; tabs?: { name: string; blocks?: TernBlock[] }[] }[] }

const MERGED_PER_PAGE = 100;
const MAX_MERGED_PAGES = 10;

/** Bounded paginated list of PRs merged within [dayStartMs, dayEndMs), filtered strictly by mergedAt. */
async function fetchMergedPrsForDay(dayStartMs: number, dayEndMs: number): Promise<GhMerged[]> {
  const out: GhMerged[] = [];
  const seen = new Set<number>();
  for (let page = 1; page <= MAX_MERGED_PAGES; page++) {
    const batch = await gh<GhRestPull[]>([
      "api",
      `repos/${REPO}/pulls?state=closed&sort=updated&direction=desc&per_page=${MERGED_PER_PAGE}&page=${page}`,
    ]);
    for (const p of batch) {
      if (seen.has(p.number) || !p.merged_at) continue;
      const mergedMs = Date.parse(p.merged_at);
      if (!Number.isFinite(mergedMs) || mergedMs < dayStartMs || mergedMs >= dayEndMs) continue;
      seen.add(p.number);
      out.push({
        number: p.number,
        title: p.title,
        labels: p.labels ?? [],
        mergedAt: p.merged_at,
        url: p.html_url,
        headRefOid: p.head?.sha ?? "",
      });
    }
    const oldestUpdated = batch.at(-1)?.updated_at;
    if (batch.length < MERGED_PER_PAGE || (oldestUpdated && Date.parse(oldestUpdated) < dayStartMs)) break;
  }
  return out;
}

// ---------------------------------------------------------------- markdown parsing
interface Bullet { text: string; children: Bullet[] }
interface Section { title: string; lines: string[] }

function sections(text: string): Section[] {
  const out: Section[] = [];
  let cur: Section | null = null;
  for (const line of text.split("\n")) {
    const m = /^##\s+(.*)$/.exec(line);
    if (m) { cur = { title: m[1].trim(), lines: [] }; out.push(cur); } else if (cur) cur.lines.push(line);
  }
  return out;
}

/** Nested bullet tree from `- ` lines; continuation lines are appended to the previous bullet. */
function bullets(lines: string[]): Bullet[] {
  const roots: Bullet[] = [];
  const stack: { indent: number; b: Bullet }[] = [];
  for (const line of lines) {
    const m = /^(\s*)[-*]\s+(.*)$/.exec(line);
    if (m) {
      const indent = m[1].length;
      const b: Bullet = { text: m[2], children: [] };
      while (stack.length && stack[stack.length - 1].indent >= indent) stack.pop();
      if (stack.length) stack[stack.length - 1].b.children.push(b); else roots.push(b);
      stack.push({ indent, b });
    } else if (/^\s+\S/.test(line) && stack.length) {
      stack[stack.length - 1].b.text += " " + line.trim();
    } else if (/^\S/.test(line) && !/^\|/.test(line)) stack.length = 0;
  }
  return roots;
}

function tableRows(lines: string[]): string[] {
  const out: string[] = [];
  let header: string[] | null = null;
  for (const line of lines) {
    if (!/^\s*\|/.test(line)) { header = null; continue; }
    const cells = line.trim().replace(/^\||\|$/g, "").split("|").map((c) => c.trim());
    if (cells.every((c) => /^:?-{2,}:?$/.test(c))) continue;
    if (!header) { header = cells; continue; }
    out.push(cells.map((c, i) => (i === 0 ? c : `${header![i] ?? ""}: ${c}`)).join("\n"));
  }
  return out;
}

const flat = (b: Bullet): string => [b.text, ...b.children.map(flat)].join("\n");

// ---------------------------------------------------------------- charters
function parseCharters(): Lane[] {
  const lines = readFileSync(join(ORCH, "CHARTERS.md"), "utf8").split("\n").filter((l) => /^\|/.test(l));
  const lanes: Lane[] = [];
  for (const l of lines.slice(2)) {
    const c = l.trim().replace(/^\||\|$/g, "").split("|").map((x) => x.trim());
    if (c.length < 5) continue;
    const m = /^(\S+)(?:\s+\(([^)]*)\))?/.exec(c[0])!;
    const label = /lane:(\w+)/.exec(c[2])?.[1] ?? null;
    const id = label ?? m[1].toLowerCase();
    const agent = /agent:\/\/\d+/.exec(c[1])?.[0] ?? null;
    lanes.push({
      id, name: m[1], tab: m[2]?.replace(/ tab$/, "") ?? null, agent, label: label ? `lane:${label}` : null,
      owns: clean(c[3]), doesNotOwn: clean(c[4]), now: null, session: null, manifestUpdatedAt: null, manifestAgeHours: null, handoffs: [],
      counts: { prs: {}, issues: {}, prTotal: 0, issueTotal: 0 },
    });
  }
  laneNameToId = new Map(lanes.map((l) => [l.name, l.id]));
  return lanes;
}

// ---------------------------------------------------------------- tern
interface TernPane { pane: number; title: string; omp_session_file?: string; working?: boolean; quiet_ms?: number; workers?: Workers; key?: string }
interface TernInspect extends TernLs {
  panes: TernPane[];
}

const TARGET_TERN_SESSION = REPO.split("/")[1] ?? REPO;
const normalizeTernName = (s: string) => s.replace(/\p{Co}/gu, "").trim().toLowerCase();
const isTargetSession = (name: string) => normalizeTernName(name) === normalizeTernName(TARGET_TERN_SESSION);
const isOmpPane = (p: TernPane | undefined): p is TernPane & { omp_session_file: string } =>
  typeof p?.omp_session_file === "string" && p.omp_session_file.trim().length > 0;

function pickTabOmpPane(
  tab: { blocks?: TernBlock[] },
  paneById: Map<number, TernPane>,
  liveOnly = false,
): { block: TernBlock; pane: TernPane & { omp_session_file: string } } | null {
  const candidates = (tab.blocks ?? [])
    .filter((b) => !b.browser && (!liveOnly || b.exited == null))
    .map((b) => ({ block: b, pane: paneById.get(b.id) }))
    .filter((x): x is { block: TernBlock; pane: TernPane & { omp_session_file: string } } => isOmpPane(x.pane));
  if (!candidates.length) return null;
  return candidates.find((x) => x.block.exited == null && x.pane.working)
    ?? candidates.find((x) => x.block.exited == null)
    ?? candidates[0];
}

async function inspectTern(): Promise<TernInspect | null> {
  if (!existsSync(TERN)) return null;
  try {
    const p = Bun.spawn([TERN, "inspect", "--json"], { stdout: "pipe", stderr: "ignore" });
    const output = await new Response(p.stdout).text();
    if (await p.exited !== 0) return null;
    const inspect = JSON.parse(output) as TernInspect;
    const workers = readWorkers();
    for (const pane of inspect.panes ?? []) {
      if (!isOmpPane(pane)) continue;
      pane.key = sessionKey(pane.omp_session_file);
      pane.workers = workers[pane.key];
    }
    return inspect;
  } catch { return null; }
}

/** Resolve each charter lane to its actual OMP pane in the target Tern session (no shell/browser or unrelated-session fallback). */
function resolveLaneSessions(lanes: Lane[], inspect: TernInspect): void {
  const paneById = new Map((inspect.panes ?? []).map((p) => [p.pane, p]));
  const targetSess = (inspect.sessions ?? []).find((s) => isTargetSession(s.name));
  for (const lane of lanes) {
    if (!lane.tab || !targetSess) { lane.session = null; continue; }
    const wantTab = normalizeTernName(lane.tab);
    const tab = (targetSess.tabs ?? []).find((t) => normalizeTernName(t.name) === wantTab);
    if (!tab) { lane.session = null; continue; }
    const chosen = pickTabOmpPane(tab, paneById, false);
    if (!chosen) {
      lane.session = { tab: tab.name, paneId: null, title: null, live: false };
      continue;
    }
    lane.session = {
      tab: tab.name,
      paneId: chosen.block.id,
      title: cleanTernLabel(chosen.pane.title || chosen.block.title || "") || null,
      live: chosen.block.exited == null,
      sessionKey: chosen.block.exited == null ? chosen.pane.key : undefined,
      ...(chosen.block.exited == null ? chosen.pane.workers : undefined),
      working: chosen.pane.working,
      quietMs: chosen.pane.quiet_ms,
    };
  }
}

/** List all live OMP Tern tabs NOT belonging to a charter lane (excluding shell/browser panes; no file paths). */
function collectOtherSessions(lanes: Lane[], inspect: TernInspect): OtherSession[] {
  const paneById = new Map((inspect.panes ?? []).map((p) => [p.pane, p]));
  const charterTabs = new Set(
    lanes.map((l) => l.tab).filter((t): t is string => Boolean(t)).map(normalizeTernName),
  );
  const out: OtherSession[] = [];
  for (const sess of inspect.sessions ?? []) {
    const inTarget = isTargetSession(sess.name);
    for (const tab of sess.tabs ?? []) {
      if (inTarget && charterTabs.has(normalizeTernName(tab.name))) continue;
      const chosen = pickTabOmpPane(tab, paneById, true);
      if (!chosen) continue;
      const quietMs = typeof chosen.pane.quiet_ms === "number" && Number.isFinite(chosen.pane.quiet_ms)
        ? chosen.pane.quiet_ms
        : null;
      out.push({
        session: cleanTernLabel(sess.name),
        tab: cleanTernLabel(tab.name),
        paneId: chosen.block.id,
        working: Boolean(chosen.pane.working),
        quietMs,
        sessionKey: chosen.pane.key!,
        ...chosen.pane.workers,
      });
    }
  }
  return out;
}

/** Read a bounded tail, discarding the potentially partial first JSONL record. */
function sessionTail(path: string): string {
  const fd = openSync(path, "r");
  try {
    const size = statSync(path).size, start = Math.max(0, size - 4 * 1024 * 1024);
    const buffer = Buffer.alloc(size - start);
    const length = readSync(fd, buffer, 0, buffer.length, start);
    const text = buffer.toString("utf8", 0, length);
    return start ? text.slice(text.indexOf("\n") + 1) : text;
  } finally { closeSync(fd); }
}

const DISCLAIMER_RE = /^(?:this\s+(?:does\s+not|doesn['’]t|is\s+not|isn['’]t)\b|note(?:\s*:|$))/i;
const GENERIC_WH_QUESTION_RE = /^(?:who|what|which|how)\b.{0,23}\?$/i;
const DEPLOY_APPROVAL_RE = /\b(?:release|deploy(?:ment)?)\b.*\b(?:approval|approve)\b/i;

function splitSentences(text: string): string[] {
  return text.split(/(?<=[.!?])\s+/).map((s) => s.trim()).filter(Boolean);
}

function firstQuestion(sentences: string[]): string | undefined {
  const q = sentences.find((s) => s.includes("?"));
  return q ? q.slice(0, q.indexOf("?") + 1) : undefined;
}

/** Pick the best non-disclaimer question or sentence from extracted candidates. */
export function pickQuestionText(candidates: string[]): string {
  if (!candidates.length) return "Question in Tern";
  const entries = candidates.map((raw) => {
    const all = splitSentences(raw);
    const nonDisclaimer = all.filter((s) => !DISCLAIMER_RE.test(s));
    return { all, nonDisclaimer };
  });
  const usable = entries.filter((e) => e.nonDisclaimer.length > 0);
  const pool = usable.length
    ? usable.map((e) => e.nonDisclaimer)
    : entries.map((e) => e.all).filter((a) => a.length > 0);
  if (!pool.length) return "Question in Tern";

  const picked = pool.map((sentences) => firstQuestion(sentences) ?? sentences[0]);
  const directQuestions = picked.filter((s) => s.endsWith("?") && !GENERIC_WH_QUESTION_RE.test(s));
  const chosen =
    directQuestions.find((s) => DEPLOY_APPROVAL_RE.test(s))
    ?? directQuestions[0]
    ?? picked.find((s) => DEPLOY_APPROVAL_RE.test(s))
    ?? picked[0];
  return cap(chosen, 200);
}

/** Prefer a direct question over generic headings and numeric emphasis. */
export async function questionText(html: string): Promise<string> {
  const candidates: string[] = [];
  for (const selector of ["h1, h2, h3, h4", "legend", "p", "card"]) {
    let active = false, text = "";
    const rewriter = new HTMLRewriter().on(selector, {
      element(element) {
        if (active) return;
        active = true;
        text = "";
        element.onEndTag(() => {
          active = false;
          const value = clean(text).replace(/^\s*\d+[.)]\s*/, "").replace(/:\s*$/, "").trim();
          if (value && !/^[\d\W_]+$/.test(value) && !/^(?:question|questions|decision|approval|details?)$/i.test(value)) candidates.push(value);
        });
      },
      text(chunk) { if (active) text += chunk.text; },
    });
    await rewriter.transform(new Response(html)).text();
  }
  return pickQuestionText(candidates);
}

function questionMore(html: string): number {
  const groups = (html.match(/<(?:fieldset|card)\b/gi) ?? []).length;
  const outside = html.replace(/<fieldset\b[\s\S]*?<\/fieldset\s*>/gi, "");
  const controls = (outside.match(/<input\b[^>]*type\s*=\s*["']?checkbox\b/gi) ?? []).length
    + (outside.match(/<(?:select|textarea)\b/gi) ?? []).length;
  return Math.max(0, groups + controls - 1);
}

async function questionUrl(html: string): Promise<string | null> {
  const urls: string[] = [];
  const rewriter = new HTMLRewriter().on("a[href]", { element(el) {
    const href = el.getAttribute("href");
    if (href?.startsWith("https://")) urls.push(href);
  } });
  await rewriter.transform(new Response(html)).text();
  const run = urls.find((u) => /^https:\/\/github\.com\/[\w.-]+\/[\w.-]+\/actions\/runs\/\d+\/?$/i.test(u));
  return run ?? urls.find((u) => u.startsWith(`${SUIVI_URL}#`) && /^[\da-f-]+$/i.test(u.slice(SUIVI_URL.length + 1))) ?? null;
}

async function pendingAsksFromInspect(lanes: Lane[], inspect: TernInspect): Promise<LiveAsk[]> {
  resolveLaneSessions(lanes, inspect);
  const results: LiveAsk[] = [];
  for (const pane of inspect.panes ?? []) {
    if (!isOmpPane(pane)) continue;
    const location = (inspect.sessions ?? []).flatMap((session) => (session.tabs ?? []).map((tab) => ({ session, tab })))
      .find(({ tab }) => tab.blocks?.some((block) => !block.browser && block.exited == null && block.id === pane.pane));
    if (!location) continue;
    let tail: string;
    try { tail = sessionTail(pane.omp_session_file); } catch { continue; }
    const calls = new Map<string, { html: string; since: string }>();
    const answered = new Set<string>();
    for (const line of tail.split("\n")) {
      let entry: { type?: string; timestamp?: string; message?: { role?: string; toolCallId?: string; content?: { type?: string; name?: string; id?: string; arguments?: { html?: string } }[] } };
      try { entry = JSON.parse(line); } catch { continue; }
      if (entry.type !== "message" || !entry.message) continue;
      if (entry.message.role === "toolResult" && entry.message.toolCallId) answered.add(entry.message.toolCallId);
      if (entry.message.role === "assistant" && Array.isArray(entry.message.content)) {
        for (const item of entry.message.content) if (item.type === "toolCall" && item.name === "ask" && item.id && entry.timestamp)
          calls.set(item.id, { html: item.arguments?.html ?? "", since: entry.timestamp });
      }
    }
    const lane = lanes.find(
      (l) => l.session?.paneId === pane.pane
        || (isTargetSession(location.session.name) && l.tab && normalizeTernName(l.tab) === normalizeTernName(location.tab.name)),
    );
    for (const [id, call] of calls) if (!answered.has(id)) results.push({
      id, paneId: pane.pane, sessionKey: sessionKey(pane.omp_session_file), lane: lane?.id ?? null,
      session: clean(location.session.name.replace(/\p{Co}/gu, "")),
      tab: clean(location.tab.name.replace(/\p{Co}/gu, "")),
      title: clean((pane.title ?? "").replace(/\p{Co}/gu, "")),
      since: call.since, question: await questionText(call.html), tickets: tickets(call.html), more: questionMore(call.html), url: await questionUrl(call.html),
    });
  }
  return results;
}

export async function pendingAsks(lanes: Lane[]): Promise<{ liveAsks: LiveAsk[]; otherSessions: OtherSession[] }> {
  const inspect = await inspectTern();
  if (!inspect) throw new Error("Tern inspection failed");
  const liveAsks = await pendingAsksFromInspect(lanes, inspect);
  return { liveAsks, otherSessions: collectOtherSessions(lanes, inspect) };
}

// ---------------------------------------------------------------- manifests
interface Block { lane: string; number: number; kind: "pr" | "issue"; text: string }
/** `head` is the text above the first `##`: where the structured lines live. */
interface Manifest { lane: string; mtime: Date; secs: Section[]; text: string; head: string }

const HISTORICAL_SECTION = /^(?:history|historical|past|previous|archive|completed|done|resolved|shipped|landed|merged|changelog|log|recent(?:ly)?\s+(?:merged|landed|shipped|closed|completed)|earlier|not mine)\b/i;
const FREEZE_LIFTED = /\b(?:no\s+(?:active\s+)?(?:landing\s+)?freeze|freeze\s+(?:is\s+|was\s+|has\s+been\s+)?(?:lifted|ended|over|off|cleared|inactive|removed|finished|done)|lifted\s+(?:the\s+)?(?:landing\s+)?freeze|unfrozen|out\s+of\s+freeze|post-freeze)\b/i;
const FREEZE_PAST = /\b(?:was|were|had|previous|prior|old|earlier|last|yesterday(?:'s)?|historical)\s+(?:a\s+)?(?:landing\s+)?freeze\b|\bfreeze\s+(?:was|had|ended|lifted)\b/i;
const FREEZE_ACTIVE_LINE = /\b(?:landing\s+freeze\s+(?:is\s+)?(?:active|in\s+effect|on|holds|applies|remains)|(?:currently\s+)?(?:under|in)\s+(?:a\s+)?landing\s+freeze|freeze\s*(?::|—|-)\s*(?:active|on|yes|true|nothing\s+lands|in\s+effect)|nothing\s+lands\s+(?:until|except)|all\s+landings\s+(?:are\s+)?(?:frozen|held))\b/i;
const PAST_OR_RESOLVED_CLAUSE = /\b(?:was|were|had\s+been|previously|formerly|used\s+to\s+be|no\s+longer|not|never)\s+(?:blocked|held|waiting|frozen|depending)\b|\b(?:unblocked|blockers?\s+(?:cleared|resolved|lifted|gone)|already\s+(?:landed|merged|closed|resolved|done|fixed|shipped))\b/i;
const NON_BLOCKING_STATUS = /^(?:(?:still|currently|just|only)\s+)?(?:(?:waiting|awaiting)\s+(?:for|on|to)\s+)?(?:(?:(?:[a-z0-9_-]+\s+)?(?:re-?)?review|approval|reviewer|merge\s+queue|landing\s+queue|the\s+queue|queue|auto-?merge|merge|land|green\s+ci|ci(?:\s+(?:checks?|runs?|green|to\s+pass))?|checks?(?:\s+(?:to\s+pass|running|pending))?|tests?(?:\s+to\s+pass)?|build|rebase)|(?:in|under|ready\s+for|needs?|pending|addressing)\s+(?:(?:re-?)?review|approval|merge\s+queue|landing\s+queue|the\s+queue|queue|draft|ci|checks?)|(?:draft|wip|work\s+in\s+progress|not\s+ready(?:\s+for\s+review)?|changes\s+requested|approved|ready\s+to\s+(?:merge|land)|queued(?:\s+(?:for|to)\s+(?:merge|land))?|ci\s+(?:running|pending|in\s+progress)|checks?\s+(?:running|pending)))(?:[\s.,;()]*)$/i;
const INCIDENTAL_REF = /\b(?:fixes|fixed|fix|closes|closed|close|resolves|resolved|for|refs?|references?|tracks?|tracking|see|from|per|re|via|implements?|implementing|addresses?|addressing|related(?:\s+to)?|follow-?up(?:\s+(?:to|from))?|part\s+of|replaces?|supersedes?|split\s+from|extracted\s+from|updates?|comment(?:\s+on)?|mentions?|linked(?:\s+to)?|was|were|formerly|previously)\s+(?:issue\s+|pr\s+|ticket\s+)?#\d{2,5}\b/gi;
const PAST_REF = /#\d{2,5}\s+(?:is\s+)?(?:already\s+)?(?:landed|merged|closed|shipped|done|resolved|completed)\b/gi;
const EXPLICIT_DEP_TRIGGER = /\b(?:blocked\s+(?:on|by|until)|held\s+(?:on|by|until)|waiting\s+(?:for|on)|depends?\s+on|lands?\s+after|merges?\s+after|rebase\s+(?:on|onto|after)|stacked\s+on|queued\s+behind|behind|requires?|needs?)\s+(?:pr\s+|issue\s+)?((?:#\d{2,5})(?:\s*(?:,|\/|&|\+|\band\b)\s*(?:pr\s+|issue\s+)?#\d{2,5})*)/gi;

/** A structured `key: value` line of the head; a leading bullet or bold marks around the key are tolerated. */
const headLine = (m: Manifest, key: string) => { const v = new RegExp(`^\\s*(?:[-*]\\s+)?\\**${key}\\**\\s*:\\**\\s*(.+)$`, "im").exec(m.head)?.[1]; return v ? clean(v) : null; };

function activeManifestLines(m: Manifest): string[] {
  return [
    ...m.head.split("\n"),
    ...m.secs.filter((s) => !HISTORICAL_SECTION.test(s.title)).flatMap((s) => s.lines),
  ].filter((l) => l.trim() && !/^\s*[-*]?\s*~~.*~~\s*$/.test(l));
}

function readManifests(): Manifest[] {
  const dir = join(ORCH, "manifests");
  return readdirSync(dir).filter((f) => f.endsWith(".md")).map((f) => {
    const p = join(dir, f);
    const text = readFileSync(p, "utf8");
    return { lane: f.replace(/\.md$/, "").toLowerCase(), mtime: statSync(p).mtime, secs: sections(text), text, head: text.split(/^##\s/m)[0] };
  });
}

function itemBlocks(m: Manifest): Block[] {
  const out: Block[] = [];
  for (const s of m.secs.filter((s) => /^open (prs|pull|issues)/i.test(s.title))) {
    const kind: Block["kind"] = /^open issues/i.test(s.title) ? "issue" : "pr";
    for (const b of bullets(s.lines)) {
      const n = /^\**#(\d{2,5})\b/.exec(b.text);
      if (n) out.push({ lane: m.lane, number: +n[1], kind, text: flat(b) });
    }
    for (const r of tableRows(s.lines)) {
      const n = /^\**#(\d{2,5})\b/.exec(r);
      if (n) out.push({ lane: m.lane, number: +n[1], kind, text: r });
    }
  }
  return out;
}

function pickBlocker(text: string, freezeActive: boolean): string | null {
  let raw: string | null = null;
  const field = /\bblockers?:\s*([^\n|—]+)/i.exec(text)?.[1];
  if (field) {
    const trimmed = clean(field.split(/\b(?:Next(?: step)?|Short|State):/i)[0]).replace(/[.\s]+$/, "");
    if (!trimmed || /^(?:none|n\/a|nil|[-—]|no\s+blockers?|not\s+blocked|unblocked|cleared|resolved|lifted)\b/i.test(trimmed)) return null;
    const liveClauses = trimmed.split(/[;]|(?:\.\s+)/).map((c) => c.trim()).filter((c) => c && !PAST_OR_RESOLVED_CLAUSE.test(c));
    if (!liveClauses.length) return null;
    raw = liveClauses.join("; ");
  } else {
    const body = text.split(/\b(?:Next(?: step)?|Short):/i)[0];
    for (const rawClause of body.split(/[;\n|]|(?:\.\s+)|(?:\s+[—–]\s+)/)) {
      const clause = clean(rawClause).replace(/[.\s]+$/, "");
      if (!clause || PAST_OR_RESOLVED_CLAUSE.test(clause)) continue;
      let candidate: string | null = null;
      const m = /\b(held\s+(?:on|by|until)\s+[^.\n;—|]+|blocked\s+(?:on|until|by)\s+[^.\n;—|]+|depends?\s+on\s+[^.\n;—|]+|waiting\s+(?:for|on)\s+[^.\n;—|]+)/i.exec(clause);
      if (m) {
        const prefix = clause.slice(Math.max(0, (m.index ?? 0) - 24), m.index ?? 0);
        if (!/\b(?:not|no\s+longer|was|were|previously|formerly|un)\s*$/i.test(prefix)) candidate = m[1];
      } else {
        const b = /\bBLOCKED\b[.,:]?\s*([^\n]*)/.exec(clause);
        if (b?.[1] && !/\b(?:NOT|NO\s+LONGER|WAS|WERE)\s+BLOCKED\b/i.test(clause)) candidate = b[1];
      }
      if (!candidate) continue;
      candidate = clean(candidate).replace(/[.\s]+$/, "");
      if (!candidate || /^(?:none|n\/a|nil|[-—]|no\s+blockers?|not\s+blocked|unblocked|cleared|resolved|lifted)\b/i.test(candidate)) continue;
      const cKind = blockerKind(candidate);
      if (cKind === "freeze" && !freezeActive) continue;
      if (cKind !== "freeze" && cKind !== "ci-capacity" && NON_BLOCKING_STATUS.test(candidate)) continue;
      raw = candidate;
      break;
    }
  }
  if (!raw) return null;
  raw = clean(raw).replace(/[.\s]+$/, "");
  if (!raw || /^(?:none|n\/a|nil|[-—]|no\s+blockers?|not\s+blocked|unblocked|cleared|resolved|lifted)\b/i.test(raw)) return null;
  const kind = blockerKind(raw);
  if (kind === "freeze") return freezeActive ? cap(raw) : null;
  if (kind === "ci-capacity") return cap(raw);
  if (NON_BLOCKING_STATUS.test(raw)) return null;
  return cap(raw);
}

function blockerKind(b: string): Item["blockerKind"] {
  if (/\bfreeze\b/i.test(b) && !FREEZE_LIFTED.test(b) && !FREEZE_PAST.test(b)) return "freeze";
  if (/ci slot|slots? held|waiting for .*slot|ci capacity|hosted overflow|release qualification/i.test(b)) return "ci-capacity";
  if (/#\d{2,5}/.test(b)) return "item";
  if (namedLane(b) || /\b(RO|dispatch|qualification)\b/.test(b)) return "lane";
  return "other";
}

function extractDepNumbers(text: string, viaBlocker: boolean, selfNumber: number): number[] {
  const out = new Set<number>();
  for (const rawClause of text.split(/[;\n]|(?:\.\s+)|(?:\s+[—–]\s+)/)) {
    const clause = rawClause.trim();
    if (!clause || PAST_OR_RESOLVED_CLAUSE.test(clause)) continue;
    const cleaned = clause
      .replace(/\((?:[^()]*\b(?:see|for|from|fixes|closes|refs?|re|per|formerly|was|merged|landed|already)\b[^()]*)\)/gi, " ")
      .replace(INCIDENTAL_REF, " ")
      .replace(PAST_REF, " ");
    let matched = false;
    for (const m of cleaned.matchAll(EXPLICIT_DEP_TRIGGER)) {
      const prefix = cleaned.slice(Math.max(0, (m.index ?? 0) - 24), m.index ?? 0);
      if (/\b(?:not|no\s+longer|was|were|previously|formerly|un)\s*$/i.test(prefix)) continue;
      matched = true;
      for (const n of nums(m[1])) if (n !== selfNumber) out.add(n);
    }
    if (viaBlocker && !matched) {
      const lead = /^(?:pr\s+|issue\s+)?((?:#\d{2,5})(?:\s*(?:,|\/|&|\+|\band\b)\s*(?:pr\s+|issue\s+)?#\d{2,5})*)/i.exec(cleaned);
      if (lead) for (const n of nums(lead[1])) if (n !== selfNumber) out.add(n);
    }
  }
  return [...out];
}

function liveNamedLane(text: string, selfLane: string, skipNumberedClauses = false): string | null {
  for (const rawClause of text.split(/[;\n]|(?:\.\s+)|(?:\s+[—–]\s+)/)) {
    const clause = rawClause.trim();
    if (!clause || PAST_OR_RESOLVED_CLAUSE.test(clause) || NON_BLOCKING_STATUS.test(clause)) continue;
    if (skipNumberedClauses && /#\d{2,5}/.test(clause)) continue;
    const lane = namedLane(clause) ?? (/\b(?:dispatch|qualification|RO)\b/.test(clause) ? "release" : null);
    if (lane && lane !== selfLane) return lane;
  }
  return null;
}

function pickNext(text: string): string | null {
  const m = /Next(?: step)?:\s*([^\n]*?)(?=\s+Blockers?:|\n|$)/i.exec(text);
  return m ? cap(clean(m[1]).replace(/[.\s]+$/, ""), 220) : null;
}

function pickShort(text: string): string | null {
  const m = /\bshort:\s*([^.\n|—]+)/i.exec(text);
  return m ? clean(m[1]) : null;
}

function manifestState(text: string, head: string | null): { state: Item["state"] | null; draft: boolean | null; reason: string } {
  const head1 = text.split("\n")[0];
  const draft = /\bdraft\b/i.test(head1 + " " + (/State:\s*([^\n]*)/i.exec(text)?.[1] ?? "")) ? true : /\bready\b/i.test(head1) ? false : null;
  const ch = /(?:changes requested|request changes)(?:[^.\n]{0,20}?\bat\s+([0-9a-f]{7,40}))?/i.exec(text);
  let state: Item["state"] | null = null;
  let reason = "";
  if (ch) {
    const sha = ch[1];
    const stale = sha && head && !head.startsWith(sha.slice(0, 7)) && !sha.startsWith(head.slice(0, 7));
    if (!stale) { state = "changes"; reason = "manifest: changes requested"; }
  }
  if (!state && /\bapproved\b|approve at/i.test(head1 + " " + (/State:\s*([^\n]*)/i.exec(text)?.[1] ?? ""))) { state = "approved"; reason = "manifest: approved"; }
  return { state, draft, reason };
}

// ---------------------------------------------------------------- operator decisions, promises, holds
const MONTHS: Record<string, number> = { jan: 1, feb: 2, mar: 3, apr: 4, may: 5, jun: 6, jul: 7, aug: 8, sep: 9, oct: 10, nov: 11, dec: 12 };
function parseSince(s: string, now: Date): string | null {
  const m = /(?:(\d{1,2})\s+(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[a-z]*[^0-9]{0,14})?~?(\d{1,2}):(\d{2})\s*Paris/i.exec(s);
  if (!m) return null;
  const p = parisParts(now);
  const month = m[2] ? MONTHS[m[2].toLowerCase().slice(0, 3)] : p.month;
  const day = m[1] ? +m[1] : p.day;
  let year = p.year;
  if (m[2] && month > p.month + 6) year -= 1;
  let d = parisWallTimeToUtc(year, month, day, +m[3], +m[4], 0);
  if (!m[1] && d > now) {
    const prev = new Date(Date.UTC(p.year, p.month - 1, p.day - 1));
    d = parisWallTimeToUtc(prev.getUTCFullYear(), prev.getUTCMonth() + 1, prev.getUTCDate(), +m[3], +m[4], 0);
  }
  return d.toISOString();
}

function parseDecisions(m: Manifest, now: Date): Decision[] {
  const out: Decision[] = [];
  for (const s of m.secs.filter((s) => /^(decisions waiting on the operator|needs operator)/i.test(s.title))) {
    const section = /needs/i.test(s.title) ? "needs-operator" : "decisions-waiting";
    for (const b of bullets(s.lines)) {
      const t = clean(b.text);
      if (/^(?:none|decided|answered)\b/i.test(t) || /other than the operator|^Handled by/i.test(t)) continue;
      const hint = (x: string): Decision["status"] =>
        /\bnot due\b/i.test(x) ? "not-due" : /not (?:yet )?asked/i.test(x) ? "not-asked"
        : /\b(?:operator|he) (?:chose|answered|said|leans|wants)\b/i.test(x) ? "replied" : /Recorded as .* flags|flagged/i.test(x) ? "flagged"
        : /\bRO owns\b/.test(x) ? "delegated" : /\basked\b/i.test(x) ? "asked" : "unspecified";
      const kids = b.children.filter((c) => !/other than the operator|^Handled by/i.test(c.text));
      const entries = kids.length ? kids.map((c) => ({ txt: flat(c), st: hint(flat(c)) === "unspecified" ? hint(t) : hint(flat(c)) })) : [{ txt: b.text + (b.children.length ? "" : ""), st: hint(b.text) }];
      for (const e of entries) {
        const q = clean(e.txt);
        const subjects = nums(q.split(":")[0]).length ? nums(q.split(":")[0]) : nums(q).slice(0, 1);
        const key = subjects.length ? `#${subjects[0]}` : tickets(q).length ? `n${tickets(q)[0]}` : q.toLowerCase().replace(/[^a-z0-9]+/g, "-").slice(0, 24);
        const link = /https?:\/\/[^\s)>\]]+/.exec(q)?.[0].replace(/[.,;:!?]+$/, "") ?? null;
        // A Suivi ticket is a reference; it does not establish a live question.
        const status = e.st === "unspecified" && section === "decisions-waiting" && link?.startsWith(SUIVI_URL) ? "flagged" : e.st;
        out.push({
          id: `${m.lane}:${key}`, lane: m.lane, question: cap(q.replace(/\bshort:\s*[^.\n|—]+[.|—]?\s*/i, ""), 420), short: pickShort(q),
          since: parseSince(q, now), link, status, items: nums(q), subjects, tickets: tickets(q), section, source: "parsed",
        });
      }
    }
  }
  // An entry that only points back ("n° 12 (see above)") is the earlier entry; any other repeat of a key gets its own id.
  const seen = new Map<string, number>();
  return out.filter((d) => {
    const n = seen.get(d.id) ?? 0;
    if (n && /\b(?:see|as|same as) above\b/i.test(d.question)) return false;
    seen.set(d.id, n + 1);
    if (n) d.id += `-${n + 1}`;
    return true;
  });
}

function parsePromises(m: Manifest): Promise_[] {
  const out: Promise_[] = [];
  for (const s of m.secs.filter((s) => /^promises to the operator/i.test(s.title))) {
    for (const b of bullets(s.lines)) {
      const t = clean(flat(b));
      if (/^none\b/i.test(t)) continue;
      out.push({ lane: m.lane, text: cap(t, 360), done: /\bdone\b|\blive\b/i.test(t.slice(0, 120)) && /\bdone\b/i.test(t), items: nums(t) });
    }
  }
  return out;
}

function isFreezeActive(ms: Manifest[]): boolean {
  const rel = ms.find((m) => m.lane === "release");
  if (!rel) return false;
  const declared = headLine(rel, "release")?.toLowerCase().replace(/[^a-z]+/g, " ").trim();
  if (declared) {
    if (declared.startsWith("frozen") || declared.startsWith("freeze")) return true;
    if (/^(?:shipped|lifted|open|clear|unfrozen|none|normal)\b/.test(declared)) return false;
  }
  const freezeHead = headLine(rel, "freeze")?.toLowerCase().trim();
  if (freezeHead) {
    if (/^(?:no|none|off|false|lifted|ended|cleared|inactive)\b/.test(freezeHead)) return false;
    if (/^(?:yes|on|true|active|frozen)\b/.test(freezeHead)) return true;
  }
  const activeLines = activeManifestLines(rel).map(clean).filter(Boolean);
  if (activeLines.some((l) => FREEZE_LIFTED.test(l))) return false;
  return activeLines.some((l) => FREEZE_ACTIVE_LINE.test(l) && !FREEZE_PAST.test(l));
}

function parseHolds(ms: Manifest[], freezeActive: boolean, exempt: number[], mergedNumbers: Set<number>): Hold[] {
  const holds: Hold[] = [];
  if (freezeActive) {
    // Landing freeze (owned by RELEASE, acknowledged by other lanes).
    const freezeLines: { lane: string; line: string }[] = [];
    for (const m of ms) {
      for (const l of activeManifestLines(m)) {
        const c = clean(l);
        if (/\bfreeze\b/i.test(c) && !FREEZE_LIFTED.test(c) && !FREEZE_PAST.test(c)) freezeLines.push({ lane: m.lane, line: c });
      }
    }
    let until: string | null = null;
    for (const { line } of freezeLines) { const e = /ends with ([^;)]+)/i.exec(line); if (e) { until = clean(e[1]); break; } }
    if (!until) for (const { line } of freezeLines) { const e = /nothing lands until ([^.;]+)/i.exec(line); if (e) { until = clean(e[1]); break; } }
    const ack = [...new Set(freezeLines.map((f) => f.lane))];
    holds.push({
      by: "release",
      what: "Landing freeze: nothing lands except the revert and fix set",
      until,
      source: "parsed",
      affects: "all landings",
      ref: `acknowledged by ${(ack.length ? ack : ["release"]).join(", ")}; exempt: ${exempt.map((n) => "#" + n).join(", ")}`,
    });
  }
  const staleHold = /\b(?:lifted|ended|reopened|resolved|done|completed|merged|landed|shipped|no longer|was closed|previously|restored|re-enabled)\b/i;
  for (const m of ms) {
    for (const l of activeManifestLines(m)) {
      const t = clean(l);
      if (staleHold.test(t)) continue;
      const n = /^[-*|]?\s*\|?\s*#(\d{2,5})\b/.exec(t);
      let e: RegExpExecArray | null;
      if (n && (e = /(?:closed until|CLOSED \(held[^)]*\)|temporarily CLOSED)[^.;]*?(?:until ([^.;|]+))?(?:\.|;|$)/i.exec(t)) && /closed/i.test(t)) {
        const num = +n[1];
        if (mergedNumbers.has(num)) continue;
        const until = /closed until ([^.;|]+)/i.exec(t)?.[1] ?? /Reopen after ([^.;|]+)/i.exec(t)?.[1] ?? null;
        holds.push({ by: m.lane, what: `PR #${num} closed on purpose`, until: until ? clean(until) : null, source: "parsed", affects: [num], ref: `#${num}` });
      } else if ((e = /#(\d{2,5})[^|]*\|?\s*trial running until ([^;|.]+)/i.exec(t))) {
        const num = +e[1];
        if (mergedNumbers.has(num)) continue;
        holds.push({ by: m.lane, what: `#${num} trial running`, until: clean(e[2]), source: "parsed", affects: [num], ref: `#${num}` });
      } else if ((e = /overflow stays off until ([^.;]+)/i.exec(t))) {
        holds.push({ by: m.lane, what: "Hosted CI overflow stays off", until: clean(e[1]), source: "parsed", affects: [], ref: null });
      }
    }
  }
  const seen = new Set<string>();
  return holds.filter((h) => !seen.has(h.what) && seen.add(h.what));
}

function freezeExempt(ms: Manifest[], freezeActive: boolean): number[] {
  if (!freezeActive) return [];
  const rel = ms.find((m) => m.lane === "release");
  if (!rel) return [];
  const s = new Set<number>();
  for (const l of activeManifestLines(rel)) {
    const c = clean(l);
    if (!FREEZE_LIFTED.test(c) && !FREEZE_PAST.test(c) && /allowed in the freeze|exempt(?:\s+from\s+(?:the\s+)?freeze)?|Revert and fix PRs/i.test(c)) {
      nums(c).forEach((n) => s.add(n));
    }
  }
  return [...s];
}

function releaseLastShipped(last: GhRelease | null): Release["lastShipped"] {
  return last
    ? { name: last.name || last.tagName, at: last.publishedAt, url: `https://github.com/${REPO}/releases/tag/${last.tagName}` }
    : null;
}

function parseRelease(ms: Manifest[], holds: Hold[], exempt: number[], freeze: boolean, last: GhRelease | null): Release {
  const rel = ms.find((m) => m.lane === "release");
  const failedPins: Release["failedPins"] = [];
  // Prose such as "Pins 1a2b3c4d (refused at the gate) and 5e6f7a8b (red qualification) failed".
  for (const l of rel ? activeManifestLines(rel) : []) {
    if (!/\bpins?\b/i.test(l) || !/\bfailed\b/i.test(l)) continue;
    for (const m of l.matchAll(/\b(?=[0-9a-f]*[a-f])([0-9a-f]{7,12})\b\s*\(([^)]+)\)/g)) if (!failedPins.some((p) => p.pin === m[1])) failedPins.push({ pin: m[1], why: clean(m[2]) });
  }
  return {
    declared: { state: rel ? headLine(rel, "release") : null, pin: rel ? headLine(rel, "pin") : null, eta: rel ? headLine(rel, "eta") : null, blocker: rel ? headLine(rel, "blocker") : null },
    failedPins, freeze, freezeUntil: freeze ? holds.find((h) => h.affects === "all landings")?.until ?? null : null, exempt,
    lastShipped: releaseLastShipped(last),
  };
}

// ---------------------------------------------------------------- HIST ## Board report
function emptyBoardReport(): BoardReport {
  return {
    reported: false,
    goals: { reported: false },
    needsYou: { reported: false },
    release: { reported: false },
    lanes: { reported: false },
    timeline: { reported: false },
  };
}

function splitTrailingOwner(raw: string): { text: string; owner: string | null } {
  const trimmed = clean(raw);
  const m = /^(.*?)\s*\(([^()]+)\)\s*$/.exec(trimmed);
  if (m) {
    const text = m[1].trim();
    const owner = m[2].trim();
    if (text && owner) return { text, owner };
  }
  return { text: trimmed, owner: null };
}

function parsePipedFields(raw: string): { main: string; fields: Map<string, string> } {
  const parts = raw.split(/\s*\|\s*/);
  const main = clean(parts[0] ?? "");
  const fields = new Map<string, string>();
  for (const seg of parts.slice(1)) {
    const m = /^([a-z][a-z\s]*?)\s*:\s*(.*)$/i.exec(seg.trim());
    if (!m) continue;
    const key = m[1].trim().toLowerCase().replace(/\s+/g, " ");
    const val = clean(m[2]);
    if (val) fields.set(key, val);
  }
  return { main, fields };
}

/** Pure parser for the `## Board` section of `HIST.md`. Tolerant of missing subsections and malformed lines. */
export function parseBoardReport(text: string | null | undefined, now: Date = new Date()): BoardReport {
  if (!text) return emptyBoardReport();
  const normalized = text.replace(/\r\n?/g, "\n");
  const boardSec = sections(normalized).find((s) => /^board$/i.test(s.title));
  if (!boardSec) return emptyBoardReport();

  const subs = new Map<string, string[]>();
  let curKey: string | null = null;
  for (const line of boardSec.lines) {
    const m = /^###\s+(.*)$/.exec(line);
    if (m) {
      const title = m[1].trim().toLowerCase().replace(/\s+/g, " ");
      curKey = title === "goals" ? "goals"
        : title === "needs you" ? "needsYou"
        : title === "release" ? "release"
        : title === "lanes" ? "lanes"
        : title === "timeline" ? "timeline"
        : null;
      if (curKey && !subs.has(curKey)) subs.set(curKey, []);
    } else if (curKey) {
      subs.get(curKey)!.push(line);
    }
  }

  const candidateLines = (lines: string[]) => lines.filter((l) => {
    const t = l.trim();
    return Boolean(t) && !/^<!--[\s\S]*-->$/.test(t);
  });

  const goals: BoardSection<BoardGoalEntry> = subs.has("goals") ? { reported: true, entries: [], skipped: 0 } : { reported: false };
  if (goals.reported) {
    for (const line of candidateLines(subs.get("goals")!)) {
      const b = /^\s*[-*]\s+(.*)$/.exec(line);
      if (!b) { goals.skipped++; continue; }
      const { main, fields } = parsePipedFields(b[1]);
      if (!main || /^(?:waiting\s+on|since|steps)\s*:/i.test(main)) { goals.skipped++; continue; }
      const waitRaw = fields.get("waiting on") ?? null;
      const wait = waitRaw ? splitTrailingOwner(waitRaw) : { text: null, owner: null };
      const sinceRaw = fields.get("since") ?? null;
      const stepsRaw = fields.get("steps");
      goals.entries.push({
        goal: main,
        waitingOn: wait.text || null,
        owner: wait.owner,
        since: sinceRaw ? parseBoardUtcTime(sinceRaw, now) : null,
        ...(stepsRaw ? { steps: stepsRaw } : {}),
      });
    }
  }

  const needsYou: BoardSection<BoardNeedsYouEntry> = subs.has("needsYou") ? { reported: true, entries: [], skipped: 0 } : { reported: false };
  if (needsYou.reported) {
    for (const line of candidateLines(subs.get("needsYou")!)) {
      const b = /^\s*[-*]\s+(.*)$/.exec(line);
      if (!b) { needsYou.skipped++; continue; }
      const { main, fields } = parsePipedFields(b[1]);
      if (!main || /^(?:unblocks|asked)\s*:/i.test(main)) { needsYou.skipped++; continue; }
      const askedRaw = fields.get("asked") ?? null;
      needsYou.entries.push({
        question: main,
        unblocks: fields.get("unblocks") ?? null,
        asked: askedRaw ? parseBoardUtcTime(askedRaw, now) : null,
      });
    }
  }

  const release: BoardSection<BoardReleaseStep> = subs.has("release") ? { reported: true, entries: [], skipped: 0 } : { reported: false };
  if (release.reported) {
    for (const line of candidateLines(subs.get("release")!)) {
      const b = /^\s*[-*]\s+\[([ xX])\]\s*(.*)$/.exec(line);
      if (!b) { release.skipped++; continue; }
      const body = clean(b[2]);
      if (!body) { release.skipped++; continue; }
      const { text: stepText, owner } = splitTrailingOwner(body);
      release.entries.push({ done: b[1].toLowerCase() === "x", text: stepText, owner });
    }
  }

  const lanes: BoardSection<BoardLaneEntry> = subs.has("lanes") ? { reported: true, entries: [], skipped: 0 } : { reported: false };
  if (lanes.reported) {
    for (const line of candidateLines(subs.get("lanes")!)) {
      const b = /^\s*[-*]\s+(.*)$/.exec(line);
      if (!b) { lanes.skipped++; continue; }
      const { main, fields } = parsePipedFields(b[1]);
      if (!main || /^(?:for|waiting\s+on|since)\s*:/i.test(main)) { lanes.skipped++; continue; }
      const sinceRaw = fields.get("since") ?? null;
      lanes.entries.push({
        lane: main,
        for: fields.get("for") ?? null,
        waitingOn: fields.get("waiting on") ?? null,
        since: sinceRaw ? parseBoardUtcTime(sinceRaw, now) : null,
      });
    }
  }

  const timeline: BoardSection<BoardTimelineEntry> = subs.has("timeline") ? { reported: true, entries: [], skipped: 0 } : { reported: false };
  if (timeline.reported) {
    for (const line of candidateLines(subs.get("timeline")!)) {
      const b = /^\s*[-*]\s+(.*)$/.exec(line);
      if (!b) { timeline.skipped++; continue; }
      const body = b[1].trim();
      const timePrefix = /^(\d{1,2}:\d{2}\s*UTC)(?:\s*[:—–-]\s*|\s+)(.*)$/i.exec(body);
      if (timePrefix) {
        const event = clean(timePrefix[2]);
        if (!event) { timeline.skipped++; continue; }
        timeline.entries.push({ at: parseBoardUtcTime(timePrefix[1], now), event });
      } else if (/^\d{1,2}:\d{2}\s*UTC\s*$/i.test(body)) {
        timeline.skipped++;
      } else {
        const event = clean(body);
        if (!event) { timeline.skipped++; continue; }
        timeline.entries.push({ at: null, event });
      }
    }
  }

  return { reported: true, goals, needsYou, release, lanes, timeline };
}

// ---------------------------------------------------------------- main collect
export async function collect(): Promise<Snapshot> {
  const now = new Date();
  const hoursSince = (iso: string) => Math.max(0, Math.round(((+now - +new Date(iso)) / 36e5) * 10) / 10);
  const { startMs: dayStartMs, endMs: dayEndMs } = parisDayBounds(now);

  const lanes = parseCharters();
  const allManifests = readManifests();
  const histManifest = allManifests.find((m) => m.lane === "hist");
  const boardReport = parseBoardReport(histManifest?.text ?? null, now);
  const manifests = allManifests.filter((m) => lanes.some((l) => l.id === m.lane || l.name.toLowerCase() === m.lane));

  const [inspect, { pendingDeploys, releaseRun }, prs, issues, mergedPrs, releases, backlogDrain, fastProgress] = await Promise.all([
    inspectTern(),
    releaseStatus(),
    gh<GhPr[]>(["pr", "list", "-R", REPO, "--state", "open", "--limit", "300", "--json", "number,title,labels,isDraft,reviewDecision,mergeStateStatus,updatedAt,url,headRefOid,statusCheckRollup"]),
    gh<GhIssue[]>(["issue", "list", "-R", REPO, "--state", "open", "--limit", "800", "--json", "number,title,labels,updatedAt,url"]),
    fetchMergedPrsForDay(dayStartMs, dayEndMs),
    gh<GhRelease[]>(["release", "list", "-R", REPO, "--limit", "1", "--json", "name,tagName,publishedAt"]),
    collectBacklogDrain(REPO, now.getTime(), gh),
    collectFastProgress(REPO, histManifest?.head ?? "", gh),
  ]);
  const lastShipped = releaseLastShipped(releases[0] ?? null);
  const releasePathPromise = releasePathFor(boardReport.release, lastShipped);
  const liveAsks = inspect ? await pendingAsksFromInspect(lanes, inspect) : [];
  const otherSessions = inspect ? collectOtherSessions(lanes, inspect) : [];

  // Manifest blocks by number (merged across manifests); needed before lane resolution.
  const blocks = new Map<number, Block[]>();
  for (const m of manifests) for (const b of itemBlocks(m)) { (blocks.get(b.number) ?? blocks.set(b.number, []).get(b.number)!).push(b); }

  // Numbers a manifest mentions outside "Not mine": merged PRs have usually lost their label, so this is how they find a lane.
  const mentions = new Map<number, string>();
  for (const m of manifests) for (const s of m.secs) if (!/^not mine/i.test(s.title)) for (const n of nums(s.lines.join("\n"))) if (!mentions.has(n)) mentions.set(n, m.lane);

  /** Lane from the label; items without one fall back to the manifest that lists them, then to one that mentions them. */
  const laneOf = (labels: GhLabel[], number: number, fallback: boolean, kind?: Block["kind"]): { lane: string; laneSource: "label" | "manifest" | "none" } => {
    const l = labels.map((x) => x.name).find((n) => n.startsWith("lane:"));
    if (l) return { lane: l.slice(5), laneSource: "label" };
    const bl = blocks.get(number) ?? [];
    const kindBl = kind ? bl.find((b) => b.kind === kind) : undefined;
    const m = fallback ? (kindBl ?? bl[0])?.lane ?? mentions.get(number) : undefined;
    return m ? { lane: m, laneSource: "manifest" } : { lane: "unlabelled", laneSource: "none" };
  };

  const freezeActive = isFreezeActive(manifests);
  const exempt = freezeExempt(manifests, freezeActive);

  const decisions = manifests.flatMap((m) => parseDecisions(m, now));
  const operatorRefs = new Set<number>(decisions.filter((d) => d.status !== "not-due").flatMap((d) => d.subjects));

  // Keep open PRs, open issues, and merged PRs strictly distinct.
  const mergedPrNumbers = new Set(mergedPrs.map((p) => p.number));
  const activePrs = prs.filter((p) => !mergedPrNumbers.has(p.number));
  const activePrNumbers = new Set(activePrs.map((p) => p.number));
  const activeIssues = issues.filter((i) => !activePrNumbers.has(i.number) && !mergedPrNumbers.has(i.number));
  const openItemNumbers = new Set<number>([...activePrNumbers, ...activeIssues.map((i) => i.number)]);

  const items: Item[] = [];
  for (const p of activePrs) {
    const { lane, laneSource } = laneOf(p.labels, p.number, true, "pr");
    const bl = blocks.get(p.number) ?? [];
    const prBl = bl.filter((b) => b.kind === "pr");
    const pool = prBl.length ? prBl : bl;
    const own = pool.find((b) => b.lane === lane) ?? pool[0];
    const text = own?.text ?? "";
    const head: string | null = p.headRefOid ?? null;
    const rollup = p.statusCheckRollup ?? [];
    const ci: Item["ci"] = !rollup.length ? "none"
      : rollup.some((c) => c.conclusion === "FAILURE" || c.conclusion === "TIMED_OUT" || c.state === "FAILURE" || c.state === "ERROR") ? "red"
      : rollup.some((c) => (c.status && c.status !== "COMPLETED") || c.state === "PENDING") ? "running" : "green";
    let blocker = pickBlocker(text, freezeActive);
    let bKind = blocker ? blockerKind(blocker) : null;
    if (blocker && bKind === "item") {
      const liveNums = extractDepNumbers(blocker, true, p.number).filter((n) => openItemNumbers.has(n));
      if (!liveNums.length) {
        if (liveNamedLane(blocker, lane, true)) bKind = "lane";
        else { blocker = null; bKind = null; }
      }
    }
    const ms = manifestState(text, head);
    const draft = !!p.isDraft;
    let state: Item["state"] = draft ? "draft" : "ready";
    let stateSource = "github";
    if (!draft) {
      if (p.reviewDecision === "APPROVED") state = "approved";
      else if (p.reviewDecision === "CHANGES_REQUESTED") state = "changes";
      else if (ms.state) { state = ms.state; stateSource = "manifest"; }
    }
    // Only a live named blocker or (for non-draft PRs) a merge conflict blocks; draft, review, queue, freeze and CI-slot waits stay distinct.
    if (bKind === "item" || bKind === "lane" || bKind === "other") { state = "blocked"; stateSource = "manifest"; }
    else if (!draft && p.mergeStateStatus === "DIRTY") { state = "blocked"; stateSource = "github"; }
    const b = blocker ?? (!draft && p.mergeStateStatus === "DIRTY" ? "Merge conflict with main" : null);
    const landable = !draft && (state === "ready" || state === "approved");
    items.push({
      kind: "pr", repo: REPO, number: p.number, title: p.title, lane, laneSource, state, stateSource, draft,
      url: p.url, updatedAt: p.updatedAt, ageHours: hoursSince(p.updatedAt),
      blocker: b, blockerKind: b ? (blocker ? bKind : "other") : null,
      waitingOnOperator: operatorRefs.has(p.number),
      heldBy: freezeActive && !draft && !exempt.includes(p.number) && (landable || bKind === "freeze") ? ["release-freeze"] : [],
      head, ci, mergeState: p.mergeStateStatus ?? null, review: p.reviewDecision || null,
      next: pickNext(text), manifestLane: own?.lane ?? null, short: pickShort(text),
    });
  }
  for (const i of activeIssues) {
    const { lane, laneSource } = laneOf(i.labels, i.number, true, "issue");
    const bl = blocks.get(i.number) ?? [];
    const issueBl = bl.filter((b) => b.kind === "issue");
    const pool = issueBl.length ? issueBl : bl;
    const own = pool.find((b) => b.lane === lane) ?? pool[0];
    const text = own?.text ?? "";
    let blocker = pickBlocker(text, freezeActive);
    let bKind = blocker ? blockerKind(blocker) : null;
    if (bKind === "freeze" || bKind === "ci-capacity") { blocker = null; bKind = null; }
    else if (blocker && bKind === "item") {
      const liveNums = extractDepNumbers(blocker, true, i.number).filter((n) => openItemNumbers.has(n));
      if (!liveNums.length) {
        if (liveNamedLane(blocker, lane, true)) bKind = "lane";
        else { blocker = null; bKind = null; }
      }
    }
    items.push({
      kind: "issue", repo: REPO, number: i.number, title: i.title, lane, laneSource, state: blocker ? "blocked" : "open", stateSource: blocker ? "manifest" : "github",
      draft: false, url: i.url, updatedAt: i.updatedAt, ageHours: hoursSince(i.updatedAt),
      blocker, blockerKind: bKind, waitingOnOperator: operatorRefs.has(i.number),
      heldBy: [], head: null, ci: null, mergeState: null, review: null, next: pickNext(text), manifestLane: own?.lane ?? null, short: pickShort(text),
    });
  }
  for (const p of mergedPrs) {
    if (!p.mergedAt) continue;
    const mergedMs = Date.parse(p.mergedAt);
    if (!Number.isFinite(mergedMs) || mergedMs < dayStartMs || mergedMs >= dayEndMs) continue;
    const { lane, laneSource } = laneOf(p.labels, p.number, true, "pr");
    items.push({
      kind: "pr", repo: REPO, number: p.number, title: p.title, lane, laneSource, state: "merged", stateSource: "github", draft: false,
      url: p.url, updatedAt: p.mergedAt, ageHours: hoursSince(p.mergedAt), blocker: null, blockerKind: null, waitingOnOperator: false,
      heldBy: [], head: p.headRefOid ?? null, ci: null, mergeState: null, review: null, next: null, manifestLane: null, short: null,
    });
  }

  const byNumber = new Map(items.map((i) => [i.number, i]));

  // Dependencies: live #N references in blocker and "next" texts, named live lane blockers, and active freeze only.
  const deps: Dependency[] = [];
  const seenDep = new Set<string>();
  const addDep = (d: Dependency) => { const k = `${d.from}>${d.to}`; if (!seenDep.has(k)) { seenDep.add(k); deps.push(d); } };
  for (const it of items) {
    if (it.state === "merged") continue;
    const from = `${it.lane}:#${it.number}`;
    const texts: { t: string; viaBlocker: boolean }[] = [];
    if (it.blocker) texts.push({ t: it.blocker, viaBlocker: true });
    if (it.next) texts.push({ t: it.next, viaBlocker: false });
    for (const { t, viaBlocker } of texts) {
      const refs = extractDepNumbers(t, viaBlocker, it.number);
      let addedItemDep = false;
      for (const n of refs) {
        if (n === it.number) continue;
        const tgt = byNumber.get(n);
        if (!tgt || tgt.state === "merged") continue; // only live dependencies: the target must still be open
        addedItemDep = true;
        addDep({ from, to: `${tgt.lane}:#${n}`, reason: cap(t, 200), source: "parsed", fromNumber: it.number, toNumber: n, toLane: tgt.lane });
      }
      if (viaBlocker && !addedItemDep) {
        const lane = liveNamedLane(t, it.lane, refs.length > 0);
        if (lane) addDep({ from, to: `${lane}:${/dispatch/i.test(t) ? "dispatch" : /qualification/i.test(t) ? "qualification" : "(no PR yet)"}`, reason: cap(t, 200), source: "parsed", fromNumber: it.number, toNumber: null, toLane: lane });
      }
      if (freezeActive && viaBlocker && it.blockerKind === "freeze") {
        addDep({ from, to: "release:landing freeze", reason: cap(t, 200), source: "parsed", fromNumber: it.number, toNumber: null, toLane: "release" });
      }
    }
  }
  // Inferred: every landable PR is held by the freeze (stated by RELEASE, applied by us).
  if (freezeActive) {
    for (const it of items.filter((i) => i.heldBy.includes("release-freeze") && !i.blocker)) {
      addDep({ from: `${it.lane}:#${it.number}`, to: "release:landing freeze", reason: "Landing freeze is active; not on the revert/fix exempt list", source: "inferred", fromNumber: it.number, toNumber: null, toLane: "release" });
    }
  }

  const openPrNumbers = new Set(items.filter((i) => i.kind === "pr" && i.state !== "merged").map((i) => i.number));
  const allHolds = parseHolds(manifests, freezeActive, exempt, mergedPrNumbers);
  // A "closed on purpose" PR that GitHub shows open again is no hold any more: report the contradiction instead.
  const reopened = allHolds.filter((h) => /closed on purpose/.test(h.what) && Array.isArray(h.affects) && h.affects.some((n) => openPrNumbers.has(n)));
  const holds = allHolds.filter((h) => !reopened.includes(h));

  // Stale items and stale manifests.
  const stale: Stale[] = [];
  for (const it of items) {
    if (it.state === "merged") continue;
    const lim = it.kind === "pr" ? STALE_PR_HOURS : STALE_ISSUE_HOURS;
    if (it.ageHours >= lim) stale.push({ item: `${it.kind}:#${it.number}`, reason: `no update for ${Math.round(it.ageHours)} h (limit ${lim} h for a ${it.kind})`, lane: it.lane, ageHours: it.ageHours, source: "inferred" });
  }
  for (const m of manifests) {
    const lane = lanes.find((l) => l.id === m.lane || l.name.toLowerCase() === m.lane);
    const age = hoursSince(m.mtime.toISOString());
    if (lane) { lane.manifestUpdatedAt = m.mtime.toISOString(); lane.manifestAgeHours = age; lane.handoffs = pendingHandoffs(m); lane.now = headLine(m, "now"); }
    if (age >= STALE_MANIFEST_HOURS) stale.push({ item: `manifest:${m.lane}`, reason: `manifest not rewritten for ${Math.round(age)} h`, lane: m.lane, ageHours: age, source: "inferred" });
  }
  for (const h of reopened) stale.push({ item: `manifest-hold:${h.ref}`, reason: `${h.by} manifest says ${h.what} (until ${h.until ?? "?"}); GitHub shows it open`, lane: h.by, ageHours: null, source: "parsed" });
  // Drift: manifests list an item as open that GitHub no longer shows open.
  const drift: number[] = [];
  for (const [n, bl] of blocks) if (!byNumber.has(n) && !bl.some((b) => /\b(closed|merged|landed|reverted)\b/i.test(b.text))) drift.push(n);
  const driftInfo = await Promise.all(drift.slice(0, 40).map(async (n) => {
    try {
      const j = await gh<{ state: string; title: string; pull_request?: { merged_at: string | null } }>(["api", `repos/${REPO}/issues/${n}`]);
      return { n, state: j.pull_request?.merged_at ? "merged" : j.state, title: j.title };
    } catch { return { n, state: "unknown", title: "" }; }
  }));
  for (const d of driftInfo) {
    const owner = blocks.get(d.n)![0].lane;
    stale.push({ item: `manifest-entry:#${d.n}`, reason: `${owner} manifest lists #${d.n} as open; GitHub says ${d.state}`, lane: owner, ageHours: null, source: "parsed" });
  }
  // Unlabelled items break the "exactly one lane label" rule.
  for (const it of items.filter((i) => i.laneSource !== "label" && i.state !== "merged")) {
    stale.push({ item: `${it.kind}:#${it.number}`, reason: `no lane:* label (charter: exactly one)${it.laneSource === "manifest" ? `; lane taken from the ${it.lane} manifest` : ""}`, lane: it.laneSource === "manifest" ? it.lane : null, ageHours: it.ageHours, source: "inferred" });
  }

  const promises = manifests.flatMap(parsePromises);

  // Lane counts.
  if (items.some((i) => i.lane === "unlabelled" && i.state !== "merged")) lanes.push({ id: "unlabelled", name: "Unlabelled", tab: null, agent: null, label: null, owns: "Items with no lane:* label", doesNotOwn: "", now: null, session: null, manifestUpdatedAt: null, manifestAgeHours: null, handoffs: [], counts: { prs: {}, issues: {}, prTotal: 0, issueTotal: 0 } });
  for (const it of items) {
    const l = lanes.find((x) => x.id === it.lane);
    if (!l) continue;
    const bucket = it.kind === "pr" ? l.counts.prs : l.counts.issues;
    bucket[it.state] = (bucket[it.state] ?? 0) + 1;
    if (it.state !== "merged") it.kind === "pr" ? l.counts.prTotal++ : l.counts.issueTotal++;
  }

  items.sort((a, b) => a.lane.localeCompare(b.lane) || (a.kind === b.kind ? b.number - a.number : a.kind === "pr" ? -1 : 1));

  const release = parseRelease(manifests, holds, exempt, freezeActive, releases[0] ?? null);
  const { releasePath, releasePathError } = await releasePathPromise;

  return {
    generatedAt: now.toISOString(),
    repo: REPO,
    thresholds: { stalePrHours: STALE_PR_HOURS, staleIssueHours: STALE_ISSUE_HOURS, staleManifestHours: STALE_MANIFEST_HOURS, staleLaneMinutes: STALE_LANE_MINUTES },
    lanes, items, dependencies: deps, holds,
    operatorDecisions: decisions, liveAsks, otherSessions, pendingDeploys, releaseRun, held: [],
    promises, stale,
    release,
    boardReport,
    releasePath,
    releasePathError,
    backlogDrain,
    fastProgress,
    notes: {
      sources: "GitHub live (gh), CHARTERS.md, manifests/*.md, tern inspect --json",
      parsing: "Dependencies, holds, blockers, operator decisions and promises are parsed from manifest free text (source: parsed) or concluded by the collector (source: inferred). GitHub review decisions are mostly empty because lanes approve with PR comments, so approved/changes come from the manifests.",
      states: "pr: draft|ready|approved|changes|blocked|merged (merged = today, Europe/Paris). issue: open|blocked.",
    },
  };
}

function pendingHandoffs(m: Manifest): string[] {
  const s = m.secs.find((s) => /^pending handoffs/i.test(s.title));
  if (!s) return [];
  const bs = bullets(s.lines);
  const out: string[] = [];
  for (const b of bs) {
    const t = clean(b.text);
    if (/^none\b/i.test(t)) continue;
    out.push(cap(t, 300));
  }
  return out;
}
