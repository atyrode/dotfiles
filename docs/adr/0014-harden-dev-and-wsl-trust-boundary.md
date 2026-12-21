# ADR 0014: Harden the `dev-01` and `wsl` trust boundary

- Status: Proposed
- Date: 2026-12-21
- Related: [0004](0004-agent-trust-tiers.md) (superseded), [0008](0008-fleet-shape-and-substrate.md), [0009](0009-plain-omp-only.md), [agent-security.md](../agent-security.md), [system-boundary.md](../system-boundary.md), [hosts.md](../hosts.md)

This record is a proposal only. Merging it changes no Nix module, secret, SSH
key, CI check, or machine. Every implementation step below requires its own
pull request, review, and authorized activation.

## Context

Coding agents on `dev-01` and `wsl` run as the operator account (`alex`) using
plain `omp` ([ADR 0009](0009-plain-omp-only.md), which superseded
[ADR 0004](0004-agent-trust-tiers.md)'s retired `ompu` launcher). Local isolation
mechanisms across this repository — dedicated broker accounts, `sops`-encrypted
vars, mode-0600 credentials, and non-root CI or preview accounts — assume that
untrusted or agent-driven processes do not possess host root privilege or
standing cross-host credentials. Today, that assumption does not hold.

### Current trust model (observed in source and evaluation)

| Surface | Observed configuration | Authority granted to processes running as `alex` |
| --- | --- | --- |
| `dev-01` and `ci-01..03` sudo | `modules/nixos/vps.nix:180,194` puts `alex` in `wheel` and sets `security.sudo.wheelNeedsPassword = false`. | Unrestricted passwordless `root` on every NixOS VPS host. |
| `dev-01` and `ci-01..03` passwords | `modules/nixos/vps.nix:175,178,181` sets `users.mutableUsers = false`, `root.hashedPassword = "!"`, and `users.users.${username}.hashedPassword = "!"`. SSH sets `PasswordAuthentication = false`, `KbdInteractiveAuthentication = false`, and `PermitRootLogin = "no"` (`vps.nix:165-168`). | No interactive password authentication exists for either `alex` or `root`. |
| `dev-01` and `ci-01..03` Nix daemon | `modules/nixos/vps.nix:246` forces `nix.settings.trusted-users = lib.mkForce host.nixTrustedUsers`; `fleet/hosts.nix:48-51,69-72,88-91,116-119` declares `["root" "alex"]` for `dev-01` and `ci-01..03`. `lib/targets.nix:112-114` requires only `"root"` to be present. | Root-equivalent Nix daemon access (arbitrary unsigned store paths, cache/sandbox overrides). |
| `dev-01` and `ci-01..03` remote activation | `modules/nixos/vps.nix:125` sets `clan.core.networking.targetHost = "${username}@${config.networking.fqdn}"`. `pkgs/atyrode/lib/fleet.sh:241-242` runs `nix copy --to "ssh-ng://$target" --no-check-sigs`, and lines `254-296` preview, upload secrets, and activate over SSH as `alex`. | Remote activation depends on `alex` having both `trusted-users` (unsigned closure copy) and passwordless `sudo`. |
| `dev-01` to `ci-01..03` SSH fan-out | `modules/nixos/vps.nix:33-39,184` renders all keys in `modules/home/ssh/fleet-keys` — including `dev-01-device` — onto every `vps.nix` host. | Any process on `dev-01` holding `alex`'s SSH access can log in as `alex` on `ci-01..03`, bypassing the separation in `lib/configurations.nix:39-42,288` that omits operator secrets from CI hosts. |
| `wsl` sudo, Nix daemon, Docker, interop | `modules/nixos/wsl.nix:57-64` enables Windows interop (`wsl.interop.register`, `includePath`, `wslConf.interop.enabled`, `appendWindowsPath`). Lines `95-98,122` enable rootful Docker and put `alex` in the `docker` group. Evaluated config has `wheelNeedsPassword = false`, `hashedPassword = null`, and `trusted-users = ["root" "alex"]` (inherited from NixOS-WSL defaults; noted in `modules/nixos/atyrode-ci-wsl.nix:82-84`). `clan.core.networking.targetHost` is `null` (`wsl.nix:118`). | Passwordless `root` inside WSL, root-equivalent `docker` group, root-equivalent Nix daemon trust, and direct execution/filesystem reach into the Windows user account via `cmd.exe`/`powershell.exe` and `/mnt/c`. |
| `dev-01` to `wsl` agent SSH key | `modules/nixos/myparcelle-ci-wsl.nix:23-29,1015-1019` authorizes `dev-01-wsl-agent-admin` (`~/.ssh/wsl-agent-admin` on `dev-01`, mode `0600`, no passphrase) for `alex` on `wsl` with `restrict,from="${controllerAddress}/128",expiry-time="20270114"` and **no `command=` restriction**. `sshd` binds `[${overlay.address}]:22` behind `wsl-ci-toggle-ingress` (`myparcelle-ci-wsl.nix:36-46,1033-1063,1093-1101`). | Every agent session running as `alex` on `dev-01` holds standing, non-interactive `root` on `wsl` and login-equivalent access to the operator's Windows account until expiry (see [hosts.md](../hosts.md#wsl-agent-access)). |

### Why this defeats local UID, sops, and broker boundaries

Because plain `omp` runs with the full operating-system authority of `alex`
([agent-security.md](../agent-security.md)), the controls below provide
attribution and protection against accidental misuse, not containment:

1. **GitHub App broker and reviewer separation (`modules/nixos/github-agent-broker.nix`).**
   The broker runs as `gh-broker` with mode-`0400` private keys
   (`github-agent-broker.nix:49,100-105`), and the optional reviewer route
   restricts its socket to `myparcelle-reviewer` with a single-command sudo rule
   (`github-agent-broker.nix:25-37,274-279,317-333,449-450`). As that module
   itself states (`lines 32-35`), passwordless `sudo` lets any process running
   as `alex` read `/run/secrets/vars/github-agent-app/private-key` (and every
   other secret under `/run/secrets/vars/`, including backup, DNS, and
   registrar keys) or act as `myparcelle-reviewer`.
2. **Fleet `sops` admin audience (`sops/groups/admins/users/`).**
   `sops/groups/admins/users/` registers `alex-dev-01`, `alex-macbook`,
   `alex-wsl`, and `alex-recovery` ([ADR 0008](0008-fleet-shape-and-substrate.md),
   decision 6: Linux device keys are plain age files). Any process running as
   `alex` that can read the device's age identity (directly or via passwordless
   `sudo`) can decrypt every clan var and secret encrypted to `admins` across
   the entire fleet, not just `dev-01`'s own runtime values.
