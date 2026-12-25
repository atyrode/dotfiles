---
name: ci-cd-audit
description: Run an unbiased, evidence-backed CI/CD, testing, and engineering-loop forensic audit on any repository. Conducts blind primary-source SOTA research first, then performs a read-only wide fan-out repository audit with empirical profiling, an Amdahl-bounded interactive visual dashboard, multi-viewpoint architectural tradeoffs, and copy-ready Wave-2 issue blueprints. Also supports clean-slate before/after longitudinal re-audits.
---

# CI/CD and Verification Forensic Audit

A structured, multi-wave methodology for auditing any repository's CI/CD
pipelines, test architecture, local developer and agent feedback loops,
supply-chain security, delivery safety, and compute economics without anchoring
on existing workarounds.

## When to use and what it produces

Use this skill when auditing a repository's CI/CD and verification stack from
first principles, diagnosing slow or flaky engineering loops, planning a major
testing or pipeline overhaul, or running a clean-slate before/after re-audit
after remediation waves land.

Every complete run produces two durable checkpoints outside the target
repository:

```text
<work>/
├── sota-baseline/
│   ├── source-index.md             # fetched primary sources + commit SHAs
│   ├── url-audit.json              # automated URL/grounding verification
│   ├── wave-{1..4}-*.md            # blind 4-wave research syntheses
│   ├── rubric-a-j.md               # 10-domain rubric, tiers, 0-3 + anti-bloat
│   └── choice-axes.md              # multi-viewpoint architectural tradeoffs
└── repo-audit/
    ├── recon.md                    # pre-flight inventory + tier classification
    ├── slices/S01..S16-*.md        # wide fan-out domain & profiling reports
    ├── raw-telemetry/              # CI API dumps, benchmarks, import graphs
    ├── reconciliation.md           # cross-slice ground-truth adjudication
    ├── issue-dedup.json            # NET-NEW vs EXTENDS #<N> mapping
    ├── data/audit-master-model.json# single-source canonical model
    ├── AUDIT-REPORT.md             # exhaustive citation-grounded dossier
    ├── build_html.py               # deterministic dashboard generator
    └── index.html                  # zero-CDN interactive visual dashboard
```

## Core discipline (non-negotiables)

1. **Anti-bias firewall.** NEVER inspect the target repository (its files,
   workflows, issues, git history, or CI runs) during Phase 1. Establish the
   state-of-the-art baseline and scoring rubric completely blind first so
   existing workarounds never shrink or skew the yardstick.
2. **Lateral expansion, never literal echo.** Treat seed topics and operator
   examples as starting directions, never as an exhaustive checklist. Always
   expand into adjacent, second-order, structural dimensions: design for
   testability, the oracle problem, test suite economics, non-functional and
   adversarial surfaces, meta-testing the harness itself, and contrarian
   anti-bloat critiques.
3. **Primary-source depth and URL audit.** Fetch primary sources directly —
   engineering write-ups, peer-reviewed papers, official documentation, raw
   open-source workflow files pinned at exact commit SHAs, and candid
   practitioner postmortems. Run an automated URL and grounding audit before
   closing Phase 1. Tag every non-primary or inferred claim explicitly
   (`[vendor-reported]`, `[INFERENCE]`, `[snippet-only]`).
4. **Multi-viewpoint, anti-dogma framing.** Separate **Universal Invariants**
   (P0 security, correctness, and reproducibility laws) from **Architectural
   Choice Axes** (2–4 viable competing options with pros, cons, cost/effort,
   and explicit `"Pick this when..."` triggers). Calibrate expectations by
   maturity tier (`T1` / `T2` / `T3`) plus blast-radius modifiers, and actively
   audit for **anti-bloat / over-engineering**.
