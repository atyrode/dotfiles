import { getAgentDir, prompt } from "@oh-my-pi/pi-utils";
import { createHash } from "node:crypto";
import { readFile, realpath, stat } from "node:fs/promises";
import { homedir } from "node:os";
import { join } from "node:path";

const canonicalUrl = "@canonicalUrl@";
const maxAgeMs = Number("@maxAgeSeconds@") * 1000;
const observedRef = "refs/heads/main";
const oid = /^(?:[a-f0-9]{40}|[a-f0-9]{64})$/;
const verifyUpstream = `Before working, verify canonical main with \`git ls-remote --exit-code ${canonicalUrl} refs/heads/main\`, then read \`git --no-replace-objects show <verified-commit>:AGENTS.md\`. If the commit is missing, fetch in an independent clone. Stop if you cannot verify the rules.`;
const freshWorktree = "From a repository with the verified commit, use `git worktree add -b <branch> <new-path> <verified-commit>`; leave the launch checkout alone.";
const customType = "myparcelle-freshness";
const stateReasons = {
  "checkout-missing": "the launch checkout is missing or unreadable",
  "origin-mismatch": "origin is not the canonical repository",
  "fetch-failed": "the last fetch failed",
  "rules-unreadable": "the last run could not read HEAD and upstream rules",
};
const gitEnvironment = [
  "GIT_DIR", "GIT_COMMON_DIR", "GIT_WORK_TREE", "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES",
  "GIT_GRAFT_FILE", "GIT_SHALLOW_FILE", "GIT_CONFIG", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT", "GIT_NAMESPACE",
].flatMap((key) => ["-u", key]);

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
  const { reason, revision, rules, repository, head, behind, rulesDiffer } = state;
  if (reason !== null || ![revision, rules, head].every((id) => typeof id === "string" && oid.test(id))
    || revision.length !== rules.length || revision.length !== head.length
    || typeof repository !== "string" || !/^\d+:\d+$/.test(repository)
    || !Number.isSafeInteger(behind) || behind < 0 || typeof rulesDiffer !== "boolean") {
    return { problem: "timer state is malformed" };
  }
  return { revision, rules, repository, head, behind };
}

const render = (text) => prompt.format(prompt.closeCodeFence(text));
const boundary = /^\s*<\/?(?:repo-rules|file)\b/m;

async function loadedDocument(systemPrompt, path) {
  const blocks = systemPrompt.filter((block) => /^\s*<\/?repo-rules\b/m.test(block));
  if (blocks.length !== 1) return;
  const sections = [...blocks[0].matchAll(/^[ \t]*<\/?repo-rules\b[^\n]*/gm)];
  if (sections.length !== 2 || sections[0][0] !== "<repo-rules>" || sections[1][0] !== "</repo-rules>") return;
  const prefix = "<repo-rules>\nMUST follow these context files for all tasks:\n";
  const start = sections[0].index;
  if (!blocks[0].startsWith(prefix, start)) return;
  let contents = blocks[0].slice(start + prefix.length, sections[1].index);

  // The format does not escape tags in document bodies. In the supported
  // layout the root is the only project document, optionally preceded by
  // the user-owned AGENTS.md whose rendered bytes we can verify independently.
  const userPath = join(getAgentDir(), "AGENTS.md");
  const userOpener = `<file path="${userPath}">\n`;
  if (contents.startsWith(userOpener)) {
    const user = await readFile(userPath, "utf8").catch(() => undefined);
    if (user === undefined) return;
    const body = render(user);
    const userBlock = `${userOpener}${body}\n</file>\n`;
    if (boundary.test(body) || !contents.startsWith(userBlock)) return;
    contents = contents.slice(userBlock.length);
  }
  const opener = `<file path="${path}">\n`;
  const closer = "\n</file>\n";
  if (!contents.startsWith(opener) || !contents.endsWith(closer)) return;
  const body = contents.slice(opener.length, -closer.length);
  if (!body || boundary.test(body)) return;
  return body;
}

