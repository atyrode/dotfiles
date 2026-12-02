# ADR 0009: Ship only the plain OMP launcher

- Status: Accepted
- Date: 2026-11-29
- Issue: [#889](https://github.com/atyrode/dotfiles/issues/889)
- Implemented in [#892](https://github.com/atyrode/dotfiles/pull/892).
- Supersedes [0004](0004-agent-trust-tiers.md) and the OMP launch-layer
  decision in [0006](0006-managed-layering-over-profiles.md).
  The Codex seed and the choice not to curate profile matrices still stand.
- The OMP settings-seed policy below is superseded by [0010](0010-reconcile-settings-at-apply.md).

## Context

The plain launcher already uses OMP's native configuration and discovery.
The separate managed launcher added immutable defaults and policy, including
an extension that guarded settings writes. The restricted launcher reduced
ambient authority with separate state, a sanitized environment, integration
restrictions, and shell/task approvals. It was never an operating-system
sandbox. Keeping those paths meant maintaining a second configuration and
launcher policy alongside the drift-aware seed for plain OMP.

## Decision

Ship only the pinned `omp` launcher and its generated Zsh completion under
the existing `omp-configured` package output. Keep the plain wrapper's update
block, profile-aware session lookup, and interactive startup workaround.
Home Manager still applies the existing seed to writable configuration;
personal instructions, skills, native bundled agents, and broker ownership
remain separate from the launcher. Do not replace the retired launch modes
with aliases, equivalent policy injection, or a change to the seed.

## Consequences

- The package no longer ships a launcher that enforces Nix-owned approvals,
  secret filtering or task isolation settings, or injects the settings-write
  guard, hook-bypass denylist and managed platform rules. Seeded defaults and
  personal instructions do not replace those controls.
- The restricted launcher no longer provides separate state, credential
  sanitation, disabled integrations, or per-use shell and task approval.
  Plain `omp` is not an equivalent substitute for an untrusted repository;
  run untrusted code only in a separately secured environment without trusted
  credentials or sensitive mounts. See [Agent security](../agent-security.md).
- The change removes deployed launchers and configuration links, not mutable
  OMP state. Existing profiles, sessions, settings, credentials and any old
  restricted state are not migrated or deleted by this decision.
