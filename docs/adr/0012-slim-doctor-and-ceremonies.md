# ADR 0012: Slim `doctor` to runtime checks and replace ceremony wrappers with standard Clan/sops workflows

- Status: Proposed
- Date: 2026-12-21
- Relates to: [ADR 0007](0007-explicit-generation-cleanup.md), [ADR 0008](0008-fleet-shape-and-substrate.md), [ADR 0009](0009-plain-omp-only.md), [ADR 0010](0010-reconcile-settings-at-apply.md)
- Note: Measured against `origin/main` commit `89f345a5f7621b7b8c49db0dcdf41e9ecf34c3b8` (3,014 lines across five shell modules).

## Context

Five shell modules inside `pkgs/atyrode/lib/` now account for **3,014 lines** of custom Bash, plus JSON policy schemas and fixture-heavy test suites (`checks/atyrode/atyrode-apply.nix` alone is 3,419 lines and `atyrode-credentials.nix` is 807 lines):

| Module | Lines | Functions | Current role |
| --- | ---: | ---: | --- |
| [`pkgs/atyrode/lib/doctor.sh`](../../pkgs/atyrode/lib/doctor.sh) | 1,753 | 37 | Five diagnostic families (`host`, `system`, `git`, `tools`, `provisioning`) and aggregate runner |
| [`pkgs/atyrode/lib/git.sh`](../../pkgs/atyrode/lib/git.sh) | 396 | 14 | Git config/URL/SSH parsers, online GitHub key check, plus four host-identity helpers |
| [`pkgs/atyrode/lib/provisioning.sh`](../../pkgs/atyrode/lib/provisioning.sh) | 484 | 22 | Provisioning surface ledger, decline tracking, interactive offers, `machine-key` wrapper, archive timer & `archive push` |
| [`pkgs/atyrode/lib/operator.sh`](../../pkgs/atyrode/lib/operator.sh) | 214 | 13 | Local operator age key generation (`age-keygen` / `age-plugin-se`), registration probe, and `operator show`/`init` |
| [`pkgs/atyrode/lib/authbroker.sh`](../../pkgs/atyrode/lib/authbroker.sh) | 167 | 9 | OMP auth-broker status probe and HTTP API-key upload wrapper |
| **Total** | **3,014** | **95** | |

This layer grew before Clan/sops and NixOS/Home Manager build-time checks covered the fleet:

1. **Duplicate declarative verification.** Much of `doctor.sh` and `git.sh` re-checks at runtime invariants that NixOS, nix-darwin, Home Manager, or `checks/` already enforce at evaluation/build time — `user.name`/`user.email`, `allowed_signers`, `pushInsteadOf`, `gh` credential helper wiring, Nix daemon policy, ClamAV absence, and declared packages.
2. **Stale policy drift.** `fleet/system-boundary.json` declares `forbiddenGroups: ["docker"]` and `requiredSecurityOption: "rootless"`, while [`modules/nixos/wsl.nix`](../../modules/nixos/wsl.nix) intentionally enables rootful Docker (`virtualisation.docker.enable = true`) with `extraGroups = [ "docker" ]` for CUDA/CDI `local-qwen`. Checking that policy only in shell hides the real host-class rule.
3. **Thin ceremony wrappers.** Once [ADR 0008](0008-fleet-shape-and-substrate.md) moved secrets and machine keys to Clan vars and sops-nix, `provisioning.sh` and `operator.sh` mostly wrap `clan vars generate`, `clan secrets users add`, `clan secrets groups add-user`, and `age-keygen`/`age-plugin-se` behind extra subcommands, a decline ledger (used by only one surface: `local-qwen`), and 484 lines of policy plumbing.
4. **Hidden cross-module coupling.** Four host-identity helpers (`actual_system`, `actual_user`, `actual_home`, `actual_hostname`) live in `git.sh` even though `apply.sh`, `clean.sh`, `core.sh`, `disruption.sh`, `hosts.sh`, and `maintenance.sh` call them. `apply.sh` also calls `doctor_system`, `archive_converge_timer`, `review_provisioning`, and `provisioning_check_add`, and `context.sh` calls `clever_program` and `provisioning_check_add`.

Meanwhile, a small core **cannot** be checked at build time: live `gh` and Clever Cloud authentication, age/SSH/enrollment secret placement and permissions, live Nix daemon/Docker/osquery/auth-broker responsiveness, and live host/network/Fleet reachability.

