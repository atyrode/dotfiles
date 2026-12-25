# Phase 2 Read-Only Repository Forensic Audit Playbook

Open the target repository **only after** `<work>/sota-baseline/` has passed the Phase 1 quality gate. All Phase 2 work runs read-only against an isolated checkout with zero mutations to the repository, its branches, its issue tracker, or any live infrastructure.

## Step 1: Isolated pre-flight recon

1. **Resolve the exact target revision and open an isolated read-only checkout:**
   - After the Phase 1 anti-bias firewall lifts, resolve the target revision explicitly: use the operator-requested commit or ref (including the target commit SHA on a Phase 4 longitudinal re-audit), or resolve the repository's actual default branch (`git symbolic-ref refs/remotes/origin/HEAD` or `gh repo view --json defaultBranchRef`).
   - Pin the resolved full commit SHA (`TARGET_SHA`), open the checkout with `atyrode ovnfs checkout audit-<repo> --origin <url>` and `git switch --detach "$TARGET_SHA"` inside it when `ovnfs` is available so the operator's working tree and uncommitted files stay untouched, and carry `TARGET_SHA` through every telemetry query, slice report, and checkpoint.
   - Where `ovnfs` is unavailable, use an isolated detached `git worktree` or temporary shallow clone pinned to `TARGET_SHA` outside the operator's checkout, and remove it only when no longer needed.
2. **Collect the pre-flight inventory (read-only):**
   - **Repository map:** languages, workspaces/packages, build systems, test runners, task runners, lockfiles, container/Nix definitions.
   - **CI/CD workflow inventory:** every workflow file, reusable workflow, composite action, script, merge-queue/branch-protection config, and deployment definition.
   - **Git and PR cadence stats:** commit rate, PRs merged/day, diff-size percentiles (p50/p90/p99), revert/hotfix rate, and peak concurrency windows over a recent representative window (e.g., 30–90 days).
   - **Local developer/agent loop inventory:** git hooks, pre-commit/pre-push tools, standing instruction files (`AGENTS.md`, skills, lint configs), local dev/test scripts.
   - **Existing issue-tracker scan:** open issues and open PRs mentioning CI, tests, flakiness, runner performance, caching, security, or deployment — saved for deduplication later.
   - **Live CI telemetry probe (read-only API):** verify whether run/job/step timings, cache lists/sizes, retry/cancellation counts, and runner utilization metrics are queryable read-only. If inaccessible, record the exact evidence boundary explicitly.
3. **Classify maturity tier and blast-radius modifiers** using the frozen Phase 1 classifier (`T1` / `T2` / `T3` + modifiers), citing observed repo metrics.

## Step 2: Custom wide fan-out architecture (10–16 slices)

**Never collapse a repository audit into 3–4 broad workers.** Broad workers skim files, miss subtle failure modes, and skip empirical profiling. Decompose Phase 2 into **10–16 orthogonal forensic slices** tailored to what pre-flight recon uncovered, each writing its own structured report under `<work>/repo-audit/slices/`.

### Baseline domain slices (10 slices covering Domains `A`–`J`)