3. **Separate service accounts (`modules/nixos/myparcelle-dev-account.nix`).**
   `myparcelle-dev` correctly refuses `wheel` and `trusted-users`
   (`myparcelle-dev-account.nix:125-134`) so unattended `main` rebuilds cannot
   reach root. The inverse is currently unprotected: processes running as `alex`
   can escalate via `sudo` to modify or impersonate `myparcelle-dev`,
   `myparcelle-ci`, or `tern-workspace`.
4. **Cross-host containment (`wsl` and `ci-01..03`).**
   On `dev-01`, an agent session inherits both `~/.ssh/wsl-agent-admin`
   (unrestricted `alex` -> `sudo` -> Windows interop on `wsl`) and the
   `dev-01-device` SSH key (unrestricted `alex` -> `sudo` on `ci-01..03`). A
   single compromised agent turn on `dev-01` therefore spans the development
   VPS, all three CI hosts, the WSL guest, and the operator's Windows account.
5. **Existing test assertions lock in `wsl`'s passwordless `sudo`.**
   `checks/fleet/osquery.nix:114-116` explicitly asserts
   `!nixosConfigs.wsl.config.security.sudo.wheelNeedsPassword` (for `sudo -n`
   secret placement during supervised apply), and `checks/fleet/windows.nix:89-100`
   asserts that `wsl`'s `agentPublicKey` carries no `command=` restriction and
   that `alex` retains `wheel` with `wheelNeedsPassword = false`. Any WSL
   hardening must update those checks alongside the behavior they enforce.

