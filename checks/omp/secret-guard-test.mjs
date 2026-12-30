// Contract of modules/home/agent-tools/secret-guard.js: the commands it refuses,
// the ordinary ones it lets through, and what it masks in results; and of the
// shapes in secrets.yml beside it.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

const guard = await import(process.env.SECRET_GUARD ?? new URL("../../modules/home/agent-tools/secret-guard.js", import.meta.url).href);
// The quoted `content:` scalars are JSON strings too.
const shapes = readFileSync(process.env.SECRET_SHAPES_YML ?? new URL("../../modules/home/agent-tools/secrets.yml", import.meta.url), "utf8")
  .split("\n")
  .filter((line) => line.startsWith("  content: "))
  .map((line) => new RegExp(JSON.parse(line.slice("  content: ".length)), "g"));
const blocked = (command) => guard.judge("bash", { command })?.block === true;
// Synthetic shapes only: assembled at run time so no credential-shaped literal sits in this file.
const fake = (prefix, length) => prefix + "a1B2c3D4".repeat(8).slice(0, length);

test("refuses commands that put a secret in argv, the trace or the output", () => {
  for (const command of [
    'curl -H "Authorization: Bearer $GITHUB_TOKEN" https://api.github.com/user',
    "echo ${OPENAI_API_KEY}",
    `export CLEVER_SECRET=${fake("", 16)}`,
    "source ~/.config/myparcelle/posthog-application-reader.env && bun x.ts",
    ". deploy/clever/.env",
    'KEY="$(cat ~/.config/atyrode/myparcelle-dev.env)"',
    "cat ~/.config/clever-cloud/clever-tools.json",
    "sudo -u myparcelle-dev bash -c 'cat ~/.config/myparcelle/tyrode-notify.env'",
    "jq . ~/.config/gh/hosts.yml",
    "clever env --alias production",
    "clever env --format json --alias production | jq '.env[] | {name, value}'",
    "clever env --format json --alias production | jq -r '.env[] | select(.name) '",
    "clever env --format json --alias production | jq -r '.env[].name, .env[].value'",
    "clever env --format json --alias production | bun -e 'console.log(1) // .name'",
    "clever env set AUTH_SESSION_SECRET x --alias production",
    "  clever env --alias production",
    "\tclever curl https://api.clever-cloud.com/v2/self",
    "clever profile",
    "clever curl https://api.clever-cloud.com/v2/self",
    "gh auth token",
    "printenv",
    "env | grep TOKEN",
    "systemctl --user cat myparcelle-dev.service",
    "sudo -u myparcelle-dev systemctl --user show myparcelle-dev.service",
    `curl -u ${["admin", fake("", 12)].join(":")} https://example.test`,
    `git remote add x https://${fake("ghp_", 36)}@github.com/o/r`,
  ]) assert.ok(blocked(command), `not refused: ${command}`);
});

test("refuses through the forms matched in linear time", () => {
  for (const command of [
    "cat one two deploy/clever/.env",
    "grep -l x grep .config/gh/hosts.yml",
    "systemctl show myparcelle-dev.service",
    "systemctl show -p Environment myparcelle-dev.service",
    "curl https://example.test \\\n  --retry 2 -u deploy:$PASS",
    "sudo -u sudo-user clever env",
    "git commit -m x\n\n\n  clever env",
    "cat <<EOF\nnote\nEOF\ncat ~/.config/gh/hosts.yml",
    "jq . <<EOF > out; clever env\nnote\n",
  ]) assert.ok(blocked(command), `not refused: ${command}`);
  assert.ok(!blocked("cat <<'EOF' > notes\nclever env\nEOF"));
});

test("masks a JWT and a URL password that start inside a longer word, and keeps what precedes", () => {
  const jwt = [fake("eyJ", 16), fake("eyJ", 16), fake("", 16)].join(".");
  assert.equal(guard.mask(`id-${jwt} end`), "id-<secret masked> end");
  const scheme = "postgresql:/" + "/";
  assert.equal(guard.mask(`url=${scheme}app:${fake("", 12)}@db.example.test`), `url=${scheme}app:***@db.example.test`);
});

