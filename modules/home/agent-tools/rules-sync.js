import { getAgentDir } from "@oh-my-pi/pi-utils";
import { createHash } from "node:crypto";
import { readFile, realpath, stat } from "node:fs/promises";
import { homedir } from "node:os";
import { isAbsolute, join } from "node:path";

const myParcelleEnabled = "@myParcelleEnabled@" === "true";
const canonicalUrl = "@canonicalUrl@";
const observerGit = "@observerGit@";
const observationDir = "@observationDir@";
const ovnfs = "@ovnfs@";
const maxAgeMs = Number("@maxAgeSeconds@") * 1000;
const observedRef = "refs/heads/main";
const checkoutName = /^[a-z0-9][a-z0-9._-]{0,63}$/;
const oid = /^(?:[a-f0-9]{40}|[a-f0-9]{64})$/;
const STATE_TYPE = "rules-sync-state";
const UPDATE_TYPE = "rules-sync-update";
const STATUS_KEY = "rules-sync";
const MAX_DELIVERY_BYTES = 48 * 1024;
const NOTICE_AFTER_MS = 60 * 60 * 1000;
const heldAction = "It stays where it is until that is undone, and whoever changed the folder puts it back, nobody else. "
  + "If that was you or an agent you started, keep the work in a checkout of your own and put the folder back "
  + "(a tracked file: `git show HEAD:PATH > PATH` there, as the git guards refuse `restore`). "
  + "If it was not, change nothing there.";
const failingAction = "The timer that moves it keeps failing; `systemctl --user status atyrode-myparcelle-fetch.service` "
  + "says more. If you or an agent you started changed the folder or its origin, put that back; if not, change "
  + "nothing there and tell the operator.";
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

const sha256 = (text) => createHash("sha256").update(text, "utf8").digest("hex");
const shortHash = (hash) => (typeof hash === "string" ? hash.slice(0, 12) : "none");
const hashBlob = (text, algorithm) => createHash(algorithm)
  .update(`blob ${Buffer.byteLength(text, "utf8")}\0`).update(text, "utf8").digest("hex");

async function readText(path) {
  if (!path) return null;
  try {
    return await readFile(path, "utf8");
  } catch {
    return null;
  }
}