### Critical lockout hazard

`modules/nixos/vps.nix:181` sets `users.users.${username}.hashedPassword = "!"`
(and line `178` sets `root.hashedPassword = "!"`, line `175` sets
`users.mutableUsers = false`). SSH password login, keyboard-interactive login,
and root login are all disabled (`vps.nix:165-168`).

**Removing `security.sudo.wheelNeedsPassword = false` (`vps.nix:194`) without
first deploying and verifying an alternative `sudo` authentication mechanism
causes:**

1. **Immediate total lockout of `sudo` on `dev-01` and `ci-01..03`.** PAM rejects
   the locked `"!"` hash, no `root` password exists, and no `root` SSH login
   exists. Ordinary administration — including `/etc/myparcelle-ci/drain`
   (`docs/hosts.md:580-582`) — becomes impossible without out-of-band console
   or rescue-boot recovery.
2. **Immediate breakage of `clan` and `atyrode fleet apply`.**
   `clan.core.networking.targetHost` is `"${username}@${config.networking.fqdn}"`
   (`vps.nix:125`), and `pkgs/atyrode/lib/fleet.sh:254-296` invokes remote
   preview, secret upload, and activation over non-interactive SSH as `alex`
   escalating through `sudo`.
3. **A parallel hazard on `wsl`.** Evaluated `wsl` config has
   `hashedPassword = null` and `wheelNeedsPassword = false`. Turning
   `wheelNeedsPassword` back on without either setting a password or relying on
   `wsl.exe -u root` breaks normal-session `sudo` and breaks the Windows phase
   of `atyrode apply wsl` asserted by `checks/fleet/osquery.nix:114-116`.

## Decision

Proposed direction (pending operator ratification before any code change):
restore real privilege separation between **coding agents**, **interactive
operator administration**, and **automated fleet deployment**, without ever
removing `wheelNeedsPassword = false` before its replacement is live and
verified.

The decision has three independent axes. Evaluating them separately keeps each
step small, reversible, and safe against lockout.

### Axis A: Interactive `sudo` and remote fleet activation

| Option | Mechanism | Lockout risk | Tradeoffs |
| --- | --- | --- | --- |
| **A1. Dedicated deploy account + interactive auth** *(recommended)* | Add a separate deploy account (e.g., `fleet-deploy`) for `clan.core.networking.targetHost` and `atyrode fleet apply` with its own key never stored on `dev-01`'s agent-accessible `~/.ssh`. Pair with A2 or A3 for interactive `alex` `sudo`. | Low if deployed while `wheelNeedsPassword = false` remains active, verified first, then switched on a canary host. | Preserves unattended `atyrode fleet apply` and CI drains without granting coding agents `alex`'s `sudo`. Adds one account and key lifecycle to maintain. |
| **A2. `sops`-managed `hashedPasswordFile` for `alex`** | Replace `hashedPassword = "!"` with `users.users.${username}.hashedPasswordFile` sourced from a root-only file (`neededForUsers = true` if using `sops-nix`). Keep a high-entropy passphrase hashed with yescrypt/argon2id. | Low once `test -s` and live `sudo -k` prompt are verified before removing `wheelNeedsPassword = false`. | Simple and works over headless SSH and out-of-band consoles. **Caveat:** encrypting the hash to `admins` still exposes the hash (for offline cracking) to any agent that can read `alex-dev-01`'s age key; keep the passphrase high-entropy or encrypt outside the `dev-01` age audience. Breaks non-interactive `atyrode fleet apply` unless paired with A1. |
| **A3. `pam_ssh_agent_auth` or FIDO2 (`pam_u2f`)** | Authenticate interactive `sudo` via SSH agent signature (e.g., hardware-backed Mac key) or physical FIDO2 token. | Medium-high if used alone: agent-forwarding drops or missing tokens lock out remote VPS `sudo`. | Strongest resistance to static-password theft. Requires pairing with A2 (or verified out-of-band console recovery) on remote VPS hosts, and SSH agent forwarding carries its own session-hijacking risk if enabled broadly. |

