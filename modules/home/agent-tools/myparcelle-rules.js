import { prompt } from "@oh-my-pi/pi-utils";
import { readFile, realpath, stat } from "node:fs/promises";
import { homedir } from "node:os";
import { join } from "node:path";

const canonicalUrl = "@canonicalUrl@";
const maxAgeMs = Number("@maxAgeSeconds@") * 1000;
const trackingRef = "refs/remotes/origin/main";
const oid = /^(?:[a-f0-9]{40}|[a-f0-9]{64})$/;
const verifyUpstream = `Before working, verify canonical main with \`git ls-remote --exit-code ${canonicalUrl} refs/heads/main\`, then read \`git show <verified-commit>:AGENTS.md\`. If the commit is missing, fetch in an independent clone. Stop if you cannot verify the rules.`;
const freshWorktree = "From a repository with the verified commit, use `git worktree add -b <branch> <new-path> <verified-commit>`; leave the launch checkout alone.";
const stateReasons = {
  "checkout-missing": "the launch checkout is missing or unreadable",
  "origin-mismatch": "origin is not the canonical repository",
  "fetch-failed": "the last fetch failed",
  "symbolic-destination": "origin/main is a symbolic reference",
  "tracking-changed": "origin/main changed while fetching",
  "rules-unreadable": "the last run could not read HEAD and upstream rules",
};

async function observe(path) {
  let state;
  try {
    state = JSON.parse(await readFile(path, "utf8"));
  } catch {
    return { problem: "timer state is missing, unreadable or malformed" };
  }
  const parsed = typeof state?.checked === "string" ? Date.parse(state.checked) : NaN;
  const age = Date.now() - parsed;
  if (!Number.isFinite(age) || age < 0 || new Date(parsed).toISOString().replace(".000Z", "Z") !== state.checked) {
    return { problem: "the timer timestamp is invalid" };
  }
  if (age > maxAgeMs) return { problem: "the timer result is overdue" };
  if (typeof state.reason === "string" && Object.hasOwn(stateReasons, state.reason)) {
    return { problem: stateReasons[state.reason] };
  }
  if (state.reason !== null || typeof state.revision !== "string" || !oid.test(state.revision)
    || typeof state.repository !== "string" || !/^\d+:\d+$/.test(state.repository)
    || !Number.isSafeInteger(state.behind) || state.behind < 0 || typeof state.rulesDiffer !== "boolean") {
    return { problem: "timer state is malformed" };
  }
  return state;
}

function loadedDocument(systemPrompt, opener) {
  const footer = systemPrompt.find((block) => block.includes("<repo-rules>"));
  const rules = footer?.split("<repo-rules>")[1]?.split("</repo-rules>")[0] ?? "";
  const start = rules.indexOf(`${opener}\n`);
  const bodyStart = start + opener.length + 1;
  const end = start < 0 ? -1 : rules.indexOf("\n</file>", bodyStart);
  return end < 0 ? undefined : rules.slice(bodyStart, end);
}

export default function myParcelleRules(pi) {
  const payload = (content) => ({ customType: "myparcelle-freshness", content, display: true });
  let pendingResume = false;

  function unknown(problem, differs = false) {
    const mismatch = differs ? " The loaded rules differ from the cached copy, which is not authoritative." : "";
    return `myParcelle freshness is unknown: ${problem}.${mismatch} ${verifyUpstream} Report this to the operator in your first reply.`;
  }

  async function check(ctx, systemPrompt = ctx.getSystemPrompt()) {
    // OMP drops AGENTS.md from task subagents; the parent hands off their rules.
    if (ctx.agent.kind !== "main") return;
    const home = homedir();
    const launchRoot = await realpath(join(home, "myParcelle")).catch(() => undefined);
    const git = (...args) => pi.exec("git", args, { cwd: ctx.cwd, timeout: 2000 });
    const location = await git("rev-parse", "--path-format=absolute", "--show-toplevel", "--git-common-dir");
    if (location.code !== 0) {
      const cwd = await realpath(ctx.cwd).catch(() => undefined);
      if (launchRoot && (cwd === launchRoot || cwd?.startsWith(`${launchRoot}/`))) {
        return unknown(stateReasons["checkout-missing"]);
      }
      return;
    }
    const [root, common] = location.stdout.trimEnd().split("\n");
    const isLaunch = root === launchRoot;
    const remote = await git("remote", "get-url", "--all", "origin");
    const trusted = remote.code === 0 && remote.stdout.replace(/\n$/, "") === canonicalUrl;
    if (!trusted) return isLaunch ? unknown(stateReasons["origin-mismatch"]) : undefined;

    const statePath = join(process.env.XDG_STATE_HOME || join(home, ".local/state"), "atyrode/myparcelle-freshness.json");
    const observation = await observe(statePath);
    let problem = observation.problem;
    if (!problem) {
      const identity = await stat(common, { bigint: true }).catch(() => undefined);
      if (!identity || `${identity.dev}:${identity.ino}` !== observation.repository) {
        problem = "the recorded result belongs to another clone";
      }
    }
    const tracking = await git("for-each-ref", "--format=%(refname) %(objectname) %(symref)", trackingRef);
    const [ref, revision, symbolic] = tracking.stdout.trimEnd().split(" ");
    if (tracking.code !== 0 || ref !== trackingRef || !oid.test(revision) || symbolic) {
      return unknown(problem ?? "cannot identify a direct local origin/main ref");
    }
    if (!problem && revision !== observation.revision) {
      problem = "local origin/main does not match the recorded revision";
    }
    const upstream = await git("show", `${revision}:AGENTS.md`);
    if (upstream.code !== 0) return unknown(problem ?? "cannot read rules at local origin/main");
    const opener = `<file path="${join(root, "AGENTS.md")}">`;
    const differs = loadedDocument(systemPrompt, opener) !== prompt.format(prompt.closeCodeFence(upstream.stdout));
    if (problem) return unknown(problem, differs);
    if (differs) {
      return `The loaded myParcelle repository rules differ from the last observed upstream rules. ${verifyUpstream} Follow the verified rules. Tell the operator in your first reply. ${freshWorktree}`;
    }
    if (!isLaunch) return;
    const count = await git("rev-list", "--count", `HEAD..${revision}`);
    if (count.code !== 0 || !/^\d+$/.test(count.stdout.trim())) {
      return unknown("cannot count how far the current checkout is behind");
    }
    const behind = Number(count.stdout.trim());
    if (behind > 0) {
      return `myParcelle launch folder is ${behind} ${behind === 1 ? "commit" : "commits"} behind main; the rules match. Do not read or run files from this folder as current. ${verifyUpstream} ${freshWorktree}`;
    }
  }

  async function notify(_event, ctx) {
    const content = await check(ctx);
    if (content) pi.sendMessage(payload(content));
  }

  pi.on("session_start", notify);
  pi.on("session_switch", (event, ctx) => {
    // In the pinned harness resume fires before replacing messages and the base
    // prompt. Do not inspect or append to that still-departing conversation.
    pendingResume = event.reason === "resume";
    if (event.reason === "new") return notify(event, ctx);
  });
  pi.on("input", (event, ctx) => {
    if (!pendingResume) return;
    pendingResume = false;
    return notify(event, ctx);
  });
  pi.on("before_agent_start", async (event, ctx) => {
    if (!pendingResume || event.reason !== "prompt") return;
    pendingResume = false;
    const content = await check(ctx, event.systemPrompt);
    if (content) return { message: payload(content) };
  });
}
