# ADR 0011: Retire redundant `atyrode` subcommands and wrappers

- Status: Proposed
- Date: 2026-12-21
- Affects: [ADR 0007](0007-explicit-generation-cleanup.md) (interactive cleanup
  wrapper and daily store-notice timer),
  [ADR 0008](0008-fleet-shape-and-substrate.md) ("As built" flow: `changelog`
  polling and shell notice). Leaves
  [ADR 0010](0010-reconcile-settings-at-apply.md) settings reconciliation
  semantics intact.

## Context

The `pkgs/atyrode/` CLI shell surface totals 9,322 lines across `atyrode`,
`runtime`, and `lib/*.sh`. Six of those modules duplicate work that maintained
upstream tools (`nh`, `systemd`, Podman Quadlet, `winget configure`, login
MOTD) already perform, or wrap an upstream tool with custom lifecycle logic. A
seventh component, `pkgs/ovnfs-guard/`, adds a 259-line Bash argument parser
around `ovnfs` because the pinned upstream client lacks native
system-daemon-only and protected-source controls.

Together, these seven surfaces carry **2,507 lines of Bash** (2,551 lines
including `pkgs/ovnfs-guard/default.nix`) — accounting for 2,248 lines (**24.1%**)
of `pkgs/atyrode/`'s shell codebase — plus dedicated timers, companion helpers,
and thousands of lines of mock-driven tests that must be kept green on every
change.

[`AGENTS.md`](../../AGENTS.md) states the governing rule:

> Prefer a suitable maintained upstream tool to custom glue, considering
> compatibility and migration cost.

This ADR evaluates each surface against the actual pinned upstream tools in this
repository, records which ADR 0007/0008 promises would change, names the safety
properties that must survive deletion, and orders a zero-downtime phased
retirement sequence to execute after Wave 1–3 cleanup PRs merge.

This proposal does not authorize deleting code or activating machines; each
phase below requires operator acceptance and its own reviewed PR.

## Inventory of target surfaces

Measured against `origin/main` (`89f345a5f762`):

