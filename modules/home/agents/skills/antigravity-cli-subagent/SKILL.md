---
name: antigravity-cli-subagent
description: Use when delegating a bounded task to the official Antigravity CLI (agy) from OMP or supervising and resuming its saved work.
---

# Antigravity CLI subagent

## Delegate a task, not a model turn

Under the [Google Antigravity Terms, §6](https://antigravity.google/terms), use
`agy` through the official runtime and supported interfaces such as headless
print mode or ACP, including its supported custom agents, MCP, skills, rules,
hooks and plugins. Give it a complete task to run in its own agent loop and
return findings or changes. Do not have it generate each next step of OMP's
agent loop or route it through a raw model provider. The OMP Antigravity model
provider is not needed.

Do not modify or bypass the runtime, export, share or pool entitlements, or
read, copy, refresh or reuse credentials outside the official runtime. In
particular, leave `~/.gemini/antigravity-cli/antigravity-oauth-token` alone.
If authentication is needed, use the official sign-in flow. On a quota or
HTTP 429 response, back off and report the limit and any stated reset time;
never rotate accounts or route around it.

## Choose a model

Run `agy models` to see the IDs available to the current account and CLI.
Run `agy usage` before a large fan-out; check both the weekly and five-hour
limits for the relevant pool. The CLI has shown separate pools for **Gemini
Models** and **Claude and GPT models**. Reduce or defer the batch if quota is
low. Use `agy changelog` to check CLI behavior for the installed version.

Example catalog from `agy models` on 2026-12-08; the live list takes precedence.
The brace lists below describe ID suffixes, not arguments to pass verbatim.

| Model IDs | Task fit |
|---|---|
| `gemini-4-neon-{low,medium,high,xhigh}` | Deep single-model reasoning across steps; use for complex architecture, migrations or subtle debugging. |
| `gemini-4-carbon-{low,medium,high}` | Also suited to deep single-model reasoning and complex architecture or debugging. |
| `gemini-4-hydrogen-{low,medium,high,xhigh}` | Fast routine coding: scoped tests, maintenance, docs or small scripts. Google's default Orchestrator executor. |
| `gemini-pro-orchestrator-neon`, `gemini-pro-orchestrator`, `gemini-pro-orchestrator-argon` | Neon, Carbon and Argon planner variants for tasks that benefit from planning and executor handoffs. Google describes [Argon](https://antigravity.google/blog/gemini-4-argon-in-google-antigravity/) as suited to complex engineering workflows; the snapshot lists it as a planner variant, not a standalone model. |
| `claude-opus-5-5-{low,medium,high}` | Complex work requiring sustained judgment; also listed by Google as an Orchestrator planner option on eligible plans. |
| `claude-sonnet-5-5-{low,medium,high}` | Well-scoped everyday work and bug fixes; also listed by Google as an executor option on eligible plans. |

Use the [Google model guide](https://antigravity.google/docs/models/) for
Gemini and Orchestrator task fit, and
[Anthropic's comparison](https://www.anthropic.com/claude-sonnet-5-5) for the
Claude models. Choose a lower thinking level for quick work and a higher
one when deeper reasoning is needed. Orchestrator's planner and executor
effort are configured in `agy`, not by standalone `--effort`.
Prefer OMP's configured providers when you just need a Claude worker; use
Claude through `agy` when the operator wants that or needs its harness.

## Choose who coordinates

- **OMP fans out:** Have the OMP orchestrator (for example, Opus) assign
  independent tasks and ownership to OMP workers. Each picks a listed model
  that fits its task and runs one `agy` at a time. Use separate isolated
  checkouts for parallel writes. OMP collects and reconciles the results.
- **Antigravity fans out:** Give a whole batch to one `agy` Orchestrator
  session, passing a listed Orchestrator ID as `--model`. Ask it to delegate
  independent chunks to [native subagents](https://antigravity.google/docs/subagents/)
  where available, tell them their scope and repo rules, and return a combined
  result. Orchestrator itself pairs a planner and executor inside one agent;
  that pairing alone is not parallel fan-out. Bound child scope and writes
  under the same repo rules; keep the batch read-only if compliant write
  isolation is unavailable. OMP reviews the combined result.

Neither pattern guarantees concurrency or adds quota. Do not assign the same
batch to both coordinators.

## Launch and supervise

1. Run from the intended repository checkout.
2. Give `agy` the objective, scope and allowed actions, expected output,
   stop conditions, and relevant repo rules. It does not inherit OMP's
   context: include the rules or tell it to read the applicable `AGENTS.md`
   at a specific revision you verified. Keep secrets out of prompts and logs.
   Do not send private context or give access to data unless authorized for
   this runtime.
3. Prefer `--mode plan` for reviews and `--mode accept-edits` when edits are
   authorized. State the actual boundaries in the prompt; a mode is not
   authorization. Do not bypass permission prompts. Review findings and any
   diff before integrating; OMP owns the final result.

Set `task` to the complete handoff from step 2 and `model_id` to a listed ID.
For example, delegate a read-only review of a parser patch and ask for file
and line evidence for regressions:

```sh
agy --mode plan --model "$model_id" -p "$task"
```

For a machine-readable final result, supply a schema for the task's deliverable.
Check the exit status and JSON `status`, read `structured_output` and keep
`conversation_id` for resume. See the [headless guide](https://antigravity.google/docs/cli/headless/).

```sh
agy --mode plan --model "$model_id" -p "$task" --output-format json \
  --json-schema '{"type":"object","properties":{"findings":{"type":"array","items":{"type":"string"}}},"required":["findings"]}'
```

For a long task, run the command in OMP's `bash` tool with `async: true` and a
finite task-specific `timeout`. Use `--print-timeout 0` to let the outer deadline
bound the run rather than imposing a second deadline on the turn. Keep track
of the job and conversation ID; let OMP deliver the outcome instead of polling
or launching a duplicate. A timeout is not task completion.

## Inspect, pause and resume

- Start with `agy conversations list --limit 0 --sort age`. Match the intended
  conversation and status before resuming; do not use `-c` to guess.
- If more evidence is needed, inspect only the authorized conversation. Under
  `~/.gemini/antigravity-cli/`, open `conversations/<id>.db` using an SQLite URI
  with `mode=ro` (Python `sqlite3.connect(uri, uri=True)` works without the CLI).
  Read relevant rows from `steps`: `step_payload` contains protobuf blobs, not
  JSON. Extract only the needed printable UTF-8 snippets. Step types 14 and 15
  are user and assistant messages, 132 is tool activity, and 101 includes
  subagent or system messages. Treat these internals as version-dependent.
- For a specific step's output, read
  `brain/<id>/.system_generated/steps/<n>/output.txt` if present. For a known
  subagent, use `brain/<sub-id>/.system_generated/logs/transcript.jsonl`.
  Do not mutate, compact or clean state during inspection. Keep private prompts,
  conversation excerpts and tool output out of public traces; report only
  technical conclusions and sanitized evidence.
- If decisions are needed, have `agy` stop and return a handoff with progress,
  open questions and a proposed resume prompt. Inspect the handoff read-only,
  collect decisions through OMP's `ask` tool, then send **one** consolidated
  instruction to the same conversation from the same checkout:

  ```sh
  agy -r "$conversation_id" --mode plan -p "$resume_instruction" --output-format json
  ```

  Use the mode appropriate to the authorized work when resuming.
