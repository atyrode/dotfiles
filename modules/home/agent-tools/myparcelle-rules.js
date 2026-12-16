import { Tokenizer } from "@oh-my-pi/pi-agent-core";
import { AgentRegistry } from "@oh-my-pi/pi-coding-agent/registry/agent-registry";
import { getAgentDir, prompt } from "@oh-my-pi/pi-utils";
import { createHash } from "node:crypto";
import { readFile, realpath, stat } from "node:fs/promises";
import { homedir } from "node:os";
import { dirname, isAbsolute, join } from "node:path";

const canonicalUrl = "@canonicalUrl@";
const observerGit = "@observerGit@";
const observationDir = "@observationDir@";
const ovnfs = "@ovnfs@";
const maxAgeMs = Number("@maxAgeSeconds@") * 1000;
const observedRef = "refs/heads/main";
const checkoutName = /^[a-z0-9][a-z0-9._-]{0,63}$/;
const oid = /^(?:[a-f0-9]{40}|[a-f0-9]{64})$/;
const verifyUpstream = `Verify canonical main manually at the start of repository work and before a consequential action (merge, release or policy change), not before each command; a repeated notice is not a new verification request. Run \`git ls-remote --exit-code ${canonicalUrl} refs/heads/main\`, then read \`GIT_NO_LAZY_FETCH=1 git --no-replace-objects show <verified-commit>:AGENTS.md\`. If objects are missing, fetch and read in an independent clone. Stop if you cannot verify the rules.`;
const freshCheckout = "Keep using an existing isolated checkout. For new work, from a repository outside the ovnfs mount with the verified commit, use `ovnfs new --rev <verified-commit>` when ovnfs is available; otherwise use `git worktree add -b <branch> <new-path> <verified-commit>`. Leave the launch checkout alone.";
const customType = "myparcelle-freshness";
const stateReasons = {
  "checkout-missing": "the launch checkout is missing or unreadable",
  "checkout-changed": "the launch checkout changed during the observation",
  "origin-mismatch": "origin is not the canonical repository",
  "fetch-failed": "the last fetch failed",
  "rules-unreadable": "the last run could not read HEAD and upstream rules",
};
const gitEnvironment = [
  "GIT_DIR", "GIT_COMMON_DIR", "GIT_WORK_TREE", "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES",
  "GIT_GRAFT_FILE", "GIT_SHALLOW_FILE", "GIT_CONFIG", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT", "GIT_NAMESPACE",
].flatMap((key) => ["-u", key]);

async function readState(path) {
  if (!path) return null;
  return readFile(path, "utf8").then(JSON.parse).catch(() => null);
}

function repositoryId(state) {
  return typeof state?.repository === "string" && /^\d+:\d+$/.test(state.repository) ? state.repository : undefined;
}

function observe(state) {
  if (!state) return { problem: "timer state is missing, unreadable or malformed" };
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
    || !repositoryId(state) || !Number.isSafeInteger(behind) || behind < 0 || typeof rulesDiffer !== "boolean"
    || (head === revision && (behind !== 0 || rulesDiffer))) {
    return { problem: "timer state is malformed" };
  }
  return { revision, rules, repository, checked: state.checked };
}

const render = (text) => prompt.format(prompt.closeCodeFence(text));
const hashBlob = (text, algorithm) => createHash(algorithm)
  .update(`blob ${Buffer.byteLength(text, "utf8")}\0`).update(text, "utf8").digest("hex");
const boundary = /^\s*<\/?(?:repo-rules|file)\b/m;