test("answers in bounded time on 100 KB made to make a pattern backtrack", () => {
  for (const unit of ["cat ", "cat <<x ", "TOKEN", "(clever env ", "env a=", "sudo -a ", "eyJ-", "postgres:/" + "/a:", "env -0 ", "ssh a ", "ssh a ''", "\nsudo -a", "-c '", "\"\\\"", "{bin/", "$(cat ", "</proc/1/environ", "cat /proc/1/environ|", "(grep ", "<(grep x "]) {
    const command = unit.repeat(Math.ceil(100_000 / unit.length));
    const started = performance.now();
    guard.judge("bash", { command });
    guard.mask(command);
    assert.ok(performance.now() - started < 5000, `slow on ${unit}`);
  }
  // A long run of blanks inside the names-only exception, on the first line and on a later one.
  for (const start of ["env | cut -d", "echo a\nenv | cut -d", "env -0 | cut -d", "printenv | cut -d"]) {
    const started = performance.now();
    guard.judge("bash", { command: `${start}${" ".repeat(100_000)}x` });
    assert.ok(performance.now() - started < 5000, `slow on blanks after ${start}`);
  }
});

test("lets a command name the environment inside a search pattern", () => {
  for (const command of [
    "grep -nE 'host|env|port' server.ts",
    "rg 'value\\.(set|get)' src",
    'git grep -n "(env)" -- src | head -5',
    "cd app && grep -rn \"declare -p|printenv\" scripts 2>/dev/null | sort | uniq",
    "if grep -q 'a|env)' notes.txt; then echo found; fi",
    "LC_ALL=C egrep -c '(set|unset)' notes.txt # it's counted",
  ]) assert.ok(!blocked(command), `refused: ${command}`);
});

test("refuses printing the environment through quoted text that runs or reaches a program", () => {
  for (const command of [
    "bash -c 'env | sort'",
    'sh -c "env | grep x"',
    'eval "printenv"',
    "ssh host 'env | grep x'",
    "nix develop -c bash -c 'env | grep x'",
    'echo "$(env)"',
    'grep "$(printenv)" notes.txt',
    "grep x `sh -c 'env|sort'`",
    "'bash' grep 'x;env|sort'",
    "bash <<'EOF'\ncd /; env | sort\nEOF",
    "echo 'env;' | sh",
    "echo 'env|sort' | { cat /dev/null; bash; }",
    "printf -vc 'env|sort'; eval \"$c\"",
    "echo 'env|sort'; bash -c \"$_\"",
    "echo 'env|sort' | sort --out=run.sh; sh run.sh",
    "awk 'BEGIN{for(k in ENVIRON)print k\"=\"ENVIRON[k]}' | grep -vE 'host|env|port'",
    "awk '{x=/\"/;print \"\"|\"env|sort\"}' notes.txt",
    "grep -aE 'host|env|.' /proc/self/environ",
    "git grep '-O' 'env|cat' x",
    "rg --pre 'env|cat' x",
    "grep() { eval \"$2\"; }; grep -e 'env;'",
    "# it's here\ntrue; grep x notes.txt; env",
    "grep 'a|env)' notes.txt; env",
    "echo 'env|sort'; bash -c \"${_}\"",
    "grep ( ) { eval \"$2\"; }; grep -e 'env;'",
    // An assignment whose value goes on past a space is not the start of a search.
    "A=x\\ grep bash -c 'env|sort'",
    "A=${x:-a grep } bash -c 'env|sort'",
    // The environment is printed outside the pattern, in a form the rule itself does not match.
    "/usr/bin/env | grep -E 'MARK|env|port'",
    "echo start\nenv | grep -E 'MARK|env|port'",
    "if true; then env | grep -E 'MARK|env|port'; fi",
    "env -0 | grep -zE 'MARK|env|port'",
    "export | grep -E 'MARK|env|port'",
  ]) assert.ok(blocked(command), `not refused: ${command}`);
});

test("refuses a command that lists the environment in quoted shell code, on a later line or by its path", () => {
  for (const command of [
    "bash -c 'env'",
    'sh -c "set"',
    "zsh -lc 'export -p'",
    "sudo -u deploy bash -c 'cd /; env'",
    "bash -c '\nenv\n'",
    "eval 'env'",
    "ssh host 'env'",
    "ssh -o ConnectTimeout=5 host 'cd /\nenv | sort'",
    "timeout 5 ssh host \"bash -c 'env'\"",
    "bash <<'EOF'\nenv\nEOF",
    "echo a\nenv",
    "echo a\nprintenv",
    "echo a\nset",
    "echo a\ndeclare -x",
    "if true; then env; fi",
    "echo a\nenv | grep MARK",
    "echo a\nenv 2>&1",
    "/usr/bin/env",
    "/run/current-system/sw/bin/printenv",
    "env -0",
    "env --null",
    "env -u HOME",
    // A backslash before a newline joins the lines.
    "echo a\nenv \\\n | sort",
    "bash -c \\\n 'env'",
    "ssh host \\\n 'env'",
    // A long connection command.
    `ssh -i ~/.ssh/id_ed25519 ${"-o ConnectTimeout=5 ".repeat(12)}host 'env'`,
  ]) assert.ok(blocked(command), `not refused: ${command}`);
});

