---
name: antigravity-cli-subagent
description: Use when delegating an eligible independent, bounded task and the Antigravity (agy) route is an option, unless the operator has opted out. Covers worker naming, capacity, supervision and what stays on OMP.
---

# Antigravity CLI subagent

Use this skill before routing a task through Antigravity/`agy`. Supervised
`agy` is a standing option in every session for eligible independent tasks,
unless the operator or the session has opted out; the personal Operator policy
(**Supervised AGY routes**) decides when to use it. It is neither
all-or-nothing nor a last resort. An operator's instruction not to use `agy`,
Gemini or Google ends the option for its scope.

A task is eligible when it is bounded and can be handed over as one
self-contained prompt. Eligibility depends on what the `agy` run can reach, not
on what the code is about. A code, test, docs or research task in any area (CI
routing, release evidence and auth code included) is eligible when the run needs
no credentials, private conversations or personal data, or live-system access,
and its result gets an independent OMP review before landing. Reading or
handling credentials, acting on live systems, machine, fleet and release
operations, and the final review of what `agy` produced stay with ordinary OMP
workers.
Code, test, docs, ticket and research work, and first-pass reviews, fit.

The named-worker routing below is OMP's: it needs the `task` tool's named,
operator-visible workers. A session in a harness without them is not eligible;
it does not run `agy` another way.

Carry any applicable exclusion or opt-out into every delegated assignment and
handoff, without forwarding private conversation text. A delegated worker does
not choose `agy` itself unless its assignment allows it.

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
Check `agy usage` before a substantial batch, using the policy's decision-field
projection; check both the weekly and five-hour windows for the relevant pool.
The CLI has shown separate pools for **Gemini Models** and **Claude and GPT
models**. The policy's projection selects only the Gemini pool; for a Claude
run, select the other one the same way. Reuse one reading across the batch and
its tiny dispatches; refresh it on a limit, a reset or a stale reading. Reduce
or defer the batch if the relevant headroom is low against its time to reset.
Use `agy changelog` to check CLI behavior for the installed version.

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
Claude inside `agy` draws on a pool of its own, apart from OMP's configured
providers. Use it there for first drafts and first readings only, with the
newest Opus or Sonnet that `agy models` lists and the same eligibility,
supervision and independent OMP review as a Gemini run. OMP workers themselves
and every final review stay on OMP's own providers. Among the Gemini models,
pick Hydrogen for routine work and Neon for complex work.

## Give each task a visible OMP worker

Use OMP's `task` tool for **every** `agy` task, even a single short review,
with one named worker per bounded `agy` job. Name it descriptively in CamelCase
with the inner model's family first, such as `AgyHydrogenDocsFix` or
`AgyNeonParserReview`, so the Agents panel shows which model actually runs.
Choose the OMP supervisor by **OMP delegation** in the personal Operator
policy: a shell-capable bundled agent (`task`, not a read-only `scout` or a
git-only `reviewer`), inheriting its native model and
effort. That choice is separate from the model running inside `agy`, selected
through the CLI as described above. The named supervisor appears in OMP's
Agents panel with its status, activity and transcript; the operator can
message or stop it there. Never launch the task as an anonymous background
shell job from the orchestrator. If no eligible OMP supervisor can run, stop and
report instead of substituting a script, a bash job or any other shim.

Shift eligible work early, while OMP capacity remains, but conserve OMP runway:
supervision, final review and verification still run on OMP.

For parallel work, assign independent tasks and ownership to named OMP
workers, with separate isolated checkouts for parallel writes. The parent
reconciles the results. Each worker supervises one `agy` process at a time,
using a listed standalone model appropriate to its task.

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
to the handoff above and `model_id` to a listed standalone model ID:

```sh
agy --mode plan --model "$model_id" -p "$task" --output-format stream-json
```

Run with a finite foreground OMP `bash` timeout; OMP promotes a long call to a
background job by itself, so do not request that. Use `wait` or the job's stream
log, and a narrow `notify` pattern over stream events if useful. Use
`--print-timeout 0` to let the outer deadline bound the call. Record the
conversation ID from `init` and relay meaningful milestones, blocks and
decisions to the parent, not raw event payloads. Observe the run; do not prompt
`agy` step by step, generate its next actions in OMP, or touch its credentials.

Stopping the wrapper (Kill in the Agents panel or `proc://<id>/kill`) ends
a child started by its foreground `bash` call. This was tested with a
stand-in process on 2026-12-08, not with `agy` itself. Keep `agy` in the
foreground of that call, including when OMP promotes it to a job. Never detach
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

- Resume only the conversation ID recorded from this worker's `init` event and
  handed over in the handoff. Never list or browse saved conversations: the
  listing shows titles or first-prompt previews from unrelated sessions. With no
  recorded ID, start a fresh run; do not use `-c` to guess. Confirm the previous
  process has exited and read its final `result` status first.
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

## Limits, partial work and reassignment

On a quota or HTTP 429 response, the worker stops, backs off and reports the
limit and any stated reset time. It never switches or rotates accounts or
logins, or routes around the limit. Keep the checkout, diff and conversation
ID as partial work and report their state; do not discard or redo them.
Keep one writer per checkout and per conversation. Reassign the remainder to
another worker or route only after the first worker's `agy` process is confirmed
stopped, and hand the successor the preserved state.
