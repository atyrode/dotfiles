// Secret guard for OMP tool calls (docs/agent-tools.md#secret-guard).
//
// The bash tool keeps every expanded word, assignment and sourced file of a
// command in the session file (`details.trace`), and tool output goes to the
// model provider. A secret that passes through the tool's shell therefore
// stays in plain text in `~/.omp/agent/sessions` and its archive. Before a
// call runs, this extension refuses the commands that would put a secret in
// argv, the trace or the output, and names the safe form. After a call, it
// masks credential-shaped text in the result and drops a bash trace that
// still carries one. It reads the command text, not what a script does once
// started: it lowers accidents, it does not replace the written rule.

const SECRET_WORD = String.raw`(?:SECRET|TOKEN|PASSWORD|PASSWD|API_KEY|PRIVATE_KEY|WEBHOOK_URL|CREDENTIALS?)`;
const SECRET_NAME = String.raw`[A-Za-z0-9_]*${SECRET_WORD}[A-Za-z0-9_]*`;
const SECRET_NAME_ONLY = new RegExp(`^${SECRET_NAME}$`);

/** Files that hold only secrets: no tool should print or source them. */
const SECRET_PATH = String.raw`(?:\.config/(?:myparcelle|atyrode|clever-cloud|cloudflare|gh|sops)/[^\s'"|;&)<>]*|deploy/clever/\.env(?![\w.-])|/run/secrets\b[^\s'"|;&)<>]*|\.omp/(?:auth-broker\.token|agent/secret-placeholder\.key)|\.ssh/id_[^\s'"|;&)<>]*|hygiene/cost-review/apps\.json|[^\s'"|;&)<>]*\.service\.d/[^\s'"|;&)<>]*\.conf)`;

const SAFE = "Safe form: only a child process reads the secret, from its file or stdin (`bun --env-file=<file> script.ts`, `curl -H @<header-file>`, a script run as `bash <file>.sh`); a secret change is the operator's, in his own terminal.";

/** Credential shapes: masked in results, refused as literals in commands. */
export const SECRET_SHAPES = [
  /\bgh[pousr]_[A-Za-z0-9]{30,}\b/g,
  /\bgithub_pat_[A-Za-z0-9_]{40,}\b/g,
  /\bsk-(?:proj-|svcacct-|admin-)?[A-Za-z0-9_-]{20,}\b/g,
  /\bsk-ant-[A-Za-z0-9_-]{20,}\b/g,
  /\bphx_[A-Za-z0-9]{20,}\b/g,
  /\bxox[abprs]-[A-Za-z0-9-]{10,}\b/g,
  /\bAKIA[0-9A-Z]{16}\b/g,
  /\bAIza[0-9A-Za-z_-]{35}\b/g,
  /\beyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}/g,
  /https:\/\/(?:discord|discordapp)\.com\/api\/webhooks\/\d+\/[A-Za-z0-9_-]+/g,
  /-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----/g,
  /\b(postgres(?:ql)?|mysql|mongodb(?:\+srv)?|redis|amqps?):\/\/([^\s:@/"']+):[^\s@"']{6,}@/g,
  // A whole header value to the end of its line, OAuth parameter lists included.
  /\b((?:Authorization|Proxy-Authorization|X-Api-Key|Private-Token):[ \t]*)(?=[^\r\n]{8,})[^\r\n]+/gi,
  // clever's `{"name":"NAME_SECRET","value":"…"}`: the whole JSON string, escapes included.
  new RegExp(String.raw`("name"\s*:\s*"${SECRET_NAME}"\s*,\s*"value"\s*:\s*)"(?:[^"\\]|\\.)*"`, "g"),
  // `NAME_SECRET=value`, `NAME_SECRET: value`, `"NAME_SECRET": "value"`: a quoted value whole, else the rest of the line.
  new RegExp(String.raw`\b(${SECRET_NAME}["']?[ \t]*[:=][ \t]*)(?="[^"\n]{6,}|'[^'\n]{6,}|[^\s"'][^\r\n]{5,})(?:"(?:[^"\\\n]|\\.)*"|'[^'\n]*'|[^\r\n]+)`, "g"),
  /("(?:password|secret|token|clientSecret|client_secret|webhookSecret|refreshToken|refresh_token|access_token|privateKey)"\s*:\s*)"(?:[^"\\]|\\.){6,}"/g,
];
/** What each shape becomes: the context it captured stays readable, the value does not. */
const REPLACEMENTS = new Map([
  [SECRET_SHAPES[11], "$1://$2:***@"],
  [SECRET_SHAPES[12], "$1<secret masked>"],
  [SECRET_SHAPES[13], '$1"<secret masked>"'],
  [SECRET_SHAPES[14], "$1<secret masked>"],
  [SECRET_SHAPES[15], '$1"<secret masked>"'],
]);