test("lets through a command run through env, one variable, and text that only mentions the environment", () => {
  for (const command of [
    "env NAME=value command",
    "env -i command",
    "env -i bash --norc -c 'set'",
    "/usr/bin/env python3 script.py",
    "cat > run.sh <<'EOF'\n#!/usr/bin/env bash\nset -euo pipefail\nenv\nEOF",
    "# /usr/bin/env\nls",
    "set -e",
    "set -o pipefail",
    "echo a\nset -- x y",
    "echo a\nprintenv HOME",
    "echo a\nexport A=1",
    "command -v env",
    "tool=/usr/bin/env; echo ok",
    "for x in a \\\n env; do ls; done",
    "env -i\\\n A=1 bash -c 'set'",
    "echo then env",
    "rg then env",
    "echo please do set\nls",
    "ssh host uptime",
    "echo a\ngrep -nE 'host|env|port' server.ts",
    "grep -c 'env' notes.txt",
    "git commit -m 'notes\nenv\nset\n'",
    "python3 - <<'EOF'\nset\nEOF",
    "echo a\nenv | cut -d= -f1",
    "bash -c 'env | cut -d= -f1'",
  ]) assert.ok(!blocked(command), `refused: ${command}`);
});

test("refuses a read of a process's environment that nothing selects from", () => {
  for (const command of [
    "cat /proc/self/environ",
    "strings \"/proc/$p/environ\"",
    "sudo cat /proc/1/environ",
    "tr '\\0' '\\n' < /proc/1234/environ",
    "cat /proc/1/environ | tr '\\0' '\\n' | sort",
    "xargs -0 -n1 < /proc/$$/environ",
    "mapfile -d '' -t v < /proc/12/environ && echo ok",
    "ssh host 'cat /proc/1/environ'",
    "x=$(cat /proc/self/environ)",
    "cat \\\n /proc/1/environ",
    // Later stages that print their input.
    "cat /proc/1/environ | cat",
    "cat /proc/1/environ | tr '\\0' '\\n' | head -50",
    "cat /proc/1/environ | tr '\\0' '\\n' | sort | uniq",
    "cat /proc/1/environ | xargs -0 -n1",
    "cat /proc/1/environ | base64",
    "cat /proc/1/environ | less",
  ]) assert.ok(blocked(command), `not refused: ${command}`);
});

test("lets through a process's environment that is selected, counted or only named", () => {
  for (const command of [
    "tr '\\0' '\\n' </proc/1/environ | grep ^PATH=",
    "cat /proc/1/environ | tr '\\0' '\\n' | cut -d= -f1",
    "tr '\\0' '\\n' 2>&1 </proc/1/environ | sed -n 's/^PATH=//p'",
    "wc -c < /proc/1/environ",
    "ls -l /proc/self/environ",
    "rg /proc/self/environ docs",
    "echo /proc/self/environ",
    "tr '\\0' '\\n' < /proc/1/environ \\\n | grep ^PATH=",
    // A search of its own, however the command reaches it.
    "if grep -qz X < /proc/1/environ; then echo y; fi",
    "! grep -qz X < /proc/1/environ",
    "while grep -qz X < /proc/1/environ; do sleep 1; done",
    "x=$(grep -z X < /proc/1/environ)",
    "sudo grep -z X < /proc/1/environ",
    "LC_ALL=C grep -z X < /proc/1/environ",
    "for p in 1 2; do grep -z X < /proc/$p/environ; done",
  ]) assert.ok(!blocked(command), `refused: ${command}`);
});

// The installed guard rewrites a source line that pairs a secret's name with a
// value, so the lines below split each name with `·`, removed at run time.
const joined = (line) => line.replaceAll("·", "");

test("leaves references readable in results", () => {
  for (const line of [
    "const API_·KEY = process.env.API_·KEY;",
    "  SERVICE_TO·KEN: env.SERVICE_TO·KEN,",
    'export API_TO·KEN="$VAULT_TO·KEN"',
    "  API_TO·KEN: ${{ secrets.API_TO·KEN }}",
    '  -H "Authoriza·tion: Bearer $API_TO·KEN" \\',
    '  headers: { authoriza·tion: `Bearer ${token}`, "content-type": "application/json" },',
    "url = `postgresql:/·/app:${password}@db.example.test/app`;",
    '  "pass·word": "${DB_PASS·WORD}",',
    '[[ -n "${API_TO·KEN:-}" ]]; then',
    "lines.push(`API_TO·KEN=${token}`);",
  ].map(joined)) assert.equal(guard.mask(line), line);
});

