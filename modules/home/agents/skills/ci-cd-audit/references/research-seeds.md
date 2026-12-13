# Phase 1 Research Seeds and Rubric Architecture

> **Important:** Every item below is a starting direction, axis of inquiry, and open engineering debate to investigate **fresh against current primary sources** during Phase 1. Never treat these seeds as frozen conclusions, pre-filled scores, or substitutes for fetching primary evidence.

Keep the anti-bias firewall closed throughout all four waves: do not read, search, or query the target repository until Phase 1 passes its URL-grounding gate and is checkpointed under `<work>/sota-baseline/`.

## Four-wave research catalog

Run each wave as parallel primary-source investigations. Every wave should collect direct URLs, publication dates, exact commit SHAs for OSS files, empirical measurements where available, and explicit disagreement between reputable sources.

### Wave 1 — Core CI/CD pillars

1. **CI as agent harness, feedback loops, and context-efficient backpressure**
   - *Inquiry:* How do fast, structured failure diagnostics reduce retry loops for both humans and coding agents? What output shaping (compact failure summaries, exact file/line/assertion extraction, bounded logs, deterministic exit codes) minimizes context pollution while preserving debuggability?
   - *Primary targets:* Engineering write-ups on compiler/test diagnostics, structured test reporters, agent harness feedback loops, and iteration-latency studies.
   - *Debate:* Verbose full-trace logs by default vs terse failure-only stdout with downloadable full artifacts.
2. **Reproducibility, hermeticity, local-CI parity, and CI-as-code**
   - *Inquiry:* How do teams prevent "works locally, fails in CI" drift? What patterns keep workflow YAML as thin orchestration wrappers around versioned scripts/task runners? How do pinned toolchains, lockfiles, Nix/containerized environments, and ephemeral worktrees hold parity?
   - *Primary targets:* Reproducible-builds specifications, declarative build-system docs, and thin-YAML CI patterns.
   - *Debate:* Fully hermetic declarative environments (higher onboarding/tooling cost) vs pinned runtime managers plus containerized CI parity.
3. **Verification depth, high-throughput integration, and merge queues**
   - *Inquiry:* At what PR merge frequency does linear trunk integration break due to semantic merge conflicts and stale CI runs? How do serialized merge queues, speculative batching, stacked PRs, and automated post-merge bisect compare?
   - *Primary targets:* Merge-queue engineering designs, speculative batching literature, and large-monorepo integration reports.
   - *Debate:* Optimistic trunk merge with fast revert/bisect vs strict merge queue with speculative batching.
4. **Security, agent sandboxing, supply-chain hardening, and auditability**
   - *Inquiry:* What are the concrete CI attack vectors (untrusted PR triggers, script injection via PR metadata, artifact poisoning, cache poisoning across branches, mutable action tags, overly broad runner tokens)? How do short-lived OIDC tokens, SHA-pinned actions, network egress controls, SLSA provenance, and sandboxed agent execution mitigate them?
   - *Primary targets:* Platform security advisories, SLSA / OpenSSF Scorecards docs, workflow-injection vulnerability analyses, and OIDC federation guides.
   - *Debate:* Strict allowlisted egress and immutable SHA pinning everywhere vs pragmatic boundary isolation for internal-only repositories.
5. **Continuous delivery, stateful backability, safe rollbacks, and progressive delivery**
   - *Inquiry:* How do teams promote immutable artifact digests across environments instead of rebuilding per stage? What database migration disciplines (expand-and-contract, backward-compatible reads/writes, rehearsal against sanitized snapshots, regular restore drills) keep rollbacks real? How should ephemeral preview environments manage lifecycle, data seeding, and teardown?
   - *Primary targets:* Zero-downtime schema migration guides, progressive delivery / canary analysis write-ups, and disaster-recovery drill postmortems.
   - *Debate:* Full rollback capability at every release vs fast roll-forward with feature-flag kill switches and additive-only migrations.
6. **Observability, DORA/delivery metrics, FinOps, and closed-loop production feedback**
   - *Inquiry:* How does OpenTelemetry instrumentation of CI pipelines expose hidden queue wait, setup tax, and step regressions? Which delivery metrics (change failure rate, lead time, deployment frequency, MTTR, queue latency, wasted compute ratio) steer engineering without incentivizing gaming? Where should read-only production telemetry boundaries sit for automated agents?
   - *Primary targets:* DORA research reports, CI OpenTelemetry tracing specs, SLO burn-rate alerting guides, and engineering-metrics critiques.
   - *Debate:* Comprehensive telemetry pipelines vs lightweight CI run-log queries until scale justifies dedicated observability.
