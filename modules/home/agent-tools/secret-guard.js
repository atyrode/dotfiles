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
//
// Two false alarms are excepted: a reference after a secret's name is not
// masked, and what `grep` or `rg` only searches for is not read as a command
// that prints the environment. Anything else is masked or refused.

const SECRET_WORD = String.raw`(?:SECRET|TOKEN|PASSWORD|PASSWD|API_KEY|PRIVATE_KEY|WEBHOOK_URL|CREDENTIALS?)`;
// One pass over a name, however often the word repeats in it.
const SECRET_NAME = String.raw`(?=[A-Za-z0-9_]*?${SECRET_WORD})[A-Za-z0-9_]+`;
const SECRET_NAME_ONLY = new RegExp(`^${SECRET_NAME}$`);

/** Files that hold only secrets: no tool should print or source them. */
const SECRET_PATH = String.raw`(?:\.config/(?:myparcelle|atyrode|clever-cloud|cloudflare|gh|sops)/[^\s'"|;&)<>]*|deploy/clever/\.env(?![\w.-])|/run/secrets\b[^\s'"|;&)<>]*|\.omp/(?:auth-broker\.token|agent/secret-placeholder\.key)|\.ssh/id_[^\s'"|;&)<>]*|hygiene/cost-review/apps\.json|\.service\.d/(?:(?!\.service\.d/)[^\s'"|;&)<>])*\.conf)`;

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
  // A JWT. Tried once from the start of each run of its characters, not from every `eyJ` in it.
  /(?<![A-Za-z0-9_-])(?=[A-Za-z0-9_-]*\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10})([A-Za-z0-9_-]*?)\beyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}/g,
  /https:\/\/(?:discord|discordapp)\.com\/api\/webhooks\/\d+\/[A-Za-z0-9_-]+/g,
  /-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----/g,
  // A connection URL's password, tried the same way: a run that ends on `@`.
  /(?<![^\s@"'])(?=[^\s@"']*@)([^\s@"']*?)\b(postgres(?:ql)?|mysql|mongodb(?:\+srv)?|redis|amqps?):\/\/([^\s:@/"']+):[^\s@"']{6,}@/g,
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
  // The first group of these two is what stands before the match in its run.
  [SECRET_SHAPES[8], "$1<secret masked>"],
  [SECRET_SHAPES[11], "$1$2://$3:***@"],
  [SECRET_SHAPES[12], "$1<secret masked>"],
  [SECRET_SHAPES[13], '$1"<secret masked>"'],
  [SECRET_SHAPES[14], "$1<secret masked>"],
  [SECRET_SHAPES[15], '$1"<secret masked>"'],
]);

// Where a command word starts: line or list start, `bash -c '…'`, or after sudo/timeout/env prefixes. Text in
// messages and search patterns (`git commit -m "… clever env …"`) is not a command.
// Each repeated part stops where a later start would take over, which keeps it linear.
const AT_COMMAND = String.raw`(?:^\s*|[;&|(\n][^\S\n]*|\s-c\s+['"]?|\bsudo\s+(?:-\S+\s+(?:(?!sudo\s)[A-Za-z0-9_.][\w.-]*\s+)?)*|\btimeout\s+\S+\s+|\benv\s+(?:(?!\S*\benv\s)\S[^\s=]*=\S*\s+)*)`;

/** Where the first match of `regex` in `part` ends, or -1. */
const endOf = (regex) => (part) => {
  const found = regex.exec(part);
  return found ? found.index + found[0].length : -1;
};

/**
 * What `begin[^separator]*tail` matches, in linear time: in each part, only the
 * first `begin` is followed up, and `tail` (global) is searched forward once.
 */
const inOnePart = (separator, begin, tail) => ({
  test(command) {
    let from = 0;
    let found = { index: -1 };
    for (const part of command.split(separator)) {
      const end = begin(part);
      if (end >= 0) {
        if (found.index < from + end) {
          tail.lastIndex = from + end;
          found = tail.exec(command);
          if (!found) return false;
        }
        if (found.index <= from + part.length) return true;
      }
      from += part.length + 1;
    }
    return false;
  },
});