Note: `modules/shared/omp-auth-broker.nix:11-16,35` opens an SSH local-forward
as `<broker.username>@<broker.hostname>.<domain>` (`alex@dev-01`). It needs SSH
login only, not `sudo` or `trusted-users`, so Axis A and Axis B leave it intact.

### Axis B: Removing `alex` from `nix.settings.trusted-users`

Impact of removing `alex` from `fleet/hosts.nix:48-119`:

- `lib/targets.nix:112-114` already permits `nixTrustedUsers = [ "root" ]` (it
  checks only that `"root"` is present).
- `pkgs/atyrode/lib/doctor.sh:668-710` compares running `trusted-users` against
  `host.nixTrustedUsers`, so updating `fleet/hosts.nix` keeps `doctor` aligned.
- **`pkgs/atyrode/lib/fleet.sh:234-246` breaks** if the SSH user running
  `nix copy --to "ssh-ng://$target" --no-check-sigs "$closure"` is no longer a
  trusted user. Unsigned locally built closures are rejected by the target Nix
  daemon.
- On `dev-01` and `ci-01..03`, removing `alex` from `trusted-users` closes a
  root-equivalence path **only after** `alex` also loses passwordless `sudo`.

| Option | Mechanism | Tradeoffs |
| --- | --- | --- |
| **B1. Move trust to `[ "root" "<deploy-user>" ]`** *(recommended with A1)* | Replace `"alex"` with the dedicated deploy account in `fleet/hosts.nix` and `vps.nix:246`. | Minimal change to `atyrode fleet apply` and preserves the single-entry official cache policy (`docs/system-boundary.md:521-524`). |
| **B2. `[ "root" ]` only + signed closures** | Trust only `root`; sign closures with a fleet signing key added to `nix.settings.trusted-public-keys` (or build on the target host). | Tightest daemon boundary (even the deploy SSH user cannot upload unsigned paths). Requires changing `modules/shared/binary-caches.nix` and `fleet/system-boundary.json`, managing a signing key, and either running a binary cache or building closures on target hosts (undesirable on CI hosts). |

### Axis C: Retiring `~/.ssh/wsl-agent-admin` and separating the agent UID

| Option | Mechanism | Tradeoffs |
| --- | --- | --- |
| **C1. Retire `~/.ssh/wsl-agent-admin` for forced-command keys** *(recommended)* | Delete `agentPublicKey` from `modules/nixos/myparcelle-ci-wsl.nix:23-29,1015-1019` and remove `~/.ssh/wsl-agent-admin` from `dev-01`. Follow `modules/home/ssh/deploy-keys` (`vps.nix:41-64`) and `wsl-ci-toggle` (`myparcelle-ci-wsl.nix:1020-1031`): narrow forced commands on a non-`wheel`, non-`docker` system account (e.g., read-only `status`, bounded `journalctl`, `wg show` without `showconf`). | Immediately eliminates standing root + Windows interop from `dev-01`. Rare root/Windows repairs (including `ip netns exec`, `systemctl edit`, and `ci-burst attest`, which `docs/hosts.md:1862-1866` notes cannot be safely allowlisted in `sudoers`) return to the operator's local WSL console. |
| **C2. Run coding agents under a separate unprivileged user** *(recommended alongside C1)* | Follow the `myparcelle-dev` precedent (`modules/nixos/myparcelle-dev-account.nix:125-160`): create an agent user with no `wheel`, no `docker`, not in `trusted-users`, and no read access to `alex`'s `~/.ssh`, `sops` age key, or `~/.config`. Agents reach GitHub solely through `github-agent-broker` sockets owned by that user. | Strongest defense-in-depth on both `dev-01` and `wsl`: restores real kernel UID boundaries for `github-agent-broker`, `myparcelle-reviewer`, `sops` admin keys, and SSH keys even while `alex` keeps convenient operator workflows. **Cost:** migrating checkouts, OMP/Codex state, git identity, and session habits. On `wsl`, a separate UID still shares the WSL2 utility VM/kernel unless interop/automount are also restricted (`modules/nixos/atyrode-ci-wsl.nix:9-12`). |
| **C3. Short-lived / manual forwarding instead of standing key** | Replace the passphrase-less on-disk `~/.ssh/wsl-agent-admin` with manual per-session opt-in agent forwarding or short-lived SSH certificates minted for a specific recovery task. | Keeps remote root recovery possible when needed without a 30-day standing key on disk. Adds ceremony and still grants full Windows interop during an active session. |