7. **AI-in-CI patterns, frontier engineering reports, and review-bottleneck economics**
   - *Inquiry:* When code generation accelerates faster than human review and CI capacity, where do queues accumulate? Which AI-in-CI uses earn their latency and token cost (flake triage, narrow risk routing, spec-vs-diff auditing) versus which create noisy review spam?
   - *Primary targets:* Empirical studies on AI-assisted PR volume, code-review bottlenecks, and production engineering reports on automated review filters.
   - *Debate:* Automated LLM review gates on every PR vs deterministic static/behavioral checks plus targeted human review on high-blast-radius diffs.

### Wave 2 — Meta-testing foundations

8. **Test sharding, matrix design, selective test execution / Test Impact Analysis (TIA), and vertical vs horizontal scaling economics**
   - *Inquiry:* When does adding horizontal shards hit diminishing returns due to per-shard boot, checkout, install, and straggler tail latency? When is vertical scaling (faster single runner) strictly superior to horizontal sharding? How do path filters, static import-graph TIA, and coverage-based TIA trade off missed-bug risk against CI speed?
   - *Primary targets:* Engineering papers on regression test selection, monorepo build-graph caching, and empirical shard-bin-packing studies.
   - *Debate:* Dynamic timing-balanced sharding + full suite vs graph-based selective execution on PR with full suite on merge queue / nightly.
9. **AI overtesting, vacuous/tautological assertions, over-mocking ("mock hell"), and anti-gaming / reward-hacking defenses**
   - *Inquiry:* How do coding agents and hurried contributors accidentally write tests that mirror implementation details, mock the system under test, assert tautologies, or loosen checks to turn CI green? What detection methods (mutation probes, mock-density heuristics, assertion-strength review, behavioral contract checks, immutable verification harnesses) catch test theater reliably?
   - *Primary targets:* Empirical studies on test smells, mutation testing research, and engineering write-ups on reward hacking in automated coding loops.
   - *Debate:* Continuous mutation testing in CI (high compute cost) vs targeted differential mutation checks on changed critical modules plus strong contract tests.
10. **Test topology (pyramid, trophy, diamond) and execution cadence tiering**
    - *Inquiry:* How should verification divide across five distinct cadences — inner edit loop (seconds), pre-push (tens of seconds), PR gate (minutes), merge queue (bounded batch), and nightly/post-merge (deep fuzzing, soak, full matrix, mutation, restore drills)? How does the right test shape vary between pure libraries, stateful web APIs, and UI-heavy apps?
    - *Primary targets:* Testing topology literature (pyramid, trophy, honeycomb/diamond) and high-velocity CI cadence case studies.
    - *Debate:* Heavy unit pyramid vs integration-heavy trophy/diamond backed by fast ephemeral dependencies.
11. **Agent standing instructions and repo guidance vs deterministic mechanical guardrails**
    - *Inquiry:* Where do prose instruction files degrade as they grow (instruction budget saturation, conflicting rules, silent drift)? Which invariants belong in deterministic mechanical enforcement (linters, AST rules, type systems, schema validators, CI gates) instead of prose prompts? How should instruction precedence and modularity work?
    - *Primary targets:* Context-length and instruction-following studies, mechanical-enforcement engineering essays, and lint/AST-policy design docs.
    - *Debate:* Comprehensive prose conventions vs minimal prose pointers backed by fast deterministic linters with actionable error messages.
12. **Flakiness eradication, hermetic test environments, data isolation, and quarantine discipline**
    - *Inquiry:* How does combinatorial flake amplification (`1 - (1 - f)^N`) collapse CI reliability as PR volume and shard count grow? What root causes dominate (shared state, wall-clock/timer assumptions, async races, network dependence, port/file collisions, test order coupling)? How do teams enforce strict quarantine SLAs so quarantined tests get fixed instead of forgotten?
    - *Primary targets:* Academic and industry studies on flaky test root causes, hermetic test databases/sandboxes, and flake quarantine workflows.
    - *Debate:* Zero-tolerance immediate revert/fix on flakes vs automated retry with mandatory quarantine ticket and expiry SLA.

### Wave 3 — Second-order and adjacent meta-testing axes