| Slice | Focus area | Key artifacts and questions |
|---|---|---|
| **S01** | Workflows, Reproducibility & Local-CI Parity (`A`) | Workflow DAG, thin-wrapper discipline, toolchain/lockfile pinning, local-vs-CI command divergence, redundant steps. |
| **S02** | Agent Instructions, Skills & Mechanical Harness (`B`) | Instruction bloat/conflicts, prose vs deterministic lints, output noise on failure, inner-loop feedback latency. |
| **S03** | Test Architecture, Testability & Oracle Independence (`D`) | Coupling to I/O, Sans-I/O seams, circularity risk, property/stateful/differential oracles, boundary contracts. |
| **S04** | Test Hygiene, Over-Mocking, Suite Economics & Anti-Gaming (`E`) | Mock density, vacuous/tautological assertions, fixture architecture (DAMP vs DRY), shard-killer files, dead or redundant tests. |
| **S05** | Sharding, Execution Cadence, Path Filters & TIA (`C`) | Cadence tiering (inner/pre-push/PR/merge/nightly), shard balance, path-filter gaps or over-triggering, TIA feasibility. |
| **S06** | Flakiness, Hermeticity & Non-Functional Surfaces (`F`) | Retry/rerun evidence, shared state/timers/ports, authz/IDOR, races/sanitizers, query/perf budgets, a11y, i18n/tz coverage. |
| **S07** | PR Throughput, Merge Topology & Review Evidence (`G`) | PR size/velocity vs CI capacity, stale-branch reruns, merge conflicts, review artifacts vs rubber-stamp theater. |
| **S08** | CI/CD Security, Sandboxing, Supply-Chain, IaC & Secrets (`H`) | PR trigger injection (`pull_request_target`, untrusted inputs), action SHA pinning, token permissions/OIDC, secret handling, IaC plan/apply isolation. |
| **S09** | Continuous Delivery, Migrations, Rollbacks & Previews (`I`) | Build-once digest promotion, migration expand-and-contract safety, rollback rehearsal, preview provisioning/teardown leaks. |
| **S10** | Observability, CI FinOps, Runner Sizing & Anti-Bloat (`J`) | CI tracing/metrics, wasted compute (cancels, retries, redundant matrices), runner utilization vs ceiling, `[OVER-ENGINEERED]` / `[CEREMONY-DRAG]` / `[THEATER]` findings. |

### Empirical profiling slices (2–6 additional slices triggered by recon)

Select and tailor every profiling slice that matches the repository's actual surface:

- **S11 — Live CI Run & Waterfall Telemetry:** Fetch recent representative runs (passing, failing, retried, cancelled) via read-only CI API; compute step-level queue wait, checkout/setup, cache restore/save, build/typecheck, test execution, and critical-path distributions (p50/p90/p95).
- **S12 — Cache Size, Hit Rate, Key Volatility & Eviction Physics:** Inspect cache keys, total footprint vs platform cache ceiling, hit/miss ratios, save/restore seconds, and whether volatile inputs trigger LRU eviction thrash.
- **S13 — Local Dev Loop, Git Hooks & Lock Contention Forensics:** Time safe local commands (format, lint, typecheck, narrow unit test, pre-push checks) cold and warm using check-only/offline flags; identify serial locks, build-cache invalidation, or hook bottlenecks.
- **S14 — Fast-Anything Toolchain & Test Straggler Micro-Benchmarks:** Run verified side-effect-free local benchmarks on the isolated checkout to produce Pareto top-N slowest test files/cases, compiler/bundler phases, CPU vs wall utilization, and peak RSS.
- **S15 — Heavy Surface Profiling (triggered when present):** Profile browser E2E suites, visual snapshot/story suites, ephemeral container/database boot overhead, or loopback-isolated multi-service harness startup.
- **S16 — Import-Graph Coupling, Blast-Radius Hubs & PR/Commit Anatomy:** Build a static import/dependency graph to identify high-fan-in hub modules (whose edits trigger maximal transitive test blast radius) and correlate with recent PR touch heatmaps.

### Process and network safety during profiling (mandatory)

Copy-on-write checkouts (such as `ovnfs`) isolate **local files**, NOT processes, network calls, external APIs, or shared host services. Before executing any git hook, formatter, build script, test runner, or service harness in slices S13–S15:

- Inspect the script/hook source first to confirm it has **no external side effects** (no git pushes, remote API writes, external database/service mutations, secret exfiltration, or shared host-daemon restarts).
- Prefer check-only, offline, and hermetic flags (for example `--check`, `--dry-run`, ephemeral containers/ports, and `127.0.0.1` loopback-only binds).
- Whenever safe isolated execution cannot be guaranteed, **skip execution** and record that measurement explicitly as `unavailable` with the exact reason rather than risking live mutation or fabricating numbers.