## Decision

1. **Collapse `doctor.sh` and `git.sh` (2,149 L) into a ~200 L runtime-only `doctor`.**
   - Delete checks that NixOS, nix-darwin, Home Manager, or `bootstrap/install.sh` already own.
   - Promote static configuration invariants from runtime shell probes to NixOS/nix-darwin assertions and [`checks/fleet/system-boundary.nix`](../../checks/fleet/system-boundary.nix) / [`checks/fleet/git-identity.nix`](../../checks/fleet/git-identity.nix).
   - Keep only live runtime checks that require the running host, filesystem secrets, or network.
2. **Retire the 865 L of custom ceremony wrappers (`provisioning.sh`, `operator.sh`, `authbroker.sh`) in favor of documented, standard `clan vars generate`, `clan secrets`, `sops`, and direct tool workflows**, extracting only the genuinely non-ceremony helpers (`actual_*`, `clever_program`, `cmd_archive`/`archive_arm_timer`, and, unless moved upstream or into `sops`/vars, the ~40 L live HTTP credential upload to the OMP auth broker).
3. **Preserve every safety boundary** during the transition:
   - Never copy or export tool sessions or private keys between machines.
   - Keep `permission-unknown` distinct from `missing` on root-owned secret metadata probes.
   - Preserve Linux `age-plugin-se` wrapping on Clan writes (`nix shell --inputs-from <repo> nixpkgs#age-plugin-se -c clan ...`) because Linux profiles omit `age-plugin-se`'s 2.1 GiB Swift closure ([`modules/home/profiles/security.nix`](../../modules/home/profiles/security.nix)).
   - Do not remove `doctor host --json` (required by `windows_check_host` in [`pkgs/atyrode/lib/windows.sh`](../../pkgs/atyrode/lib/windows.sh) and remote `fleet apply` post-activation verification).

## Complete classification: `doctor.sh` + `git.sh` (2,149 L)

Actions:

- **Delete** — already enforced declaratively by NixOS/nix-darwin/HM, duplicated by another owner, or plumbing for retired probes.
- **Promote** — static evaluated invariant; move to NixOS/nix-darwin assertion or `checks/` build-time gate.
- **Keep** — live runtime check in the ~200 L `doctor` (estimated line budget noted for kept pieces).
- **Relocate** — non-diagnostic helper needed by other `pkgs/atyrode/lib/*.sh` modules.

### `pkgs/atyrode/lib/doctor.sh` (1,753 L, 37 functions)

