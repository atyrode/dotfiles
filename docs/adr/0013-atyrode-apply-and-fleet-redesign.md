# ADR 0013: Redesign `atyrode apply` and fleet activation

- Status: Proposed
- Date: 2026-12-21
- Related: [ADR 0007](0007-explicit-generation-cleanup.md), [ADR 0008](0008-fleet-shape-and-substrate.md), [ADR 0010](0010-reconcile-settings-at-apply.md)

## Context

The activation and fleet deployment path in `atyrode` grew into a multi-language
pipeline anchored by roughly 3,000 lines of Bash sharing mutable state through
dynamic scoping, alongside Python closure analyzers, a standalone Go preview
parser, and repeated `jq` subprocess transformations:

| Component | Path | Language | Lines | Responsibility |
| --- | --- | --- | ---: | --- |
| Local apply orchestration | [`pkgs/atyrode/lib/apply.sh`](../../pkgs/atyrode/lib/apply.sh) | Bash | 1,364 | Argument parsing, remote ref re-exec, runtime adapter flakes, `nh` invocation, WSL CI drain/attestation interlock, settings confirmation (ADR 0010), key placement, post-switch convergence |
| Fleet SSH deployment | [`pkgs/atyrode/lib/fleet.sh`](../../pkgs/atyrode/lib/fleet.sh) | Bash | 501 | `fleet plan`, `fleet apply` (local build, `nix copy`, remote preview, `clan vars upload`, guarded `apply --candidate`, identity check), `fleet register-secrets` |
| Supervised apply jobs | [`pkgs/atyrode/lib/apply-job.sh`](../../pkgs/atyrode/lib/apply-job.sh) | Bash | 466 | Transient `systemd-run --user` submission (`--pty` vs detached), state JSON files, polling loop, `apply-status` and `--cancel` |
| Disruption wrapper & lock | [`pkgs/atyrode/lib/disruption.sh`](../../pkgs/atyrode/lib/disruption.sh) | Bash | 282 | Current-generation resolution, `flock` fd inheritance, analyzer invocation, report rendering/enforcement, `activate_closure` (including `darwin-rebuild` fallback) |
| Interactive maintenance | [`pkgs/atyrode/lib/maintenance.sh`](../../pkgs/atyrode/lib/maintenance.sh) | Bash | 383 | Interactive drain/restore of protected units, SSH-removal prompt, post-kernel-change reboot offer (reads and mutates `apply_config` locals directly) |
| **Bash orchestration subtotal** | | **Bash** | **2,996** | **Core apply, fleet, job, disruption, and maintenance state machine** |
| Disruption analyzer | [`pkgs/atyrode/disruption`](../../pkgs/atyrode/disruption) | Python 3 | 1,331 | Static closure comparison mirroring `switch-to-configuration-ng`, `sd-switch`, and `launchd` plists, SSH key-removal detection, `--runtime` manager probes, `flock` fd verification |
| Preview diff parser | [`pkgs/atyrode-preview/`](../../pkgs/atyrode-preview/README.md) | Go | 401 | Parses `nh` human-readable ANSI diff output into `--preview-json` (`schemaVersion: 1`, `main.go` 40 L, `parser.go` 209 L, `schema.go` 54 L, `parser_test.go` 98 L) |
| Declared-inputs checker | [`pkgs/atyrode/inputs`](../../pkgs/atyrode/inputs) | Python 3 | 235 | Pre-activation verification of declared `clan` generator sources |

The core behavioral contract is backed by 4,573 lines of automated checks
([`atyrode-apply.nix`](../../checks/atyrode/atyrode-apply.nix) 3,419 L,
[`apply-maintenance.py`](../../checks/atyrode/apply-maintenance.py) 512 L,
[`disruption-test.py`](../../checks/atyrode/disruption-test.py) 380 L,
[`declared-inputs.py`](../../checks/atyrode/declared-inputs.py) 135 L,
[`apply-jobs.py`](../../checks/atyrode/apply-jobs.py) 127 L). Outside this
path, [`windows.sh`](../../pkgs/atyrode/lib/windows.sh) (621 L) reconciles
native Windows state from NixOS-WSL and is invoked by `apply.sh`.

