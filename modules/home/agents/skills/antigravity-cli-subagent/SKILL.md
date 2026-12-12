---
name: antigravity-cli-subagent
description: Use ONLY when the operator asks the current session to work through Antigravity/agy subagents. It is never a default for other sessions, and a session must not choose agy on its own.
---

# Antigravity CLI subagent

Use this skill **ONLY** when the operator asks the current session to work
through Antigravity/`agy` subagents. It is never a default for other sessions,
and a session must not choose `agy` on its own.

Once the operator opts a session in, that session routes its code and ticket
work through `agy`, supervised by named OMP workers. Machine or fleet
operations, credential-touching work and reviews of `agy`'s output stay with
ordinary OMP workers.

## Delegate a task, not a model turn

Under the [Google Antigravity Terms, §6](https://antigravity.google/terms), use
`agy` through the official runtime and supported interfaces such as headless
print mode or ACP, including its supported custom agents, MCP, skills, rules,
hooks and plugins. Give it a complete task to run in its own agent loop and
return findings or changes. Do not have it generate each next step of OMP's
agent loop or route it through a raw model provider. The OMP Antigravity model
provider is not needed.

Section 6 expressly allows calling the unmodified harness “as a tool or
subagent from another harness.” An OMP worker handing `agy` a whole task fits
that permission. The terms do not explicitly address nesting depth or
concurrency. Keep each worker to one bounded task, stay within the account's
quota and never route around limits.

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
Use Claude through OMP's configured providers for OMP workers, not as the
delegated model inside `agy`.

## Give each task a visible OMP worker

Use OMP's `task` tool for **every** `agy` task, even a single short review.
Give the subagent a descriptive CamelCase name, such as `AgyParserReview`.
Choose the OMP supervisor's model and thinking level using **OMP delegation**
in the personal Operator policy. That choice is separate from the model
running inside `agy`, selected through the CLI as described above. The named
supervisor appears in OMP's Agents panel with its status, activity and
transcript; the operator can message or stop it there. Never launch the task
as an anonymous background shell job from the orchestrator.

For parallel work, assign independent tasks and ownership to named OMP
workers, with separate isolated checkouts for parallel writes. The parent
reconciles the results. Each worker supervises one `agy` process at a time,
using a listed standalone Gemini model appropriate to its task.

Only named OMP workers appear in OMP's agent tree. `agy`'s internal steps and
subagents do not. Reserve Antigravity's
[native subagents](https://antigravity.google/docs/subagents/) for operators
working directly in `agy`.
An Orchestrator model pairs a planner and executor in one agent; native
subagents are a separate mechanism for parallel work. If a legacy conversation
already fans out internally, let its current turn finish before switching
subsequent work to named OMP workers.

Remote Control is optional and is never started by default. Bare
`agy remote-control start` registers a persistent daemon that starts at boot;
run it only with explicit operator opt-in. For a login-scoped web or mobile
view, the operator can opt in with `agy remote-control start --session`.

## Run and supervise inside the worker

1. Run from the intended repository checkout.
2. Give `agy` the objective, scope and allowed actions, expected output,
   stop conditions, and relevant repo rules. It does not inherit OMP's
   context: include the rules or tell it to read the applicable `AGENTS.md`
   at a specific revision you verified. Keep secrets out of prompts and logs.
   Do not send private context or give access to data unless authorized for
   this runtime.
3. Prefer `--mode plan` for reviews and `--mode accept-edits` when edits are
   authorized. State the actual boundaries in the prompt; a mode is not
   authorization. Do not bypass permission prompts.

Hand off **one whole task** in one prompt. For example, delegate a read-only
parser review and ask for file and line evidence for regressions. Set `task`
to the handoff above and `model_id` to a listed standalone Gemini ID:

```sh
agy --mode plan --model "$model_id" -p "$task" --output-format stream-json
```

Run with a finite OMP `bash` timeout. For a long run, the named worker can
use `async: true` and a narrow `notify` pattern over stream events, or follow
its job's stream log. Use `--print-timeout 0` to let the outer deadline bound
the call. Record the conversation ID from `init` and relay meaningful
milestones, blocks and decisions to the parent, not raw event payloads.
Observe the run; do not prompt `agy` step by step, generate its next actions
in OMP, or touch its credentials.

Stopping the wrapper (Kill in the Agents panel or `proc://<id>/kill`) ends
a child started by its foreground `bash` call. This was tested with a
stand-in process on 2026-12-08, not with `agy` itself. Keep `agy` in the
foreground of that call, even when using OMP's `async: true`. Never detach
it with `nohup`, `&`, or `setsid`; a detached process can survive the stop.
After stopping, check that no stray `agy` remains. For a resumed run, use
`pgrep -af 'agy .*--conversation <id>'` with the actual conversation ID.
For a fresh run, check the job's process instead; its command line has no
`--conversation` argument.

Check the CLI exit status and the final `result` event's status. A timeout or
missing final event is not completion. Sanity-check the result and any diff
against the acceptance criteria, then report findings, evidence and any gaps
to the parent. The parent owns integration.

For a machine-readable deliverable, add a schema to the same invocation:

```sh
agy --mode plan --model "$model_id" -p "$task" --output-format stream-json \
  --json-schema '{"type":"object","properties":{"findings":{"type":"array","items":{"type":"string"}}},"required":["findings"]}'
```

Read `result.structured_output` from the final event, not partial output. See
the [headless guide](https://antigravity.google/docs/cli/headless/) for event
formats.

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
  collect decisions through OMP's `ask` tool, then have the named worker send
  **one** consolidated instruction to the same conversation from the same
  checkout, once the previous `agy` process has exited:

  ```sh
  agy --conversation "$conversation_id" --mode plan -p "$resume_instruction" --output-format stream-json
  ```

  Keep one writer per conversation: never let two wrappers send to the same
  conversation ID. Use the mode appropriate to the authorized work.
