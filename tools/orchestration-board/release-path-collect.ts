/**
 * Collector for the release path: gathers the minimal technical GitHub facts via `gh`
 * and hands them to `deriveReleasePath`.
 */
import type { BoardReleaseStep } from "./collect.ts";
import { deriveReleasePath, requiredFromBoard } from "./release-path.ts";
import type { NotePr, ReleasePath, ReleasePathInput, RequiredPr } from "./release-path.ts";

export type GhRunner = (args: string[]) => Promise<unknown>;

export const ghRunner: GhRunner = async (args) => {
  const p = Bun.spawn(["gh", ...args], { stdout: "pipe", stderr: "pipe" });
  const [out, err] = await Promise.all([new Response(p.stdout).text(), new Response(p.stderr).text()]);
  if ((await p.exited) !== 0) throw new Error(`gh ${args.slice(0, 3).join(" ")} failed: ${err.trim()}`);
  return JSON.parse(out);
};

export const FAIL_JQ = '(.conclusion=="FAILURE" or .conclusion=="TIMED_OUT" or .conclusion=="STARTUP_FAILURE" or .conclusion=="ACTION_REQUIRED" or .state=="FAILURE" or .state=="ERROR")';
export const PEND_JQ = '((.status!=null and .status!="COMPLETED") or .state=="PENDING" or .state=="EXPECTED")';
export const NOTE_JQ = `[.[]|select(.title|startswith("docs(news)"))|{number,state,isDraft,createdAt,mergedAt,url,mergeCommit:(.mergeCommit.oid),mergeState:.mergeStateStatus,checks:{failing:([.statusCheckRollup[]?|select(${FAIL_JQ})]|length),pending:([.statusCheckRollup[]?|select(${PEND_JQ})]|length)}}]`;
export const DEPLOY_JQ = '[.[]|select(.status!="completed")|{id:.databaseId,status,createdAt,url,pin:((.displayTitle|capture("^(?:deploy|rollback) (?<sha>[0-9a-f]{40})$")|.sha)?)}]';

export const ghCalls = {
  tagCommit: (r: string, tag: string) => ["api", `repos/${r}/commits/${tag}`, "--jq", "{sha}"],
  mainHead: (r: string) => ["api", `repos/${r}/branches/main`, "--jq", "{sha: .commit.sha}"],
  fullGreen: (r: string) => ["api", `repos/${r}/git/ref/heads/ci/main-full-green`, "--jq", "{sha: .object.sha}"],
  compare: (r: string, base: string, head: string) => ["api", `repos/${r}/compare/${base}...${head}`, "--jq", "{status,ahead_by,behind_by}"],
  qualify: (r: string, sha: string) => ["run", "list", "-R", r, "-w", "main-qualify", "--commit", sha, "--limit", "5", "--json", "databaseId,status,conclusion,createdAt,updatedAt,url,headSha"],
  notePrs: (r: string) => ["pr", "list", "-R", r, "--state", "all", "--label", "lane:release", "--limit", "30", "--json", "number,title,state,isDraft,mergedAt,createdAt,mergeCommit,url,mergeStateStatus,statusCheckRollup", "--jq", NOTE_JQ],
  pr: (r: string, n: number) => ["pr", "view", String(n), "-R", r, "--json", "number,state,isDraft,mergedAt,mergeCommit,url", "--jq", "{number,state,isDraft,mergedAt,url,mergeCommit:(.mergeCommit.oid)}"],
  deploys: (r: string) => ["run", "list", "-R", r, "-w", "deploy.yml", "--event", "workflow_dispatch", "--limit", "10", "--json", "databaseId,status,displayTitle,createdAt,url", "--jq", DEPLOY_JQ],
  pending: (r: string, id: number) => ["api", `repos/${r}/actions/runs/${id}/pending_deployments`, "--jq", "[.[]|{environment:.environment.name,since:.wait_timer_started_at}]"],
};

export interface ReleasePathContext {
  repo: string;
  lastShipped: { name: string; at: string; url: string } | null;
  boardRelease: BoardReleaseStep[];
}

interface GhSha { sha: string }
interface GhCompare { status: string; ahead_by: number; behind_by: number }
interface GhQualifyRun {
  databaseId: number;
  status: string;
  conclusion: string | null;
  createdAt: string;
  updatedAt: string;
  url: string;
  headSha: string;
}
interface GhNotePr {
  number: number;
  state: "OPEN" | "MERGED" | "CLOSED";
  isDraft: boolean;
  createdAt: string;
  mergedAt: string | null;
  url: string;
  mergeCommit: string | null;
  mergeState: string | null;
  checks: { failing: number; pending: number };
}
interface GhPrView {
  number: number;
  state: "OPEN" | "MERGED" | "CLOSED";
  isDraft: boolean;
  mergedAt: string | null;
  url: string;
  mergeCommit: string | null;
}
interface GhDeployRun {
  id: number;
  status: string;
  createdAt: string;
  url: string;
  pin?: string | null;
}
interface GhPendingDeployment {
  environment: string;
  since: string | null;
}