async function readJson(path) {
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

// The launch checkout stops following main while something holds it or the timer's runs keep failing.
// Either often ends by itself; after an hour the sessions in the folder are told, once per cause.
function standstill(folder, since, cause, action) {
  if (!(Date.now() - Date.parse(since) >= NOTICE_AFTER_MS)) return;
  return { key: `${since} ${cause}`, text: `${folder} has not followed origin/main since ${since}. ${cause}\n\n${action}` };
}

function isHashOrNull(value) {
  return value === null || (typeof value === "string" && /^[a-f0-9]{64}$/.test(value));
}

function isValidState(value) {
  return value !== null
    && typeof value === "object"
    && !Array.isArray(value)
    && isHashOrNull(value.personalInitialHash)
    && isHashOrNull(value.personalDeliveredHash)
    && isHashOrNull(value.projectInitialHash)
    && isHashOrNull(value.projectDeliveredHash)
    && (value.lastCompactionId === null || typeof value.lastCompactionId === "string");
}

function readBranchSnapshot(ctx) {
  const branch = ctx?.sessionManager?.getBranch?.() ?? [];
  let state = null;
  let hasAssistantMessage = false;
  let latestCompactionId = null;
  for (const entry of branch) {
    if (!entry || typeof entry !== "object") continue;
    if (entry.type === "custom" && entry.customType === STATE_TYPE && isValidState(entry.data)) {
      state = entry.data;
    } else if (entry.type === "message" && entry.message?.role === "assistant") {
      hasAssistantMessage = true;
    } else if (entry.type === "compaction" && typeof entry.id === "string") {
      latestCompactionId = entry.id;
    }
  }
  return { state, hasAssistantMessage, latestCompactionId };
}

function setStatus(ctx, text) {
  ctx?.ui?.setStatus?.(STATUS_KEY, text);
}

export default function rulesSync(pi) {
  let turnHandledByBeforeStart = false;
  let continueChecked = false;
  let continuePayload;

  function resetTurnState() {
    turnHandledByBeforeStart = false;
    continueChecked = false;
    continuePayload = undefined;
  }

  async function readPersonalPolicy() {
    const text = await readText(join(getAgentDir(), "AGENTS.md"));
    return text !== null ? { hash: sha256(text), text } : { hash: null, text: null };
  }

  async function resolveProjectPolicy(ctx) {
    const git = (...args) => pi.exec("env", [...gitEnvironment, "GIT_NO_LAZY_FETCH=1", "GIT_OPTIONAL_LOCKS=0",
      "git", "--no-replace-objects", ...args], { cwd: ctx.cwd, timeout: 2000 });
    const locate = async (...prefix) => {
      const location = await git(...prefix, "rev-parse", "--path-format=absolute", "--show-toplevel", "--git-common-dir");
      if (location.code !== 0) return;
      const parts = location.stdout.slice(0, -1).split("\n");
      if (parts.length === 2) return parts;
    };
    const [root, common] = await locate() ?? [];
    const launchRoot = myParcelleEnabled
      ? await realpath(join(homedir(), "myParcelle")).catch(() => undefined)
      : undefined;
    if (!root || (launchRoot && launchRoot.startsWith(`${root}/`))) {
      if (myParcelleEnabled && launchRoot) {
        const cwd = await realpath(ctx.cwd).catch(() => undefined);
        if (cwd === launchRoot || cwd?.startsWith(`${launchRoot}/`)) {
          return {
            local: { hash: null, text: null },
            target: null,
            skipProject: true,
            statusProblem: stateReasons["checkout-missing"],
          };
        }
      }
      if (!root) {
        return {
          local: { hash: null, text: null },
          target: { hash: null, text: null, source: "none" },
          skipProject: false,
          statusProblem: undefined,
        };
      }
    }

    const localText = await readText(join(root, "AGENTS.md"));
    const local = localText !== null ? { hash: sha256(localText), text: localText } : { hash: null, text: null };

    if (!myParcelleEnabled) {
      return {
        local,
        target: { ...local, source: "disk" },
        skipProject: false,
        statusProblem: undefined,
      };
    }

    const remote = await git("remote", "get-url", "--all", "origin");
    const canonicalOrigin = (result) => result.code === 0 && result.stdout === `${canonicalUrl}\n`;
    const hasCanonicalOrigin = canonicalOrigin(remote);
    const hint = await git("config", "--local", "--get", "ovnfs.checkout");
    let observedCommon = common;
    if (hint.code === 0 && ovnfs) {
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
        if (hasCanonicalOrigin) {
          return {
            local,
            target: null,
            skipProject: true,
            statusProblem: "cannot verify the ovnfs checkout's source repository",
          };
        }
      } else {
        observedCommon = sourceRepo[1];
        if (hasCanonicalOrigin && !canonicalOrigin(await git("-C", sourceRoot, "remote", "get-url", "--all", "origin"))) {
          return {
            local,
            target: null,
            skipProject: true,
            statusProblem: "the ovnfs source origin is not the canonical repository",
          };
        }
      }
    }

    const identity = await stat(observedCommon, { bigint: true }).catch(() => undefined);
    const id = identity && `${identity.dev}:${identity.ino}`;
    const runtime = process.env.XDG_RUNTIME_DIR;
    const statePath = runtime && join(runtime, observationDir, "freshness.json");
    const observedState = await readJson(statePath);
    const isLaunch = root === launchRoot;
    const serviceState = async () => {
      const status = await pi.exec("systemctl", [
        "--user", "show", "atyrode-myparcelle-fetch.service",
        "--property=LoadState,ActiveState,Result,ExecMainCode,ExecMainStatus",
      ], { cwd: ctx.cwd, timeout: 2000 }).catch(() => undefined);
      if (status?.code === 0) return new Map(status.stdout.trimEnd().split("\n").map((line) => line.split("=", 2)));
    };
    // The runs have failed since the last one that observed the folder, or since the first one. `since` is
    // left open when no past time says so: the session then counts from when it first saw the failure.
    const outage = async (problem) => {
      if (!isLaunch) return;
      // While a run is under way its receipt is absent: that is no failure.
      if ((await serviceState())?.get("ActiveState") === "activating") return;
      const since = (await readText(statePath && `${statePath}.ok`))?.trim();
      return { folder: root, since: Date.parse(since) <= Date.now() ? since : undefined,
        cause: `What fails: ${problem}`, action: failingAction };
    };
    if (!hasCanonicalOrigin) {
      if (isLaunch || (id && (id === repositoryId(observedState)
        || (statePath && id === repositoryId(await readJson(`${statePath}.previous`)))))) {
        return {
          local,
          target: null,
          skipProject: true,
          statusProblem: stateReasons["origin-mismatch"],
          halt: await outage(stateReasons["origin-mismatch"]),
        };
      }
      const launch = launchRoot && await locate("-C", launchRoot);
      if (launch?.[0] === launchRoot && launch?.[1] === observedCommon) {
        return {
          local,
          target: null,
          skipProject: true,
          statusProblem: stateReasons["origin-mismatch"],
        };
      }
      return {
        local,
        target: { ...local, source: "disk" },
        skipProject: false,
        statusProblem: undefined,
      };
    }

    let halt;
    let observed = false;
    const fail = (statusProblem) => ({ local, target: null, skipProject: true, statusProblem, halt, observed });
    const observation = observe(observedState);
    if (observation.problem) {
      halt = await outage(observation.problem);
      return fail(observation.problem);
    }
    if (id !== observation.repository) return fail("the recorded result belongs to another clone");

    // A readable receipt can survive failure before rotation. Only the
    // manager can tell whether the latest service invocation completed.
    const service = await serviceState();
    if (!service) return fail("cannot verify the timer service result");
    if (service.get("LoadState") !== "loaded" || service.get("ActiveState") !== "inactive"
      || service.get("Result") !== "success" || service.get("ExecMainCode") !== "1" || service.get("ExecMainStatus") !== "0") {
      const problem = "the latest timer service run did not complete successfully";
      halt = await outage(problem);
      return fail(problem);
    }
    observed = true;
    // Before the rules checks: what holds the folder can be the very change that fails one of them.
    const { held, heldSince } = observedState;
    if (isLaunch && typeof held === "string" && typeof heldSince === "string") {
      halt = { folder: root, since: heldSince, cause: `What holds it: ${held}`, action: heldAction };
    }

    const cache = `--git-dir=${observerGit}`;
    const tracking = await git(cache, "for-each-ref", "--format=%(refname) %(objectname) %(symref)", observedRef);
    if (tracking.code !== 0 || tracking.stdout !== `${observedRef} ${observation.revision} \n`) {
      return fail("observer main does not match the recorded revision");
    }
    const upstream = await git(cache, "cat-file", "blob", `${observation.revision}:AGENTS.md`);
    if (upstream.code !== 0) return fail("cannot read the original observed rules");
    const algorithm = observation.rules.length === 40 ? "sha1" : "sha256";
    const blobHash = hashBlob(upstream.stdout, algorithm);
    if (blobHash !== observation.rules) return fail("the observed rules do not match the recorded blob");

    const upstreamHash = sha256(upstream.stdout);
    let headBlobHash;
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
      if (rev === "HEAD") {
        if (blob === observation.rules) {
          headBlobHash = upstreamHash;
        } else {
          const headDoc = await git("cat-file", "blob", `${hex}:AGENTS.md`);
          if (headDoc.code === 0) headBlobHash = sha256(headDoc.stdout);
        }
      }
      if (blob === observation.rules) return;
      if ((await git(cache, "merge-base", "--is-ancestor", hex, observation.revision)).code !== 0) {
        return `the checkout's committed AGENTS.md at ${rev} differs from the observed upstream rules and is not provably older`;
      }
    };
    const policyProblem = await policyOlder("HEAD") ?? await policyOlder("refs/remotes/origin/main");
    if (policyProblem) return fail(policyProblem);

    // Do not overwrite uncommitted local AGENTS.md edits that match neither HEAD nor upstream.
    if (local.hash !== null && local.hash !== upstreamHash && headBlobHash !== undefined && local.hash !== headBlobHash) {
      return fail("uncommitted local AGENTS.md edits differ from HEAD and observed upstream");
    }

    return {
      local,
      target: {
        hash: upstreamHash,
        text: upstream.stdout,
        source: "myParcelle-upstream",
        revision: observation.revision,
        checked: observation.checked,
      },
      skipProject: false,
      statusProblem: undefined,
      halt,
      observed,
    };
  }

  async function sync(ctx, mode) {
    if (ctx.agent?.kind !== "main") return undefined;
    const [personal, project, branch] = await Promise.all([
      readPersonalPolicy(),
      resolveProjectPolicy(ctx),
      Promise.resolve(readBranchSnapshot(ctx)),
    ]);

    let state;
    let stateDirty = false;
    if (branch.state) {
      state = { ...branch.state };
      if (branch.latestCompactionId && branch.latestCompactionId !== state.lastCompactionId) {
        if (state.personalDeliveredHash !== state.personalInitialHash) {
          state.personalDeliveredHash = state.personalInitialHash;
        }
        if (state.projectDeliveredHash !== state.projectInitialHash) {
          state.projectDeliveredHash = state.projectInitialHash;
        }
        state.lastCompactionId = branch.latestCompactionId;
        stateDirty = true;
      }
    } else if (branch.hasAssistantMessage) {
      // Legacy resumed session created before rules-sync-state existed.
      state = {
        personalInitialHash: null,
        personalDeliveredHash: null,
        projectInitialHash: null,
        projectDeliveredHash: null,
        lastCompactionId: branch.latestCompactionId,
      };
      stateDirty = true;
    } else {
      // Brand-new session: snapshot the local disk files as initial/delivered baseline.
      state = {
        personalInitialHash: personal.hash,
        personalDeliveredHash: personal.hash,
        projectInitialHash: project.local.hash,
        projectDeliveredHash: project.local.hash,
        lastCompactionId: branch.latestCompactionId,
      };
      stateDirty = true;
    }

    // A failure nothing dates is counted from when this session first saw it, until a run succeeds again.
    const { halt } = project;
    const firstSeen = halt && !halt.since ? state.failingSince ?? new Date().toISOString() : undefined;
    if (firstSeen && firstSeen !== state.failingSince) {
      state.failingSince = firstSeen;
      stateDirty = true;
    } else if (project.observed && state.failingSince) {
      delete state.failingSince;
      stateDirty = true;
    }
    const due = halt && standstill(halt.folder, halt.since ?? firstSeen, halt.cause, halt.action);

    const sections = [];
    const nextState = { ...state };
    if (personal.hash !== state.personalDeliveredHash) {
      sections.push(
        personal.text !== null
          ? `Updated personal AGENTS.md (hash ${shortHash(state.personalDeliveredHash)} -> ${shortHash(personal.hash)}) supersedes the earlier copy for this session:\n\n${personal.text}`
          : `Personal AGENTS.md was removed (hash ${shortHash(state.personalDeliveredHash)} -> none).`,
      );
      nextState.personalDeliveredHash = personal.hash;
    }
    if (!project.skipProject && project.target && project.target.hash !== state.projectDeliveredHash) {
      if (project.target.text !== null) {
        const heading = project.target.source === "myParcelle-upstream"
          ? `Updated myParcelle AGENTS.md at ${project.target.revision} (observed ${project.target.checked}, hash ${shortHash(state.projectDeliveredHash)} -> ${shortHash(project.target.hash)})`
          : `Updated repository AGENTS.md (hash ${shortHash(state.projectDeliveredHash)} -> ${shortHash(project.target.hash)})`;
        sections.push(`${heading} supersedes the earlier copy for this session:\n\n${project.target.text}`);
      } else {
        sections.push(`Repository AGENTS.md was removed (hash ${shortHash(state.projectDeliveredHash)} -> none).`);
      }
      nextState.projectDeliveredHash = project.target.hash;
    }
    if (due && !state.told?.includes(due.key)) {
      sections.push(due.text);
      // Several causes can take turns: remember more than the last one.
      nextState.told = [...(state.told ?? []), due.key].slice(-8);
    }

    let statusText = project.statusProblem ? `rules-sync: ${project.statusProblem}` : undefined;
    if (sections.length > 0) {
      const content = sections.join("\n\n---\n\n");
      const bytes = Buffer.byteLength(content, "utf8");
      if (bytes > MAX_DELIVERY_BYTES) {
        const sizeProblem = `update exceeds 48 KiB limit (${bytes} bytes); skipped`;
        statusText = statusText ? `${statusText}; ${sizeProblem}` : `rules-sync: ${sizeProblem}`;
        setStatus(ctx, statusText);
        if (stateDirty && mode === "persist") {
          pi.appendEntry(STATE_TYPE, state);
        }
        return undefined;
      }
      setStatus(ctx, statusText);
      if (mode === "persist") {
        pi.appendEntry(STATE_TYPE, nextState);
      }
      return {
        customType: UPDATE_TYPE,
        content,
        display: false,
        details: {
          personalHash: personal.hash,
          projectHash: project.skipProject ? undefined : project.target?.hash,
          standstill: due?.key,
        },
      };
    }

    setStatus(ctx, statusText);
    if (stateDirty) {
      pi.appendEntry(STATE_TYPE, state);
    }
    return undefined;
  }

  pi.on("before_agent_start", async (event, ctx) => {
    if (event?.reason === "revive" || ctx.agent?.kind !== "main") return;
    turnHandledByBeforeStart = true;
    continueChecked = false;
    continuePayload = undefined;
    const message = await sync(ctx, "persist");
    if (message) return { message };
  });

  pi.on("context", async (event, ctx) => {
    if (ctx.agent?.kind !== "main" || turnHandledByBeforeStart) return;
    if (!continueChecked) {
      continueChecked = true;
      continuePayload = await sync(ctx, "ephemeral");
    }
    if (!continuePayload) return;
    const alreadyPresent = event.messages.some(
      (message) => message?.role === "custom"
        && message.customType === UPDATE_TYPE
        && message.details?.personalHash === continuePayload.details.personalHash
        && message.details?.projectHash === continuePayload.details.projectHash
        && message.details?.standstill === continuePayload.details.standstill,
    );
    if (alreadyPresent) return;
    return {
      messages: [
        ...event.messages,
        {
          role: "custom",
          customType: UPDATE_TYPE,
          content: continuePayload.content,
          display: false,
          details: continuePayload.details,
          timestamp: Date.now(),
        },
      ],
    };
  });

  pi.on("session_compact", (event, ctx) => {
    if (ctx.agent?.kind !== "main") return;
    const branch = readBranchSnapshot(ctx);
    if (branch.state) {
      const compactionId = event?.compactionEntry?.id ?? branch.latestCompactionId ?? null;
      if (!compactionId || compactionId !== branch.state.lastCompactionId) {
        pi.appendEntry(STATE_TYPE, {
          ...branch.state,
          personalDeliveredHash: branch.state.personalInitialHash,
          projectDeliveredHash: branch.state.projectInitialHash,
          lastCompactionId: compactionId,
        });
      }
    }
    resetTurnState();
  });

  pi.on("agent_end", resetTurnState);
  pi.on("session_switch", resetTurnState);
}