**Cross-host SSH cleanup (companion to Axis C):** Remove `dev-01-device` from
`ci-01..03`'s authorized keys (or split `modules/home/ssh/fleet-keys` into
operator-device keys vs. host-class keys) so `dev-01` cannot pivot directly
into the CI hosts as `alex`.

### Recommended combined shape

Adopt **C1 + C2** first to remove the widest standing blast radius (no
`wsl-agent-admin` unrestricted login, separate unprivileged coding-agent UID on
`dev-01`), scope `dev-01-device` off `ci-01..03`, then adopt **A1 (+ A2 hash
break-glass) + B1** on `vps.nix` hosts starting with `ci-03` as canary. Treat
`wsl`'s `wheelNeedsPassword = false` and `docker` group separately because of
its Windows interop, `osquery`, and rootful CUDA Docker constraints
(`modules/nixos/wsl.nix:92-98`, `checks/fleet/osquery.nix:114-116`).

## Phased rollout, verification, and recovery

No phase below removes `wheelNeedsPassword = false` before its replacement is
deployed and verified in a live session.

### Phase 0: Preconditions and operator decisions

1. Ratify choices for Axis A (`A1`/`A2`/`A3`), Axis B (`B1`/`B2`), Axis C
   (`C1`/`C2`/`C3`), and `dev-01-device` scoping on `ci-01..03`.
2. Confirm out-of-band console / rescue-boot access works for `dev-01`, `ci-01`,
   `ci-02`, and `ci-03`, and confirm local `wsl.exe -u root` access on the
   Windows workstation.
3. Confirm every CI host and `dev-01` has a clean rollback target (GRUB keeps
   10 generations per `modules/nixos/vps.nix:227`).

### Phase 1: Cut cross-host agent keys and pilot unprivileged agent UID

1. Remove `agentPublicKey` from `modules/nixos/myparcelle-ci-wsl.nix`, replace
   with any needed read-only forced-command account, update
   `checks/fleet/windows.nix:89-100`, and delete `~/.ssh/wsl-agent-admin` on
   `dev-01` after applying `wsl`.
2. Split `dev-01-device` out of `ci-01..03`'s `authorized_keys` (keeping
   `alex-windows` and `alex-macbook-air` for operator access). Verify `ssh
   ci-01` fails from `dev-01` as `alex` and succeeds from operator devices.
3. Pilot a dedicated unprivileged coding-agent account on `dev-01` (no `wheel`,
   no `docker`, not in `trusted-users`, scoped `github-agent-broker` socket).

### Phase 2: Add non-locking auth **while keeping `wheelNeedsPassword = false`**

1. Deploy the chosen Axis A mechanism (`hashedPasswordFile` with
   `neededForUsers = true` if using A2, and/or the dedicated `fleet-deploy`
   account for A1, and/or `pam_ssh_agent_auth` / `pam_u2f` for A3) **without**
   changing `security.sudo.wheelNeedsPassword`.
2. Verification gate on every target host before Phase 3:
   - Open and keep an idle `sudo -i` root shell throughout the switch.
   - Verify password file presence/non-emptiness (if A2): `sudo test -s <path>`
     and verify `sudo getent shadow alex` no longer shows `!`.
   - Verify the replacement auth mechanism works from a **second, fresh SSH
     session** (e.g., `su -c true alex` to exercise PAM password auth while
     `wheelNeedsPassword = false` is still active, a `pam_u2f` test, or
     `ssh fleet-deploy@...` running `atyrode fleet plan` and dry-run preview).

### Phase 3: Drop `wheelNeedsPassword = false` (canary first)

