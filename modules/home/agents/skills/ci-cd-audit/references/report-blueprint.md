# Phase 3 Report Blueprint, Canonical Model, and Browser Verification

Phase 3 turns reconciled Phase 2 evidence into a single-source canonical model and two synchronized human deliverables: an exhaustive Markdown dossier and an interactive, zero-CDN HTML dashboard.

## Single-source-of-truth pipeline

```text
<work>/repo-audit/data/audit-master-model.json
   ├──> <work>/repo-audit/AUDIT-REPORT.md      (exhaustive citation-grounded Markdown dossier)
   └──> <work>/repo-audit/build_html.py
           └──> <work>/repo-audit/index.html   (zero-CDN self-contained interactive dashboard)
```

- **One source for every number.** KPI cards, causal domino text, Amdahl simulator baselines, waterfall charts, Pareto tables, atomic scorecard rows, and Wave-2 issue blueprints MUST all read from `data/audit-master-model.json`. Never hand-copy metrics separately into HTML and Markdown.
- **Zero runtime external dependencies.** `index.html` must embed its CSS, JS, JSON payload, and SVG rendering logic inline — zero CDN scripts, zero external web fonts, zero external stylesheets — so it works identically offline (`file://`) and over loopback HTTP (`127.0.0.1`).

## Canonical JSON schema (`audit-master-model.json`)

Every telemetry-backed section or dataset MUST declare an explicit availability state so inaccessible evidence is never disguised as an empty repository surface or filled with placeholders:

- `measured` — Directly observed from the audited `TARGET_SHA`, CI API, or verified safe local profiling.
- `absent` — The surface genuinely does not exist in this repository (for example, no browser E2E suite or no preview environments).
- `unavailable` — The surface exists in the repository, but telemetry, CI APIs, logs, or safe isolated local execution were inaccessible, denied, or skipped for safety. Record the exact `boundary_reason` and **never fabricate placeholder waterfalls, baselines, or simulator levers** for `unavailable` surfaces.

Populate every telemetry-backed section with `{ "availability": "measured" | "absent" | "unavailable", "boundary_reason": null | string, ... }`:

| Top-level key | Required contents |
|---|---|
| `meta` | `repo`, `commit_sha` (exact resolved `TARGET_SHA`), `branch`, `audit_date`, `maturity_tier` (`T1`/`T2`/`T3`), `blast_radius_modifiers[]`, `baseline_ref` (null on initial audit; prior SHA + date on re-audits), `slices[]` (id, title, `availability`, `boundary_reason`). |
| `executive` | `verdict`, `headline_kpis[]` (`label`, `value`, `delta`, `epistemic_tag`: `MEASURED` \| `PROJECTED MODEL`, `availability`, `detail`), `top_risks[]`, `anti_bloat_findings[]`. |
| `domino_chain` | Ordered causal nodes (`id`, `step`, `title`, `mechanism`, `measured_cost`, `evidence_refs[]`, `downstream_ids[]`) linking root causes to engineering-loop impact. |
| `simulator` | `availability`, `boundary_reason`; when `measured`: `baseline_metrics` (measured wall, queue, compute hrs/day, cost/PR), `amdahl_floors` (serial floor + explanation), `rollout_waves[]` (presets such as Wave 1 Quick Wins / Wave 2 Structural / Full Target), `levers[]` (`id`, `name`, `wave`, `domain`, `targets`, `measured_basis`, `speedup_model`, `effort`, `risk`, `default_enabled`). When `unavailable`, omit fabricated baselines/levers and render the boundary callout. |
| `waterfalls` | `availability`, `boundary_reason`, `runs[]` (sampled live CI runs with `run_id`, `label`, `outcome`, `total_sec`, `queue_sec`, `critical_path_sec`, `jobs[]` with `name`, `start_sec`, `end_sec`, `phase`, `status`, `notes`). Never fabricate runs when `unavailable`. |
| `throughput_and_pr_anatomy` | `availability`, `boundary_reason`; measured PRs/day, diff-size buckets, cycle/queue percentiles, and operating-model comparisons (current vs higher-volume/agent-swarm projections labeled `[PROJECTED MODEL]`). |
| `waste_and_finops` | `availability`, `boundary_reason`; cache hit/eviction physics (size vs ceiling, restore/save seconds), retry/cancel compute waste, runner utilization bars plotted against capacity ceilings, compute hours/day, and provider-agnostic unit economics. |
| `local_loop` | `availability`, `boundary_reason`; measured local command timings (cold vs warm), git hook overhead, and lock/contention bottlenecks. |
| `profiling_pareto` | `availability`, `boundary_reason`, `datasets[]` (`id`, `label`, `unit`, `total_work_sec`, `elapsed_wall_sec`, `items[]` with `name`, `work_sec`, `work_share_pct` summing to `<=100%` over `total_work_sec`, `critical_path_sec`, `cpu_pct`, `rss_mb`, `notes`). |
| `blast_radius_hubs` | `availability`, `boundary_reason`, `hubs[]` (high-fan-in import-graph modules with `module`, `direct_dependents`, `transitive_dependents`, `recent_pr_touches`, `affected_test_share_pct`). |
| `scorecard` | Domains `A`–`J`, each containing atomic criteria: `id`, `criterion`, `score` (`0`\|`1`\|`2`\|`3`\|`"N/A"`), `priority` (`P0`\|`P1`\|`P2`\|`P3`), `anti_bloat_flag` (null \| `OVER-ENGINEERED` \| `CEREMONY-DRAG` \| `THEATER`), `evidence[]`, `remediation`, `blueprint_ids[]`. |
| `choice_axes` | Multi-viewpoint decision axes (`id`, `title`, `domain`, `current_state`, `options[]` each with `name`, `summary`, `pros[]`, `cons[]`, `cost_effort`, `impact`, `pick_when`). |
| `issue_blueprints` | Copy-ready Wave-2 items: `id`, `title`, `wave`, `priority`, `status` (`NET-NEW` \| `EXTENDS #<N>`), `existing_issue`, `domain`, `files[]`, `effort`, `impact`, `acceptance_criteria[]`, `markdown_body`, `gh_command` (`gh issue create ...` **only** when `status == "NET-NEW"`; `gh issue comment <N> --body ...` when `status == "EXTENDS #<N>"`, never `gh issue create`). |

