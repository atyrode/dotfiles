import { prompt } from "@oh-my-pi/pi-utils";
import { readFile, realpath } from "node:fs/promises";
import { homedir } from "node:os";
import { join } from "node:path";

const canonicalUrl = "@canonicalUrl@";
const maxAgeMs = Number("@maxAgeSeconds@") * 1000;
const updateCommand = 'git -C "$HOME/myParcelle" pull --ff-only origin main';
const stateReasons = {
  "checkout-missing": "the launch checkout is missing or unreadable",
  "origin-mismatch": "origin is not the canonical repository",
  "fetch-failed": "the last fetch failed",
  "rules-unreadable": "the last run could not read HEAD and upstream rules",
};

async function stateProblem(path) {
  let state;
  try {
    state = JSON.parse(await readFile(path, "utf8"));
  } catch {
    return "timer state is missing, unreadable or malformed";
  }
  const parsed = typeof state?.checked === "string" ? Date.parse(state.checked) : NaN;
  const age = Date.now() - parsed;
  if (!Number.isFinite(age) || age < 0 || new Date(parsed).toISOString().replace(".000Z", "Z") !== state.checked) {
    return "the timer timestamp is invalid";
  }
  if (age > maxAgeMs) return "the timer result is overdue";
  if (typeof state.reason === "string" && Object.hasOwn(stateReasons, state.reason)) {
    return stateReasons[state.reason];
  }
  if (state.reason !== null || typeof state.revision !== "string"
    || !/^(?:[a-f0-9]{40}|[a-f0-9]{64})$/.test(state.revision)
    || !Number.isSafeInteger(state.behind) || state.behind < 0 || typeof state.rulesDiffer !== "boolean") {
    return "timer state is malformed";
  }
}

function loadedDocument(ctx, opener) {
  const footer = ctx.getSystemPrompt().find((block) => block.includes("<repo-rules>"));
  const rules = footer?.split("<repo-rules>")[1]?.split("</repo-rules>")[0] ?? "";
  const start = rules.indexOf(`${opener}\n`);
  const closer = "\n</file>";
  const end = start < 0 ? -1 : rules.indexOf(closer, start + opener.length);
  return end < 0 ? undefined : rules.slice(start, end + closer.length);
}

export default function myParcelleRules(pi) {
  async function check(_event, ctx) {
    // OMP drops AGENTS.md from task subagents; the parent hands off their rules.
    if (ctx.agent.kind !== "main") return;
    const git = (...args) => pi.exec("git", args, { cwd: ctx.cwd, timeout: 2000 });
    const location = await git("rev-parse", "--show-toplevel");
    if (location.code !== 0) return;
    const root = location.stdout.trimEnd();
    const home = homedir();
    const launchRoot = await realpath(join(home, "myParcelle")).catch(() => undefined);
    const isLaunch = root === launchRoot;
    const remote = await git("remote", "get-url", "--all", "origin");
    const trusted = remote.code === 0 && remote.stdout.replace(/\n$/, "") === canonicalUrl;
    if (!isLaunch && !trusted) return;

    let problem, behind, outdated = false;
    if (isLaunch) {
      const statePath = join(process.env.XDG_STATE_HOME || join(home, ".local/state"), "atyrode/myparcelle-freshness.json");
      problem = await stateProblem(statePath);
    }
    if (trusted) {
      const upstream = await git("show", "refs/remotes/origin/main:AGENTS.md");
      if (upstream.code === 0) {
        const opener = `<file path="${join(root, "AGENTS.md")}">`;
        outdated = loadedDocument(ctx, opener) !== prompt.format(`${opener}\n${upstream.stdout}\n</file>`);
        if (isLaunch && !problem && !outdated) {
          const count = await git("rev-list", "--count", "HEAD..refs/remotes/origin/main");
          if (count.code === 0 && /^\d+$/.test(count.stdout.trim())) behind = Number(count.stdout.trim());
          else problem = "cannot count how far the current checkout is behind";
        }
      } else {
        problem ??= "cannot read rules from the local origin/main ref";
      }
    } else {
      problem = stateReasons["origin-mismatch"];
    }

    const unknown = problem ? `myParcelle freshness is unknown: ${problem}.` : "";
    let message;
    if (outdated) {
      message = `The loaded myParcelle repository rules are outdated or missing. Read \`git show origin/main:AGENTS.md\` now and follow it. Tell the operator in your first reply; once the launch checkout is on clean main, the operator can update it with \`${updateCommand}\`.`;
      if (unknown) message += ` ${unknown}`;
    } else if (unknown) {
      message = `${unknown} Verify the upstream rules before working and report this to the operator.`;
    } else if (behind > 0) {
      message = `myParcelle launch folder is ${behind} ${behind === 1 ? "commit" : "commits"} behind main; the rules match. Do not read or run files from this folder as current; work in a fresh worktree from origin/main.`;
    }
    if (message) pi.sendMessage({ customType: "myparcelle-freshness", content: message, display: true });
  }

  pi.on("session_start", check);
  pi.on("session_switch", (event, ctx) => {
    if (event.reason === "new" || event.reason === "resume") return check(event, ctx);
  });
}