const NOT_FOUND_RE = /HTTP 404|Not Found|Could not resolve/i;

function isNotFound(err: unknown): boolean {
  const msg = err instanceof Error ? err.message : String(err);
  return NOT_FOUND_RE.test(msg);
}

function tagFromReleaseUrl(url: string): string | null {
  const segment = url.replace(/\/+$/, "").split("/").at(-1);
  return segment || null;
}

function pickNotePr(prs: GhNotePr[], lastShippedAt: string | null): GhNotePr | null {
  const open = prs.find((p) => p.state === "OPEN");
  if (open) return open;
  const shippedMs = lastShippedAt ? Date.parse(lastShippedAt) : null;
  return prs.find((p) => {
    if (p.state !== "MERGED") return false;
    if (shippedMs == null || !Number.isFinite(shippedMs)) return true;
    if (!p.mergedAt) return false;
    return Date.parse(p.mergedAt) > shippedMs;
  }) ?? null;
}

async function collectDeploys(
  repo: string,
  run: GhRunner,
): Promise<{ approvals: ReleasePathInput["approvals"]; deploy: ReleasePathInput["deploy"] }> {
  const runs = (await run(ghCalls.deploys(repo))) as GhDeployRun[];
  const waiting = runs.filter((r) => r.status === "waiting");
  const pendingByRun = await Promise.all(
    waiting.map(async (r) => ({
      run: r,
      pending: (await run(ghCalls.pending(repo, r.id))) as GhPendingDeployment[],
    })),
  );

  const approvals: ReleasePathInput["approvals"] = [];
  const running: GhDeployRun[] = runs.filter((r) => r.status === "queued" || r.status === "in_progress");

  for (const { run: deployRun, pending } of pendingByRun) {
    const prod = pending.find((p) => p.environment === "production");
    if (prod) {
      approvals.push({
        runId: deployRun.id,
        pin: deployRun.pin ?? null,
        since: prod.since ?? null,
        url: deployRun.url,
      });
    } else {
      running.push(deployRun);
    }
  }

  running.sort((a, b) => Date.parse(b.createdAt) - Date.parse(a.createdAt));
  const newest = running[0];
  const deploy: ReleasePathInput["deploy"] = newest
    ? {
        runId: newest.id,
        pin: newest.pin ?? null,
        status: newest.status,
        url: newest.url,
        createdAt: newest.createdAt,
      }
    : null;

  return { approvals, deploy };
}

