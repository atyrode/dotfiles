# ADR 0010: Reconcile declared desktop settings at apply time

- Status: Accepted
- Date: 2026-11-29
- Issue: [#906](https://github.com/atyrode/dotfiles/issues/906)
- Supersedes the local-edits-win and Home Manager settings-seed behavior for OMP in [0006](0006-managed-layering-over-profiles.md) and [0009](0009-plain-omp-only.md). The Codex decision and OMP launcher decision are unchanged.

## Context

OMP and Tern need real, writable configuration files. A three-way seed
preserved local edits to declared keys, then required snapshots, per-key
review and durable exceptions to explain why a machine differed from the
repository. An immutable configuration file would prevent the tools from
saving local preferences at all.

## Decision

Treat the repository as authoritative for the keys it declares, not for the
whole file. After activation, `atyrode apply` lists changes and reconciles the
declared keys using the selected closure. A terminal apply asks once before
writing; without a terminal, apply writes without asking. Skipping creates
no exception, so those changes appear again next time. Bare rebuilds and
Home Manager activation do not write these settings. The same boundary
applies to native Tern settings and the pinned quota-plugin entry through
the WSL Windows phase.

## Consequences

Users and tools can still edit either file; keys that are not declared are
left alone. A local value at a declared key lasts until the next
reconciliation. There is no merge history or drift ledger. Preview does not
write. Invalid or unwritable settings fail the settings step without replacing
the file, separate from generation activation and Windows package or tunnel
reconciliation.