1. Remove `security.sudo.wheelNeedsPassword = false` first on **`ci-03` only**
   (matching the repository's existing canary pattern in
   `lib/configurations.nix:259,274-286`), while keeping the live root shell
   from Phase 2 open.
2. Verify from a fresh SSH session on `ci-03`:
   - `sudo -n true` **fails** for `alex`.
   - Interactive `sudo -k true` **succeeds** using the new auth mechanism.
   - `atyrode fleet apply ci-03` (using `fleet-deploy`, if A1) succeeds.
   - `/etc/myparcelle-ci/drain status` succeeds via the operator auth path.
3. Roll out to `ci-01`, `ci-02`, and finally `dev-01`, repeating step 2 on each
   host before moving to the next.
4. Handle `wsl` in a separate PR that updates `checks/fleet/osquery.nix:114-116`
   and `checks/fleet/windows.nix:97` together with the WSL apply path.

### Phase 4: Remove `alex` from `nix.settings.trusted-users`

1. Update `fleet/hosts.nix:48-119` to replace `"alex"` with the deploy user
   (B1) or `["root"]` (B2, after signing/cache changes land).
2. Verify on `ci-03` first, then `ci-01`, `ci-02`, `dev-01`:
   - `nix config show trusted-users` matches `host.nixTrustedUsers` and excludes
     `alex`.
   - `atyrode doctor` reports Nix policy passing.
   - `atyrode fleet apply` completes closure copy and activation.
   - `nix copy --to ssh-ng://alex@... --no-check-sigs` with an unsigned path is
     rejected.

### Phase 5: Regression guards

1. Add NixOS boundary assertions in `checks/fleet/system-boundary.nix` enforcing
   the ratified invariants (`wheelNeedsPassword`, `trusted-users`, no
   unrestricted `agentPublicKey`, `dev-01-device` scoped off CI hosts).
2. Revisit `docs/hosts.md`, `docs/system-boundary.md`, and
   `modules/nixos/github-agent-broker.nix`'s accepted-risk comment once live
   activation is verified on every host.

### Recovery path

- **During switch:** keep an existing `sudo -i` root shell open before switching
  and restore the previous generation (`/nix/var/nix/profiles/system-<N>-link/bin/switch-to-configuration switch`)
  if a fresh SSH session fails auth.
- **After total `sudo` + SSH lockout on a VPS (`dev-01`, `ci-01..03`):** boot
  the previous GRUB generation via out-of-band console (`vps.nix:227` retains
  10 generations), or boot a rescue image, mount the root filesystem, and run
  `nixos-enter` to point `/nix/var/nix/profiles/system` back to the last
  working generation before rebooting.
- **On `wsl`:** open a Windows terminal and enter as root directly with
  `wsl.exe -u root` (`modules/nixos/atyrode-ci-wsl.nix:62-63`), then roll back
  the NixOS generation or restore config.

## Consequences

- **Positive:** Restores genuine kernel UID isolation for `github-agent-broker`,
  `myparcelle-reviewer`, `myparcelle-dev`, `sops` runtime secrets, and SSH
  keys. Removes standing cross-host root and Windows-interop reach from coding
  agents on `dev-01`. Eliminates the silent risk that a future refactor drops
  `wheelNeedsPassword = false` without handling `hashedPassword = "!"`.
- **Negative / Costs:** Adds a deploy account (or signing/cache infrastructure
  under B2), requires interactive auth for human `sudo`, removes agent
  self-service root recovery on `wsl`, and (under C2) introduces workflow
  migration for running coding agents outside `alex`.
- **Unresolved residual risks:** Even after Phases 1–4, human-run `alex`
  sessions with an unlocked `admins` age key still govern all fleet secrets
  (by design under [ADR 0008](0008-fleet-shape-and-substrate.md)); WSL2
  distributions continue to share a single utility VM/kernel; and rootful
  Docker for CUDA on `wsl` remains root-equivalent for any user in the `docker`
  group.
- **Not proof of implementation:** Until each phase's PR merges and is
  activated on the target machines, the current trust model documented above
  remains the live posture.