| Function | Lines | Action | Rationale / target owner |
| --- | --- | --- | --- |
| `doctor_host` | 8–33 | **Keep** (~20 L) | Live identity check vs [`fleet/hosts.nix`](../../fleet/hosts.nix); called by [`windows.sh`](../../pkgs/atyrode/lib/windows.sh) (`windows_check_host`) and remote `fleet apply` verification (`atyrode doctor host --json`). |
| `doctor_git` (row: `git-configuration`) | 47–112 | **Delete** | Home Manager renders `~/.config/git/config` from [`modules/home/git/default.nix`](../../modules/home/git/default.nix); config corruption surfaces directly from Git. |
| `doctor_git` (row: `author-identity`) | 114–132 | **Delete** | Already asserted at eval time across `portableHomes` in [`checks/fleet/system-boundary.nix`](../../checks/fleet/system-boundary.nix) (L206–212). |
| `doctor_git` (row: `signing-key`) | 134–188 | **Keep** (~12 L) | Runtime-only: verifies placed `/run/secrets/vars/git-identity/signing-key` is readable, mode `0600` (no group/other bits), and a valid private key. |
| `doctor_git` (row: `allowed-signers`) | 190–235 | **Delete** | HM links `git/allowed_signers` declaratively ([`modules/home/git/default.nix`](../../modules/home/git/default.nix), L121), and [`checks/fleet/git-identity.nix`](../../checks/fleet/git-identity.nix) verifies every generated `signing-key.pub` is in [`modules/home/git/allowed-signers`](../../modules/home/git/allowed-signers) at build time. |
| `doctor_git` (row: `remote-protocol`) | 237–320 | **Delete** | HM sets `pushInsteadOf` rewrites for `github.com`/`gitlab.com` ([`modules/home/git/default.nix`](../../modules/home/git/default.nix), L92–95). Per-cwd remote classification is noisy static lint, not host health. |
| `doctor_git` (row: `credential-helper-plaintext`) | 324–338 | **Promote** | Assert in [`checks/fleet/system-boundary.nix`](../../checks/fleet/system-boundary.nix) that no HM Git configuration sets `credential.helper=store`; drop the runtime parser. |
| `doctor_git` (row: `credential-file-plaintext`) | 340–361 | **Keep** (~4 L) | Cheap runtime hygiene check for stray `~/.git-credentials` or `$XDG_CONFIG_HOME/git/credentials`, which Nix cannot prevent. |
| `doctor_git` (row: `gh-credential-helper`) | 363–380 | **Delete** | Declaratively enabled via `programs.gh.gitCredentialHelper.enable = true` ([`modules/home/git/default.nix`](../../modules/home/git/default.nix), L113); optionally assert in `system-boundary.nix`. |
| `doctor_git` (row: `gh-auth-storage`) | 382–473 | **Keep** (~25 L) | Core live check: `timeout 10s gh auth status`, keyring vs headless-Linux `hosts.yml` mode check (warn on mode `0600` on headless Linux, fail on Darwin or open mode). |
| `doctor_tools` | 490–529 | **Delete** | Package presence is guaranteed by Nix closures and capability bounds in [`checks/fleet/system-boundary.nix`](../../checks/fleet/system-boundary.nix); PATH adoption is handled by `adopt_activated_path` in [`core.sh`](../../pkgs/atyrode/lib/core.sh). |
| `system_check_add` | 534–536 | **Delete** | JSON row accumulator solely for retired `doctor_system`. |
| `load_system_fixture` | 538–549 | **Delete** | Fixture seam solely for retired `doctor_system`. |
| `has_system_fixture` | 551–553 | **Delete** | Fixture seam solely for retired `doctor_system`. |
| `is_nixos_owned` | 555–562 | **Delete** | Only callers are `nix_system_owner`, `probe_login_shell`, and `portable_system_owner` (which is itself only called by `doctor.sh` L738/802/877). |
| `nix_system_owner` | 564–574 | **Delete** | Only callers are `probe_nix_daemon` and `probe_nix_policy`. |
| `probe_login_shell` | 576–640 | **Promote + Delete** | NixOS (`vps.nix` L195, `wsl.nix` L113/121) and nix-darwin ([`modules/darwin/default.nix`](../../modules/darwin/default.nix) L43) own the login shell declaratively. Promote NixOS check into `system-boundary.nix` (Darwin is already checked at L107–113). Keep a ~10 L `getent passwd` check inside `converge_login_shell` ([`apply.sh`](../../pkgs/atyrode/lib/apply.sh), L1171–1231) solely for standalone portable HM hosts. |
| `probe_nix_daemon` | 642–666 | **Keep** (~6 L) | Live liveness probe: `nix store info --store daemon --json`. Build-time checks cannot prove the daemon socket is answering. |
| `probe_nix_policy` | 668–732 | **Promote** | `trusted-users`, `substituters`, `trusted-public-keys`, `require-sigs`, and Darwin `nix-optimise` are already asserted for Darwin in [`checks/fleet/system-boundary.nix`](../../checks/fleet/system-boundary.nix) (L114–119). Extend the same assertions to `nixosConfigs` (respecting `host.nixTrustedUsers` per ADR 0008). Delete the 65 L runtime `nix config show` parser. |
| `probe_container_engine` | 734–796 | **Promote + Keep** (~8 L) | **Promote** static host-class policy to `system-boundary.nix`: rootless + no `docker` group on `dev-01`/`ci-*`, OrbStack on `macbook`, and the explicit documented exception for rootful CUDA/CDI Docker + `docker` group on `wsl` ([`modules/nixos/wsl.nix`](../../modules/nixos/wsl.nix), L95–123). **Keep** ~8 L live socket/context reachability check (`docker info`). |
| `probe_antivirus` | 798–831 | **Delete** | Already enforced at build time by `noClamAV` in [`checks/fleet/system-boundary.nix`](../../checks/fleet/system-boundary.nix) (L34, L198–199). |
| `android_rule_roots` | 833–839 | **Delete** | Helper solely for `probe_android_policy`. |
| `probe_android_policy` | 841–871 | **Promote** | Static udev rule policy belongs in a NixOS assertion if any Linux host ever selects `mobile`; currently only `macbook` selects it ([`fleet/hosts.nix`](../../fleet/hosts.nix), L15). |
| `probe_device_permissions` | 873–938 | **Delete / Promote** | On Darwin, only checks `command -v adb` (declarative package). On Linux, subsumed by the promoted NixOS udev assertion above. |
| `probe_homebrew_drift` | 940–1004 | **Delete** | `nix-homebrew` + `homebrew.onActivation.cleanup = "zap"` enforces declared casks on every apply and is asserted in `system-boundary.nix` (L120–135). Ad-hoc drift between applies can be checked directly with `brew bundle check`. |
| `bootstrap_etc_root` | 1010–1016 | **Delete** | Test seam solely for `probe_bootstrap_residue`. |
| `probe_bootstrap_residue` | 1029–1136 | **Delete** | 108 L duplicating [`bootstrap/install.sh`](../../bootstrap/install.sh)'s macOS pre-Nix `/etc` detectors. Recovery belongs solely in `bootstrap/install.sh plan`, not steady-state `doctor`. |
| `doctor_system` | 1138–1193 | **Delete** | Orchestrator for retired/split `system-boundary.json` probes. Decouple `apply.sh` L1174/1225 (`converge_login_shell`) first. |
| `probe_git_identity` | 1199–1223 | **Delete** | Duplicates `doctor_git`'s `signing-key` check; one file check avoids two diagnostics answering the same question. |
| `probe_declared_inputs` | 1225–1252 | **Keep** (~12 L) | Runtime check invoking [`pkgs/atyrode/inputs`](../../pkgs/atyrode/inputs) against `/etc/atyrode/declared-inputs.json` and `clan vars check` to verify live secret placement/ownership and HM symlinks. |
| `probe_omp_session_archive` | 1256–1308 | **Keep** (~18 L) | Runtime check: placed `restic.env`, password file readability, and 48 h `last-success` stamp freshness. |
| `probe_omp_auth_broker` | 1314–1333 | **Keep** (~10 L) | Fold with `auth_broker_status` from `authbroker.sh`: checks `~/.omp/auth-broker.token` symlink target plus user unit state (`systemctl --user` / `launchctl`). |
| `probe_local_qwen` | 1338–1356 | **Keep** (~6 L) | Thin call-through to `atyrode runtime status local-qwen --json` for out-of-store model state (optional/non-gating). |
| `osquery_daemon_state` | 1361–1408 | **Keep** (~20 L) | Live `osqueryd.service` / `system/org.nixos.osqueryd` state. |
| `osquery_enrollment_secret_state` | 1410–1426 | **Keep** (~12 L) | Metadata-only `stat -L -c '%F'` check on `/run/secrets/vars/fleet-osquery*/enroll-secret`; preserves `permission-unknown` vs `missing`. |
| `doctor_osquery_surface` | 1428–1485 | **Keep** (~15 L) | Combines daemon + enrollment secret check; ideal place to add a bounded live Fleet server reachability probe. |
| `memory_guard_swap` | 1503–1510 | **Delete** | Telemetry helper for `doctor_memory_guard_surface`. |
| `memory_guard_scope` | 1515–1528 | **Delete** | Same. |
| `memory_guard_stops` | 1530–1546 | **Delete** | Same. |
| `doctor_memory_guard_surface` | 1548–1603 | **Delete** | 101 L total of host-specific `earlyoom` journal telemetry; move active alerting to [`modules/nixos/operator-alerts.nix`](../../modules/nixos/operator-alerts.nix) or check ad hoc via `journalctl`. |
| `doctor_nixpkgs_surface` | 1605–1626 | **Delete** | Duplicates `atyrode changelog` ([`pkgs/atyrode/lib/changelog.sh`](../../pkgs/atyrode/lib/changelog.sh)) and its hourly shell notice. |
| `doctor_provisioning` | 1631–1659 | **Delete** | Family wrapper tied to `fleet/provisioning.json`; replaced by the single flat runtime `doctor` output. |
| `doctor_family_json` | 1664–1672 | **Delete** | Aggregates five separate families; unnecessary with one flat check list. |
| `doctor_worse_status` | 1677–1685 | **Delete** | Same; replaced by direct exit-code selection (65 identity mismatch, 69 findings, 0 ready). |
| `doctor_all` | 1693–1753 | **Keep** (rewrite, ~30 L) | Single runtime `doctor` entrypoint adding live **operator age key presence/mode** (`~/.config/sops/age/keys.txt`, mode `0600`, recipient line present), **machine age key presence** (`/var/lib/sops-nix/key.txt` metadata probe preserving `permission-unknown`), and **Clever Cloud auth** (`timeout 15s clever profile`, shared with `context.sh`) alongside the kept checks above. |