| Surface | Lines | Primary entry points | Internal & module callers | Covering checks (lines) |
| --- | ---: | --- | --- | --- |
| [`pkgs/atyrode/lib/clean.sh`](../../pkgs/atyrode/lib/clean.sh) | 230 (Bash) | `cmd_clean`, `cmd_rollback`, `clean_macos_residue`, `gen_profile` | `pkgs/atyrode/atyrode` (`clean`, `rollback`); `wsl_ci_outgoing_needs_drain` / `wsl_ci_abort_unchanged` inside `cmd_rollback` | [`checks/atyrode/atyrode-generations.nix`](../../checks/atyrode/atyrode-generations.nix) (188); [`checks/fleet/wsl-ci-apply-test.sh`](../../checks/fleet/wsl-ci-apply-test.sh) (352, calls `cmd_rollback` at line 340 via `wsl-ci-attest.nix:174`) |
| [`pkgs/atyrode/lib/maintenance.sh`](../../pkgs/atyrode/lib/maintenance.sh) | 383 (Bash) | `maintenance_drain_protected`, `maintenance_restore`, `maintenance_confirm_ssh_removal`, `maintenance_reboot_offer`, `maintenance_reboot_now`, `maintenance_protected_hint`, `maintenance_ssh_hint` | `pkgs/atyrode/lib/apply.sh` (lines 895–896, 921, 975, 1117); `pkgs/atyrode/lib/apply-job.sh` (line 291); `apply_exit_cleanup` trap | [`checks/atyrode/apply-maintenance.py`](../../checks/atyrode/apply-maintenance.py) (512) |
| [`pkgs/atyrode/lib/changelog.sh`](../../pkgs/atyrode/lib/changelog.sh) | 230 (Bash) | `cmd_changelog`, `changelog_shell_notice`, `nixpkgs_drift_document`, `nixpkgs_drift_summary`, `probe_convergence` | `pkgs/atyrode/atyrode` (`changelog`, `__update-notice`); `modules/home/atyrode/default.nix` (`atyrode-update-check` timer/launchd + zsh hook); `lib/context.sh` (lines 102, 114); `lib/doctor.sh` (`doctor_nixpkgs_surface`, lines 1607–1608); `lib/provisioning.sh` (line 176) | [`checks/atyrode/atyrode-apply.nix`](../../checks/atyrode/atyrode-apply.nix) (lines 2413–2520 test `changelog` and `__update-notice`) |
| [`pkgs/atyrode/lib/store.sh`](../../pkgs/atyrode/lib/store.sh) | 110 (Bash) | `cmd_store_check`, `store_shell_notice` | `pkgs/atyrode/atyrode` (`__store-check`, `__update-notice`); `modules/home/atyrode/default.nix` (`atyrode-store-check` timer/launchd + zsh hook) | [`checks/atyrode/atyrode-store-notice.nix`](../../checks/atyrode/atyrode-store-notice.nix) (106) |
| [`pkgs/atyrode/lib/windows.sh`](../../pkgs/atyrode/lib/windows.sh) | 621 (Bash) | `cmd_windows` (`plan`, `apply`, `bootstrap-preflight`, `settings-plan`), `windows_reconcile`, `windows_candidate_cli`, `windows_candidate_plan`, `windows_tern_settings`, `windows_wslconfig`, `windows_firewall`, `windows_osquery`, `windows_tunnel` | `pkgs/atyrode/atyrode` (`windows`); `pkgs/atyrode/lib/apply.sh` (lines 155–175, 639–644, 830–883, 1006–1044); `.github/workflows/tern-windows.yml` path filter | [`checks/atyrode/atyrode-apply.nix`](../../checks/atyrode/atyrode-apply.nix) (78 matches across lines 2096–3008+ covering `windows plan\|apply\|settings-plan`) |
| [`pkgs/atyrode/runtime`](../../pkgs/atyrode/runtime) | 674 (Bash) | `atyrode runtime` (`list`, `status`, `provision`, `start`, `stop`, `run`, `reap`, `autostart`, `boot`, `shortcut`) | `pkgs/atyrode/default.nix` (`libexec/atyrode-runtime`); `pkgs/atyrode/atyrode` (`runtime`); `modules/nixos/wsl.nix` (`atyrode-local-qwen-idle-reaper`, lines 133–148); `lib/doctor.sh` (`probe_local_qwen`, lines 1341–1353); `lib/provisioning.sh` (line 370); `fleet/provisioning.json` (lines 11, 57–59) | [`checks/atyrode/atyrode-runtime.nix`](../../checks/atyrode/atyrode-runtime.nix) (197; lines 19–105 test `local-qwen`, lines 106–196 test portable runtime-identity profiles); [`checks/fixtures/local-qwen-lifecycle.sh`](../../checks/fixtures/local-qwen-lifecycle.sh) (101, run from `atyrode-generations.nix:39`) |
| [`pkgs/ovnfs-guard/`](../../pkgs/ovnfs-guard/default.nix) | 259 (Bash) + 44 (Nix) | `guard.bash` wrapped as `bin/ovnfs` | `lib/packages.nix:63`; `modules/home/ovnfs/default.nix:21` (imported for `macbook`, `dev-01`, `wsl` in `lib/targets.nix:258–266`) | [`checks/omp/ovnfs.nix`](../../checks/omp/ovnfs.nix) (452; covers guard, `ovnfs.service`, and idle observer) |
| **Total (7 targets)** | **2,507 Bash (+ 44 Nix = 2,551)** | | | |

### Related non-Bash companions (accounted separately)

Retiring the Bash surfaces above does not automatically eliminate these
adjacent files, which own distinct responsibilities:

- [`pkgs/atyrode/windows/`](../../pkgs/atyrode/windows/default.nix) (2,088 lines:
  `default.nix` 30 L, `OsqueryFleet.cs` 401 L, `TernPlatform.cs` 629 L,
  `TernProfileStore.cs` 194 L, `TernTunnel.cs` 475 L, `wsl-ci-firewall.ps1`
  100 L, `wsl-config.ps1` 259 L) — native Windows helpers and PowerShell
  reconcilers tested by [`checks/fleet/windows.nix`](../../checks/fleet/windows.nix)
  (431 L).