export default function myParcelleRules(pi) {
  let verdict;

  function unknown(problem) {
    return `myParcelle freshness is unknown: ${problem}. ${verifyUpstream} Report this to the operator in your first reply.`;
  }

  async function check(ctx) {
    // OMP drops AGENTS.md from task subagents; the parent hands off their rules.
    if (ctx.agent.kind !== "main") return;
    const home = homedir();
    const launchRoot = await realpath(join(home, "myParcelle")).catch(() => undefined);
    const git = (...args) => pi.exec("env", [...gitEnvironment, "GIT_NO_LAZY_FETCH=1", "GIT_OPTIONAL_LOCKS=0",
      "git", "--no-replace-objects", ...args], { cwd: ctx.cwd, timeout: 2000 });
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
    if (!trusted) {
      // An origin rename affects every linked worktree. Determine association
      // independently of the remote name before ignoring an unrelated repo.
      if (!isLaunch && !launchRoot) return;
      if (!isLaunch) {
        const launch = await git("-C", launchRoot, "rev-parse", "--path-format=absolute", "--git-common-dir");
        if (launch.code !== 0 || launch.stdout !== `${common}\n`) return;
      }
      return unknown(stateReasons["origin-mismatch"]);
    }

    const statePath = join(process.env.XDG_STATE_HOME || join(home, ".local/state"), "atyrode/myparcelle-freshness.json");
    const observation = await observe(statePath);
    if (observation.problem) return unknown(observation.problem);
    const identity = await stat(common, { bigint: true }).catch(() => undefined);
    if (!identity || `${identity.dev}:${identity.ino}` !== observation.repository) {
      return unknown("the recorded result belongs to another clone");
    }

    const cache = `--git-dir=${statePath.replace(/\.json$/, ".git")}`;
    const tracking = await git(cache, "for-each-ref", "--format=%(refname) %(objectname) %(symref)", observedRef);
    if (tracking.code !== 0 || tracking.stdout !== `${observedRef} ${observation.revision} \n`) {
      return unknown("observer main does not match the recorded revision");
    }
    const upstream = await git(cache, "cat-file", "blob", `${observation.revision}:AGENTS.md`);
    if (upstream.code !== 0) return unknown("cannot read the original observed rules");
    const bytes = Buffer.from(upstream.stdout, "utf8");
    const hash = createHash(observation.rules.length === 40 ? "sha1" : "sha256")
      .update(`blob ${bytes.length}\0`).update(bytes).digest("hex");
    if (hash !== observation.rules) return unknown("the observed rules do not match the recorded blob");

    const expected = render(upstream.stdout);
    const loaded = await loadedDocument(ctx.getSystemPrompt(), join(root, "AGENTS.md"));
    if (loaded === undefined || !expected || boundary.test(expected)) {
      return unknown("the loaded repository rules cannot be identified unambiguously");
    }
    if (isLaunch) {
      const currentHead = await git("rev-parse", "--verify", "HEAD^{commit}");
      if (currentHead.code !== 0 || currentHead.stdout !== `${observation.head}\n`) {
        return unknown("the launch HEAD changed since the observation");
      }
    }
    if (loaded !== expected) {
      return `The loaded myParcelle repository rules differ from the last observed upstream rules. ${verifyUpstream} Follow the verified rules. Tell the operator in your first reply. ${freshWorktree}`;
    }
    if (!isLaunch) return;
    const { behind } = observation;
    if (behind > 0) {
      return `myParcelle launch folder is ${behind} ${behind === 1 ? "commit" : "commits"} behind main; the rules match. Do not read or run files from this folder as current. ${verifyUpstream} ${freshWorktree}`;
    }
  }

  // The context transform is on the provider path for both typed input and
  // bare agent.continue(), after a switched session has installed its prompt.
  // Recheck each run and keep the verdict out of persisted conversation history.
  const reset = () => { verdict = undefined; };
  pi.on("agent_start", reset);
  pi.on("session_switch", reset);
  pi.on("context", async (event, ctx) => {
    verdict ??= check(ctx);
    const content = await verdict;
    const messages = event.messages.filter((message) => message.role !== "custom" || message.customType !== customType);
    if (content) messages.push({ role: "custom", customType, content, display: false, timestamp: Date.now() });
    if (messages.length !== event.messages.length || content) return { messages };
  });
}