/** Collect all GitHub facts required to derive the release path. */
export async function collectReleasePathInput(
  ctx: ReleasePathContext,
  run: GhRunner = ghRunner,
): Promise<ReleasePathInput> {
  const { required: boardRequired, unparsed } = requiredFromBoard(ctx.boardRelease);

  const shipped = ctx.lastShipped;
  const lastShippedPromise: Promise<ReleasePathInput["lastShipped"]> = shipped
    ? (async () => {
        const tag = tagFromReleaseUrl(shipped.url);
        let sha: string | null = null;
        if (tag) {
          try {
            sha = ((await run(ghCalls.tagCommit(ctx.repo, tag))) as GhSha).sha;
          } catch (err) {
            if (!isNotFound(err)) throw err;
          }
        }
        return { ...shipped, sha };
      })()
    : Promise.resolve(null);

  const fullGreenShaPromise: Promise<string | null> = (run(ghCalls.fullGreen(ctx.repo)) as Promise<GhSha>)
    .then((r) => r.sha)
    .catch((err) => {
      if (isNotFound(err)) return null;
      throw err;
    });

  const requiredPrsPromise = Promise.all(
    boardRequired.map(async (item) => {
      try {
        const raw = (await run(ghCalls.pr(ctx.repo, item.number))) as GhPrView;
        return { item, raw };
      } catch (err) {
        if (isNotFound(err)) return { item, raw: null };
        throw err;
      }
    }),
  );

  // Wave 1: all calls that do not depend on mainHead or fullGreenSha.
  const [lastShipped, mainHeadRes, fullGreenSha, rawNotePrs, deployState, rawRequiredPrs] = await Promise.all([
    lastShippedPromise,
    run(ghCalls.mainHead(ctx.repo)) as Promise<GhSha>,
    fullGreenShaPromise,
    run(ghCalls.notePrs(ctx.repo)) as Promise<GhNotePr[]>,
    collectDeploys(ctx.repo, run),
    requiredPrsPromise,
  ]);

  const mainHead = mainHeadRes.sha;
  const compareCache = new Map<string, Promise<boolean>>();
  /** Is `sha` an ancestor of (or equal to) `head`? */
  const reaches = (sha: string, head: string): Promise<boolean> => {
    if (sha === head) return Promise.resolve(true);
    const key = `${sha}...${head}`;
    const cached = compareCache.get(key);
    if (cached) return cached;
    const promise = (run(ghCalls.compare(ctx.repo, sha, head)) as Promise<GhCompare>).then(
      (c) => c.status === "identical" || c.status === "ahead",
    );
    compareCache.set(key, promise);
    return promise;
  };
  const inFullGreen = (sha: string | null): Promise<boolean | null> =>
    !fullGreenSha || !sha ? Promise.resolve(null) : reaches(sha, fullGreenSha);
  /** Is the merge part of the last recorded release? Falls back to the merge time when the tag's commit is unknown. */
  const inLastShipped = async (sha: string | null, mergedAt: string | null): Promise<boolean | null> => {
    if (!lastShipped) return null;
    if (sha && lastShipped.sha) return reaches(sha, lastShipped.sha);
    const shippedMs = Date.parse(lastShipped.at);
    const mergedMs = mergedAt ? Date.parse(mergedAt) : NaN;
    return Number.isFinite(shippedMs) && Number.isFinite(mergedMs) ? mergedMs <= shippedMs : null;
  };

  const chosenNote = pickNotePr(rawNotePrs, ctx.lastShipped?.at ?? null);

  // Wave 2: qualification run for mainHead and full-green containment checks.
  const [qualifyRuns, headInFullGreen, noteInFullGreen, required] = await Promise.all([
    run(ghCalls.qualify(ctx.repo, mainHead)) as Promise<GhQualifyRun[]>,
    fullGreenSha ? inFullGreen(mainHead) : Promise.resolve(null),
    chosenNote && chosenNote.state === "MERGED"
      ? inFullGreen(chosenNote.mergeCommit ?? null)
      : Promise.resolve(null),
    Promise.all(
      rawRequiredPrs.map(async ({ item, raw }): Promise<RequiredPr> => {
        if (!raw) {
          return {
            number: item.number,
            url: `https://github.com/${ctx.repo}/pull/${item.number}`,
            state: "missing",
            isDraft: false,
            mergeCommit: null,
            inFullGreen: null,
            owner: item.owner,
            boardDone: item.boardDone,
            inLastShipped: null,
          };
        }
        const state = raw.state.toLowerCase() as "open" | "merged" | "closed";
        const mergeCommit = raw.mergeCommit ?? null;
        return {
          number: raw.number,
          url: raw.url,
          state,
          isDraft: raw.isDraft,
          mergeCommit,
          inFullGreen: state === "merged" ? await inFullGreen(mergeCommit) : null,
          owner: item.owner,
          boardDone: item.boardDone,
          inLastShipped: state === "merged" ? await inLastShipped(mergeCommit, raw.mergedAt) : null,
        };
      }),
    ),
  ]);

  const latestQualify = qualifyRuns
    .filter((r) => r.headSha === mainHead)
    .sort((a, b) => Date.parse(b.createdAt) - Date.parse(a.createdAt))[0];

  const qualify: ReleasePathInput["qualify"] = latestQualify
    ? {
        id: latestQualify.databaseId,
        status: latestQualify.status,
        conclusion: latestQualify.conclusion,
        url: latestQualify.url,
        createdAt: latestQualify.createdAt,
      }
    : null;

  const fullGreen: ReleasePathInput["fullGreen"] = fullGreenSha
    ? { sha: fullGreenSha, containsHead: headInFullGreen === true }
    : null;

  const notePr: NotePr | null = chosenNote
    ? {
        number: chosenNote.number,
        url: chosenNote.url,
        state: chosenNote.state.toLowerCase() as NotePr["state"],
        isDraft: chosenNote.isDraft,
        mergedAt: chosenNote.mergedAt ?? null,
        mergeCommit: chosenNote.mergeCommit ?? null,
        inFullGreen: noteInFullGreen,
        checks: { failing: chosenNote.checks.failing, pending: chosenNote.checks.pending },
        mergeState: chosenNote.mergeState ?? null,
      }
    : null;

  return {
    repo: ctx.repo,
    lastShipped,
    mainHead,
    fullGreen,
    qualify,
    notePr,
    required,
    approvals: deployState.approvals,
    deploy: deployState.deploy,
    unparsed,
  };
}

/** Collect GitHub facts and derive the release path checklist in one step. */
export async function collectReleasePath(
  ctx: ReleasePathContext,
  run: GhRunner = ghRunner,
): Promise<ReleasePath> {
  return deriveReleasePath(await collectReleasePathInput(ctx, run));
}