5. **Fast-anything empirical profiling.** Measure before prescribing: wall
   time, CPU utilization, peak RSS, queue wait, cache restore/save physics,
   import-graph blast radius, and PR throughput/size. Quantify impact with
   **Amdahl-floored orders of magnitude** (`x` speedup, compute hours/day,
   cost/PR). Reconcile cross-slice contradictions against raw ground-truth
   records before synthesis. Label `[MEASURED]` vs `[PROJECTED MODEL]`
   strictly; never sum overlapping speedups additively or equate correlation
   with proven causation.
6. **Read-only until Wave 2.** Run Phase 2 inside an isolated read-only
   checkout pinned to the resolved target SHA (`atyrode ovnfs checkout`, then
   `git switch --detach "$TARGET_SHA"` inside it, where available) with zero repository, issue-tracker, or live-system
   mutations. Copy-on-write checkouts isolate files, not processes or network
   calls: inspect scripts/hooks before running and skip anything that cannot be
   proven side-effect-free, recording it as `unavailable`.

## Phase 0: Isolation, capacity, and scope setup

1. **Create a durable workspace outside the target repository** (for example
   `/tmp/ci-cd-audit-<repo>-<date>`) with `sota-baseline/` and `repo-audit/`.
   Never write audit scratch files into the target repository.
2. **Record scope metadata without inspecting the repo:** target repository
   identifier, operator-requested target ref/SHA if supplied (or resolve the
   default branch after Phase 1), and whether this is an initial baseline or a
   longitudinal re-audit (recording the prior checkpoint path and baseline
   commit SHA when re-auditing).
3. **Check delegation capacity once per wave.** Inspect available subagent
   providers, routes, and concurrency budgets up front so parallel research
   waves and forensic slices fan out cleanly without saturating one route.
4. **Enforce the firewall (including startup context).** Until
   `<work>/sota-baseline/` passes the Phase 1 verification gate, do not open
   target repository files, query its git log, list its open issues, or inspect
   its CI runs. If the session was launched inside the target repository's
   working directory, the harness may already have auto-loaded repository
   instructions (`AGENTS.md`/`CLAUDE.md`) into startup context — changing
   directories later in the same session does not unload them. When that
   applies, either launch a **fresh session** from a neutral working directory
   outside the target repository or delegate Phase 1 research and rubric
   synthesis to clean, non-inheriting subagents launched from a neutral
   directory with zero target-repo context passed.

## Phase 1: Independent 4-wave SOTA research and rubric synthesis

Read [references/research-seeds.md](references/research-seeds.md) for the
complete 4-wave inquiry catalog, 10-domain rubric skeleton, maturity
classifier, and architectural choice axes.

1. **Execute 4 structured research waves in parallel batches:**
   - **Wave 1 — Core CI/CD Pillars:** agent-harness feedback loops,
     reproducibility and local-CI parity, verification depth and merge queues,
     security/sandboxing/supply-chain, stateful continuous delivery and
     rollbacks, observability/DORA/FinOps, and AI-in-CI economics.
   - **Wave 2 — Meta-Testing Foundations:** sharding/TIA/scaling economics, AI
     overtesting/over-mocking/anti-gaming, test topology and execution cadence
     tiering, standing instructions vs mechanical guardrails, and
     flakiness/hermeticity discipline.
   - **Wave 3 — Second-Order & Adjacent Axes:** design for
     testability/Sans-I/O/DST, breaking the oracle problem, suite economics
     and deletion culture, neglected non-functional and adversarial surfaces,
     proof-carrying PRs vs review theater, and meta-testing the harness itself.
   - **Wave 4 — Ground-Truth Reality Check & Contrarian Red-Team:** raw OSS
     reference workflow teardowns at exact commit SHAs, candid practitioner
     failure threads, provider-agnostic CI FinOps and cache physics, IaC and
     agent-safe secrets, and a dedicated contrarian anti-bloat pass.
