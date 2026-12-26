// Refuses file-tool writes below ~/myParcelle, the folder agent sessions start in
// (docs/agent-tools.md#launch-folder-guard). It follows origin/main by itself, and a changed file there stops
// it from moving. It reads the paths a call names; what `bash` or an `eval` cell writes itself is not seen.

import { realpath } from "node:fs/promises";
import { homedir } from "node:os";
import { basename, dirname, join, resolve, sep } from "node:path";
import { fileURLToPath } from "node:url";

const canonicalUrl = "@canonicalUrl@";

// The real path of the deepest ancestor that exists, the rest appended: a new file has no real path of its own.
async function realTarget(path) {
  const rest = [];
  for (let head = path; head !== dirname(head); head = dirname(head)) {
    try {
      return join(await realpath(head), ...rest);
    } catch {
      rest.unshift(basename(head));
    }
  }
  return path;
}

/** The files an `edit` call names. */
function editTargets(input) {
  const text = typeof input.input === "string" ? input.input : "";
  const first = text.split("\n").find((line) => line.trim() && line.trim() !== "*** Begin Patch") ?? "";
  // One format's body rows can look like another's header: read only the headers of the format the text opens in.
  const headers = first.startsWith("@@:open ") ? /^@@:open (.+)$/gm
    : first.startsWith("*** ") ? /^\*\*\* (?:(?:Add|Update|Delete) File|Move to): (.+)$/gm
      : first.startsWith("[") ? /^(?:\[(.+?)(?:#[0-9A-Fa-f]{4})?\]|\s*MV (.+))$/gm
        : first.startsWith("# ") ? /^# (.+)$/gm
          : undefined;
  // OMP's own `path`/`paths` of a text payload take any `[…]` body row for a file, so they count only without headers.
  if (!headers) return [input.path, ...(input.paths ?? []), ...(input.edits ?? []).map((edit) => edit?.rename)];
  return Array.from(text.matchAll(headers), (match) => (match[1] ?? match[2]).trim().replace(/^"(.*)"$/, "$1"));
}

/** The paths a call would write. */
function writeTargets(toolName, input) {
  switch (toolName) {
    case "write":
      return [input.path];
    case "edit":
    case "apply_patch":
      return editTargets(input);
    case "ast_edit":
      // A pattern starts at the last directory named before its first wildcard.
      return [input.path, ...(input.paths ?? [])].map((path) =>
        typeof path === "string" ? path.replace(/[^/]*[*?[{].*$/s, "") || "." : path);
    case "lsp":
      if (input.action === "rename" && input.apply !== false) return [input.file];
      if (input.action === "rename_file" && input.apply !== false) return [input.file, input.new_name];
      return input.action === "code_actions" && input.apply === true ? [input.file] : [];
    default:
      return [];
  }
}

/** Absolute form of a tool path; undefined for internal URLs, which name no file of the host. */
function absolute(path, cwd) {
  let file = path.trim();
  if (file.startsWith("file://")) file = fileURLToPath(file);
  else if (/^[a-z][a-z0-9+.-]*:\/\//i.test(file)) return undefined;
  file = file.replace(/^@/, "");
  if (file === "~" || file.startsWith("~/")) file = homedir() + file.slice(1);
  return resolve(cwd, file);
}

export default function launchFolderGuard(pi) {
  pi.on("tool_call", async (event, ctx) => {
    const targets = writeTargets(event.toolName, event.input ?? {}).filter((path) => typeof path === "string" && path);
    if (targets.length === 0) return undefined;
    const folder = join(homedir(), "myParcelle");
    const roots = [folder, await realTarget(folder)];
    const inside = (path, directory) => path === directory || path.startsWith(directory.endsWith(sep) ? directory : directory + sep);
    const below = (path) => roots.some((root) => inside(path, root));
    // `ast_edit` rewrites everything under where it starts, so starting above the folder reaches into it.
    const above = (path) => event.toolName === "ast_edit" && roots.some((root) => inside(root, path));
    for (const target of targets) {
      const path = absolute(target, ctx.cwd);
      if (path === undefined) continue;
      const real = await realTarget(path);
      const within = below(path) || below(real);
      if (!within && !above(path) && !above(real)) continue;
      return {
        block: true,
        reason: `Launch folder guard: ${path} ${within ? "is inside" : "reaches into"} ${folder}, which follows origin/main by itself; nothing is written there. `
          + "Work in a checkout of your own: "
          + `\`checkout=$(atyrode ovnfs checkout NAME --repo ${folder} --origin ${canonicalUrl} --branch BRANCH)\`, `
          + "then give this tool the full path below that checkout: a relative path still resolves against the "
          + "session's folder, even after `cd`.",
      };
    }
    return undefined;
  });
}