### `pkgs/atyrode/lib/git.sh` (396 L, 14 functions)

| Function | Lines | Action | Rationale / target owner |
| --- | --- | --- | --- |
| `actual_system` | 8–20 | **Relocate** | Move to [`pkgs/atyrode/lib/hosts.sh`](../../pkgs/atyrode/lib/hosts.sh); called by `apply.sh`, `core.sh`, `hosts.sh`. |
| `actual_user` | 22–28 | **Relocate** | Move to [`pkgs/atyrode/lib/hosts.sh`](../../pkgs/atyrode/lib/hosts.sh); called by `apply.sh`, `clean.sh`, `disruption.sh`, `hosts.sh`, `maintenance.sh`. |
| `actual_home` | 30–36 | **Relocate** | Move to [`pkgs/atyrode/lib/hosts.sh`](../../pkgs/atyrode/lib/hosts.sh); called by `hosts.sh`. |
| `actual_hostname` | 38–44 | **Relocate** | Move to [`pkgs/atyrode/lib/hosts.sh`](../../pkgs/atyrode/lib/hosts.sh); called by `apply.sh`, `hosts.sh`. |
| `check_row` | 49–71 | **Keep** (~15 L) | Small JSON row formatter used by the slim runtime `doctor --json` output. |
| `git_check_add` | 75–77 | **Delete** | Accumulator solely for retired `doctor_git`. |
| `git_helper_is_store` | 79–83 | **Promote** | Move plaintext `credential.helper=store` guard into `checks/fleet/system-boundary.nix`. |
| `git_helper_is_gh` | 85–88 | **Delete** | HM declares `programs.gh.gitCredentialHelper.enable = true`. |
| `git_helper_is_secure` | 90–97 | **Delete** | Only served retired `remote-protocol` / `gh-credential-helper` checks. |
| `git_forge_url_kind` | 99–135 | **Delete** | Per-cwd remote URL classifier; HM `pushInsteadOf` already covers HTTPS pushes to GitHub/GitLab. |
| `git_ssh_identity_selection` | 148–173 | **Delete** | HM writes `core.sshCommand` deterministically ([`modules/home/git/default.nix`](../../modules/home/git/default.nix), L89–91). |
| `git_github_ssh_relevant` | 180–194 | **Delete** | Gating helper for retired cwd-based remote checks; `--online` directly queries `user/keys`. |
| `git_github_registered_keys` | 198–213 | **Keep** (~15 L) | Optional `--online` check verifying GitHub knows the machine's placed SSH auth key (catches signing-only or unregistered keys). |
| `doctor_git_authentication` | 223–396 | **Split** | **Delete** static `core.sshCommand` and signing-vs-auth config parsing (declared in Nix). **Keep** ~20 L live check: placed `auth-key` exists, mode `0600`, readable, valid private key, plus optional `--online` `git_github_registered_keys` call. |