2. **Synthesize the blind rubric before opening the repository:**
   - Define atomic, auditable criteria across Domains `A`–`J`.
   - Define the `T1` / `T2` / `T3` maturity tiers, blast-radius modifiers,
     `0`–`3` + `N/A` scoring scale, and anti-bloat flags (`[OVER-ENGINEERED]`,
     `[CEREMONY-DRAG]`, `[THEATER]`).
   - Document 8–10 multi-viewpoint Architectural Choice Axes with 2–4 competing
     options and concrete `"Pick this when..."` triggers.
3. **Phase 1 verification gate (mandatory before Phase 2):**
   - Run an automated script over all Phase 1 notes verifying cited URLs
     against fetched source logs, separating primary sources from secondary
     snippets, and ensuring every vendor, truncated, or deduced claim carries
     `[vendor-reported]`, `[snippet-only]`, or `[INFERENCE]`.
   - Freeze the rubric and source index under `<work>/sota-baseline/`. Only
     then lift the anti-bias firewall.

## Phase 2: Read-only repository forensic audit (wide fan-out)

Read [references/repo-audit-slices.md](references/repo-audit-slices.md) for
pre-flight recon, wide fan-out design, profiling discipline, and reconciliation
rules.

1. **Isolated pre-flight recon.** Resolve the exact target revision first: use
   the operator-requested commit/ref (including the target SHA on a Phase 4
   re-audit) or resolve the repository's actual default branch
   (`git symbolic-ref refs/remotes/origin/HEAD` / `gh repo view --json defaultBranchRef`).
   Pin that exact resolved SHA (`TARGET_SHA`), open a clean read-only checkout
   with `atyrode ovnfs checkout`, run `git switch --detach "$TARGET_SHA"` inside it (or use an isolated detached worktree at
   `TARGET_SHA`), and carry `TARGET_SHA` through every telemetry query, report,
   and checkpoint. Gather the repository map, workflow inventory, git/PR
   cadence statistics, local hooks and scripts, open CI/testing issues, and
   read-only live CI API availability. Classify maturity tier and blast-radius
   modifiers using observed metrics.
2. **Design a tailored 10–16 slice wide fan-out.** Never collapse a full audit
   into 3–4 broad workers. Assign 10 core domain slices (`A`–`J`) plus 2–6
   empirical profiling slices triggered by pre-flight findings (live CI
   waterfall telemetry, cache hit/eviction physics, local loop/hook/lock
   latency, fast-anything straggler micro-benchmarks, heavy browser/service
   suites, import-graph blast-radius hubs).
3. **Profile empirically with Amdahl discipline.** Measure wall time, CPU
   user/sys, peak RSS, queue wait, cache restore/save overhead, cold vs warm
   loops, and straggler Pareto tails. Compute irreducible serial critical-path
   floors before modeling any projected speedups.
4. **Epistemic and reconciliation gate (mandatory before Phase 3):**
   - Reconcile every contradiction between slices directly against raw logs,
     API responses, or source files and log the resolution.
   - Stamp every quantitative figure as `[MEASURED]`, `[PROJECTED MODEL]`, or
     `[INFERENCE]`; verify non-additive speedup math and separate correlation
     from causation.
   - Deduplicate every candidate remediation against open repository issues
     (`NET-NEW` vs `EXTENDS #<N>`).
   - Freeze all slice reports and reconciliation logs under
     `<work>/repo-audit/`.

## Phase 3: Canonical model, dossier, and interactive visual report

Read [references/report-blueprint.md](references/report-blueprint.md) for the
canonical JSON schema, editorial dashboard standards, and mandatory headless
Chromium verification checklist.

1. **Build the single-source canonical model.** Assemble
   `<work>/repo-audit/data/audit-master-model.json` as the sole source of truth
   for KPIs, causal domino chains, Amdahl simulator parameters, live CI
   waterfalls, PR anatomy, FinOps/cache data, profiling Paretos, blast-radius
   hubs, the atomic `A`–`J` scorecard, choice axes, and Wave-2 issue blueprints.