test("masks a word, a property, a call, a number, and a literal beside a reference", () => {
  const value = fake("", 24);
  for (const [line, ...literals] of [
    ["DB_PASS·WORD=hunter2horse", "hunter2horse"],
    ["DB_PASS·WORD: correcthorsebattery,", "correcthorsebattery"],
    ["DB_PASS·WORD: correcthorsebattery - staging", "correcthorsebattery"],
    ["DB_PASS·WORD: correcthorsebattery (staging)", "correcthorsebattery"],
    ["DB_PASS·WORD: correcthorsebattery ; old", "correcthorsebattery"],
    ["INFO DB_PASS·WORD: hunter2word | DB_HOST: db1", "hunter2word"],
    ["environment: { DB_USER: app, DB_PASS·WORD: correcthorsebattery }", "correcthorsebattery"],
    ["X-Api-Key: correcthorsebattery,", "correcthorsebattery"],
    ["API_TO·KEN: qhwnrkzpmvtlbyxd,", "qhwnrkzpmvtlbyxd"],
    ["API_TO·KEN: Tq7bLmXcRvKpWzNh,", "Tq7bLmXcRvKpWzNh"],
    ["const API_TO·KEN = config.session.secret;", "config.session.secret"],
    ["const API_TO·KEN = loadToken(vault);", "loadToken"],
    ["const TO·KEN_LIFETIME = 60 * 60 * 24;", "60 * 60"],
    ["DB_PASS·WORD='$ECRET_WORDS'", "ECRET_WORDS"],
    ["DB_PASS·WORD=$ecretPassw0rd", "ecretPassw0rd"],
    ["DB_PASS·WORD=${OTHER:-hunter2horse}", "hunter2horse"],
    [`const API_TO·KEN = process.env.API_TO·KEN ?? "${value}";`, value],
    [`const API_TO·KEN = env.API_TO·KEN || 'hunter2';`, "hunter2"],
    [`  authoriza·tion: \`Bearer \${token}\`, "x-api-key": "${value}" },`, value],
    [`-H "Authoriza·tion: Bearer $API_TO·KEN" -d ${value}`, value],
    [`Authoriza·tion: Bearer $API_TO·KEN${value}`, value],
    [`{"name":"API_TO·KEN","value":"$X ${value}"}`, value],
  ]) {
    const masked = guard.mask(joined(line));
    for (const literal of literals) assert.ok(!masked.includes(literal), `not masked: ${line} -> ${masked}`);
  }
  // The session trace is stored: there, what a shape names goes even when it is a reference.
  assert.equal(guard.traceHoldsSecret({ history: [{ text: joined("const API_·KEY = process.env.API_·KEY;") }] }), true);
});

test("the provider-side shapes skip environment references, not words or literals", () => {
  const matches = (text) => shapes.some((shape) => (shape.lastIndex = 0, shape.test(text)));
  for (const line of [
    "const API_·KEY = process.env.API_·KEY;",
    "  SERVICE_TO·KEN: env.SERVICE_TO·KEN,",
    "url = `postgresql:/·/app:${password}@db.example.test/app`;",
  ].map(joined)) assert.ok(!matches(line), line);
  for (const line of [
    "DB_PASS·WORD: correcthorsebattery,",
    "const SESSION_SEC·RET = config.session.secret;",
    "DB_PASS·WORD=env.hunter2.horse",
    `{"name":"API_TO·KEN","value":"${fake("", 24)}"}`,
    `postgresql:/·/app:${fake("", 16)}@db.example.test/app`,
  ].map(joined)) assert.ok(matches(line), line);
});

test("lets ordinary and names-only commands through", () => {
  for (const command of [
    "clever env --format json --alias production | jq -r '.env[].name'",
    "clever env rm DISCORD_ALERTS_WEBHOOK_URL --alias production",
    "clever env --help",
    "env | cut -d= -f1 | sort",
    "systemctl --user show myparcelle-dev.service -p ActiveState",
    "systemctl cat myparcellepreview.slice",
    "ls -la ~/.config/myparcelle",
    "grep -l OPENAI ~/.config/myparcelle/openai.env",
    "curl -H @/run/user/1000/header https://example.test",
    "bun --env-file=$HOME/.config/myparcelle/x.env script.ts",
    "echo 'literal $GITHUB_TOKEN text'",
    "python3 - <<'EOF'\nprint('clever env --alias production')\nEOF",
    "git commit -m 'set -e'",
    "cat deploy/clever/.env.example",
    "curl -H 'Cookie: consent=yes' https://example.test",
    "curl -H 'Authorization: Bearer <token>' https://example.test",
    "clever env --format json --alias production | jq -r '.env[].name' | sort",
  ]) assert.ok(!blocked(command), command);
});