**Resulting `doctor` footprint:** ~200–220 lines covering host identity, live `gh` and Clever Cloud auth, operator & machine age key presence/mode, placed Git signing/auth key checks (+ optional `--online` registration), `declared-inputs`, `omp-session-archive`, `omp-auth-broker` status, `nix-daemon` / Docker socket reachability, `osquery` + Fleet reachability, stray plaintext `.git-credentials`, and `local-qwen` status pass-through.

Note: `portable_system_owner` in [`pkgs/atyrode/lib/hosts.sh`](../../pkgs/atyrode/lib/hosts.sh) (L137–145) becomes dead once `doctor.sh` is slimmed and can be removed in the same PR.

## Replacement plan: 865 L of ceremonies

### 1. `pkgs/atyrode/lib/provisioning.sh` (484 L)

| Piece | Lines | Replacement |
| --- | --- | --- |
| Surface policy & decline ledger (`provisioning_policy_field`, `provisioning_ledger`, `provisioning_declined`, `provisioning_record_decline`, `provisioning_clear_decline`, `provisioning_check_add`, `provisioning_unconfigured`, `collect_provisioning_checks`) | 36–180 | **Delete.** Only `local-qwen` has `declinable: true` in [`fleet/provisioning.json`](../../fleet/provisioning.json). Move optional model-runtime opt-in/decline state (if still wanted) directly into `atyrode runtime`. |
| `probe_machine_key` | 132–162 | **Fold** (~10 L) into slim runtime `doctor` (metadata-only check on `/var/lib/sops-nix/key.txt`, preserving `permission-unknown` vs `missing` and checking `sops/secrets/<host>-age.key` in packaged source). |
| `run_self_visible`, `provision_now`, `review_provisioning`, `report_degraded_surface`, `review_incomplete_surface`, `provisioning_run` | 194–373 | **Delete.** `atyrode apply` stops prompting for interactive provisioning ceremonies and instead prints a short summary of missing runtime prerequisites (age keys, `clan vars generate <host>`, `gh auth login`, `clever login`). |
| `provision_machine_key`, `cmd_provision` | 381–400, 465–484 | **Replace with standard `clan vars generate`.** On macOS: `clan vars generate <host> --flake <repo>`. On Linux (where `age-plugin-se` is not installed): `nix shell --inputs-from <repo> nixpkgs#age-plugin-se -c clan vars generate <host> --flake <repo>`. Document both in [`docs/secrets.md`](../secrets.md). Review and push the commit Clan makes. |
| `clever_program`, `clever_logged_out` | 212–230 | **Relocate** (~15 L) to [`pkgs/atyrode/lib/context.sh`](../../pkgs/atyrode/lib/context.sh), its only consumer outside `provisioning.sh` (also called by slim `doctor` for Clever auth). |
| `cmd_archive` | 402–421 | **Relocate** (~20 L) to [`pkgs/atyrode/lib/core.sh`](../../pkgs/atyrode/lib/core.sh) or a tiny `archive.sh`; `atyrode archive push` is an operational command, not a provisioning ceremony. |
| `archive_arm_timer`, `archive_converge_timer` | 433–459 | **Relocate** (~25 L) to [`pkgs/atyrode/lib/apply.sh`](../../pkgs/atyrode/lib/apply.sh) (only caller: `apply.sh:1086`). Required because systemd evaluates `ConditionPathExists` only when the timer starts, not when `sops-nix` creates `restic.env`. |