13. **Design for testability, harnessability, Sans-I/O architecture, and Deterministic Simulation Testing (DST)**
    - *Inquiry:* When slow or flaky tests are actually a symptom of coupled production architecture, how do functional-core / imperative-shell (Sans-I/O) boundaries, dependency inversion at real I/O edges, fake clocks/RNGs, and deterministic simulation testing unlock orders-of-magnitude faster, deeper verification?
    - *Primary targets:* Sans-I/O architecture docs, deterministic simulation testing papers and engineering talks, and hexagonal/ports-and-adapters case studies.
    - *Debate:* Refactoring core logic for deterministic simulation vs investing in faster containerized integration infrastructure.
14. **The oracle problem: breaking circularity**
    - *Inquiry:* When the same author or agent writes both code and example-based tests, circular bugs pass both. How do lightweight formal specifications, property-based testing, stateful model-based testing, metamorphic relations, differential oracles (comparing against a naive reference model), and golden contract specs break circularity?
    - *Primary targets:* Property-based testing papers, stateful model checking guides, metamorphic testing literature, and differential testing write-ups.
    - *Debate:* Property/model-based testing selectively on invariants and state machines vs example-based tests everywhere for readability.
15. **Test suite economics, deletion/pruning culture, and fixture architecture**
    - *Inquiry:* How do teams measure test ROI (defects caught vs runtime, flake tax, and maintenance churn)? How do DAMP vs DRY fixtures, minimal builders/factories, and splitting "shard-killer" monolithic test files prevent suite entropy? When should teams actively delete low-signal or redundant tests?
    - *Primary targets:* Software testing economics papers, fixture design guides, and engineering retrospectives on test-suite pruning.
    - *Debate:* High line-coverage floors (can incentivize low-value tests) vs risk-weighted behavioral coverage and periodic suite pruning.
16. **Non-functional and adversarial testing surfaces agents routinely neglect**
    - *Inquiry:* Beyond happy-path functional specs, which high-severity surfaces go untested unless explicitly scheduled: authorization/IDOR matrices, concurrency/race detectors/sanitizers, query-count and N+1 performance budgets, fault/chaos injection, accessibility (keyboard/screen-reader/contrast), and i18n/timezone/DST boundaries?
    - *Primary targets:* OWASP authorization testing guides, sanitizer/race-detector docs, query-budget testing patterns, WCAG automated+manual testing guides.
    - *Debate:* Running lightweight non-functional budgets on every PR vs deep adversarial/chaos/accessibility suites on merge queue or nightly schedules.
17. **Proof-carrying PRs, verification evidence artifacts, and shift-right verification**
    - *Inquiry:* How do structured evidence artifacts (deterministic visual diffs, trace summaries, migration dry-run plans, contract diff reports, benchmark deltas) replace rubber-stamp human-in-the-loop theater? Where does shift-right verification (shadow traffic, dark launches, automated canary checks) outperform pre-merge simulation?
    - *Primary targets:* Evidence-based code review write-ups, visual regression engineering posts, and progressive canary verification docs.
    - *Debate:* Rich automated PR verification summaries vs lightweight PR checks paired with automated post-deploy canary verification.
18. **Meta-testing the harness itself**
    - *Inquiry:* Who tests the tests, linters, CI scripts, and guardrails? How do teams apply TDD and positive/negative canary fixtures to custom lints, policy scripts, and CI classifiers? How do periodic mutation probes and guardrail-decay audits prove checks still fail when a real regression is introduced?
    - *Primary targets:* Compiler/linter test-suite designs, policy-as-code testing patterns, and CI self-test architectures.
    - *Debate:* Full unit/fixture test suites for all CI/policy code vs targeted canary fixtures on high-risk gates.

### Wave 4 — Ground-truth reality check and contrarian red-team

19. **Real OSS reference CI/CD teardowns**
    - *Inquiry:* Inspect raw workflow YAML, test runner configs, merge policies, and repo instruction files from 3–6 high-rigor open-source repositories across relevant stacks, **pinned at exact commit SHAs**. Compare what high-performing repos actually run versus what blog posts claim they run.
    - *Primary targets:* Raw files fetched at immutable commit SHAs (workflows, test configs, build definitions, policy scripts).
    - *Debate:* Heavy bespoke monorepo orchestration vs small, readable, standard workflows.
20. **Candid practitioner and community mining**
    - *Inquiry:* What fails in production six months after teams adopt trendy CI tools, remote caches, merge queues, E2E frameworks, or AI reviewers? Look for candid postmortems, maintainer issue threads, and engineering forum war stories documenting hidden maintenance taxes.
    - *Primary targets:* Public postmortems, maintainer retrospectives, issue-tracker discussions, and engineering forum threads.
    - *Debate:* Vendor-promised speedups (`[vendor-reported]`) vs real-world maintenance and debugging costs reported by adopters.