- [`modules/home/atyrode/default.nix`](../../modules/home/atyrode/default.nix)
  (140 L) — declares `atyrode-update-check`, `atyrode-store-check`, their
  launchd equivalents, and the interactive Zsh `__update-notice` hook.
- [`modules/nixos/ovnfs.nix`](../../modules/nixos/ovnfs.nix) (89 L) and
  [`pkgs/ovnfs/default.nix`](../../pkgs/ovnfs/default.nix) (49 L) — system unit
  for `ovnfs serve --idle-exit 0` (`ovnfs` 0.13.2 with `OVNFS_NO_AUTOSTART`
  patch). `checks/fleet/operator-alerts-test.py` (lines 627–669) tests
  `unit:system:ovnfs.service` alerts independently of `ovnfs-guard`.

## Decision

Retire all seven surfaces over an ordered, zero-downtime sequence of pull
requests by adopting maintained upstream mechanisms where they already cover
the behavior, and documenting exact native fallbacks where a verified gap
remains.

### 1. `clean.sh` -> `nh clean` and `nh os rollback` (with explicit native fallbacks)

Verified against locked `nh` **4.5.2** in this flake:

- **`nh clean all` / `nh clean user`** completely replaces `cmd_clean`.
  **Verified caveat:** `nh clean all` defaults to `--keep 1 --keep-since 0h`
  when flags are omitted. Documentation and scheduled cleanup must always pass
  explicit retention bounds (workstations: `--keep 5 --keep-since 30d --ask`;
  headless servers already declare `programs.nh.clean` with
  `--keep 10 --keep-since 14d` in
  [`modules/nixos/vps.nix`](../../modules/nixos/vps.nix)).
- **macOS stale aliases (`clean_macos_residue`, 26 L):** if still wanted on
  `macbook`, keep a small optional snippet documented in
  [`docs/day-to-day.md`](../day-to-day.md) (or a standalone Home Manager
  cleanup script), rather than wrapping `nh clean` in a 230-line CLI module.
- **Rollback — verified platform gap in `nh` 4.5.2:**
  - `nh os rollback` (supports `--dry`, `--ask`, `--to=N`, `--diff=...`)
    replaces `cmd_rollback` on NixOS hosts **once** the disruption check and
    WSL CI drain precondition are handled outside `clean.sh` (see Safety
    properties below). `nh os info` replaces generation listing.
  - `nh darwin` in 4.5.2 exposes only `switch`, `build`, and `repl` — no
    `rollback` or `info` subcommand. Native fallback:
    `darwin-rebuild --list-generations` and
    `darwin-rebuild --switch-generation N`.
  - `nh home` in 4.5.2 exposes only `switch`, `build`, and `repl` — no
    `rollback` or `info` subcommand. Native fallback:
    `home-manager generations` and running `<generation>/activate`.
  - ADR 0007 already anticipates native fallbacks "only for a tested platform
    gap"; re-check `nh` when nixpkgs advances.

### 2. `maintenance.sh` -> non-interactive refusal with manual commands

Replace the 383-line interactive stop/capture/signal-trap/restore state machine
(`maintenance_drain_protected`, `maintenance_restore`,
`maintenance_confirm_ssh_removal`, `maintenance_reboot_offer`) with the existing
non-interactive contract:

- When the disruption analyzer blocks on protected units, print the exact
  `sudo systemctl stop ...` / `systemctl --user stop ...` command and refuse
  (matching what unattended runs, `--json`, previews, and fleet deploys already
  do today).
- When SSH access removal is detected, keep the existing explicit
  `--acknowledge-ssh-removal <fingerprint>` flag requirement without the
  interactive prompt branch.
- After a NixOS kernel change, print the existing notice
  (`A reboot is needed to run the new kernel.`) and let the operator run
  `sudo systemctl reboot` directly.

This eliminates the `maintenance_pending` recovery trap, socket-trigger
introspection, sole-user-manager probing, and `reboot-requested` handoff in
`apply-job.sh`, while keeping the disruption report as the sole authority.

### 3. `changelog.sh` -> lightweight MOTD / login notice