### 2. `pkgs/atyrode/lib/operator.sh` (214 L)

Replace `atyrode operator init` and `atyrode operator show` with standard `age`/`age-plugin-se` and `clan secrets` commands documented in [`docs/secrets.md`](../secrets.md):

1. **Mint the device key (once per fixed host, never copied):**
   - macOS (Secure Enclave):
     ```sh
     install -d -m 700 ~/.config/sops/age
     (umask 077 && age-plugin-se keygen --access-control=any-biometry-or-passcode -o ~/.config/sops/age/keys.txt)
     ```
   - Linux (plain age file):
     ```sh
     install -d -m 700 ~/.config/sops/age
     (umask 077 && age-keygen -o ~/.config/sops/age/keys.txt)
     ```
2. **Read the public recipient (never print the identity line):**
   ```sh
   sed -n 's/^# public key: //p' ~/.config/sops/age/keys.txt
   ```
3. **Register and join `admins` in a checkout (re-encrypts existing values automatically):**
   - macOS:
     ```sh
     clan secrets users add "alex-<host>" "age1..."
     clan secrets groups add-user admins "alex-<host>"
     ```
   - Linux (wrap with `age-plugin-se` because `alex-macbook` is a Secure Enclave recipient):
     ```sh
     nix shell --inputs-from . nixpkgs#age-plugin-se -c clan secrets users add "alex-<host>" "age1..."
     nix shell --inputs-from . nixpkgs#age-plugin-se -c clan secrets groups add-user admins "alex-<host>"
     ```
4. **Revoke a lost device:** `clan secrets users remove "alex-<host>"` (wrapped in `nix shell` on Linux).
5. **Inspect/rotate an existing secret manually:** `clan vars get <host> <gen>/<file>`, `clan vars set <host> <gen>/<file>` (stdin), or `sops` with `SOPS_AGE_KEY_FILE=~/.config/sops/age/keys.txt` (already exported by [`modules/home/profiles/security.nix`](../../modules/home/profiles/security.nix), L48, and keep the 1-line `SOPS_AGE_KEY_FILE` fallback in [`pkgs/atyrode/atyrode`](../../pkgs/atyrode/atyrode), L301).