const PRINTER = /(?:^|[\s('"])(?:cat|bat|less|more|head|tail|nl|xxd|od|hexdump|strings|base64|sed|awk|cut|tr|jq|yq|sops\s+(?:-d|decrypt))\s/;
const SEARCHER = /(?:^|[\s('"])(?:grep|rg)(?=\s)/g;
// The options with which `grep`/`rg` print names or counts, not lines.
const NAMES_ONLY = /\s-(?:(?=[a-zA-Z]*?[lcqL])[a-zA-Z]+|-files-with-matches|-count|-quiet)\b/g;

/** Where a command that prints file content starts in `part`, or -1. */
function readerEnd(part) {
  const printer = endOf(PRINTER)(part);
  let namesOnly = -1;
  for (const option of part.matchAll(NAMES_ONLY)) namesOnly = option.index;
  for (const search of part.matchAll(SEARCHER)) {
    const end = search.index + search[0].length;
    if (end <= namesOnly) continue;
    return printer < 0 ? end + 1 : Math.min(printer, end + 1);
  }
  return printer;
}

// myparcelle-dev's drop-ins carried secrets inline until they moved to EnvironmentFiles.
const DROP_INS = {
  test(command) {
    return command.split(/[|;&]/).some((part) => {
      let unit = -1;
      for (const found of part.matchAll(/myparcelle-dev\b/g)) unit = found.index;
      const systemctl = unit < 0 ? -1 : endOf(/(?:^|[('"]\s*|\s)systemctl\b/)(part);
      if (systemctl < 0) return false;
      let environment = part.lastIndexOf("Environment");
      let named = -1;
      for (const option of part.matchAll(/(?:-p\s*|--property[= ])(?=[A-Za-z])/g)) {
        if (option.index + option[0].length > environment) named = option.index;
      }
      const verbs = /\s(cat|show)\b/g;
      verbs.lastIndex = systemctl;
      for (let verb = verbs.exec(part); verb; verb = verbs.exec(part)) {
        if (verbs.lastIndex > unit) return false;
        if (verb[1] === "cat" || named < verbs.lastIndex) return true;
      }
      return false;
    });
  },
};

const ENVIRONMENT_DUMP = /(?:^|[;&|('"]\s*|\s-c\s+|\bsudo\s+(?:-\S+\s+)*)(?:gh\s+auth\s+(?:token|status\b(?:(?![('"]\s*gh\s+auth\s+status\b)[^|;&])*(?:\s-t\b|--show-token))|printenv\b(?!\s*\|\s*cut\s+-d\s*(?:=\s*)?-f\s*1\b)|(?:env|set|export\s+-p|declare\s+-[px])\s*(?:$|[;&>)]|\|(?!\s*cut\s+-d\s*(?:=\s*)?-f\s*1\b)))/;

const BASH_RULES = [
  [new RegExp(String.raw`\$\{?#?!?${SECRET_NAME}\b`), "a secret-named variable is expanded by the tool's shell, so its value lands in the session trace"],
  [new RegExp(String.raw`(?:^|[\s;&|('"])(?:export\s+|declare\s+-x\s+|local\s+|readonly\s+)?${SECRET_NAME}=(?:'[^']{8,}'|"[^"$]{8,}"|[^\s$'"]{8,})`), "a secret value is written into the command, which the session stores"],
  [new RegExp(String.raw`(?:^|[;&|('"]\s*|\s)(?:source|\.)\s+[^\s;&|]*(?:\.env\b|${SECRET_PATH})`), "`source` of a secret file records its content in the session trace"],
  [inOnePart(/\)/, endOf(/\$\(\s*(?:<|cat|head|tail|jq|sed|awk|grep|rg|base64|xxd|tr|cut)\b/), new RegExp(SECRET_PATH, "g")), "command substitution passes the file's secret through the tool's shell"],
  [inOnePart(/[|;&]/, readerEnd, new RegExp(SECRET_PATH, "g")), "this prints a secret file into the tool output, which goes to the model provider"],
  [new RegExp(String.raw`(?:^|[\s;&|('"])<\s*(?:[^\s'"|;&)<>]*(?=\.service\.d/))?${SECRET_PATH}`), "redirecting a secret file into a command shows it to the tool's shell"],
  // Allowed: `rm`, `--help`, and exactly the names-only projection; anything else prints values, puts one in argv
  // (`set`) or replaces the whole set (`import`).
  [new RegExp(String.raw`${AT_COMMAND}clever\s+(?:env|addon\s+env|published-config)\b(?![^|;&\n]*--help\b)(?!\s+rm\s)(?!(?:\s+(?:--format[= ]json|(?:-a|--alias|--app)[= ][\w.-]+))+\s*\|\s*jq\s+-r\s+'\.env\[\]\.name'\s*(?:$|[|;&)\n]))`), "`clever env` prints every value (`set` puts one in argv, `import` replaces them all); read names only with exactly `clever env --format json --alias <app> | jq -r '.env[].name'`"],
  [new RegExp(String.raw`${AT_COMMAND}clever\s+(?:profile|diag|tokens?\b|curl\b)(?![^|;&\n]*--help\b)`), "`clever profile`/`diag` print the login, and `clever curl` puts it in curl's argv; use `bun deploy/clever/app-env.ts` for writes"],
  [ENVIRONMENT_DUMP, "this prints tokens or the whole environment"],
  [{ test: listsEnvironment }, "this prints the whole environment"],
  [DROP_INS, "`systemctl cat` and a full `systemctl show` of myparcelle-dev print its drop-ins' secrets; ask for named properties (`systemctl show <unit> -p ActiveState`)"],
  // A user:password pair, or a credential header whose value is expanded or token-long; placeholders and public headers pass.
  [inOnePart(/[|;&]/, endOf(/\bcurl\b/i), /(?:\s(?:-u|--user)[\s=]*['"]?[^\s'":]*:(?:\$|[^\s'"<]{6,})|\s(?:-H|--header)[\s=]*['"]?(?:Authorization:\s*(?:Bearer|Basic|token|OAuth)\s+|X-Api-Key:\s*|Private-Token:\s*)(?:\$|[A-Za-z0-9._~+/=-]{12,}))/gi), "a credential in curl's arguments is visible in `/proc` and the trace; pass the header with `-H @<file>` or `--config -` on stdin"],
];

// A here-document fed to an interpreter or a file is data, not shell: its body is not judged as commands.
const DATA_COMMAND = /\b(?:python3?|node|bun|deno|perl|ruby|jq|cat|tee|gh|git)\b/;
// What follows `<<`: the word, and its quote when it has one.
const HEREDOC_WORD = /-?\s*(['"]?)([A-Za-z_][A-Za-z0-9_]*)/y;

/** The first of the ascending `numbers` that is at least `floor`, if any. */
function firstFrom(numbers, floor) {
  let low = 0;
  let high = numbers.length;
  while (low < high) {
    const middle = (low + high) >> 1;
    if (numbers[middle] < floor) low = middle + 1;
    else high = middle;
  }
  return numbers[low];
}

/**
 * `command` with those bodies removed: from the last `<<` after the program's
 * name whose word, or for an unquoted word its longest prefix, stands alone on a
 * later line. One pass over the lines.
 */
function withoutDataBodies(command) {
  if (!command.includes("<<")) return command;
  const lines = command.split("\n");
  // The lines that could close a here-document, by their word.
  const closers = new Map();
  const starts = [];
  let offset = 0;
  for (const [index, line] of lines.entries()) {
    starts.push(offset);
    offset += line.length + 1;
    const word = /^[ \t]*([A-Za-z_][A-Za-z0-9_]*)[ \t]*$/.exec(line)?.[1];
    if (!word) continue;
    if (!closers.has(word)) closers.set(word, []);
    closers.get(word).push(index);
  }
  const lengths = [...new Set([...closers.keys()].map((word) => word.length))].sort((a, b) => b - a);
  /** The body opened at `<<` on line `index`: the line of its word, the closing word and its line. */
  const bodyAt = (index, at) => {
    HEREDOC_WORD.lastIndex = starts[index] + at + 2;
    const opener = HEREDOC_WORD.exec(command);
    if (!opener) return undefined;
    const [, quote, word] = opener;
    if (quote && command[HEREDOC_WORD.lastIndex] !== quote) return undefined;
    const opened = index + opener[0].split("\n").length - 1;
    for (const length of quote ? [word.length] : lengths) {
      if (length > word.length) continue;
      const end = word.slice(0, length);
      // At least one line, even an empty one, lies between the opening line and the closing word.
      const closed = firstFrom(closers.get(end) ?? [], opened + 2);
      if (closed !== undefined) return { opened, end, closed };
    }
    return undefined;
  };
  const kept = [];
  for (let index = 0; index < lines.length; index++) {
    const line = lines[index];
    const program = DATA_COMMAND.exec(line);
    let body;
    if (program) {
      const from = program.index + program[0].length;
      for (let at = line.lastIndexOf("<<"); !body && at >= from; at = line.lastIndexOf("<<", at - 1)) body = bodyAt(index, at);
    }
    if (body) {
      for (let opening = index; opening <= body.opened; opening++) kept.push(lines[opening]);
      kept.push(body.end);
      index = body.closed;
    } else kept.push(line);
  }
  return kept.join("\n");
}

// The environment rule does not read the quoted arguments of `grep`, `rg` and `git grep`: a search pattern is not
// printed by itself, and `rg 'a|env)'` prints no environment. A command in which quoted text could run, be given
// to a program, or that names a way to print the environment outside those patterns is read as written.
const PIECE = /\\[\s\S]|'[^']*'|"[^"\\]*(?:\\[\s\S][^"\\]*)*"|(?<=^|[\s;&|()`])#[^\n]*|[;&|()\n`]|[^\\'"#;&|()\n`]+|[\s\S]/g;
// An assignment's value holds no `\`, `{` or `[`: `A=x\ grep bash -c …` and `A=${x:-a grep } bash -c …` run `bash`.
const SEARCH = /^\s*(?:(?:!|if|while|until|then|do|else|time|\{)\s+|[A-Za-z_]\w*=[^\s\\{[]*\s+)*(?:[ef]?grep|rg|git\s+(?:-C\s+\S+\s+)?grep)\s/;
// Here-documents, `$'…'`, `$_`, options that run a program, redefinitions and environment files.
const NOT_ONLY_SEARCH = /<<|\$'|\$\{?_\b|--(?:pre|hostname-bin|op)|[\s'"]-[A-Za-z]*O|\b(?:grep|rg|git)\s*\(\s*\)|\b(?:alias|function)\b|\benviron\b|\bENVIRON\b|\/proc\/|RIPGREP_CONFIG/;
// `env` or `printenv` in any position, a `set`, `export`, `declare` or `typeset` with nothing to set, and a
// language's own name for the environment. The rule misses some of these: a search pattern must not hide them.
const PRINTS_ENVIRONMENT = /(?<![\w.$-])(?:(?:print)?env(?![\w.\/=-])|(?:set|export|declare|typeset)(?:\s+-\w+)*\s*(?:$|[|;&<>)}\n]))|\bprocess\.env\b(?![.[])|[$%]ENV\b/;

/** `command` with the quoted arguments of its searches emptied; `command` itself when unsure. */
function withoutSearchPatterns(command) {
  if (NOT_ONLY_SEARCH.test(command)) return command;
  let kept = "";
  let segment = "";
  for (const [piece] of command.matchAll(PIECE)) {
    if (/^[;&|()\n`]$/.test(piece)) segment = "";
    else {
      const quoted = piece.length > 1 && (piece[0] === "'" || piece[0] === '"');
      if (quoted) {
        if (piece[0] === '"' && /`|\$\(/.test(piece)) return command;
        if (SEARCH.test(segment)) {
          kept += "''";
          continue;
        }
      }
      // A search is told by how its segment starts: its first 200 characters or so are enough.
      if (segment.length < 200) segment += quoted ? "''" : piece.slice(0, 200);
    }
    kept += piece;
  }
  return PRINTS_ENVIRONMENT.test(kept) ? command : kept;
}

// A command that only lists the environment is refused on any line, by a `bin` path and in code quoted for a shell.
// Other quoted text and comments are not read.
const BARE_DUMP = /(?:^|[;&|(\n{])[ \t]*(?:(?:then|do|else)\s+)?(?:sudo\s+(?:-[^\s;&|()]+\s+)*)?(?:[^\s;&|()'"{=]*bin\/)?(?:env(?:[ \t]+(?:-[0v]+|--null|-u[ \t]*\w+|--unset=\w+))*|printenv(?:[ \t]+-[^\s;&|()<>]+)*|set|(?:export|declare|typeset)(?:[ \t]+-[px]+)?)[ \t]*(?=$|[;&\n]|\d*>|\|(?![ \t]*cut\s+-d\s*(?:=\s*)?-f\s*1\b))/;

// A process's environment read by a printer or a redirection; a path quoted as a whole is kept in the skeleton.
const ENVIRON_READ = /(?:<[ \t]*|(?:^|\$\()[ \t]*(?:(?:sudo|then|do|else)\s+(?:-\S+\s+)*)?(?:[^\s(]*bin\/)?(?:cat|strings|xxd|od|hexdump|base64|head|tail)\s(?:[^()]*\s)?)\/proc\/(?:self|\*|''|\d+|\$\$|\$\{?\w+\}?)\/environ(?![\w/])/;

// The reading stage is a search or a count of its own, however it is reached.
const READS_SELECTED = /(?:^|\()\s*(?:(?:if|while|until|then|do|else|!|sudo|[A-Za-z_]\w*=[^\s(]*)\s+)*(?:grep|rg|wc)\s[^()]*(?:<\([^()]*)?(?:\)[\s)]*)?$/;

/** Whether a pipeline reads one and no later stage selects from it; those listed print their input. */
const readsEnvironment = (skeleton) =>
  skeleton.split(/;|&&|\|\||\n/).some((pipeline) => {
    const stages = pipeline.split("|");
    const read = stages.findIndex((stage) => ENVIRON_READ.test(stage) && !READS_SELECTED.test(stage));
    return read >= 0 && stages.slice(read + 1).every((stage) => /^&?[ \t]*(?:tr|sort|uniq|cat|head|tail|less|more|nl|tee|strings|xxd|od|hexdump|base64|xargs)\b/.test(stage));
  });

/** Whether a shell runs a quoted string that follows `words`, with the tool's environment. */
const runsQuoted = (words) =>
  !/\benv\s+(?:-i|-)\s/.test(words) &&
  (/^\s*(?:(?:[A-Za-z_]\w*=\S*|sudo|timeout\s+\S+|then|do|!)\s+)*(?:eval|ssh(?:\s+-\S+(?:\s+[^\s-]\S*)?)*\s+[^\s-]\S*(?:\s+-\S+)*)\s+$/.test(words) ||
    (/\s-[a-z]*c\s+$/.test(words) && /(?:^|[\s/])(?:(?:ba|z|da)?sh|su)\s/.test(words)));

/** Whether `code`, or code it quotes for a shell, holds such a command or such a read. */
function listsEnvironment(code, depth = 0) {
  let skeleton = "";
  // The start of the current command, its first 600 characters.
  let words = "";
  for (const [piece] of code.matchAll(PIECE)) {
    const quoted = piece.length > 1 && (piece[0] === "'" || piece[0] === '"');
    if (quoted && depth < 4 && words.length < 600 && runsQuoted(words)) {
      const inner = piece.slice(1, -1);
      if (listsEnvironment(piece[0] === "'" ? inner : inner.replace(/\\(["\\$`])/g, "$1"), depth + 1)) return true;
    }
    // Comments go, and a backslash before a newline with it, as the shell joins the lines.
    const path = quoted && /^.\/proc\/\S*\/environ.$/.test(piece);
    const kept = quoted ? (path ? piece.slice(1, -1) : "''") : piece === "\\\n" || (piece.length > 1 && piece[0] === "#") ? "" : piece;
    skeleton += kept;
    if (/^[;&|()\n`]$/.test(piece)) words = "";
    else if (words.length < 600) words += kept.slice(0, 600);
  }
  return BARE_DUMP.test(skeleton) || readsEnvironment(skeleton);
}

// A process's environment as a file tool's path: alone or in a `;` list, with or without a line selector.
const ENVIRON_PATH = /(?:^|;)\s*(?:file:\/\/)?\/proc\/(?:self|thread-self|\d+|\*)(?:\/task\/(?:\d+|\*))?\/environ(?=\s*(?:$|[:;]))/;

/** `{ block, reason }` for a call that would expose a secret; undefined otherwise. */
export function judge(toolName, input) {
  if (toolName === "bash") {
    const raw = String(input?.command ?? "");
    const command = withoutDataBodies(raw);
    // The tool's shell expands nothing between single quotes.
    const expanding = command.replace(/'[^']*'/g, "''");
    for (const [index, [pattern, why]] of BASH_RULES.entries()) {
      if (!pattern.test(index === 0 ? expanding : command)) continue;
      if (pattern === ENVIRONMENT_DUMP && !pattern.test(withoutSearchPatterns(command))) continue;
      return { block: true, reason: `Secret guard: ${why}. ${SAFE}` };
    }
    for (const shape of SECRET_SHAPES.slice(0, 12)) {
      shape.lastIndex = 0;
      if (shape.test(raw)) return { block: true, reason: `Secret guard: the command carries a credential literal, which the session stores. ${SAFE}` };
    }
  }
  if (toolName === "read" || toolName === "grep" || toolName === "ast_grep") {
    const path = String(input?.path ?? "");
    if (new RegExp(SECRET_PATH).test(path)) return { block: true, reason: `Secret guard: that file holds only secrets and the result goes to the model provider. ${SAFE}` };
    if (ENVIRON_PATH.test(path)) return { block: true, reason: `Secret guard: that file is a process's whole environment and the result goes to the model provider. ${SAFE}` };
  }
  return undefined;
}

// The only values left readable after a secret's name are references, which hold no value: `$NAME`, `${NAME}`,
// `${NAME:-}`, `${{ … }}`, `process.env.NAME`, `env.NAME`, and quoted strings of the `$` forms with no more than
// a scheme word and punctuation. A word, a property, a call or a number is masked.
const DOLLAR_REFERENCE = String.raw`\$\{\{[ \t]*[\w.-]+(?:[ \t]*\|\|[ \t]*[\w.-]+)*[ \t]*\}\}|\$\{(?:(?:process\.env|env)\.)?[A-Za-z_]\w*(?::-)?\}|\$(?:[A-Z_][A-Z0-9_]*|[a-z_][a-z0-9_]*)(?![\w$])`;
const SCHEME = "(?:Bearer|Basic|Token|token|OAuth|ApiKey|Bot)";
const REFERENCE_TEXT = new RegExp(String.raw`^(?:${SCHEME} |[ \t:/@.,=_-])*(?:${DOLLAR_REFERENCE})(?:${SCHEME} |[ \t:/@.,=_-]|${DOLLAR_REFERENCE})*$`);
const QUOTED = "\"[^\"\\\\\\n]*(?:\\\\.[^\"\\\\\\n]*)*\"|'[^'\\n]*'|`[^`\\\\\\n]*(?:\\\\.[^`\\\\\\n]*)*`";

/** Whether a quoted string holds only references. Between single quotes, `$NAME` is text: a password can look like it. */
const isQuotedReference = (value) => REFERENCE_TEXT.test(value.slice(1, -1)) && !(value[0] === "'" && /\$(?!\{)/.test(value));

// The rest of a line may follow a reference only with closing punctuation, and in a set of headers with a content
// type: `` authorization: `Bearer ${token}`, "content-type": "application/json" }, ``.
const HEADER = String.raw`(?:[Cc]ontent-[Tt]ype|[Aa]ccept)`;
const MEDIA_TYPE = String.raw`(?:application|text|image|multipart|audio|video)/[a-z0-9.+-]+`;
const BARE_REFERENCE = String.raw`(?:${SCHEME} )?(?:${DOLLAR_REFERENCE}|(?:process\.env|env)\.[A-Za-z_]\w*(?![\w$])!?)`;
/** A value that is a reference and nothing else, quoted or not, to the end of its line. */
const REFERENCE_LINE = new RegExp(
  String.raw`^(?:(?<quoted>${QUOTED})|${BARE_REFERENCE}(?:\\[nrt])?["'\x60]?)` +
    String.raw`(?:[ \t]*[,;)}\]]|[ \t]*(?:"${HEADER}"|'${HEADER}'|${HEADER})[ \t]*:[ \t]*(?:"${MEDIA_TYPE}"|'${MEDIA_TYPE}'))*` +
    String.raw`[ \t]*\\?$`,
);
/** `${NAME:-}`, an empty default, with no more than the end of a shell test after it. */
const EMPTY_DEFAULT_TAIL = /^-\}"?[ \t]*(?:\]\]?[ \t]*)?(?:(?:;|&&|\|\|)[ \t]*(?:then|do)?[ \t]*)?\\?$/;

function isReferenceLine(value) {
  const found = REFERENCE_LINE.exec(value);
  return found !== null && (found.groups.quoted === undefined || isQuotedReference(found.groups.quoted));
}

const isQuotedValue = (match, name) => isQuotedReference(match.slice(name.length));

/** For the shapes that name a value: whether that match holds only references. */
const HARMLESS = new Map([
  [SECRET_SHAPES[11], (match, before, scheme, user) =>
    new RegExp(`^(?:${DOLLAR_REFERENCE})$`).test(match.slice(before.length + scheme.length + user.length + 4, -1))],
  [SECRET_SHAPES[12], (match, name) => isReferenceLine(match.slice(name.length))],
  [SECRET_SHAPES[13], isQuotedValue],
  [SECRET_SHAPES[14], (match, name, offset, text) => {
    const value = match.slice(name.length);
    return isReferenceLine(value) || (EMPTY_DEFAULT_TAIL.test(value) && /\$\{[#!]?$/.test(text.slice(Math.max(0, offset - 3), offset)));
  }],
  [SECRET_SHAPES[15], isQuotedValue],
]);

/**
 * `text` with every credential shape masked; the same string when none matched.
 * `strict` masks what a shape names even when it is a reference.
 */
export function mask(text, strict = false) {
  let masked = text;
  for (const shape of SECRET_SHAPES) {
    shape.lastIndex = 0;
    const replacement = REPLACEMENTS.get(shape) ?? "<secret masked>";
    const harmless = strict ? undefined : HARMLESS.get(shape);
    masked = masked.replace(shape, harmless
      ? (match, ...found) => (harmless(match, ...found) ? match : replacement.replace(/\$([123])/g, (_, group) => found[group - 1]))
      : replacement);
  }
  return masked;
}

/** Whether a bash trace still holds a secret: a shape anywhere, or a value bound to a secret-named variable. */
export function traceHoldsSecret(trace) {
  const serialized = JSON.stringify(trace);
  // The session file keeps the trace: there, anything a shape names goes.
  if (mask(serialized, true) !== serialized) return true;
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