Retire the GitHub REST API comparison (`compare/`, `commits/*/check-runs`),
`changelog_document`, `changelog_shell_notice`, and the hourly
`atyrode-update-check` systemd timer / launchd agent:

- Replace interactive shell polling with a lightweight MOTD (or a single
  optional line generated at activation / login from the embedded commit SHA in
  `/etc/atyrode/declared-inputs.json`, or a minimal `git ls-remote` check on
  demand).
- Move nixpkgs staleness visibility to the existing scheduled CI workflows
  (`.github/workflows/flake-update.yml` / `.github/workflows/update-pins.yml`)
  rather than fetching `contents/flake.lock?ref=main` from every managed host.
- Before deleting `changelog.sh`, decouple its three cross-module callers:
  `lib/context.sh` (`nixpkgsDrift`), `lib/doctor.sh`
  (`doctor_nixpkgs_surface`), and `lib/provisioning.sh` (`probe_convergence`).

### 4. `store.sh` -> `programs.nh.clean` + simple disk threshold MOTD

Retire the daily `atyrode-store-check` timer / launchd agent and the
`nix-store --gc --print-dead` + batched `nix path-info --json` walk:

- Headless NixOS servers (`dev-01`, `ci-01`..`ci-03`) already run weekly
  `programs.nh.clean` (`modules/nixos/vps.nix:222–227`) with
  `boot.loader.grub.configurationLimit = 10`, so a daily dead-path measurement
  provides little value there.
- On interactive workstations (`macbook`, `wsl`), replace the heavy store walk
  with a cheap `df` free-space threshold line in MOTD / login notice (for
  example, when `/nix/store` exceeds 85% used), pointing the operator at
  `nh clean`.

### 5. `windows.sh` -> `winget configure` DSC (with narrow non-DSC helpers)

Adopt `winget configure` (WinGet Desired State Configuration) for declarative
Windows package management from [`fleet/windows-packages.nix`](../../fleet/windows-packages.nix)
(replacing the 621-line Bash `winget.exe` polling, conflict loop, and JSON
schema plumbing in `windows.sh`):

- **What `winget configure` DSC replaces:** package presence/version assertions
  for `DEVCOM.JetBrainsMonoNerdFont`, `WireGuard.WireGuard`, `osquery.osquery`,
  and `Zen-Team.Zen-Browser.Twilight`, plus standard file/registry declarations
  that upstream DSC resources cover.
- **What `winget configure` DSC does *not* replace natively:**
  1. Retained WireGuard identity pinning and enrollment checking
     (`TernTunnel.cs`).
  2. Feeding the placed `osquery` enroll secret over stdin only, never argv or
     disk (`OsqueryFleet.cs`).
  3. Attestation inbound firewall reconciliation (`wsl-ci-firewall.ps1`).
  4. Native Tern `settings.json` reconciliation and pinned quota-plugin
     handling owned by [ADR 0010](0010-reconcile-settings-at-apply.md).
  5. `.wslconfig` drift vs running VM `btime` restart detection
     (`wsl-config.ps1` + `/proc/stat`).

Those five narrow concerns should be invoked directly (as typed helpers or
explicit PowerShell DSC custom resources) without the `windows.sh` Bash
orchestrator, keeping `atyrode apply` free of 621 lines of interop glue.
`windows.sh` is the last surface to retire because `apply.sh` and `get.ps1`
bootstrap (`windows bootstrap-preflight --json`) depend on it.

### 6. `runtime` (`local-qwen`) -> declarative NixOS systemd / Podman Quadlet

Replace the 674-line Bash launcher, custom hardlink lifecycle lock, PID-tick
session-lease tracker, `compose.override.yml` generator, Prometheus-metrics
idle reaper, and `atyrode-local-qwen-idle-reaper` timer with standard NixOS
units on `wsl`:

- **Service definition:** declare `local-qwen` as a NixOS `systemd` service (or
  Podman Quadlet unit via `virtualisation.quadlet` / OCI container module)
  bound to `127.0.0.1` with explicit GPU passthrough, memory/restart policy
  (`Restart=no` for on-demand start), and the pinned source/image reference.