Slim `doctor` checks the read-only invariant (keys file exists, mode `0600`, valid `# public key: age1...` line, registered in `sops/users/alex-<host>/key.json` and `sops/groups/admins/users/alex-<host>`).

### 3. `pkgs/atyrode/lib/authbroker.sh` (167 L)

Be explicit about what Clan/sops **does** and **does not** already own:

- **Already declarative (delete wrapper logic):**
  - The broker bearer token (`omp-auth-broker/token`) is already generated and rotated by `clan.core.vars.generators.omp-auth-broker` ([`modules/shared/omp-auth-broker.nix`](../../modules/shared/omp-auth-broker.nix)). Rotate with `clan vars generate --regenerate` (wrapped with `age-plugin-se` on Linux) + `atyrode apply` on all fleet hosts.
  - Broker role (`serve` / `tunnel` / `none`) and host are already declared in [`fleet/auth-broker.json`](../../fleet/auth-broker.json).
- **`auth_broker_status` (L76–99) and `auth_broker_service_state` (L57–74):** Fold into the slim runtime `doctor` (checks `~/.omp/auth-broker.token` symlink and user unit state) or query directly via `systemctl --user status atyrode-omp-auth-brokers.service` / `launchctl print`.
- **`auth_broker_add_api_key` (L101–152) — explicit design boundary:** This command uploads a *dynamic runtime credential* over loopback HTTP (`POST http://127.0.0.1:46171/v1/credential`) to the running broker; it is **not** stored in `vars/`. Two concrete options exist:
  1. **Preferred long-term:** move provider API keys to prompted `clan.core.vars.generators` secrets (or `sops`-encrypted secrets placed under `/run/secrets/vars/`), so the broker reads them declaratively and no upload ceremony exists at all.
  2. **Interim fallback:** if the broker requires live HTTP push, keep a minimal ~40 L secret-safe helper (mode-600 tmpfs `curl --config` + `--data-binary @payload`, never placing tokens or keys in argv/logs) until option 1 or an upstream `omp` CLI command lands. Do not ask operators to hand-type bearer-authenticated `curl` commands.

### Standard-workflow quick reference

| Operation | Today | After ADR 0012 |
| --- | --- | --- |
| Enroll operator device | `atyrode operator init` | `age-plugin-se keygen` (macOS) / `age-keygen` (Linux) + `clan secrets users add` + `clan secrets groups add-user admins` |
| Show operator recipient | `atyrode operator show` | `sed -n 's/^# public key: //p' ~/.config/sops/age/keys.txt` |
| Mint machine key & vars | `atyrode provision machine-key --repo PATH` | `clan vars generate <host> --flake <repo>` (via `nix shell --inputs-from <repo> nixpkgs#age-plugin-se -c` on Linux) |
| Rotate broker bearer token | (already Clan) | `clan vars generate --regenerate` + `atyrode apply` |
| Check static host/Git invariants | `atyrode doctor system` / `atyrode doctor git` | `nix flake check` (`system-boundary`, `git-identity`, NixOS/Darwin assertions) |
| Check live machine readiness | 5-family `atyrode doctor` (1,753 L + 396 L) | Single ~200 L runtime `atyrode doctor` (`--json` / `--online`) |
| Check pre-Nix macOS `/etc` residue | `atyrode doctor system` (`probe_bootstrap_residue`) | `bootstrap/install.sh plan` |
| Check nixpkgs age drift | `atyrode doctor provisioning` (`nixpkgs-drift`) | `atyrode changelog` |

## Phased migration PR plan (post Wave 1–3 merge)

All phases below target `main` **after** the current Wave 1–3 PRs affecting `pkgs/atyrode/`, `checks/fleet/system-boundary.nix`, `checks/atyrode/`, and docs have merged so diffs stay disjoint and reversible.

1. **Phase 1 — Promote static assertions (no CLI removals yet).**
   - Extend [`checks/fleet/system-boundary.nix`](../../checks/fleet/system-boundary.nix) with NixOS assertions covering `nixosConfigs` (login shell, `nix.settings` exact lists honoring `host.nixTrustedUsers`, `programs.gh.gitCredentialHelper.enable`, no `credential.helper=store`, rootless Docker + no `docker` group on `dev-01`/`ci-*` with the explicit `wsl` CUDA/CDI exception).
   - Add NixOS udev rule assertion if/when a Linux host selects `mobile`.
   - Zero behavior change for `atyrode` callers; establishes build-time coverage before deleting runtime probes.
