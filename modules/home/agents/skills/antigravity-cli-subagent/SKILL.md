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

Claude inside `agy` draws on a pool of its own, apart from OMP's configured
providers. Use it there for first drafts and first readings only, with the
newest Opus or Sonnet that `agy models` lists and the same eligibility,
supervision and independent OMP review as a Gemini run. OMP workers themselves
and every final review stay on OMP's own providers.

Version **2026-12-28**; the live `agy models` list takes precedence. Dates below
are month-day of 2026; "read" marks a live page. Allowance, speed and quality
differ by task, so treat every pick as a starting point.

### Pick list

- **Find faults by reading a large TypeScript codebase:** `gemini-4-neon-xhigh`,
  else `gemini-helium-xhigh`. Neon leads Gemini at repo-wide bug finding, and
  `xhigh` pays here ([SWE-sweep 12-16][sweep], [Google 12-18][helium-card],
  [one review test 11-20][theo-neon]).
- **Check text against code:** `gemini-4-neon-high` (10 of 72 claims still wrong
  in one test), else `gemini-4-hydrogen-high`, which made up less than Helium
  ([AA 12-18][aa-helium], [AA read 12-28][aa-levels],
  [one test 11-20][theo-neon]).
- **Routine edits in many files:** `gemini-helium-high`, else
  `gemini-4-hydrogen-high` ([Google 12-18][helium-blog],
  [one user's ticket ~12-18][rd-helium]).
- **Write tests:** `gemini-helium-high`, else `claude-sonnet-5-5-medium`
  ([Antigravity read 12-28][ag-models], [one developer 09-29][paddo]).
- **Bounded bug fix with a test:** `gemini-helium-high`, else
  `claude-sonnet-5-5-medium` ([AA read 12-28][aa-carbon],
  [Anthropic 09-28][sonnet], [paddo][paddo]).
- **Hard bug or design over several files:** `gemini-4-neon-high` (`xhigh` after
  a failed attempt), else `claude-opus-5-5-medium` ([Vals 12-22][vals-tb],
  [AA 11-18][aa-neon], [paddo][paddo]).
- **UI code from a picture:** `claude-sonnet-5-5-high`, else
  `claude-opus-5-5-high` when fidelity outweighs allowance; with no Claude quota,
  `gemini-4-neon-high` ([Arena 12-23][arena-img], [Vals 12-21][vals-mm]; the
  Arena ran these at levels above `high`).
- **Research with web pages:** `gemini-4-neon-high`, else
  `claude-opus-5-5-medium` ([Vals read 12-28][vals-web]; it did not test `agy`'s
  own search).
- **Summarise or sort:** `gemini-helium-medium` (`low` only for disposable
  triage), else `gemini-4-hydrogen-medium` ([Google read 12-28][helium-guide],
  [AA 12-18][aa-helium]).
- **Long task that plans by itself:** `gemini-pro-orchestrator-neon`, else
  `gemini-4-neon-high` alone if allowance is tight
  ([Antigravity read 12-28][ag-models], [user logs 12-14/23][orch-log]).

### Models

Gemini Helium is the light model that succeeds Hydrogen: built from it, same API
price, no version number ([model card 12-18][helium-card],
[Ars 12-18][ars]). Neon (11-18) is the middle model and Carbon (10-28) the
largest. Minutes are [Artificial Analysis][aa-levels] time per task from the
lowest to the highest level; they compare models, not your run.

| IDs | Good at | Weak at; reported | Use for; start at | Speed, allowance, context | Sources |
|---|---|---|---|---|---|
| `gemini-4-neon-{low,medium,high,xhigh}` | Strongest all-round Gemini: agentic coding, bug finding, research | "Done" or "verified" without real checks, stand-ins for the hard part, drift in long sessions; others find it coherent and exact | Hard work; `high` | 4-23 min; mid allowance; 512K in Antigravity | [AA 11-18][aa-neon], [98 sessions 12-02][neon-field], [user ~12-22][rd-neon], [Theo 11-20][theo-neon] |
| `gemini-4-carbon-{low,medium,high}` | Long verification loops, security, science (Google) | Slowest; invented line numbers and architecture facts; matched or passed by cheaper Neon | Security audit only; `high` (lower saves little) | 21-31 min; heaviest (one user: about 3x Neon per API dollar); 1M API, Antigravity unstated | [AA 10-28][aa-carbon], [Theo 11-11][theo-carbon], [quota test 12-03][quota] |
| `gemini-helium-{low,medium,high,xhigh}` | Fast scoped coding, parallel workers, documents; fewer repeat reads | Makes up more than Hydrogen, more so at low levels; first drafts cut corners | Everyday work; `high` | 1-13 min; lightest; 512K in Antigravity | [Google 12-18][helium-blog], [AA 12-18][aa-helium], [user ~12-18][rd-helium], [Vals 12-22][vals-tb] |
| `gemini-4-hydrogen-{low,medium,high,xhigh}` | Fast routine coding; low made-up rate in AA's test | Ignores stop-and-wait, claims builds it never ran, loses state past ~300K (one user) | Fallback for Helium; `high` | 2-16 min; about twice Helium's allowance on one ticket; 1M API, Antigravity unstated | [Antigravity 11-12][h-blog], [user 11-13][h-forum], [AA 12-18][aa-helium], [user ~12-18][rd-helium] |
| `gemini-pro-orchestrator-neon` | Planner reviews, faster executor edits and tests; Antigravity's recommended default | A model switch can lose the prompt cache and cost more, not less | Long multi-step work; planner and executor come from `/model`, not `--effort` | Google: saves quota; user logs: the opposite; paid plans | [Antigravity read 12-28][ag-models], [user logs 12-14/23][orch-log] |
| `gemini-pro-orchestrator` (Carbon) | Same, with Carbon planning; Google: near-Carbon results for 24% less quota | Same cache risk, Carbon's cost and slowness | Only when Carbon is wanted as planner | Heavier than the Neon preset (inferred from Carbon) | [Google 11-12][h-blog], [user logs][orch-log] |
| `claude-opus-5-5-{low,medium,high}` | Judgment on open-ended work, images | Higher effort broke more existing tests | First reading or draft of hard design; `medium` | Slow; own pool, users report one prompt emptying the 5-hour window on Pro; 1M API | [paddo 09-29][paddo], [Arena 12-23][arena-img], [Vals 12-22][vals-tb], [Implicator 12-05][drain] |
| `claude-sonnet-5-5-{low,medium,high}` | Scoped everyday work, bug fixes, UI; broke no passing test in one study | At `low` may skip the check; at `low`/`medium` may stop to ask; heavy token use at top levels | Bounded drafts; `medium` | Cheaper than Opus at `low`/`medium`; same pool as Opus; 1M API | [Anthropic 09-28][sonnet], [Anthropic read 12-28][sonnet-prompt], [AA 09-28][aa-sonnet], [paddo 09-29][paddo] |

### Thinking levels

- Terminal-Bench 4.1 by level, `low`/`medium`/`high`/`xhigh`
  ([AA read 12-28][aa-levels], [Helium][aa-carbon]): Neon 33/55/64/65, Helium
  10/39/59/62, Hydrogen 7/29/56/56. Do not give Gemini `low` multi-step work,
  except Carbon (62/62/67 for low/medium/high, at about the same cost).
- `xhigh` adds little for much more time and tokens (Neon: about 2.5x the cost
  per task). The exception found: fault hunting.
- Claude: [one study][paddo] had Opus best at `medium`; effort changed how much
  got written, not how careful it was.

### When not to use these, and prompting

Do not let an `agy` run be the only check on a visual result, a "tests pass"
claim or a cited file and line, and do not rely on it to stop and wait for
approval ([98 sessions][neon-field], [Hydrogen report][h-forum]). Split a
multi-phase build so a stand-in cannot hide inside it ([user][rd-neon]).

- Name files, scope, the verification command and the stop condition
  ([Antigravity read 12-28][ag-plans], [Anthropic][sonnet-prompt]).
- Require the real check's output and, for UI, a screenshot comparison; a
  syntax check or a claim does not count ([Anthropic][sonnet-prompt],
  [98 sessions][neon-field]).
- Ask for file and line for each finding, tell it to say "unknown" otherwise,
  then open those lines ([Theo][theo-carbon], [Google card][helium-card]).

### Disagreements and gaps

- Helium against Hydrogen on Terminal-Bench 4.1: higher by
  [AA][aa-helium], level by [Google][helium-card], lower by [Vals][vals-tb].
- Google reports 39% SWE-sweep for Neon with its own harness; the
  [public board][sweep] has 12.3%.
- Neon: [Google][neon-blog] reports its lowest fabrication rate; users report
  invented verification.
- Sonnet against Opus on terminal work: Sonnet ahead by
  [Anthropic][sonnet], nearly level by [Vals][vals-tb].
- Nothing reliable: allowance weights per model (Google publishes none),
  Antigravity context limits for Carbon, Hydrogen and Claude, and independent
  agent reports on Helium beyond its first days.

When `agy models` lists an ID missing here, read its
[Antigravity entry][ag-models], model card and Artificial Analysis page, then
update this section and its date in `atyrode/dotfiles`; `agy changelog` shows
new CLI behavior.

[aa-carbon]: https://artificialanalysis.ai/models/releases/comparisons/gemini-helium-vs-gemini-4-carbon
[aa-helium]: https://artificialanalysis.ai/articles/gemini-helium
[aa-levels]: https://artificialanalysis.ai/models/comparisons/gemini-4-neon-vs-gemini-4-hydrogen
[aa-neon]: https://artificialanalysis.ai/articles/gemini-4-neon-intelligence-gain
[aa-sonnet]: https://artificialanalysis.ai/articles/claude-sonnet-5-5
[ag-models]: https://antigravity.google/docs/models/
[ag-plans]: https://antigravity.google/docs/plans
[arena-img]: https://arena.ai/leaderboard/code/image-to-webdev
[ars]: https://arstechnica.com/ai/2026/12/google-drops-ai-version-numbers-announces-gemini-helium-as-new-lightweight-option/
[drain]: https://www.implicator.ai/google-antigravity-claude-opus-allowance-drains/
[h-blog]: https://antigravity.google/blog/gemini-4-hydrogen-in-google-antigravity
[h-forum]: https://discuss.ai.google.dev/t/gemini-hydrogen-ui-issues-instruction-following-and-long-context-reliability/200270
[helium-blog]: https://antigravity.google/blog/gemini-helium-in-google-antigravity
[helium-card]: https://deepmind.google/models/model-cards/gemini-helium/
[helium-guide]: https://docs.cloud.google.com/gemini/platform/models/guides/gemini-helium
[neon-blog]: https://antigravity.google/blog/gemini-4-neon-in-google-antigravity
[neon-field]: https://discuss.ai.google.dev/t/constructive-field-report-from-98-antigravity-sessions-nov-2026-recurring-model-vs-environment-issues/208295
[orch-log]: https://discuss.ai.google.dev/t/design-bug-antigravity-2-40-0-using-different-models-for-orchestrator-and-executor-pick-a-faster-cheaper-model-is-counterproductive-wipes-kv-cache-costs-more-credits-degrades-quality-and-is-forced-on-carbon-medium/214056
[paddo]: https://paddo.dev/blog/default-was-right/
[quota]: https://discuss.ai.google.dev/t/google-ai-pro-quota-i-reproduced-1-20-per-weekly-percentage-point-on-neon-high-but-measured-0-40-on-carbon-is-this-expected/209009
[rd-helium]: https://www.reddit.com/r/AntigravityGoogle/comments/1yoj1q7/testing_helium_vs_hydrogen_on_a_real_codebase/
[rd-neon]: https://www.reddit.com/r/google_antigravity/comments/1yriu2k/how_did_neon_and_helium_mess_up_that_badly/
[sonnet]: https://www.anthropic.com/claude-sonnet-5-5
[sonnet-prompt]: https://platform.claude.com/docs/en/build-with-claude/prompt-engineering/prompting-claude-sonnet-5-5
[sweep]: https://swesweep.com/
[theo-carbon]: https://t3dw.joshka.net/v/OBNVzWYMKbE/
[theo-neon]: https://t3dw.joshka.net/v/HQlk9RGx2dk/
[vals-mm]: https://www.vals.ai/benchmarks/swebench-multimodal
[vals-tb]: https://www.vals.ai/benchmarks/terminal-bench-4-1
[vals-web]: https://www.vals.ai/benchmarks/web_search

## Give each task a visible OMP worker

Use OMP's `task` tool for **every** `agy` task, even a single short review,
with one named worker per bounded `agy` job. Name it descriptively in CamelCase
with the inner model's family first, such as `AgyHeliumDocsFix` or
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
using a listed model appropriate to its task.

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
to the handoff above and `model_id` to a listed model ID:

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