- **Manual lifecycle:** `systemctl --user start local-qwen` / `stop` (or
  socket activation if automatic wake is desired) replaces
  `atyrode runtime start|stop|autostart|boot`.
- **OMP profile:** declare `~/.omp/profiles/local-qwen/agent/models.yml` and
  `local-only.yml` via Home Manager (preserving the existing token-reserve
  invariant `reserveTokens >= 36864` and local-only retry/fallback chains now
  tested by `checks/atyrode/atyrode-runtime.nix:59–105`).
- **One-time 40 GB download:** document as an explicit operator command in
  [`docs/hosts.md`](../hosts.md) rather than a bespoke `provision` ceremony in
  `fleet/provisioning.json`.
- **Preserve portable-profile checks:** split lines 106–196 of
  `checks/atyrode/atyrode-runtime.nix` into a dedicated check before removing
  the `local-qwen` portion, because those lines cover runtime-identity portable
  profiles (`development-x86_64-linux`), not `local-qwen`.

### 7. `pkgs/ovnfs-guard/` -> native `ovnfs` + systemd daemon readiness

Retire the 259-line Bash argument parser (`guard.bash`) and its Nix wrapper
once upstream `ovnfs` provides equivalent guarantees natively:

- **Daemon-ownership / no-autostart:** `pkgs/ovnfs/default.nix` already patches
  `OVNFS_NO_AUTOSTART=1` into `ovnfs` 0.13.2. On hosts where `ovnfs.service`
  owns the daemon (`dev-01`, `wsl`), set `OVNFS_NO_AUTOSTART=1` declaratively
  in the user session environment (`home.sessionVariables`) and rely on systemd
  readiness (`Type=notify` / socket activation once upstream supports it, or
  `After=ovnfs.service` for dependent units) instead of polling
  `ovnfs status` for up to 180 seconds in a wrapper script.
- **Protected source folders:** **precondition before deletion** — do not drop
  `guard.bash` until upstream `ovnfs` natively enforces protected/read-only
  source paths (including `apply`, `land`, raw `ctl`, and local `config` edits
  on `/home/alex/myParcelle`), or the repository accepts an alternative
  OS-level enforcement (such as read-only permissions / separate owner for the
  protected checkout). Dropping the guard without a replacement would silently
  reopen a write path into the operator's shared checkout.
- **No action needed on `modules/nixos/ovnfs.nix`:** the system service,
  `OOMScoreAdjust = -500`, `Restart = "always"`, and `operator-alerts-test.py`
  coverage remain unchanged.

## Relationship to ADR 0007, ADR 0008, and ADR 0010

### Promises that change (if accepted)

| Record | Current promise | Proposed change |
| --- | --- | --- |
| [ADR 0007](0007-explicit-generation-cleanup.md) | `atyrode clean` wraps `nh clean` with repository defaults and adds macOS stale-alias cleanup | Operators invoke `nh clean` directly (with documented flags); `atyrode clean` is removed |
| [ADR 0007](0007-explicit-generation-cleanup.md) | Daily `atyrode-store-check` records dead-path bytes and a shell hook announces reclaimable GB | Replaced by `programs.nh.clean` on servers and an optional lightweight `df` threshold line in MOTD on workstations |
| [ADR 0008](0008-fleet-shape-and-substrate.md) ("As built", flow row) | Hourly `atyrode changelog --record` polls GitHub REST and prints one line in every new interactive shell | Replaced by a lightweight MOTD / on-demand comparison; nixpkgs drift moves to CI workflows |

### Safety properties that must be preserved