21. **CI FinOps, runner sizing, self-hosted vs managed economics, and remote caching physics**
    - *Inquiry:* Keep analysis strictly **provider-agnostic**. Compare ephemeral managed runners vs self-hosted runner fleets vs hybrid architectures across utilization curves, queue burstiness, cold-start latency, maintenance labor, and security isolation. Examine cache physics: serialization/compression time, network transfer vs local rebuild time, cache-size ceilings, LRU eviction thrash, and key-invalidation blast radius.
    - *Primary targets:* Build-cache architecture papers, runner-sizing benchmarks, and engineering FinOps retrospectives.
    - *Debate:* Managed ephemeral runners (zero ops, predictable isolation, higher per-minute cost) vs self-hosted fleet (faster local cache/CPU, lower unit cost at sustained load, higher security and ops burden).
22. **Infrastructure-as-Code (IaC) CI/CD, agent-safe secrets management, and environment parity**
    - *Inquiry:* How do teams validate IaC diffs safely in CI (plan on PR, policy check, gated apply, drift detection) without exposing production credentials to untrusted branches or coding agents? How do short-lived tokens, encrypted secret stores, and read-only plan identities enforce least privilege?
    - *Primary targets:* IaC security models, policy-as-code engines, encrypted-secrets workflows, and OIDC least-privilege guides.
    - *Debate:* Automated CI apply on merge vs manual/environment-gated apply with automated drift alerts.
23. **Contrarian / Red-Team anti-bloat synthesis**
    - *Inquiry:* Steel-man boring, minimal CI. Where do extra tools, heavy caching layers, flaky browser matrices, excessive lints, or premature merge queues make delivery *slower* and *less safe*? Reconcile empirical contradictions across Waves 1–4 explicitly instead of smoothing them away.
    - *Primary targets:* Minimalist CI essays, postmortems of over-engineered pipelines, and contradicting benchmarks gathered in Waves 1–4.
    - *Debate:* Comprehensive defense-in-depth pipelines vs ruthless deletion of low-signal gates to protect fast iteration speed.

## Ten-domain rubric skeleton (`A`–`J`)

Synthesize Phase 1 evidence into atomic, auditable criteria organized under ten stable domains:

| Domain | Scope |
|---|---|
| **A** | Pipeline Architecture, Reproducibility & Local-CI Parity |
| **B** | Agent Harness, Feedback Loops & Deterministic Guardrails |
| **C** | Test Topology, Cadence Tiering & Execution Speed (Sharding / TIA) |
| **D** | Test Architecture, Testability & Independent Oracles |
| **E** | Test Hygiene, Suite Economics & Anti-Gaming Defenses |
| **F** | Hermeticity, Flakiness Eradication & Non-Functional / Adversarial Surfaces |
| **G** | PR Throughput, Merge Integration & Evidence-Backed Review |
| **H** | CI/CD Security, Sandboxing, Supply-Chain & IaC / Secrets |
| **I** | Continuous Delivery, Stateful Migrations, Rollbacks & Previews |
| **J** | Observability, CI FinOps, Cache Physics & Anti-Bloat Discipline |

## Maturity tier and blast-radius classifier

Calibrate rubric expectations to the repository's real operating scale so small repos are not penalized for skipping large-monorepo machinery, while high-risk surfaces still meet P0 invariants:

- **`T1` — Lean / Early-Stage / Low PR Volume:** Small codebase or low daily PR cadence (`< ~10` PRs/day). Prioritize fast single-job parity, reproducible lockfiles, P0 security/secret hygiene, and zero ceremony drag.
- **`T2` — Scaling / Active Team or Multi-Agent / Moderate-to-High PR Volume:** Active multi-contributor or agent-assisted repository (`~10–50` PRs/day), multi-package workspace or stateful service. Prioritize cadence tiering, selective execution or timing-balanced sharding, flake discipline, cache hygiene, safe migrations, and deterministic guardrails.
- **`T3` — High-Throughput / Large Monorepo / Heavy Agent Swarm:** High daily PR concurrency (`50+` PRs/day) or large dependency graph. Requires merge-queue or stacked integration discipline, graph-aware TIA or remote build caching, formal flake quarantine SLAs, FinOps/utilization governance, and automated progressive delivery.
- **Blast-radius modifiers (elevate specific domains regardless of tier):**
  - *Multi-tenant stateful database / financial or PII data* → elevates Domains `F`, `H`, and `I` to strict P0 standards.
  - *Public repository accepting untrusted external PRs* → elevates Domain `H` (workflow injection, fork isolation, pinned actions, egress/token scoping) to strict P0.
  - *High-availability SLA / continuous deployment* → elevates Domains `I` and `J` (digest promotion, tested rollbacks, canary/SLO feedback).

