import { readFile, realpath } from "node:fs/promises";
import { homedir } from "node:os";
import { join } from "node:path";

// OMP trims trailing spaces, condenses blank lines and compacts Markdown
// tables on injection. Keep directive text and code indentation significant.
function comparable(body) {
  let fenced = false;
  return body.split("\n").flatMap((raw) => {
    const line = raw.trimEnd();
    const content = line.trimStart();
    if (/^(?:```|~~~)/.test(content)) {
      fenced = !fenced;
    } else if (!fenced) {
      if (!content) return [];
      if (content.startsWith("|") && content.endsWith("|")) {
        const separator = /^[\s|:-]+$/.test(content);
        const table = content.split("|").map((cell) => cell.trim());
        return [line.slice(0, line.length - content.length) + table
          .map((cell) => separator ? cell.replace(/-+/g, "---") : cell).join("|")];
      }
    }
    return [line];
  }).join("\n");
}

export default function myParcelleRules(pi) {
  pi.on("session_start", async (_event, ctx) => {
    // OMP intentionally drops AGENTS.md in task subagents. The parent policy
    // supplies those rules; do not generate a missing-file alarm in every child.
    if (ctx.agent.kind !== "main") return;
    const home = homedir();
    const statePath = join(process.env.XDG_STATE_HOME || join(home, ".local/state"), "atyrode/myparcelle-follow.json");
    const stateText = await readFile(statePath, "utf8").catch(() => undefined);
    if (!stateText) return;
    const location = await pi.exec("git", ["rev-parse", "--path-format=absolute", "--show-toplevel", "--git-common-dir"], {
      cwd: ctx.cwd, timeout: 2000,
    });
    if (location.code !== 0) return;
    const [root, common] = location.stdout.trimEnd().split("\n");
    const operatorGit = await realpath(join(home, "myParcelle/.git")).catch(() => undefined);
    if (!operatorGit || await realpath(common).catch(() => undefined) !== operatorGit) return;

    const state = JSON.parse(stateText);
    let reason = state.message;
    if (!reason) {
      const upstream = await pi.exec("git", ["show", "refs/remotes/origin/main:AGENTS.md"], { cwd: root, timeout: 2000 });
      const opener = `<file path="${join(root, "AGENTS.md")}">\n`;
      const footer = ctx.getSystemPrompt().find((block) => block.includes("<repo-rules>"));
      const prompt = footer?.split("<repo-rules>")[1]?.split("</repo-rules>")[0] ?? "";
      const start = prompt.indexOf(opener);
      const end = start < 0 ? -1 : prompt.indexOf("\n</file>", start + opener.length);
      if (upstream.code !== 0 || end < 0 || comparable(prompt.slice(start + opener.length, end)) !== comparable(upstream.stdout)) {
        reason = "the loaded repository rules are missing, different from fetched main, or could not be verified";
      }
    }
    if (reason) {
      pi.sendMessage({
        customType: "myparcelle-stale-rules",
        content: `myParcelle freshness warning: ${reason}. Stop and report this to the operator before any repository work.`,
        display: true,
      });
    }
  });
}
