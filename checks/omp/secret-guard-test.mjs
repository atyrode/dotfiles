// Contract of modules/home/agent-tools/secret-guard.js: the commands it refuses,
// the ordinary ones it lets through, and what it masks in results.
import assert from "node:assert/strict";
import { test } from "node:test";

const guard = await import(process.env.SECRET_GUARD ?? new URL("../../modules/home/agent-tools/secret-guard.js", import.meta.url).href);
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