1. **Rollback window never emptied (ADR 0007):** every documented or scheduled
   `nh clean` invocation must pass explicit `--keep` and `--keep-since` values
   (never rely on `nh 4.5.2`'s default `--keep 1 --keep-since 0h`), and
   `boot.loader.grub.configurationLimit` on NixOS servers must stay `<= --keep`.
2. **Cleanup never runs inside `atyrode apply` (ADR 0007):** disk reclamation
   remains explicit (interactive workstations) or on its own weekly timer
   (headless servers), never a side effect of activation.
3. **Service-protection and disruption checks on rollback:** `cmd_rollback`
   currently runs `disruption_analyze` / `disruption_enforce` and, on WSL,
   `wsl_ci_outgoing_needs_drain` / `wsl_ci_abort_unchanged`. Before removing
   `cmd_rollback`, either keep a thin rollback-safety check or document and
   enforce that WSL CI burst is drained before `nh os rollback`.
4. **No silent protected-service stop or SSH lockout:** non-interactive refusal
   of protected-service restarts and `--acknowledge-ssh-removal <fingerprint>`
   stay mandatory after `maintenance.sh` is removed.
5. **No private `ovnfs` daemon on system-managed hosts, and no `ovnfs` writes
   to `/home/alex/myParcelle`:** keep `OVNFS_NO_AUTOSTART=1` in the session
   environment on `dev-01`/`wsl`, and require upstream (or OS-level)
   protected-source enforcement before removing `pkgs/ovnfs-guard/`.
6. **Windows mutation boundary & secret stdin-only delivery:** native Windows
   changes stay outside Nix generations and rollback; the `osquery` enroll
   secret continues to cross only via stdin (never argv, env, or disk);
   Zen stable vs Twilight conflict detection remains enforced;
   [ADR 0010](0010-reconcile-settings-at-apply.md) Tern `settings.json`
   reconciliation remains explicit and separate from package installation.
7. **`local-qwen` compaction reserve and local-only boundary:** when moved to
   Home Manager YAML, keep `reserveTokens >= 36864`, `modelFallback: false`, and
   empty `fallbackChains` for `widget`, `memory`, and `vision`.
8. **CI/docs-only fast path and no-root safety:** removing timers/modules must
   not disturb `modules/nixos/ovnfs.nix` protection or break unrelated
   portable-profile checks.

## Phased deletion sequence

Execute strictly **after Wave 1–3 PRs merge** (so shared files such as
`checks/default.nix`, `modules/home/atyrode/default.nix`,
`modules/nixos/ovnfs.nix`, `checks/omp/ovnfs.nix`, and `docs/atyrode.md` do
not conflict). Each phase is one independently reversible PR targeting `main`:

| Phase | Target retired | Lines removed (Bash / Nix) | Prerequisites & coupled edits | Verification gate |
| ---: | --- | ---: | --- | --- |
| 1 | `pkgs/atyrode/lib/store.sh` | 110 / 0 | Remove `__store-check` dispatch, `store_shell_notice` call, `atyrode-store-check` units in `modules/home/atyrode/default.nix`, and `checks/atyrode/atyrode-store-notice.nix` (replace workstation notice with lightweight `df` MOTD if desired). | `treefmt`, `production-facts`, `docs-links`, `atyrode-apply` (confirm `__update-notice` still behaves) |
| 2 | `pkgs/atyrode/lib/changelog.sh` | 230 / 0 | Decouple `lib/context.sh` (`nixpkgsDrift`), `lib/doctor.sh` (`doctor_nixpkgs_surface`), and `lib/provisioning.sh` (`probe_convergence`); remove `atyrode-update-check` units and `changelog` tests in `checks/atyrode/atyrode-apply.nix` (lines 2413–2520); update ADR 0008 "As built" row. | `treefmt`, `production-facts`, `docs-links`, `atyrode-apply`, `agent-tools` |
| 3 | `pkgs/atyrode/runtime` | 674 / 0 | Land declarative `local-qwen` systemd/Quadlet module + Home Manager OMP profile on `wsl` first; verify on `wsl`; split portable-profile tests (lines 106–196) out of `checks/atyrode/atyrode-runtime.nix`; then remove `runtime`, `atyrode-local-qwen-idle-reaper`, `fleet/provisioning.json` entry, `probe_local_qwen`, and `checks/fixtures/local-qwen-lifecycle.sh`. | `treefmt`, `production-facts`, `docs-links`, portable-profile check, `wsl` NixOS eval |
| 4 | `pkgs/ovnfs-guard/` | 259 / 44 | **Gate on upstream `ovnfs`** native protected-source enforcement (or accepted OS-level equivalent) and daemon-readiness/no-autostart behavior. Set `OVNFS_NO_AUTOSTART=1` in `modules/home/ovnfs/default.nix` for `dev-01`/`wsl`; switch `home.packages` to `pkgs.ovnfs`; drop `lib/packages.nix:63` and guard-specific assertions in `checks/omp/ovnfs.nix` while keeping service/observer checks. | `treefmt`, `production-facts`, `docs-links`, `ovnfs` check (including protected-source regression) |
| 5 | `pkgs/atyrode/lib/clean.sh` | 230 / 0 | Update [`docs/day-to-day.md`](../day-to-day.md) with exact `nh clean` flags, `nh os rollback` (NixOS), `darwin-rebuild --switch-generation` (`nix-darwin`), and `home-manager generations` (standalone HM). Preserve WSL CI drain safety gate before removing `cmd_rollback`. Remove `checks/atyrode/atyrode-generations.nix` (relocating generic `--help`/color/`doctor` assertions lines 120–186 first) and update `checks/fleet/wsl-ci-apply-test.sh:340`. | `treefmt`, `production-facts`, `docs-links`, `wsl-ci-attest`, `doctor` assertions |
| 6 | `pkgs/atyrode/lib/maintenance.sh` | 383 / 0 | Remove interactive drain/restore/reboot calls in `lib/apply.sh` and `lib/apply-job.sh`; keep non-interactive refusal with printed `systemctl stop` commands and `--acknowledge-ssh-removal` flag. Remove `checks/atyrode/apply-maintenance.py`. | `treefmt`, `production-facts`, `docs-links`, `atyrode-apply`, `atyrode-disruption` |
| 7 | `pkgs/atyrode/lib/windows.sh` | 621 / 0 | Author and verify WinGet DSC configuration for packages in `fleet/windows-packages.nix` plus narrow invocations for `TernTunnel.cs`, `OsqueryFleet.cs`, `wsl-ci-firewall.ps1`, `wsl-config.ps1`, and ADR 0010 `tern-settings-windows`. Migrate `lib/apply.sh` and [`get.ps1`](../../get.ps1) (`bootstrap-preflight`); update `.github/workflows/tern-windows.yml` and `checks/atyrode/atyrode-apply.nix` (keeping `checks/fleet/windows.nix` coverage for the native helpers). | `treefmt`, `production-facts`, `docs-links`, `windows`, `atyrode-apply`, native Windows acceptance |

Rollback of any single phase is a standard `git revert` of that phase's squash
merge; because phases delete retired shims only after their replacements are
active and tested, no phase requires flag days across unrelated machines.

## Consequences

- **Simpler CLI:** Completing Phases 1–6 removes 1,627 lines of `atyrode` Bash
  (17.5% of `pkgs/atyrode/`'s 9,322 lines) before touching Windows; completing
  Phase 7 reaches 2,248 lines (**24.1%**); retiring `ovnfs-guard` removes an
  additional 259 Bash + 44 Nix lines (total **2,507 Bash + 44 Nix**).
- **Fewer timers and mock suites:** Retiring `atyrode-update-check`,
  `atyrode-store-check`, and `atyrode-local-qwen-idle-reaper` removes three
  background user timers/launchd agents and over 1,200 lines of dedicated
  fixture checks (plus partial sections of `atyrode-apply.nix`).
- **Tradeoffs accepted:**
  - Operators lose interactive single-prompt service draining and in-CLI reboot
    confirmation during `atyrode apply`, gaining explicit `systemctl` commands
    and predictable non-interactive behavior.
  - Until upstream `nh` adds `darwin rollback` and `home rollback`, rollback
    documentation carries one command per platform rather than one wrapper verb.
  - Phase 4 (`ovnfs-guard`) blocks on upstream `ovnfs` capability; this ADR
    intentionally avoids deleting the protected-source guard prematurely.
  - Phase 7 (`windows.sh`) shrinks Bash orchestration but does not remove the
    non-DSC native Windows helpers (`pkgs/atyrode/windows/`, 2,088 lines).
- **No silent activation or loss of invariants:** Each phase updates its owning
  documentation and tests in the same PR and preserves every safety property
  listed above.