## Scoring scale and anti-bloat flags

Score every atomic criterion on a clear `0`–`3` scale plus `N/A`:

- **`0` — Absent / Broken / Unsafe:** Critical gap, active vulnerability, or broken mechanism.
- **`1` — Ad-Hoc / Partial / Fragile:** Exists in name or fragments, but unreliable, inconsistent, or bypassed under pressure.
- **`2` — Solid / Tier-Appropriate:** Reliable, automated, reproducible, and fit for the repository's maturity tier.
- **`3` — Best-in-Class / Self-Verifying:** Quantitative, self-testing, low-overhead, and resilient under scale.
- **`N/A` — Out of Surface:** Criterion does not apply to this repository's architecture (state why explicitly).

Attach an **Anti-Bloat Flag** whenever a mechanism costs more latency, compute, or maintenance than the risk it reduces:

- `[OVER-ENGINEERED]` — Heavy infrastructure or orchestration premature for the repository's tier and scale.
- `[CEREMONY-DRAG]` — Slow manual or redundant gates duplicating faster deterministic checks.
- `[THEATER]` — Controls that create an illusion of safety (tautological tests, rubber-stamp approvals, ignored alerts) without catching real defects.

## Canonical multi-viewpoint architectural choice axes

Keep Universal Invariants (P0 security, pinned lockfiles, non-circular verification, reproducible rollbacks) separate from genuine architectural tradeoffs. Phase 1 must frame at least these 8–10 choice axes with 2–4 competing options, explicit pros/cons, cost/effort, and `"Pick this when..."` triggers:

1. **Integration & Merge Topology** — Direct trunk merge + fast bisect/revert vs serialized merge queue vs speculative batching / stacked PRs.
2. **Selective Execution vs Full-Suite Execution** — Coarse path filters vs import-graph/build-graph TIA vs full-suite execution on fast vertical runners.
3. **Runner Topology & Scaling Strategy** — Managed ephemeral runners vs self-hosted runner fleet vs hybrid (fast vertical primary + elastic burst).
4. **Test Environment Strategy** — Sans-I/O + in-process/ephemeral DBs vs per-job containerized stacks vs shared staging environments.
5. **Caching Architecture** — Native CI cache vs remote content-addressed build cache vs Nix/hermetic store caching.
6. **Agent Guardrail Enforcement Balance** — Minimal prose + fast CI vs local pre-push hooks vs deterministic AST/policy linters + server-side gates.
7. **Review & Verification Evidence Model** — Human diff review vs proof-carrying verification artifacts vs shift-right canary + automated rollback.
8. **Preview & Stateful Deployment Strategy** — Ephemeral per-PR preview environments vs trunk-only staging vs feature-flagged progressive delivery.
9. **Flake Handling Policy** — Fail-hard immediate revert vs bounded retry + automated quarantine ticket + expiry SLA vs isolated quarantine lane.
10. **IaC & Environment Promotion Model** — Trunk-based immutable digest promotion with PR plan/gated apply vs branch-per-environment promotion.

## Phase 1 quality gate (mandatory before Phase 2)

Before opening a single file in the target repository, run a programmatic verification script over `<work>/sota-baseline/` that checks:

1. **URL grounding:** Every URL cited in Phase 1 synthesis exists in the raw fetched-source inventory (no fabricated, hallucinated, or memory-only citations).
2. **Source provenance:** Every OSS teardown cites an immutable commit SHA (never a moving branch like `main`). Every benchmark or case-study number from a vendor blog is explicitly tagged `[vendor-reported]`; truncated or unretrieved secondary excerpts are tagged `[snippet-only]`; logical extrapolations are tagged `[INFERENCE]`.
3. **Firewall integrity:** Zero references to target-repository paths, workflows, issues, or metrics appear anywhere inside `<work>/sota-baseline/`.
4. **Checkpoint completeness:** `<work>/sota-baseline/` contains the source index, wave notes, URL audit report, rubric (`A`–`J`), maturity classifier, and architectural choice axes.