test("refuses reading a process's environment through the read, grep and ast_grep tools", () => {
  const judged = (tool, path) => guard.judge(tool, { path })?.block === true;
  for (const tool of ["read", "grep", "ast_grep"]) {
    for (const path of ["/proc/self/environ", "/proc/thread-self/environ:raw", "/proc/1234/environ:1-5", "src; /proc/1/environ", "/proc/1/task/2/environ", "//proc/1/environ", "/proc/[0-9]*/environ"])
      assert.ok(judged(tool, path), `not refused: ${tool} ${path}`);
    for (const path of ["/proc/self/status", "/proc/self/environment", "docs/proc/self/environ", "proc://environ"])
      assert.ok(!judged(tool, path), `refused: ${tool} ${path}`);
  }
});

test("refuses reading secret files through the read and grep tools", () => {
  assert.equal(guard.judge("read", { path: "/home/alex/.config/clever-cloud/clever-tools.json" })?.block, true);
  assert.equal(guard.judge("read", { path: "src/app.ts" }), undefined);
  assert.equal(guard.judge("read", { path: "deploy/clever/.env.example" }), undefined);
});

test("masks credential shapes in results and keeps everything else", () => {
  const text = [
    `token ${fake("ghp_", 36)} done`,
    `AUTH_SESSION_SECRET=${fake("", 40)}`,
    `{"name":"MAILPACE_API_KEY","value":"${fake("", 32)}"}`,
    `postgresql://user:${fake("", 20)}@db.example.test:5432/app`,
    `https://discord.com/api/webhooks/123456789/${fake("", 40)}`,
    "plain line, nothing secret",
  ].join("\n");
  const masked = guard.mask(text);
  assert.doesNotMatch(masked, /a1B2c3D4a1B2/);
  assert.match(masked, /AUTH_SESSION_SECRET=<secret masked>/);
  assert.match(masked, /postgresql:\/\/user:\*\*\*@db\.example\.test/);
  assert.match(masked, /plain line, nothing secret/);
  assert.equal(guard.mask("nothing here"), "nothing here");
  // Whole values: punctuation, spaces, escapes and OAuth parameter lists leave nothing behind.
  const tail = fake("", 10);
  for (const value of [
    `SMTP_PASSWORD="pa ss;word ${tail}"`,
    `KC_SECRET='x,y z ${tail}'`,
    `SMTP_PASSWORD=pa ss;word,x ${tail}`,
    `DB_PASSWORD: a b, ${tail}`,
    `{"name":"OIDC_CLIENT_SECRET","value":"a\\"b ${tail}"}`,
    `"refresh_token": "x y ${tail}"`,
    `Authorization: OAuth oauth_consumer_key="k", oauth_signature="${tail}"`,
  ]) assert.doesNotMatch(guard.mask(value), new RegExp(tail), value);
});

test("drops a bash trace that binds or carries a secret, keeps a clean one", async () => {
  const handlers = {};
  guard.default({ on: (event, handler) => { handlers[event] = handler; } });
  const clean = { trace: { history: [{ kind: "CmdExpanded", argv: ["ls"], assigns: [] }] }, cwd: "/" };
  assert.equal(await handlers.tool_result({ toolName: "bash", content: [{ type: "text", text: "ok" }], details: clean }), undefined);
  const bound = { trace: { history: [{ kind: "CmdExpanded", argv: ["true"], assigns: [{ name: "DB_PASSWORD", value: "x" }] }] }, cwd: "/" };
  const patched = await handlers.tool_result({ toolName: "bash", content: [{ type: "text", text: "ok" }], details: bound });
  assert.deepEqual(patched.details, { cwd: "/" });
  // OMP 19.4.9 applies a tool_result patch only when it carries content: a trace-only change still returns it.
  assert.deepEqual(patched.content, [{ type: "text", text: "ok" }]);
  const shaped = { trace: { history: [{ kind: "Output", text: fake("sk-proj-", 40) }] } };
  assert.equal((await handlers.tool_result({ toolName: "bash", content: [], details: shaped })).details.trace, undefined);
});