## Step 3: Fast-anything profiling discipline

Adopt an empirical profiling posture (inspired by `EL4CTEO/fast-anything`): **measure actual execution before proposing a single optimization.**

### Measurements to capture

For every hot path in CI and local development, collect where feasible:

- **Wall time** (p50, p90, max) broken down by phase: runner queue wait, environment setup, dependency/cache restore, compile/typecheck, test execution, artifact/cache save, teardown.
- **CPU utilization** (user + sys vs wall) to distinguish CPU-bound work from I/O, lock, or network-wait stalls.
- **Peak RSS and memory pressure** to detect worker OOM risk, GC thrash, or swap stalls that masquerade as slow tests.
- **Cold vs warm deltas** to isolate incremental-cache effectiveness from first-run setup tax.
- **Straggler Pareto distributions** listing the top 10–20 slowest test files, suites, or build targets. Compute Pareto work shares using **summed execution time** (total task-seconds or CPU-seconds across all cases/jobs) as the denominator so concurrent jobs sum to `100%`, never `>100%`. Derive **critical-path wall-time contributions** separately (longest serial chain / straggler tail) for wall-time projections and Amdahl floors.

### Amdahl's-law and critical-path floor math

Before claiming any projected speedup or compute reduction, bound it mathematically:

1. Compute the **irreducible serial floor** (`T_serial`): runner provisioning/queueing, checkout, non-parallelizable setup, and the single slowest unsplit straggler file or serial gate on the critical path.
2. For any parallelizable or skippable fraction `p` improved by factor `s`, apply Amdahl's Law:
   `T_new = T_base * ((1 - p) + (p / s))`
3. **Never add overlapping speedups.** If Lever 1 skips 60% of a job via TIA and Lever 2 speeds up the remaining runs by 2x, the combined remaining time is `0.40 / 2 = 0.20` (80% reduction), not `60% + 50% = 110%`.
4. Report impact in **orders-of-magnitude decision units**: `x` wall-time speedup (bounded by Amdahl floor), compute hours saved/day, queue wait reduction, and cost/PR impact (provider-agnostic unit economics).

## Step 4: Epistemic and reconciliation gate (mandatory before Phase 3)

Before authoring the canonical model or final report, run a dedicated reconciliation pass over all slice outputs:

1. **Resolve cross-slice contradictions against ground truth.** Whenever two slices disagree on a file count, workflow runtime, cache hit rate, flake percentage, or PR cadence, inspect the raw file, git command, or CI API response directly and log the authoritative value in `<work>/repo-audit/reconciliation.md`.
2. **Enforce strict epistemic labels on every metric and claim:**
   - `[MEASURED]` — Directly observed from raw files, git history, CI API telemetry, or local profiling runs on the audited commit SHA.
   - `[PROJECTED MODEL]` — Derived from measured inputs via explicit Amdahl or unit-economics equations (always show assumptions and serial floor).
   - `[INFERENCE]` — Reasoned deduction where direct telemetry was unavailable (state the exact missing observation).
3. **Separate correlation from causation.** Observational patterns (for example, larger PRs showing higher CI failure rates) must be labeled as correlations unless an isolated benchmark or controlled comparison proved causation.
4. **Deduplicate every candidate remediation against open issues.** Cross-reference each proposed Wave-2 blueprint against the pre-flight issue inventory and stamp:
   - `NET-NEW` — No existing open issue covers this root cause.
   - `EXTENDS #<N>` — An open issue touches part of the problem; state explicitly what `#<N>` covers and what new evidence or scope the audit adds.
5. **Freeze the Phase 2 checkpoint** under `<work>/repo-audit/` (`slices/*.md`, `raw-telemetry/`, `reconciliation.md`, `issue-dedup.json`) before moving to Phase 3.
