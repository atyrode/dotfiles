# ADR 0006: Managed layering and seeding over curated profiles

- Status: Accepted
- Date: 2026-07-14
- The OMP launch-layer decision below (the `omp-managed` layer, and the
  immutable policy it gave ADR 0004) is superseded by [0009](0009-plain-omp-only.md);
  the Codex seed decision stands.
- The OMP settings-seed policy is superseded by [0010](0010-reconcile-settings-at-apply.md).

## Context

Agent tools (OMP, Codex) can be configured two ways. One is a **curated matrix of
switchable profiles**: many hand-tuned named presets the operator picks between,
plus the machinery to switch, render, and browse them. The other is a **managed
base layer** the tool always runs under, with configuration either generated
on demand or seeded once. The repository originally built the first for both
tools — an OMP preset-launcher matrix with a browsable wiki, and a Codex
multi-profile switcher. In practice the switching was never used: a single
sensible default plus the ability to synthesize a profile covered every case, and
the curated matrices were pure maintenance burden and surface area.

## Decision

Deliver agent-tool configuration as an **immutable managed layer over the user's
mutable base**, plus a **generator or a one-time seed** — not a curated set of
switchable profiles.

- **OMP**: the zero-preset `omp-managed` layer carried the managed defaults
  (retired by 0009; only the plain `omp` launcher ships); the
  hand-curated preset launchers and profiles wiki were removed (#151). This
  concerns *model routing*. Complete native profiles initially remained as the
  authentication boundary, but that split sessions, settings, and OAuth refresh
  state. Trusted clients now use one OMP v17 broker and credential store in
  profile `default`. A prompt-driven profile generator (the standalone `code`
  launcher) was later retired on 2026-11-22.
- **Codex**: runs vanilla against `~/.codex`; the curated defaults are a one-time
  seed into `config.toml` (then user-owned), and the multi-profile switcher was
  removed (#153).

See [agent-tools.md](../agent-tools.md) and [codex-state.md](../codex-state.md).

## Consequences

- Far less surface to maintain and test: one managed layer and one generator/seed
  per tool instead of a preset matrix and its switching, rendering, and browsing.
- The managed layer stayed immutable where it enforced policy (ADR 0004; both
  retired by ADR 0009); the
  configuration the operator actually edits is genuinely theirs (the seed applies
  once, then never overwrites).
- The model is uniform across tools — a plain CLI plus a managed layer — so there
  is one mental model rather than two bespoke profile systems.
- Curation moves from "pick a preset" to "generate what this task needs," which
  matches how the tools are actually used.