Four structural problems motivate a redesign rather than further incremental
edits to Bash:

1. **Implicit cross-module mutable state.** `apply.sh`, `maintenance.sh`, and
   `disruption.sh` communicate by reading and mutating locals inside
   `apply_config` (`report`, `expected_disruption`, `acknowledge_ssh_removal`,
   `settings_programs`, `settings_plans`, `settings_changes`, `settings_failed`,
   `apply_status`, `maintenance_eligible`, `adapter_dir`, `candidate_link`).
   Adding a flag or early exit requires reasoning across five sourced files.
2. **Bash `errexit` and process-control fragility.** `run_apply_job_worker`
   must spawn `( set -e; apply_config "$@" )` subshells because Bash propagates
   `errexit` suppression into callees under `|| status=$?`
   (`apply-job.sh:238-244`). State files are updated through repeated `jq`
   read-modify-write pipelines and `mktemp` + `mv`. Signal trapping for
   `maintenance_restore` and `apply_scratch_cleanup` shares a single shell
   `EXIT` trap.
3. **Split-brain JSON and binary boundaries.** The repository already builds
   and ships a Go binary (`atyrode-preview-parser`, one direct dependency:
   `github.com/charmbracelet/x/ansi`), yet `apply.sh` writes `nh` output to a
   temporary file, invokes Go via stdin, and stitches the JSON document back
   together with `jq` to attach `disruption`, `settingsChanges`,
   `settingsReadable`, and `windowsPlan`.
4. **No automatic SSH rollback on remote failures.** `atyrode fleet apply`
   checks SSH reachability before switching and verifies `atyrode doctor host
   --json` afterward, but if a bad network, firewall, or `sshd` configuration
   severs SSH mid-activation (after passing the static gate), it cannot revert
   automatically.

Two constraints from existing accepted records must be honored:

- **One safety gate, no weaker fleet path**
  ([`fleet.sh:10-17`](../../pkgs/atyrode/lib/fleet.sh#L10-L17)): local `apply`,
  supervised jobs, `rollback`, and `fleet apply` all enforce the same
  [`fleet/service-protection.json`](../../fleet/service-protection.json) and
  `X-Atyrode-SessionOwner` refusal semantics, plus exact SSH key-removal
  acknowledgement (`--acknowledge-ssh-removal`).
- **No duplicate TUI/presentation rewrite**
  ([ADR 0008, 2026-09-06 amendment](0008-fleet-shape-and-substrate.md#presentation)):
  the previous Go TUI was deleted because it duplicated the CLI's presentation
  layer in a second language. Any Go component must replace orchestration and
  own typed contracts, not introduce a second interactive UI.

## Options Considered

### Option A: Delegate activation to `clan machines update` / `deploy-rs` + `nh`, keeping a thin (~150 L) `service-protection` preflight gate

Replace `apply.sh`, `fleet.sh`, and `apply-job.sh` by delegating remote
activation to `clan machines update` (already exposed via `clanInternals` in
[`flake.nix`](../../flake.nix#L160-L163)) or `deploy-rs` (with automatic SSH
magic rollback), delegating local builds/switches/cleanups to `nh`, and
retaining only a ~150-line preflight script checking
[`fleet/service-protection.json`](../../fleet/service-protection.json).

**Strengths:**

- **Automatic SSH magic rollback (with `deploy-rs`).** A remote activation
  that breaks SSH connectivity or fails post-switch confirmation rolls back
  automatically without a console rescue. Neither `clan machines update` nor
  the current `atyrode fleet apply` provides this.
- **Smaller custom surface on headless NixOS.** `clan` already owns vars
  upload, `targetHost` inventory, and `disko` integration; `deploy-rs` is a
  widely used upstream SSH deployer for NixOS.
- **Zero new Go code to maintain** beyond the existing `atyrode-preview`
  parser.

**Weaknesses and gaps:**

- **A ~150-line preflight gate cannot preserve current safety semantics.**
  [`pkgs/atyrode/disruption`](../../pkgs/atyrode/disruption) is 1,331 lines
  because predicting what an activation actually disrupts requires mirroring
  `switch-to-configuration-ng` (unit section diffs, ignored keys,
  `X-Reload-Triggers`, `X-RestartIfChanged`, `X-StopOnRemoval`, drop-in
  folding, `/dev/null` masks), `sd-switch` (per-user embedded HM generations,
  `X-SwitchMethod`, `RefuseManualStop` read from the old side), `launchd`
  plist/domain diffs, `KillMode=process` survival proofs for `sshd.service`,
  `authorized_keys.d` removal detection, and `--runtime` manager queries. A
  150-line check could only do coarse file/unit comparisons, producing either
  chronic false refusals or silent misses of live session-owner restarts (the
  exact failure that prompted the analyzer in 2026-09-05).
- **Magic rollback does not replace pre-activation protection.** `deploy-rs`
  rolls back when SSH confirmation fails. A restart of `docker.service` (user
  or system) or a live Tern session owner leaves SSH healthy, so magic rollback
  commits the disruption instead of preventing it.
- **`clan machines update` and `deploy-rs` do not cover the repo's contract
  surface.** Neither handles `--preview-json`, `--expected-disruption`,
  `--acknowledge-ssh-removal`, `--scope`, `--settings declared|keep`
  ([ADR 0010](0010-reconcile-settings-at-apply.md)), transient `systemd-run`
  supervision so an apply outlives a restarted terminal owner, interactive
  drain/restore, or the `wsl-ci` burst drain/attestation interlock.
- **New flake input and tool tax (for `deploy-rs`).** `deploy-rs` is not
  currently in [`flake.nix`](../../flake.nix). Adding it adds an input, lock
  updates, and a second Rust deployer alongside `clan-core` and `nh`.
- **`nh darwin` store-path limitation remains.** Both
  [`apply.sh:766-773`](../../pkgs/atyrode/lib/apply.sh#L766-L773) and
  [`disruption.sh:259-277`](../../pkgs/atyrode/lib/disruption.sh#L259-L277)
  bypass `nh` when activating a prebuilt `nix-darwin` closure and call
  `nix build --profile` + `darwin-rebuild activate` directly.

### Option B: Replace the ~3,000 L Bash orchestration + `apply-job.sh` + `atyrode-preview` with a single small typed Go binary (`atyrode-core`)

Consolidate `apply.sh`, `fleet.sh`, `apply-job.sh`, `disruption.sh`,
`maintenance.sh`, and `pkgs/atyrode-preview/` into one typed Go binary
(`atyrode-core`, invoked internally by `atyrode` from `libexec/atyrode/` —
respecting `AGENTS.md`'s single-command-surface rule). `atyrode-core` directly
executes `nix`, `nh`, `clan`, `ssh`, `systemd-run`, `systemctl`, and
`darwin-rebuild` via `os/exec` (no shell interpolation), and owns the typed
JSON schemas and state machines for:

- `--preview-json` (absorbing `atyrode-preview` natively, eliminating the temp
  file and `jq` stitching),
- `--expected-disruption`, `--acknowledge-ssh-removal`, and `--scope`
  enforcement,
- `--settings declared|keep` planning, diffing, prompting, and `apply --expect`
  orchestration ([ADR 0010](0010-reconcile-settings-at-apply.md)),
- supervised `systemd-run --user` job submission, `running.json`/`result.json`
  atomic writes, cancellation, and `apply-status`,
- interactive `maintenance` drain/restore with proper Go `context` + OS
  signal handling instead of global Bash trap arrays,
- the `wsl-ci` activation lease / drain / attestation wait state machine,
- remote `fleet plan` / `fleet apply` over strict-host-key SSH, optionally
  adding a lightweight **automatic SSH-rollback watchdog** on remote NixOS
  hosts (capturing the concrete safety win from Option A without adopting
  `deploy-rs`).

`pkgs/atyrode/disruption` (1,331 L Python) and `pkgs/atyrode/inputs` (235 L
Python) stay unchanged during the initial migration and are called via JSON
over stdout with strict Go struct decoding. Rewriting `disruption` in Go is
explicitly out of scope for Phase 1–2 so unit-comparison semantics are not
changed simultaneously with orchestration.

**Strengths:**

- **Eliminates the dominant failure class.** Typed structs replace dynamic
  Bash variable scoping, `errexit` subshell traps, ad-hoc `jq` pipelines, and
  fragile exit-code/temp-file choreography across 2,996 lines of Bash.
- **Builds on an existing Go precedent in the repo.** `pkgs/atyrode-preview`
  already builds via `buildGoModule` on both Linux and Darwin with one direct
  dependency (`charmbracelet/x/ansi`). Merging it into `atyrode-core` removes
  a process boundary rather than adding a new language.
- **Preserves 100% of safety and contract parity** across local, remote,
  interactive, unattended, and agent-invoked runs (`--preview-json`,
  `--expected-disruption`, `--acknowledge-ssh-removal`, `--settings`,
  `apply-status`, `wsl-ci` interlock).
- **Composable with upstream tools.** `atyrode-core` keeps delegating builds
  and human diffs to `nh`, secrets/vars to `clan`, and activation to
  `switch-to-configuration` / `sd-switch` / `darwin-rebuild`. It does not
  reimplement Nix evaluation, secret encryption, or package diffing.
- **Single binary testability.** Unit tests run natively via `go test` in
  milliseconds alongside the existing black-box Nix sandbox integration tests,
  instead of relying solely on Bash mocks inside a 3,419-line Nix test file.

**Weaknesses and risks:**

- **Higher up-front implementation and review effort than Option A.** Porting
  2,996 lines of battle-tested Bash edge cases (locale handling, PTY
  passthrough, `sudo` announcements, test-hook seams, agent-context detection,
  macOS/Linux differences) risks subtle regressions if done as a single cutover.
- **Closure size / Go build cost on every host.** The binary must compile for
  both `x86_64-linux` and `aarch64-darwin`. (It replaces the existing
  `atyrode-preview` Go derivation, so the Go toolchain cost is already paid,
  and a static Go binary adds negligible runtime closure compared to Python or
  Nix.)
- **Must not drift back toward a Go TUI.** To respect
  [ADR 0008](0008-fleet-shape-and-substrate.md#presentation), `atyrode-core`
  emits the same plain stderr narration and structured stdout JSON as today;
  it adds no TUI library and does not absorb `doctor.sh` (1,753 L) or
  `windows.sh` (621 L).
- **Does not by itself reduce `pkgs/atyrode/disruption` (1,331 L).** Static
  unit-effect prediction remains Python complexity tied to upstream
  `switch-to-configuration-ng` and `sd-switch` behavior.

## Evaluation Across All Host Classes

The fleet registry ([`fleet/hosts.nix`](../../fleet/hosts.nix)) and portable
profile path span five distinct host classes:

| Host class | Fleet members & owner | Option A (`clan` / `deploy-rs` + `nh` + ~150 L gate) | Option B (`atyrode-core` Go + `nix`/`nh`/`clan`) |
| --- | --- | --- | --- |
| **`dev-01` (NixOS)** | Persistent workshop & services; `activation = "nixos"`; `nixTrustedUsers = ["root" "alex"]`; reachable over SSH & WireGuard | `clan`/`deploy-rs` fits remote push and adds SSH magic rollback, **but** a ~150 L gate cannot safely model embedded HM + rootless `docker.service` + `sshd.service` `KillMode=process` + live Tern session owners. Breaks interactive drain/restore, supervised jobs, and ADR 0010 settings reconciliation. | Full parity for local and `fleet apply`, preserves exact `disruption` analysis and `maintenance` drain/restore, keeps `systemd-run` supervision (essential on the workshop host where applies may restart terminal-hosting services), and can add a lightweight SSH-rollback watchdog for remote pushes. |
| **`ci-01..03` (NixOS)** | Headless CI runner hosts off the overlay; `activation = "nixos"`; no interactive user sessions; runs `docker.service` | Closest fit for Option A: `deploy-rs` magic rollback is genuinely valuable and there are no desktop settings or interactive terminals. Still loses accurate `docker.service` protection and `authorized_keys.d` removal checks unless the full analyzer stays, creating a split deployment model (`ci-*` vs `dev-01`). | Same single guarded `fleet apply` path as `dev-01`, no weaker path, with optional SSH-rollback watchdog. Only downside is keeping a thin `atyrode` CLI present on CI hosts to execute `--candidate` previews (already required today). |
| **`wsl` (NixOS-WSL)** | Local-only workstation guest; `activation = "nixos-wsl"`; **no inbound SSH login** ([ADR 0008](0008-fleet-shape-and-substrate.md), 2026-11-29); Windows interop + `wsl-ci` burst interlock | **Disqualified as a fleet deployer:** no SSH login or `targetHost`. Local `nh os switch` alone drops the `wsl-ci` drain/attestation interlock, pre/post Windows phase invocation, native Windows Tern settings plan/apply, and the ~150 L gate drops embedded HM protection. | Full fit: typed orchestration for `wsl-ci` lease/drain/attestation polling, structured JSON handoff to the packaged `windows` helpers (kept separate in `windows.sh` / `.cs` exes), and unified ADR 0010 guest + Windows Tern settings reconciliation. |
| **`mac` (`nix-darwin`)** | `macbook` (`aarch64-darwin`); `activation = "nix-darwin"`; builds only on macOS; `launchd` agents/daemons | **Poor fit:** `clan`'s darwin remote path cannot build `aarch64-darwin` from Linux and activates without service-impact checks (`fleet.sh:70-85`). `nh darwin` rejects store-path installables. Still needs custom `launchd` plist analysis, `darwin-rebuild activate` fallback, and ADR 0010 settings reconciliation. | Full fit: compiles natively on `aarch64-darwin`, wraps `nh darwin` (with the explicit `nix build --profile` + `darwin-rebuild activate` fallback for prebuilt closures), keeps `launchd` plist disruption analysis via `atyrode-disruption`, and reconciles OMP/Tern settings cleanly. |
| **Portable HM** | Standalone Home Manager (`identityMode = "runtime"`, `mkPortableHomeConfiguration`); no system closure or `clan` record | **Not applicable:** invisible to both `clan` and `deploy-rs` (no `nixosConfigurations`, no `targetHost`, no `sops-nix` machine key). Must remain a separate `nh home` wrapper regardless. | Full fit: generates the temporary runtime adapter flake cleanly using `os.MkdirTemp` + structured JSON (`identity.json`), runs `nh home`, drives `sd-switch` disruption analysis via `atyrode-disruption`, handles `converge_login_shell` and settings reconciliation without special-case Bash. |

**Key takeaway:** Option A solves only a fraction of the fleet (`ci-01..03` and
the remote-push half of `dev-01`) and cannot safely cover `wsl`, `macbook`, or
portable Home Manager — nor can it preserve the session-owner and
`authorized_keys.d` safety guarantees in ~150 lines. Adopting Option A would
leave two diverging activation paths (one for headless NixOS, one in Bash for
everything else), which is strictly worse than today's single-gate invariant.

## Decision

Adopt **Option B**, augmented with an explicit **remote SSH-rollback
watchdog** inspired by `deploy-rs` (the single concrete advantage of Option A
that our current fleet lacks):

1. Introduce a single internal Go binary, `atyrode-core`, living under
   `pkgs/atyrode-core/` and installed at `libexec/atyrode/atyrode-core` (not on
   `$PATH`, preserving the single `atyrode` command surface).
2. Merge `pkgs/atyrode-preview/` into `atyrode-core` so `--preview-json` is
   constructed natively from typed Go structs without a temp file or `jq`
   stitching. Retire the standalone `atyrode-preview` derivation once
   `atyrode-core` owns `--preview-json`.
3. Migrate the orchestration modules — `apply.sh`, `fleet.sh`, `apply-job.sh`,
   `disruption.sh`, and `maintenance.sh` — into `atyrode-core`, keeping
   `atyrode` (thin Bash entrypoint) delegating those verbs to
   `libexec/atyrode/atyrode-core`.
4. **Keep upstream tools in charge of what they do best:** `nh` for local
   build/diff/clean, `nix` for eval/copy/darwin profile updates, `clan` for
   `vars check` / `vars upload` / `secrets get`, `switch-to-configuration` /
   `sd-switch` / `darwin-rebuild` for actual switching, and `systemd-run` for
   detached job supervision.
5. **Keep `pkgs/atyrode/disruption` (Python) and `pkgs/atyrode/inputs` (Python)
   unchanged** during this redesign. `atyrode-core` invokes them via
   `os/exec` and decodes their JSON outputs into strict Go types. Any future
   port of `disruption` requires its own decision record.
6. **Add a bounded automatic SSH-rollback watchdog** for remote `fleet apply`
   on `nixos` hosts (`dev-01`, `ci-01..03`) using a transient systemd timer
   that rolls back to the pre-switch generation unless the operator session
   confirms post-switch SSH + `doctor host` health within a configurable
   timeout.
7. **Hard scope boundary (per [ADR 0008](0008-fleet-shape-and-substrate.md#presentation)):**
   `atyrode-core` includes **no TUI**, adds no extra presentation layer beyond
   the existing stderr narration contract, and does **not** absorb `doctor.sh`,
   `windows.sh` (it invokes the existing Windows phase interface), or
   non-apply subcommands (`session`, `operator`, `context`, `clean`).

## Phased Migration and Rollback Plan

Every phase keeps `atyrode` fully working, keeps existing Nix sandbox checks
green, and ships in independently revertible PRs. No live machine activation
is authorized by this ADR; each phase lands as code and waits for normal
activation.

| Phase | Scope | Exit criteria | Rollback |
| --- | --- | --- | --- |
| **Phase 0: Skeleton & preview consolidation** | Create `pkgs/atyrode-core/` (`go.mod`, `buildGoModule`), absorb `pkgs/atyrode-preview` (`parser.go`, `schema.go`, `parser_test.go`), expose `atyrode-core preview`. Keep Bash `apply.sh` invoking it with identical stdin/stdout JSON (`schemaVersion: 1`). | `go test`, `atyrode-apply.nix` preview assertions, Linux + Darwin CI builds pass. JSON output byte-compatible for existing fields. | Revert the PR; `atyrode-preview` can be restored from Git in one revert. |
| **Phase 1: Typed `disruption`, lock, & `apply-job` supervision** | Port `disruption.sh` (282 L) and `apply-job.sh` (466 L) into `atyrode-core`. Replace Bash `flock` fd dance and `jq` read-modify-write job state files with `syscall.Flock` and atomic JSON writes (`os.CreateTemp` + `Rename`). Preserve exact job directory schema (`schemaVersion: 1` for `metadata.json`, `running.json`, `result.json`) so an older `apply-status` still reads them. | `apply-jobs.py` and `disruption-test.py` pass unchanged against `atyrode-core`; old job dirs remain readable. | Feature-gate via internal dispatch in `pkgs/atyrode/atyrode`; flip back to Bash `apply-job.sh` / `disruption.sh` in a one-line revert. |
| **Phase 2: Core `apply` & `maintenance` state machine** | Port `apply.sh` (1,364 L) and `maintenance.sh` (383 L) behind `atyrode-core apply` and `atyrode-core rollback`. Keep calling `windows` helpers, `atyrode-disruption`, `atyrode-inputs`, `doctor system --json`, and `context render` at their existing boundaries. Keep all existing CLI flags, exit codes (`EX_USAGE`..`EX_SOFTWARE`), test-hook seams, and JSON schemas identical. | Full `atyrode-apply.nix` (3,419 L), `apply-maintenance.py` (512 L), `declared-inputs.py` (135 L) pass unmodified against `atyrode-core`. Darwin and WSL CI checks green. | Restore the Bash dispatch in `pkgs/atyrode/atyrode` (old `.sh` files stay in-tree during soak and are deleted only in Phase 4). |
| **Phase 3: `fleet` & automatic SSH-rollback watchdog** | Port `fleet.sh` (501 L) to `atyrode-core fleet`. Add an opt-in, then default-on, transient `systemd-run` rollback timer on remote `nixos` targets that reverts the system profile via `switch-to-configuration` if post-switch SSH + `atyrode doctor host --json` confirmation is not received before timeout. Test in a NixOS VM check before enabling by default on `dev-01` or `ci-01..03`. | VM rehearsal proves both (a) healthy switch disarms the timer cleanly and (b) simulated SSH break triggers automatic revert to the prior generation. `fleet plan` and `fleet apply` pass existing checks. | Pass `--no-rollback-watchdog` (or revert timer step) while keeping `fleet apply` functional; revert `atyrode-core fleet` dispatch to `fleet.sh` if needed. |
| **Phase 4: Remove retired Bash modules** | Delete `apply.sh`, `fleet.sh`, `apply-job.sh`, `disruption.sh`, `maintenance.sh`, and the standalone `pkgs/atyrode-preview/` package after one release cycle of real-host soak across `dev-01`, `ci-01..03`, `wsl`, and `macbook`. | Zero callers of the deleted `.sh` files; `treefmt`, `production-facts`, `docs-links`, and native Linux + Darwin checks green; net line reduction recorded. | Standard Git revert. |

## Consequences

- **Positive:** Removes ~3,000 lines of dynamically scoped Bash and replaces
  them with one statically typed, unit-testable Go binary that already matches
  the repo's `buildGoModule` precedent.
- **Positive:** Keeps a single guarded activation path across all five host
  classes (`dev-01`, `ci-01..03`, `wsl`, `macbook`, portable HM) with no weaker
  fleet path and no dropped `service-protection.json` or SSH key-removal
  checks.
- **Positive:** Closes the remote SSH-brick gap on `dev-01` and `ci-01..03`
  with an automatic rollback watchdog without importing `deploy-rs` as a new
  flake input.
- **Positive:** Absorbs `atyrode-preview` into `atyrode-core`, eliminating the
  temp-file + `jq` stitching layer for `--preview-json`.
- **Negative / Tax:** Requires disciplined multi-phase porting and review so
  subtle Bash edge cases (locale overrides, `sudo` announcements, `--pty`
  handoff, `wsl-ci` interlock, `darwin-rebuild` fallback, agent-context
  detection) are preserved identically.
- **Deferred / Open:** `pkgs/atyrode/disruption` (1,331 L Python) remains
  Python; whether to port it to Go is deferred until `atyrode-core` has soaked
  and upstream `switch-to-configuration-ng` / `sd-switch` drift pressures are
  measured. `fleet register-secrets` may move in Phase 3 or remain separate
  given its simple sequential HTTP contract.
- **Unchanged boundaries:** `AGENTS.md` single-CLI surface (`atyrode`),
  `fleet/service-protection.json` policy ownership, `clan`/sops secret
  audiences, `nh` clean retention policy ([ADR 0007](0007-explicit-generation-cleanup.md)),
  and apply-time OMP/Tern settings reconciliation ([ADR 0010](0010-reconcile-settings-at-apply.md)).