// Where a command word starts: line or list start, `bash -c '…'`, or after sudo/timeout/env prefixes. Text in
// messages and search patterns (`git commit -m "… clever env …"`) is not a command.
const AT_COMMAND = String.raw`(?:^\s*|[;&|(\n]\s*|\s-c\s+['"]?|\bsudo\s+(?:-\S+\s+(?:[\w.-]+\s+)?)*|\btimeout\s+\S+\s+|\benv\s+(?:\S+=\S*\s+)*)`;

const BASH_RULES = [
  [new RegExp(String.raw`\$\{?#?!?${SECRET_NAME}\b`), "a secret-named variable is expanded by the tool's shell, so its value lands in the session trace"],
  [new RegExp(String.raw`(?:^|[\s;&|('"])(?:export\s+|declare\s+-x\s+|local\s+|readonly\s+)?${SECRET_NAME}=(?:'[^']{8,}'|"[^"$]{8,}"|[^\s$'"]{8,})`), "a secret value is written into the command, which the session stores"],
  [new RegExp(String.raw`(?:^|[;&|('"]\s*|\s)(?:source|\.)\s+[^\s;&|]*(?:\.env\b|${SECRET_PATH})`), "`source` of a secret file records its content in the session trace"],
  [new RegExp(String.raw`\$\(\s*(?:<|cat|head|tail|jq|sed|awk|grep|rg|base64|xxd|tr|cut)\b[^)]*${SECRET_PATH}`), "command substitution passes the file's secret through the tool's shell"],
  [new RegExp(String.raw`(?:^|[\s;&|('"])(?:cat|bat|less|more|head|tail|nl|xxd|od|hexdump|strings|base64|sed|awk|cut|tr|jq|yq|sops\s+(?:-d|decrypt)|(?:grep|rg)(?![^|;&]*\s-(?:[a-zA-Z]*[lcqL][a-zA-Z]*|-files-with-matches|-count|-quiet)\b))\s[^|;&]*${SECRET_PATH}`), "this prints a secret file into the tool output, which goes to the model provider"],
  [new RegExp(String.raw`(?:^|[\s;&|('"])<\s*${SECRET_PATH}`), "redirecting a secret file into a command shows it to the tool's shell"],
  // Allowed: `rm`, `--help`, and exactly the names-only projection; anything else prints values, puts one in argv
  // (`set`) or replaces the whole set (`import`).
  [new RegExp(String.raw`${AT_COMMAND}clever\s+(?:env|addon\s+env|published-config)\b(?![^|;&\n]*--help\b)(?!\s+rm\s)(?!(?:\s+(?:--format[= ]json|(?:-a|--alias|--app)[= ][\w.-]+))+\s*\|\s*jq\s+-r\s+'\.env\[\]\.name'\s*(?:$|[|;&)\n]))`), "`clever env` prints every value (`set` puts one in argv, `import` replaces them all); read names only with exactly `clever env --format json --alias <app> | jq -r '.env[].name'`"],
  [new RegExp(String.raw`${AT_COMMAND}clever\s+(?:profile|diag|tokens?\b|curl\b)(?![^|;&\n]*--help\b)`), "`clever profile`/`diag` print the login, and `clever curl` puts it in curl's argv; use `bun deploy/clever/app-env.ts` for writes"],
  [/(?:^|[;&|('"]\s*|\s-c\s+|\bsudo\s+(?:-\S+\s+)*)(?:gh\s+auth\s+(?:token|status\b[^|;&]*(?:\s-t\b|--show-token))|printenv\b(?!\s*\|\s*cut\s+-d\s*=?\s*-f\s*1\b)|(?:env|set|export\s+-p|declare\s+-[px])\s*(?:$|[;&>)]|\|(?!\s*cut\s+-d\s*=?\s*-f\s*1\b)))/, "this prints tokens or the whole environment"],
  // myparcelle-dev's drop-ins carried secrets inline until they moved to EnvironmentFiles.
  [/(?:^|[;&|('"]\s*|\s)systemctl\b[^|;&]*\s(?:cat\b|show\b(?![^|;&]*(?:-p\s*|--property[= ])(?![^|;&]*Environment)[A-Za-z]))[^|;&]*myparcelle-dev\b/, "`systemctl cat` and a full `systemctl show` of myparcelle-dev print its drop-ins' secrets; ask for named properties (`systemctl show <unit> -p ActiveState`)"],
  // A user:password pair, or a credential header whose value is expanded or token-long; placeholders and public headers pass.
  [/\bcurl\b[^|;&]*(?:\s(?:-u|--user)[\s=]*['"]?[^\s'":]*:(?:\$|[^\s'"<]{6,})|\s(?:-H|--header)[\s=]*['"]?(?:Authorization:\s*(?:Bearer|Basic|token|OAuth)\s+|X-Api-Key:\s*|Private-Token:\s*)(?:\$|[A-Za-z0-9._~+/=-]{12,}))/i, "a credential in curl's arguments is visible in `/proc` and the trace; pass the header with `-H @<file>` or `--config -` on stdin"],
];

// A here-document fed to an interpreter or a file is data, not shell: its body is not judged as commands.
const DATA_HEREDOC = /(\b(?:python3?|node|bun|deno|perl|ruby|jq|cat|tee|gh|git)\b[^\n]*<<-?\s*(['"]?)([A-Za-z_][A-Za-z0-9_]*)\2[^\n]*)\n[\s\S]*?\n[ \t]*\3[ \t]*(?=\n|$)/g;

/** `{ block, reason }` for a call that would expose a secret; undefined otherwise. */
export function judge(toolName, input) {
  if (toolName === "bash") {
    const raw = String(input?.command ?? "");
    const command = raw.replace(DATA_HEREDOC, "$1\n$3");
    // The tool's shell expands nothing between single quotes.
    const expanding = command.replace(/'[^']*'/g, "''");
    for (const [index, [pattern, why]] of BASH_RULES.entries()) {
      if (pattern.test(index === 0 ? expanding : command)) return { block: true, reason: `Secret guard: ${why}. ${SAFE}` };
    }
    for (const shape of SECRET_SHAPES.slice(0, 12)) {
      shape.lastIndex = 0;
      if (shape.test(raw)) return { block: true, reason: `Secret guard: the command carries a credential literal, which the session stores. ${SAFE}` };
    }
  }
  if (toolName === "read" || toolName === "grep" || toolName === "ast_grep") {
    const path = String(input?.path ?? "");
    if (new RegExp(SECRET_PATH).test(path)) return { block: true, reason: `Secret guard: that file holds only secrets and the result goes to the model provider. ${SAFE}` };
  }
  return undefined;
}

/** `text` with every credential shape masked; the same string when none matched. */
export function mask(text) {
  let masked = text;
  for (const shape of SECRET_SHAPES) {
    shape.lastIndex = 0;
    masked = masked.replace(shape, REPLACEMENTS.get(shape) ?? "<secret masked>");
  }
  return masked;
}

/** Whether a bash trace still holds a secret: a shape anywhere, or a value bound to a secret-named variable. */
export function traceHoldsSecret(trace) {
  if (mask(JSON.stringify(trace)) !== JSON.stringify(trace)) return true;
  for (const event of Array.isArray(trace?.history) ? trace.history : []) {
    if (typeof event?.name === "string" && SECRET_NAME_ONLY.test(event.name) && event.value) return true;
    for (const assign of Array.isArray(event?.assigns) ? event.assigns : []) {
      const name = typeof assign === "string" ? assign.split("=")[0] : assign?.name;
      if (typeof name === "string" && SECRET_NAME_ONLY.test(name)) return true;
    }
  }
  return false;
}

export default function secretGuard(pi) {
  pi.on("tool_call", (event) => judge(event.toolName, event.input));
  pi.on("tool_result", (event) => {
    let changed = false;
    const content = event.content?.map((part) => {
      if (part?.type !== "text" || typeof part.text !== "string") return part;
      const text = mask(part.text);
      if (text === part.text) return part;
      changed = true;
      return { ...part, text };
    });
    let details = event.details;
    if (event.toolName === "bash" && details?.trace && traceHoldsSecret(details.trace)) {
      // The trace is display-only; the command and its masked output remain.
      const { trace: _dropped, ...rest } = details;
      details = rest;
      changed = true;
    }
    // OMP applies a tool_result patch only when it carries `content` (19.4.9 ExtensionToolWrapper), so it always does.
    if (changed) return { content: content ?? event.content, details };
  });
}