2. **Generate both deliverables from that single model:**
   - `<work>/repo-audit/AUDIT-REPORT.md` — Exhaustive, citation-grounded
     Markdown dossier.
   - `<work>/repo-audit/index.html` (via a deterministic build script such as
     `build_html.py`) — Self-contained, zero-CDN HTML/CSS/JS/SVG dashboard with
     dark/light theme toggle, interactive Amdahl simulator, clickable
     waterfall/Pareto SVGs, filterable scorecard, decision-axis explorer, and
     one-click copy-ready Wave-2 issue blueprints.
3. **Mandatory headless Chromium verification gate:**
   - Serve `<work>/repo-audit/` on `127.0.0.1` and drive headless Chromium at
     desktop (`1440x900`) and mobile (`390x844`).
   - Assert `0` `console.error`, `0` `pageerror`, `0` visible
     `undefined`/`NaN` tokens, and `0` horizontal overflow
     (`scrollWidth <= innerWidth`).
   - Exercise every available interactive control (domino selection, simulator
     presets and levers, waterfall run switcher, profiling tabs, scorecard
     filters/search, decision axes, issue wave filters + `NET-NEW`/`EXTENDS`
     copy actions, theme toggle) and confirm any `unavailable` surfaces render
     their explicit evidence boundary cleanly without fabricated placeholders.
   - Capture and visually inspect dark and light screenshots; fix any label
     clipping, SVG overlap, or contrast defect before presenting.
4. **Present for review.** Open the verified dashboard in a loopback browser
   view (when available) alongside the Markdown dossier path and summary of key
   tradeoffs.

## Phase 4: Operator decision, Wave-2 issue creation, and longitudinal re-audit

1. **Pause for architectural decisions.** Present Universal Invariants
   separately from Architectural Choice Axes so the operator chooses among
   competing options and approves Wave-2 scope. Never file issues or edit the
   target repository unprompted.
2. **File approved Wave-2 blueprints.** Create or update issues using the
   verified blueprints, honoring repository templates, labels, and
   deduplication status (`NET-NEW` vs commenting on `EXTENDS #<N>`).
3. **Longitudinal before/after re-audit.** After remediation waves merge, open
   a fresh isolated checkout at the new commit SHA and re-run from Phase 2 (or
   Phase 1 + Phase 2 after major ecosystem shifts). Populate `meta.baseline_ref`
   from the prior checkpoint to measure real before/after deltas across wall
   time, queue wait, flake rate, cache physics, compute cost, and rubric scores.

## Common failure modes to avoid

1. **Leaking target repo context into Phase 1** — Inspecting workflows or
   issues before freezing the SOTA rubric biases criteria toward local
   workarounds instead of first-principles standards.
2. **Literal-only research echo** — Summarizing only the topics the operator
   mentioned while missing second-order structural causes (oracle circularity,
   testability design, suite entropy, harness meta-testing).
3. **Shallow 3-query summaries** — Relying on blog roundups or vendor claims
   instead of primary engineering posts, papers, and raw OSS workflow YAML
   pinned at exact commit SHAs.
4. **Single-dogma checklists** — Prescribing one rigid architecture instead of
   separating P0 invariants from tier-calibrated multi-viewpoint tradeoffs and
   anti-bloat checks.
5. **Cramped 3–4 worker repo audits** — Overloading a few generic agents so
   profiling, cache physics, import-graph blast radius, security, and test
   hygiene get superficial skims.
6. **Unmeasured hand-waving** — Recommending optimizations without profiling
   wall/CPU/RSS/queue/cache baselines or straggler Pareto tails first.
7. **Additive or unfloored speedup math** — Summing overlapping savings past
   Amdahl's serial floor or presenting `[PROJECTED MODEL]` numbers as
   `[MEASURED]` facts.
8. **Shipping unverified HTML dashboards** — Handing over a report with broken
   JS, `NaN`/`undefined` labels, mobile overflow, or unreadable SVG overlaps
   because headless Chromium verification and screenshot inspection were
   skipped.