## Markdown dossier (`AUDIT-REPORT.md`)

Generate `AUDIT-REPORT.md` from `audit-master-model.json` (plus full narrative citations from `<work>/sota-baseline/` and `<work>/repo-audit/`) so an operator can read, search, diff, or archive the full audit without a browser. Include:

- Executive verdict, maturity classification, and explicit evidence boundaries (`measured` vs `absent` vs `unavailable`).
- Headline KPI table with `[MEASURED]` vs `[PROJECTED MODEL]` tags and baseline deltas (on re-audits).
- Causal domino analysis, empirical profiling tables, Amdahl floor derivations, and reconciliation notes.
- Complete Domain `A`–`J` scorecard with file/line/run citations and anti-bloat callouts.
- Multi-viewpoint architectural choice axes separating P0 Universal Invariants from operator decisions.
- Full Wave-2 issue blueprints with `NET-NEW` / `EXTENDS #<N>` status, status-dispatched CLI commands, and acceptance criteria.

## Editorial visual dashboard design standards (`index.html`)

Build `index.html` with clean editorial craft rather than boilerplate admin chrome:

- **Typography and layout:** System sans-serif for editorial prose, monospace with `font-variant-numeric: tabular-nums` for every metric/table/chart axis, generous whitespace, clear typographic hierarchy, sticky concise section navigation with active-section highlight, responsive layout from `1440px` desktop down to `390px` mobile.
- **Dual themes:** Dark and light theme toggle persisted in `localStorage` (respecting `prefers-color-scheme` by default), with WCAG-compliant text, border, and chart contrast in both themes.
- **Explicit epistemic and availability badges:** Visually distinguish `[MEASURED]` facts, `[PROJECTED MODEL]` simulations, and `[UNAVAILABLE]` evidence boundaries everywhere numbers appear. For any `unavailable` section, render an explicit callout stating the exact `boundary_reason` instead of empty charts or fabricated placeholders.
- **Inline SVG visualizations (zero chart libraries):**
  - *CI Waterfall Gantt:* Run switcher across sampled runs, color-coded phases (queue, setup/cache, build, test, teardown), critical-path highlight, and hover/click step inspector (or explicit `unavailable` callout when CI run API telemetry was inaccessible).
  - *Straggler Pareto Bars:* Tabbed datasets showing top-N slowest files/cases with summed-work `work_share_pct` computed over the full suite's `total_work_sec` (top-N shares therefore sum to `<=100%`, optionally accompanied by an explicit `Other / Remainder` bar rather than renormalizing top-N to `100%`), separate critical-path wall contribution, and CPU/RSS metadata.
  - *Fleet & Cache Capacity Bars:* Utilization plotted explicitly against platform/fleet capacity ceilings so saturation and eviction cliffs are visually obvious.
  - *Throughput & Operating-Model Grouped Charts:* Compare measured baseline against projected concurrency tiers.