async function loadedDocument(ctx, root) {
  const systemPrompt = ctx.getSystemPrompt();
  const tagged = (block) => /^\s*<\/?repo-rules\b/m.test(block);
  const index = systemPrompt.findIndex(tagged);
  if (index === -1 || index !== systemPrompt.findLastIndex(tagged)) return;
  const block = systemPrompt[index];
  const sections = [...block.matchAll(/^[ \t]*<\/?repo-rules\b[^\n]*/gm)];
  if (sections.length !== 2 || sections[0][0] !== "<repo-rules>" || sections[1][0] !== "</repo-rules>") return;
  const prefix = "<repo-rules>\nMUST follow these context files for all tasks:\n";
  if (!block.startsWith(prefix, sections[0].index)) return;

  // Only OMP's render-time source ranges distinguish real envelopes from
  // boundary tags in loaded file text. Never consult today's personal file.
  const metadata = AgentRegistry.global().get(ctx.agent.id)?.session?.systemPromptSources;
  if (metadata?.blocks[index] !== block) return;
  const files = metadata.sources.filter((source) => source.kind === "instruction-files");
  if (files.length < 1 || files.length > 2) return;
  const project = files.at(-1);
  if (!/^\/[^"\n]*\/AGENTS\.md$/.test(project.label)) return;
  const parent = dirname(project.label);
  // OMP can preserve a symlink spelling in the envelope; Git reports the
  // physical root. Resolve the parent only, never read the live rules body.
  if (parent !== root && await realpath(parent).catch(() => undefined) !== root) return;
  if (files.length === 2 && files[0].label !== join(getAgentDir(), "AGENTS.md")) return;

  let next = sections[0].index + prefix.length;
  let body;
  const closer = "\n</file>";
  for (const file of files) {
    const opener = `<file path="${file.label}">\n`;
    const bodyEnd = file.end - closer.length;
    if (file.block !== index || file.start !== next ||
      !block.startsWith(opener, next) || !block.startsWith(closer + "\n", bodyEnd)) return;
    body = block.slice(next + opener.length, bodyEnd);
    if (!body || boundary.test(body)) return;
    next = file.end + 1;
  }
  if (next === sections[1].index) return body;
}

export default function myParcelleRules(pi) {
  let verdict;
  let tokenizer;
  let verifiedPrompt;
  let tokenizerModel;

  function unknown(problem) {
    return `myParcelle freshness is unknown: ${problem}. ${verifyUpstream} Tell the operator only if you cannot obtain the current rules, and do not repeat a notice already given in this session.`;
  }

  async function check(ctx) {
    // OMP drops AGENTS.md from task subagents; the parent hands off their rules.
    if (ctx.agent.kind !== "main") return;
    const home = homedir();
    const launchRoot = await realpath(join(home, "myParcelle")).catch(() => undefined);
    const git = (...args) => pi.exec("env", [...gitEnvironment, "GIT_NO_LAZY_FETCH=1", "GIT_OPTIONAL_LOCKS=0",
      "git", "--no-replace-objects", ...args], { cwd: ctx.cwd, timeout: 2000 });
    const locate = async (...prefix) => {
      const location = await git(...prefix, "rev-parse", "--path-format=absolute", "--show-toplevel", "--git-common-dir");
      if (location.code !== 0) return;
      const parts = location.stdout.slice(0, -1).split("\n");
      if (parts.length === 2) return parts;
    };
    const [root, common] = await locate() ?? [];
    if (!root || (launchRoot && launchRoot.startsWith(`${root}/`))) {
      const cwd = await realpath(ctx.cwd).catch(() => undefined);
      if (launchRoot && (cwd === launchRoot || cwd?.startsWith(`${launchRoot}/`))) {
        return unknown(stateReasons["checkout-missing"]);
      }
      if (!root) return;
    }

    const remote = await git("remote", "get-url", "--all", "origin");
    const canonicalOrigin = (result) => result.code === 0 && result.stdout === `${canonicalUrl}\n`;
    const hasCanonicalOrigin = canonicalOrigin(remote);
    // The local key is only a hint to query ovnfs; ordinary Git config can
    // claim any name or source. Require the registered checkout root and a
    // cwd-based lookup so Git repos nested inside a checkout cannot borrow it.
    const hint = await git("config", "--local", "--get", "ovnfs.checkout");
    let observedCommon = common;
    if (hint.code === 0) {
      const ovnfsJson = async (verb) => {
        try {
          const result = await pi.exec(ovnfs, ["--json", verb], { cwd: ctx.cwd, timeout: 2000 });
          if (result.code === 0) return JSON.parse(result.stdout);
        } catch {
          // A stopped daemon, timeout or malformed response supplies no identity.
        }
      };
      const name = hint.stdout.slice(0, -1);
      // status does not start ovnfs; source may autostart, so only query it
      // after confirming that the daemon is running and this is its mount.
      const daemon = checkoutName.test(name) && await ovnfsJson("status");
      const mountRoot = typeof daemon?.mount === "string" && isAbsolute(daemon.mount)
        ? await realpath(daemon.mount).catch(() => undefined) : undefined;
      const reply = mountRoot && join(mountRoot, name) === root && await ovnfsJson("source");
      const sourceRoot = reply?.checkout === name && typeof reply.source === "string" && isAbsolute(reply.source)
        ? await realpath(reply.source).catch(() => undefined) : undefined;
      const sourceRepo = sourceRoot && await locate("-C", sourceRoot);
      if (!sourceRepo || sourceRepo[0] !== sourceRoot) {
        if (hasCanonicalOrigin) return unknown("cannot verify the ovnfs checkout's source repository");
      } else {
        observedCommon = sourceRepo[1];
        if (hasCanonicalOrigin && !canonicalOrigin(await git("-C", sourceRoot, "remote", "get-url", "--all", "origin"))) {
          return unknown("the ovnfs source origin is not the canonical repository");
        }
      }
    }
    const identity = await stat(observedCommon, { bigint: true }).catch(() => undefined);
    const id = identity && `${identity.dev}:${identity.ino}`;
    const runtime = process.env.XDG_RUNTIME_DIR;
    const statePath = runtime && join(runtime, observationDir, "freshness.json");
    const state = await readState(statePath);
    const isLaunch = root === launchRoot;
    if (!hasCanonicalOrigin) {
      // A linked worktree shares its origin. An ovnfs checkout can have a
      // different one; only a known repository identity establishes scope.
      if (isLaunch || (id && (id === repositoryId(state)
        || (statePath && id === repositoryId(await readState(`${statePath}.previous`)))))) {
        return unknown(stateReasons["origin-mismatch"]);
      }
      const launch = launchRoot && await locate("-C", launchRoot);
      if (launch?.[0] === launchRoot && launch?.[1] === observedCommon) {
        return unknown(stateReasons["origin-mismatch"]);
      }
      return;
    }

    const observation = observe(state);
    if (observation.problem) return unknown(observation.problem);
    if (id !== observation.repository) return unknown("the recorded result belongs to another clone");

    // A readable receipt can survive failure before rotation. Only the
    // manager can tell whether the latest service invocation completed.
    const status = await pi.exec("systemctl", [
      "--user", "show", "atyrode-myparcelle-fetch.service",
      "--property=LoadState,ActiveState,Result,ExecMainCode,ExecMainStatus",
    ], { cwd: ctx.cwd, timeout: 2000 }).catch(() => undefined);
    if (status?.code !== 0) return unknown("cannot verify the timer service result");
    const service = new Map(status.stdout.trimEnd().split("\n").map((line) => line.split("=", 2)));
    if (service.get("LoadState") !== "loaded" || service.get("ActiveState") !== "inactive"
      || service.get("Result") !== "success" || service.get("ExecMainCode") !== "1" || service.get("ExecMainStatus") !== "0") {
      return unknown("the latest timer service run did not complete successfully");
    }

    const cache = `--git-dir=${observerGit}`;
    const tracking = await git(cache, "for-each-ref", "--format=%(refname) %(objectname) %(symref)", observedRef);
    if (tracking.code !== 0 || tracking.stdout !== `${observedRef} ${observation.revision} \n`) {
      return unknown("observer main does not match the recorded revision");
    }
    const upstream = await git(cache, "cat-file", "blob", `${observation.revision}:AGENTS.md`);
    if (upstream.code !== 0) return unknown("cannot read the original observed rules");
    const algorithm = observation.rules.length === 40 ? "sha1" : "sha256";
    const hash = hashBlob(upstream.stdout, algorithm);
    if (hash !== observation.rules) return unknown("the observed rules do not match the recorded blob");

    const expected = render(upstream.stdout);
    const loaded = await loadedDocument(ctx, root);
    if (loaded === undefined || !expected || boundary.test(expected)) {
      return unknown("the loaded repository rules cannot be identified unambiguously");
    }
    // Code drift is not policy drift: compare only committed AGENTS.md with the
    // observed blob. HEAD and the checkout's own refs/remotes/origin/main, when
    // present, are quiet while their policy is equal or provably older. Policy
    // that is newer, divergent or unprovable must never be replaced by (or
    // silently accepted as) the older cache. Ancestry is read only from the
    // observer, so a commit it never fetched fails closed.
    let knownLoaded = loaded === expected;
    const policyOlder = async (rev) => {
      const commit = await git("rev-parse", "--verify", "--quiet", `${rev}^{commit}`);
      if (commit.code !== 0) {
        if (rev !== "HEAD" && (await git("show-ref", "--exists", rev)).code === 2) return;
        return `cannot read the checkout's ${rev}`;
      }
      const hex = commit.stdout.slice(0, -1);
      if (!oid.test(hex)) return "cannot read the checkout HEAD";
      const entry = await git("ls-tree", "--full-tree", "--format=%(objectmode) %(objecttype) %(objectname)", hex, "AGENTS.md");
      if (entry.code !== 0) return "cannot read the checkout's committed rules";
      const blob = /^100(?:644|755) blob ([a-f0-9]+)\n$/.exec(entry.stdout)?.[1];
      if (!blob) return `cannot identify the committed AGENTS.md at ${rev}`;
      if (blob === observation.rules) return;
      if ((await git(cache, "merge-base", "--is-ancestor", hex, observation.revision)).code !== 0) {
        return `the checkout's committed AGENTS.md at ${rev} differs from the observed upstream rules and is not provably older`;
      }
      if (!knownLoaded) {
        const previous = await git(cache, "cat-file", "blob", `${hex}:AGENTS.md`);
        knownLoaded = previous.code === 0 && render(previous.stdout) === loaded;
        if (knownLoaded) verifiedPrompt = { text: loaded, revision: hex };
      }
    };
    const policyProblem = await policyOlder("HEAD") ?? await policyOlder("refs/remotes/origin/main");
    if (policyProblem) return unknown(policyProblem);
    if (loaded !== expected) {
      if (!knownLoaded && verifiedPrompt?.text === loaded) {
        knownLoaded = (await git(cache, "merge-base", "--is-ancestor", verifiedPrompt.revision, observation.revision)).code === 0;
      }
      if (!knownLoaded) return unknown("the loaded rules are not a verified older policy");
      return {
        preamble: `The loaded myParcelle AGENTS.md is stale (loaded prompt blob ${hashBlob(loaded, algorithm)}). The verified upstream AGENTS.md at ${observation.revision} (observed ${observation.checked}) follows, governs this run and supersedes the loaded myParcelle copy. ${freshCheckout}\n\n`,
        rules: upstream.stdout,
      };
    }
    verifiedPrompt = { text: loaded, revision: observation.revision };
  }

  async function replacementFits(ctx, messages, bytes) {
    // Charge one token per replacement byte and retain room for output and
    // framing. Count the actual outgoing messages, not the saved history:
    // pending input and /btw's side prompt may not be in the history yet.
    const model = ctx.model;
    if (!model || bytes > Math.min(32 * 1024, model.contextWindow / 2)) return false;
    const breakdown = await ctx.getContextBreakdown();
    if (!breakdown) return false;
    const fixedTokens = breakdown.categories.reduce((total, category) =>
      category.id === "messages" ? total : total + category.tokens, 0);
    if (tokenizerModel !== model) {
      tokenizer = new Tokenizer(model);
      tokenizerModel = model;
    }
    const used = Math.max(breakdown.usedTokens, fixedTokens + tokenizer.countMessages(messages));
    return bytes <= model.contextWindow - used - model.maxTokens - 1024;
  }

  // The context transform is on the provider path for both typed input and
  // bare agent.continue(), after a switched session has installed its prompt.
  // Recheck each run and keep the verdict out of persisted conversation history.
  const reset = () => { verdict = undefined; };
  pi.on("agent_start", reset);
  pi.on("session_switch", () => { reset(); verifiedPrompt = undefined; });
  pi.on("context", async (event, ctx) => {
    const result = await (ctx.isIdle() ? check(ctx) : (verdict ??= check(ctx)));
    const messages = event.messages.filter((message) => message.role !== "custom" || message.customType !== customType);
    let content = result;
    if (result?.rules) {
      const { preamble, rules } = result;
      const bytes = Buffer.byteLength(preamble) + Buffer.byteLength(rules);
      content = await replacementFits(ctx, messages, bytes)
        ? preamble + rules
        : unknown("the verified upstream rules exceed the safe model input budget");
    }
    if (content) messages.push({ role: "custom", customType, content, display: false, timestamp: Date.now() });
    if (messages.length !== event.messages.length || content) return { messages };
  });
}