2. **Phase 2 — Relocate shared non-doctor helpers.**
   - Move `actual_system`, `actual_user`, `actual_home`, `actual_hostname` from `git.sh` → `hosts.sh`.
   - Move `clever_program` / `clever_logged_out` from `provisioning.sh` → `context.sh`.
   - Move `cmd_archive` → `core.sh` (or `archive.sh`) and `archive_arm_timer` / `archive_converge_timer` → `apply.sh`.
   - Keep `SOPS_AGE_KEY_FILE` default in `pkgs/atyrode/atyrode` without sourcing `operator.sh`.
   - Decouple `converge_login_shell` in `apply.sh` from `doctor_system` (inline ~10 L `getent passwd` probe for portable HM hosts only).
   - Update only affected unit/integration tests; no user-facing verb removal yet.
3. **Phase 3 — Slim `doctor.sh` + `git.sh` to ~200 L runtime-only `doctor`.**
   - Replace the 5-family `doctor` implementation with the single flat runtime `doctor` keeping `doctor host --json` intact for `windows.sh` and `fleet apply`.
   - Remove retired fixtures from `checks/atyrode/atyrode-apply.nix`, `atyrode-credentials.nix`, and `atyrode-generations.nix`; add focused tests for every kept runtime probe (including `permission-unknown` vs `missing` on root secrets).
   - Delete `fleet/system-boundary.json` consumers that no longer exist at runtime (keep the file only if `modules/shared/binary-caches.nix` and `checks/fleet/system-boundary.nix` still read it, or inline into Nix later).
   - Update [`bootstrap/install.sh`](../../bootstrap/install.sh) only if exit-code contract changes (keep `0` / `65` / `69` so bootstrap stays compatible).
   - Optionally route `earlyoom` kill-burst alerts through [`modules/nixos/operator-alerts.nix`](../../modules/nixos/operator-alerts.nix).
4. **Phase 4 — Retire `operator.sh` and `provisioning.sh` ceremonies.**
   - Remove `atyrode operator show|init`, `atyrode provision machine-key`, `review_provisioning`, and `fleet/provisioning.json` (moving optional `local-qwen` decline/status tracking into `atyrode runtime` if still needed).
   - Update [`docs/secrets.md`](../secrets.md), [`docs/atyrode.md`](../atyrode.md), and `docs/day-to-day.md` with the exact copy-ready macOS and Linux (`nix shell ... age-plugin-se`) commands.
   - Update `checks/atyrode/atyrode-apply.nix` and `bootstrap/install.sh` hints.
5. **Phase 5 — Retire `authbroker.sh` wrapper (conditional on broker API-key decision).**
   - Fold `auth_broker_status` into slim `doctor`.
   - Either migrate provider API keys to prompted `clan vars` / `sops` secrets and delete `authbroker.sh` entirely, or retain a standalone ~40 L secret-safe upload helper until upstream `omp` owns it.

Each phase ships as a single reviewable PR with targeted `checks/` green and requires no machine downtime or secret re-encryption.

## Consequences

- **Positive:** Deletes roughly **2,500+ lines** of custom Bash and fixture plumbing (3,014 L → ~200–260 L including relocated helpers), removes duplicate truth between Nix modules and shell diagnostics, surfaces the `wsl` rootful-Docker exception explicitly in evaluated policy, and makes secret/key ceremonies use unmodified upstream Clan/sops commands that match external documentation.
- **Negative / tradeoffs:**
  - Out-of-band Homebrew cask drift on macOS is caught on the next `atyrode apply` (or manual `brew bundle check`) rather than continuously by `doctor`.
  - Pre-Nix macOS `/etc` residue is diagnosed only by `bootstrap/install.sh plan`, not by steady-state `doctor`.
  - Operators enrolling a Linux device must wrap `clan` writes in `nix shell --inputs-from <repo> nixpkgs#age-plugin-se -c` until `age-plugin-se`'s Linux closure shrinks or Clan invokes it directly; docs must make that command impossible to miss.
  - `auth_broker_add_api_key` cannot be deleted outright until provider API keys move to declarative secrets or an upstream `omp` command.
- **Unchanged boundaries:** `atyrode apply` mutation safety (`fleet/service-protection.json`), `doctor host --json` identity verification, `sops-nix` secret placement under `/run/secrets/vars/`, `permission-unknown` vs `missing` semantics, and the rule that public artifacts carry no secrets or production facts.