- **Interactive controls:**
  - Clickable causal domino chain revealing root-cause evidence and downstream cost.
  - Interactive Amdahl lever simulator with rollout-wave presets, individual lever toggles, live non-additive Amdahl-floored recalculation, and serial-floor indicator (or explicit `unavailable` boundary callout when measured baselines are absent).
  - Filterable and searchable atomic scorecard (domain, score, priority, anti-bloat flag, free-text search).
  - Tabbed Architectural Choice Axis explorer highlighting pros, cons, effort, and `"Pick this when..."` triggers.
  - Wave-2 issue blueprint explorer filtered by wave/priority/status with one-click copy buttons for both the full Markdown body and the status-dispatched CLI command (`gh issue create ...` only for `NET-NEW` blueprints; `gh issue comment <N> --body ...` for `EXTENDS #<N>` blueprints).

## Mandatory headless Chromium verification checklist

Never hand an unverified HTML dashboard to the operator. Serve `<work>/repo-audit/` on loopback and verify with real headless Chromium before finishing Phase 3:

```bash
# Serve on loopback with an ephemeral port (read actual port from log)
python3 -m http.server 0 --bind 127.0.0.1 --directory "<work>/repo-audit"
```

### Programmatic checks (all must pass with zero tolerance)

1. **Zero runtime errors:** `0` `console.error` messages and `0` uncaught `pageerror` exceptions across initial load and all interactions.
2. **Zero broken interpolations:** `0` visible occurrences of `undefined`, `NaN`, or `[object Object]` in `document.body.innerText`.
3. **Zero horizontal overflow:** `document.documentElement.scrollWidth <= window.innerWidth` at both desktop (`1440x900`) and mobile (`390x844`) viewports.
4. **Full interactive and availability-state exercise:** Drive and assert visible state changes for every available interactive control, and confirm every `unavailable` surface renders its explicit boundary callout cleanly with zero JS errors and zero `NaN`/`undefined`:
   - Causal domino node selection
   - Amdahl simulator wave presets and individual lever toggles when `measured` (verify recomputed numbers obey the serial floor and never emit `NaN`), or explicit `unavailable` callout when baselines could not be measured
   - CI waterfall run switcher and step inspector when `measured`, or explicit `unavailable` boundary callout
   - Profiling Pareto dataset tabs when `measured` (verifying `work_share_pct` never exceeds `100%`), or explicit `unavailable` boundary callout
   - Scorecard domain, score, priority, anti-bloat, and search filters
   - Architectural choice axis tabs
   - Wave-2 issue wave/status filters and copy-button behavior for **both** `NET-NEW` (`gh issue create ...`) and `EXTENDS #<N>` (`gh issue comment <N> --body ...`) blueprints
   - Dark / light theme toggle

### Visual screenshot inspection (mandatory)

Capture PNG screenshots in both **dark** and **light** themes across key sections (hero/KPIs, domino + simulator, waterfall SVG, Pareto/FinOps charts, scorecard, decision axes, issue blueprints, and mobile `390px` layout). Open and visually inspect every screenshot:

- Check for truncated axis labels, overlapping SVG text, clipped tooltips, broken table wrapping, low contrast in either theme, or cramped cards.
- Fix any visual or functional defect in `build_html.py` / `audit-master-model.json`, rebuild `index.html`, and re-run verification until completely clean.

## Delivery handoff

- When running in an environment with interactive browser viewing (such as Tern browser blocks), leave a clean loopback HTTP server (`127.0.0.1`) serving `<work>/repo-audit/` and open the verified dashboard directly for operator review.
- Always print the exact paths to `index.html`, `AUDIT-REPORT.md`, `data/audit-master-model.json`, and `<work>/sota-baseline/` so the operator can reopen or archive the audit offline later.
