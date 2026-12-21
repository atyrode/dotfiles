# ADR 0008: Fleet shape, substrate, and the road there

- Status: Accepted
- Date: 2026-09-01, accepted 2026-09-02, amended 2026-09-02 (clan, layout,
  one operator key per device), 2026-09-05 (flow), 2026-09-06 (front door),
  2026-12-02 (as-built status), 2026-12-21 (WSL agent SSH `#1160`, decision 10 status)
- Supersedes: [0005](0005-no-declarative-secret-manager.md) — its stated
  trigger ("a concrete secret must be delivered declaratively") has fired.

This record lives in a public repository, so it names roles and machines,
never providers, prices, addresses or keys. Every choice below is either
**decided** or explicitly **open**, and nothing marked open is built
until the operator closes it. The fleet stays usable at every step of the
roadmap; no step may leave a machine that cannot converge.

## As built (2026-12-02)

The decisions below are recorded as made. Where the table says a decision was
not built, was reversed, or is open, the table is current and the text below it
is history.

| Decision or step | Status | What the repository does |
| --- | --- | --- |
| Machines: `dev-01`, the Mac, WSL; the original VPS left; `tyrode-ci-01` deleted | Built, plus three CI machines (`ci-01`, amendment 2026-11-27; `ci-02`, amendment 2026-12-09; `ci-03`, amendment 2026-12-10) | `fleet/hosts.nix` registers `macbook`, `wsl`, `dev-01`, `ci-01`, `ci-02`, `ci-03`; `sops/machines/` and `sops/users/` name no other machine. Step 0's inventory manifest and its 90-day snapshot are not recorded in the repository |
| One box with two slices (`services.slice` floor, `workshop.slice` ceiling; decision 1) | Not built | dev-01 instead caps its CI account slice ([runner module](../../modules/nixos/myparcelle-ci-runners.nix)) and follow-main rebuilds ([development account](../../modules/nixos/myparcelle-dev-account.nix)), guards memory host-wide ([memory policy](../../modules/nixos/dev-memory.nix)), and floors `system.slice` and sshd memory ([resource shares](../../modules/nixos/resource-shares.nix)) |
| Clan as the fleet layer; secrets as clan vars over sops-nix; one operator key per device | Built | `lib/configurations.nix` (`inventory.machines`); `sops/users/` holds `alex-dev-01`, `alex-macbook`, `alex-wsl` and `alex-recovery` |
| Plain WireGuard overlay through clan, workshop as controller | Built | `lib/configurations.nix` (`inventory.instances.fleet`); `ci-01`, `ci-02`, and `ci-03` are deliberately off the overlay |
| WSL remote SSH administration (`#1160`) | Partly built (standing expiring key) | `modules/nixos/myparcelle-ci-wsl.nix` binds `sshd` to the fleet overlay only, admitting `wsl-ci-toggle` (forced control verbs) and `alex` (`#1160` / `#1168`, 30-day expiring key from `dev-01`, passwordless `sudo` / Windows interop reach). Clan deployment remains disabled; `#1160`'s per-action approval acceptance remains open |
| Built artifacts: CI pushes every host closure to a Cellar bucket; roadmap step 1 | Not built; the opposite is documented | CI names only `https://cache.nixos.org` (`.github/workflows/nix.yml:93,132,184`) and publishes no custom binary cache ([system-boundary.md](../system-boundary.md#binary-cache-policy)) |
| Agent context generated from `doctor` at activation; roadmap step 2 | Built differently | `atyrode context render` writes the static personal policy plus provenance, with no host or authentication inventory ([atyrode.md](../atyrode.md#agent-context)) |
| Data: restic to Cellar | Partly built | Hourly restic backup of dev-01's irreplaceable state to a no-delete bucket (`modules/nixos/dev-01-state-backup.nix`, imported for `dev-01` only in `lib/configurations.nix`) and an hourly archive of agent session history (`modules/shared/omp-session-archive.nix`). `ci-01`, `ci-02`, `ci-03`, the Mac and WSL declare no host-state backup |
| Data: clan `localbackup`, the disk at home, and the enforced nag | Not built | `localbackup` appears nowhere outside this record; no stamp, udev or launchd watcher, or `doctor` nag exists. The second backup target is open |
| The exit test and the fifteen-minute test, "checked by `doctor`" | Not built | No `doctor` probe or check implements either; they remain goals |
| The flow: dispatch on release, push-on-green converge to every machine; roadmap step 4 | Reversed | No workflow pushes a converge. `update-pins` runs on a six-hourly schedule (`.github/workflows/update-pins.yml:10-11`). The converge floor is a prompt, not a switch: an hourly update check (`modules/home/atyrode/default.nix:41-51`), `atyrode changelog` (`pkgs/atyrode/lib/changelog.sh`) and the `convergence` doctor surface; `atyrode fleet apply` (`pkgs/atyrode/lib/fleet.sh:103`) is the manual "now" |
| Naming: `tyrode-<role>-NN` and `alex-<form>` (decision 2) | Not followed | Registry keys are `macbook`, `wsl`, `dev-01`, `ci-01`, `ci-02`, `ci-03`; `AGENTS.md` says registry IDs govern names, not a naming scheme |
| Repository layout, `secrets/` directory | Built under other names | Ciphertext lives in `sops/` and `vars/`; there is no `secrets/` directory |
| Plaintext never reaches a remote | Guardrails built | [`modules/home/git/pre-commit`](../../modules/home/git/pre-commit) runs gitleaks on staged changes and [`checks/lints/secret-shapes.nix`](../../checks/lints/secret-shapes.nix) scans the repository and rejects unencrypted secret files; neither establishes that a credential can never leak |
| Decision 10: the runner platform's fate, "by 2026-10-01" | Superseded in practice; [ADR 0015](0015-evaluate-standard-ci-runners.md) (`Proposed`) | The original ARC/Kubernetes/Clever runner platform is not in this repository and no archive or spin-out record exists. CI runners now run directly from this repository on `dev-01`, `ci-01`, `ci-02` and `ci-03` (`modules/nixos/myparcelle-ci-runners.nix`, `modules/nixos/myparcelle-ci-host.nix`), and the GitHub App registrar broker landed at `modules/nixos/github-registrar-broker.nix` (`#1198`, Phase 1 canary on `ci-03`). [ADR 0015](0015-evaluate-standard-ci-runners.md) (`Proposed`) evaluates standard runner stacks and closes this decision once accepted |

## Context

The repository grew into a platform run by one person: a fleet of machines, a
9,800-line Bash CLI with its own convergence model, a second convergence model
in `install.sh`, several agent tools that each carry a little cross-machine
glue, a production server managed from a separate
9,500-line repository, and secrets fetched by hand from Bitwarden on every
machine. Eight problems follow from that shape, in the order they surfaced.
Bootstrap is an interactive chain of commands and yes/no questions, so no
machine can be brought up unattended. Machines drift, because nothing pushes a
converge and nothing reports how far behind a machine is. A release of a fleet
tool costs two repositories, two CI waits and four manual applies. Secrets are
scattered across machines with a Bitwarden session as the only glue, so every
machine needs an interactive login before it can read a value. Agent context is
not generated, so an agent starts every project on every machine knowing
nothing about the machine. Clones on several machines are stale. One machine's
configuration — the original development VPS — lives outside this repository
altogether, which is why it cannot be reproduced from it. And the fleet's data
has a single provider and no test that it could be moved to another.

Four findings shape the answer, each with what establishes it:

1. **Nix's guarantee stops at the store boundary.** It builds an immutable tree
   and moves a pointer. It never reads the machine to decide what to do; it
   cannot diff, plan, or undo anything outside the store — login shells,
   sessions, secrets, `/etc/nix/nix.conf` on a non-NixOS host. Everything
   experienced as "not declarative" lives outside that boundary, and so does
   every line of shell in this repository. Investing in Nix means shrinking
   what is not Nix.
2. **Five of the seven registered profiles are standalone Home Manager on
   Ubuntu** — the host registry says so — which rules out every whole-system
   pull tool (comin, `system.autoUpgrade`, clan, colmena) as a fleet-wide
   mechanism, and makes the Ubuntu hosts the place where the shell residue
   accumulates.
3. **CI already builds full activation closures for two hosts and discards
   them** into a GitHub Actions cache no machine can read: the workflow builds
   the closures and names no substituter any machine trusts. The fleet's
   builder exists; its output has nowhere to go.
4. **The delightful installers are not delightful because of their language or
   a TUI.** Reading them says why: Omarchy is Bash; chezmoi is Go with no TUI.
   They share five mechanics: a plan that is a real object shown before
   anything runs; a receipt that makes uninstall the plan replayed backwards;
   questions batched up front and a run that is otherwise unattended; full
   output to a log with a bounded view on screen; and a `name: STATUS` recap at
   the end. This repository does the fourth and half of the first.

The constraints the decision must honour: a deep bet on Nix and NixOS as the
"can't fail" shape for an agent-driven world; everything self-hostable, so no
provider is load-bearing; `AGENTS.md` as the one standard for agent context,
never a tool-specific file maintained by hand; and large steps now rather than
small ones later, provided nothing becomes unusable in between.

## Decision

### The shape

The fleet is **three machines you can hold in your head**, plus templates for
machines that are not yours:

| Machine | Role | Platform |
| --- | --- | --- |
| `dev-01` | **workshop and services**: where development happens and where always-on services run, isolated by cgroup slice | NixOS (already) |
| MacBook Air | offline workshop and desktop | nix-darwin |
| Windows desktop / WSL | thin window and the Windows package surface | NixOS-WSL |

Everything else is decommissioned or becomes a template:

- The original development VPS (`platform-01`) is **left**, by a
  runbook, not a leap (see Roadmap step 0).
- The qualification VM (`tyrode-ci-01`) is **deleted**. CI is
  GitHub Actions; a NixOS generation is a better safety net than a VM run.
- **Client machines are not in this fleet.** A client's service is provisioned
  from a template (nixos-anywhere + disko, seeded from a RAM installer)
  by a flake that lives with the client's code, on a machine the client owns.
  The operator's *identity* on such a machine is the portable
  `development-*` profile, which already exists.

**Workshop and services on one box — decided.** The workshop is the machine
development happens on, the one built and broken deliberately. One box,
two systemd slices (`services.slice` with a memory
floor, `workshop.slice` with a memory ceiling), so a development build can never
starve a service — the failure that originally drove the fleet to two boxes.
A separate small services box is earned only if a service's uptime ever
matters to *other people*; until then, one box.

### The substrate

Applications stop inventing cross-machine glue because the fleet provides it:

| Concern | Substrate | Replaces |
| --- | --- | --- |
| Configuration | one repository, this one, for every machine including the server; **clan** (clan-core, pinned) is the fleet layer inside it and `atyrode` the single front door that wraps it — *amended 2026-09-02, below* | a second repository carrying a second convergence engine |
| Secrets and their audience | **clan vars over sops-nix**: generators mint per-machine values encrypted to the machines that may read them; `clan vars generate` mints each machine's age key on an operator device and keeps it in the repository encrypted to the `admins` group; the operator's identity is one key per device, Secure Enclave-backed where that hardware exists, plus a software recovery recipient — *amended 2026-09-02, below* | the Bitwarden ceremony, `vault.sh`, provisioning ceremonies that only existed to fetch a value, hand-encrypted `secrets/*.yaml` |
| Identity and reachability | plain WireGuard through clan's `wireguard` service: controller on the workshop, peers elsewhere, keys and addresses generated, never typed — *amended 2026-09-02* | SSH key distribution, per-app auth protocols, a hand-written peer list |
| Built artifacts | CI builds every host closure and pushes to a **Cellar** bucket (already paid for, S3 to write, plain HTTPS to read, no server) | every machine rebuilding what CI already built |
| Agent context | a **generated** `AGENTS.md` deployed by this repository to every machine (see below) | telling every agent on every machine what is authenticated where |
| Data | restic to Cellar continuously (the upstream NixOS module), and clan's `localbackup` service for the **disk at home** on a routine the fleet enforces (below) — *amended 2026-09-02* | a per-project backup story |

**Sessions are values.** Most "logins" (`clever`, `gh`, Cellar keys) produce a
token that is a string; captured once, it is a secret with an audience like any
other. The only device-bound session in the fleet is Bitwarden's, and it leaves
the daily path: Bitwarden becomes the break-glass copy of the operator's
recovery age identity, a value read by hand once and never by a timer.

**One operator identity per device, decided.** *(as amended 2026-09-02; the
record as accepted named the Mac's Secure Enclave alone.)* The key the
operator edits secrets with is one clan user per operator device
(`alex-<host>`), every one a member of the `admins` group that every value is
encrypted to, plus `alex-recovery`, the software key whose only copy is the
Bitwarden note. The Mac's key is Secure Enclave-backed (`age-plugin-se`,
Touch ID on every edit) because that hardware exists there, and it grants
nothing the others lack; a Linux device's key is a plain age file. Nothing
about the fleet depends on any one device: losing one costs `clan secrets users remove`, which drops the user and
re-encrypts every value without it.

**Publishing ciphertext is decided.** `secrets/*.yaml` is age-encrypted to
named recipients; a reader of the public repository learns the *names* of
secrets and *which machines* may read them, never the values. A leaked machine
key means rotating the values that key could read, exactly as a leaked vault
session would. A private secrets flake input remains the hedge if that ever
changes, at the cost of one more repository.

**Clever Cloud is the hosting fallback while the fleet matures.** Self-hosting
is the target and waits on one capability: the fleet must be able to provision
a machine, verify it is healthy, and hold it to a role. Until that exists,
services whose uptime is promised may live on Clever Cloud, whose costs are
kept deliberately modest.

**No provider is load-bearing.** Every external service is used through a
standard interface (S3, Postgres, HTTP) with credentials in sops and endpoints
in inventory, so leaving a provider is a configuration change; and every such
service has a NixOS equivalent the workshop can run. The exit test, checked by
`doctor`: *can the fleet stand up the self-hosted equivalent in one apply, and
is the data restorable from a backup that does not live with the provider?*

### Backups that do not depend on remembering

The first target is Cellar, continuous and unattended. The second is a disk
at home, chosen because it is truly independent of every provider — and it
cannot be unattended, because a disk has to be plugged in. So the routine is
designed around the one human step instead of hoping for a habit: the machine
that sees the disk **starts the backup itself** the moment it is attached
(udev on Linux, a launchd watcher on the Mac), records the completion in a
stamp the fleet can read, and `doctor` turns an overdue stamp into a loud,
persistent, specific nag — in the login shell and as a
desktop notification — that says exactly which disk to plug into which
machine. The only human step is plugging the disk in; the fleet does the
remembering, the starting, and the nagging.

### The flow

Green `main` is the event that matters, so it is what moves machines:

1. A release of a fleet tool (`omp`) **dispatches** the
   dotfiles pin bump the moment it publishes, instead of waiting for a cron.
2. CI builds every host closure, pushes it to the cache, and on green `main`
   **pushes** a converge to every reachable machine over the overlay.
3. A **slow timer** on every machine is the floor for machines that were
   asleep; it converges only to revisions CI has built, and never a dirty
   checkout (`self ? rev`).
4. `atyrode fleet apply` is the manual "now", from any machine.
5. `doctor` reports drift (deployed revision against `origin/main`) and the
   login shell says so.

The latency floor becomes CI itself, which is the next thing to attack.

### Agent context

`AGENTS.md` is the standard. This repository's `AGENTS.md` holds *its* rules.
The facts an agent needs about *a machine* — what is authenticated here, which
secrets are readable, where the canonical clones are, which host this is and
what the others are called, the cross-repository invariants — are machine
state, not repository state, and are **generated** by `atyrode` from `doctor`
at activation into one `AGENTS.md` that this repository deploys to every
machine. Tool-specific files (`~/.claude/CLAUDE.md`, `~/.codex/AGENTS.md`) are
symlinks to it, never maintained. This repository's own `AGENTS.md` states that
propagation is its job and must be kept true.

### Naming

One name per machine, used everywhere: host registry key, hostname, overlay
name, `doctor` output. **Decided:** servers keep the cattle
form `tyrode-<role>-NN`; personal devices take `alex-<form>` (`alex-air`,
`alex-desk`); architecture and platform stay fields in the registry, never
part of a name.

### The overlay network

Four overlays were compared before the choice, because an earlier preference
for NetBird or plain WireGuard over Tailscale carried no recorded reason. The
facts, as of this record:

| | Client | Control plane | Identity | Self-host |
| --- | --- | --- | --- | --- |
| Tailscale | open (BSD-3) | **proprietary**, US-hosted; $275M VC | Google/Microsoft/GitHub/passkey SSO only | only via Headscale, a community reimplementation |
| Headscale + Tailscale client | open | open (BSD-3), self-hosted, volunteer-maintained | punts | first-class, ~30 MB RSS |
| NetBird | open | **open (BSD-3 → AGPLv3)**, Berlin, €8.5M Series A | any OIDC | first-class, single binary since 0.65; NixOS module exists |
| plain WireGuard | in-kernel | none | keys | it *is* self-hosted; NixOS `networking.wireguard` |

The preference turns out to have a rational basis: Tailscale is the one option
whose brain is closed and whose identity is delegated to a large US provider,
which is at odds with "no provider is load-bearing". **Decided: plain
WireGuard, hub-and-spoke through the workshop, keys in sops, peers in Nix** —
forty lines, no third party, entirely inside the reliable ring, and exactly
the case it was designed for. CI never joins the overlay: it
reaches the workshop's public address with a deploy key held in CI, and the
workshop fans out to the spokes. If SSO, ACLs or a mesh are ever wanted, NetBird
self-hosted is the upgrade path with the same properties. Tailscale is not
wrong; it is the least aligned with the constraints above.

*(amended 2026-09-06)* Landed as clan's `wireguard` service, one instance
named `fleet` in `lib/configurations.nix`, with `dev-01` as the public
controller. Clan vars supply keys and ULA
addresses, and overlay members resolve each other as `<name>.fleet`. At the
time, `atyrode fleet apply wsl` targeted that name; see the local-only
amendment below. The overlay also serves the Data row's `localbackup`.
*(amended 2026-11-22)* Manifold, the application layer that once ran over
these machines, was retired on 2026-11-22; the overlay is unaffected.

*(amended 2026-11-27)* A fourth machine joins: `ci-01`, a NixOS server whose
only role is to run myParcelle's CI jobs, one throwaway container set per
job, so the workshop's cores and memory stay the workshop's. It follows the
workshop's shape (registry entry, `fleet/machines/ci-01/`, clan vars) and
serves no web port. The qualification VM deleted above is unrelated to it.

*(amended 2026-12-09)* A fifth machine joins: `ci-02`, the same size and
configuration as `ci-01` (`fleet/ci-hosts.nix`), so the CI pool has two
interchangeable hosts and either can build the release image. It is not on
the overlay either.

*(amended 2026-12-10)* A sixth machine joins: `ci-03`, the same size and
configuration again (`fleet/ci-hosts.nix`), so the CI pool has three
interchangeable hosts. It is not on the overlay either.

*(amended 2026-11-29; [#909](https://github.com/atyrode/dotfiles/issues/909))*
The WSL guest is administered locally, superseding the WSL remote-deployment
path above. WSL interop reaches the Windows workstation, so an inbound SSH
login would extend fleet administration across that boundary without a
deployment need. The guest runs no OpenSSH server, authorizes no SSH login
keys, and advertises no Clan deployment target. Its overlay address and
separately authorized private Tern endpoint remain.

The later CI-only exception allows a single, dev-01-bound forced SSH command
for burst control (`wsl-ci-toggle`: `on`, `off`, `status`, `auto-on`,
`idle-off`, `epoch`, `button-on`, `button-off`, `apply-drain`, and
`apply-abort`). It does not restore Windows administration or Clan deployment.

*(amended 2026-12-15; recorded 2026-12-21;
[#1160](https://github.com/atyrode/dotfiles/issues/1160),
[#1168](https://github.com/atyrode/dotfiles/pull/1168))* A second, separate SSH
key admits `alex` from `dev-01`'s overlay address alone
(`restrict,from="<dev-01 overlay>/128",expiry-time="<YYYYMMDD>"`, expiring
2027-01-14 and renewed by reviewed PR via `agentKeyExpiry` in
`modules/nixos/myparcelle-ci-wsl.nix`) for CI-pool diagnosis and recovery
([WSL agent access](../wsl-ci.md#wsl-agent-access)). Because `alex` has
passwordless `sudo` and WSL interop is registered, that key carries root and
Windows-user reach; it is a standing expiring grant, not the per-action
approval `#1160`'s acceptance asks for (which remains open). `sshd` still binds
the fleet overlay address only behind the ingress guard with
`pam_systemd` session start disabled, and Clan deployment remains disabled.

### Presentation

*(amended 2026-09-06)* The Go terminal interface that bare `atyrode` used to
open on a terminal was the intended front door; it was deleted in #586 before
it earned that role, because it reimplemented in a second language the
presentation the Bash engine already had to offer scripts. Its one surviving
piece is `pkgs/atyrode-preview`, the parser behind `atyrode apply
--preview-json`. The front door is the CLI itself: the bootstrap shell shrinks
to the smallest thing that can install Nix (the upstream installer, see
[Nix installer decision](../bootstrap.md#nix-installer-decision)), clone,
register the machine's age key, and hand over to `atyrode`. The three missing mechanics — a plan that
is an object with a receipt, questions batched up front, an end-of-run recap —
land in the Bash engine as `--json` contracts. The engine is not rewritten; it
shrinks. `narrate.sh` stays as the voice of what remains and receives no
further investment.

### What is deleted, and how success is measured

Success is measured in lines removed. Expected deletions once the substrate
exists: `vault.sh`; the provisioning ceremonies that only fetched values;
`install.sh`'s detect/repair pairs, which stay: there are six, and they
repair state the upstream installer and nix-darwin leave behind, so no
installer choice removes them (*amended 2026-11-30*: the Determinate installer
was not adopted, because it installs its own Nix distribution and would take
Nix management away from nix-darwin's declared settings);
`infra.sh`; the fleet half of the separate server repository (its server,
disko recipe and clan declaration come here; its RAM installer seeds the
client template); every clone on a machine that is a window rather than a
workshop.

## Consequences

- Sync, secrets and unattended operation are **one decision**: a timer cannot
  type a master password but can read a file. Adopting sops-nix is what makes
  push-on-green and the converge floor possible at all.
- The server joins this repository, so the two-repository courier chain and
  its orphaned-SHA hazard end. The prod boundary that mattered — "CI built and
  tested this revision" — is now the cache itself.
- The repository becomes the only place configuration, secrets audience,
  peers, backups and agent context are written; every machine is a projection.
  Copying anything between machines is a smell.
- Every machine must pass the **fifteen-minute test**: destroy it, re-provision
  from this repository, and be working again. A machine that fails the test
  names exactly what is not yet in Nix, sops or a backup.
- The Ubuntu hosts stop being a category: the original one is left, and the
  portable profile remains for machines that are not the operator's.

## Roadmap

Each step leaves the fleet usable. Steps marked **open** wait for the operator.

0. **Leave the original development VPS by runbook, not by leap.** An agent
   produces a read-only inventory of the machine: every git checkout and
   whether it is pushed, stashes and untracked files, dotfiles not in this
   repository, credentials under `~/.config` and `~/.local`, environment
   files, user services and timers, containers and volumes, databases,
   anything under `/srv`, `/opt`, `/var` that is not the OS. Every item is
   classified — *in git and pushed / needs pushing / secret → sops / data →
   backup / OS / junk* — into a manifest the operator reviews. Nothing is
   deleted until the manifest shows every secret has a new home **and** a
   full restic snapshot of the classified data exists at a target that is not
   the machine. The snapshot is kept for ninety days after the server is
   cancelled. The inventory exists because a machine outside this repository
   is the one place a secret can sit unrecorded, and no leap can prove that
   none does.
1. **Cache and CI as builder.** Cellar bucket (created with the authenticated
   `clever` CLI), signing key in CI, every host closure built and pushed,
   `doctor` and the system-boundary check extended to the second substituter.
   Closes the "CI never built the Darwin system" gap for good.
2. **Generated agent context.** `atyrode` renders the machine `AGENTS.md`
   from `doctor` at activation; this repository deploys it and the tool
   symlinks. This repository's own `AGENTS.md` is written at the same time.
3. **Secrets.** *(amended 2026-09-02)* The repository is restructured first
   (below), then becomes a clan whose machines are the workshop, the Mac and
   WSL; `clan vars generate` mints each machine's key on an operator device
   and keeps it in the repository encrypted to the group; the operator's
   identities are registered as clan users, one per device; the first surface
   moves (`git-identity`) as a clan var, then `clever` and Cellar tokens as
   values. Each surface leaves Bitwarden only when its clan path
   works; `vault.sh` dies last.
4. **Overlay and flow.** *(amended 2026-09-02 and 2026-09-05)* clan's
   `wireguard` service with the workshop as controller (#582); push-on-green
   from CI (#581); the converge floor, which is deliberately not an unattended
   switch — an update is a prompt on a machine someone sits at, and every
   machine here is one — so it landed as `atyrode changelog`, an hourly
   record, one shell line until the update is taken, and the `convergence`
   doctor surface; and `atyrode fleet apply`, which builds here, copies the
   closure itself and activates through the target's own `atyrode apply
   --candidate` rather than wrapping `clan machines update`.
5. **The server joins this repository.** *(amended 2026-09-02)* `dev-01`
   moves in as a clan machine with its disko, boot, network and policy
   modules (about a thousand lines); its public address becomes a value, not
   a literal, because this repository's lint refuses address literals. What
   remains of the separate server repository is the runner platform, whose
   fate is open (below). `tyrode-ci-01` is deleted.
6. **Delete.** Ceremonies, `vault.sh`, `install.sh` repairs, `infra.sh`,
   stale clones; measure the diff.
7. **Front door.** *(amended 2026-09-06)* Bootstrap hands over to `atyrode`;
   plan/receipt/recap land as `--json`; the shell engine keeps shrinking.

## Amendment 2026-09-02: clan is the fleet layer, and the repository is reshaped

The record as accepted implied dropping clan: folding the separate server
repository into this one carried "clan goes" without saying so. Re-examined
against the fleet this record is heading toward rather than today's three
machines, the implication reverses.

**Why clan.** The target fleet is self-hosted and larger than three machines:
a backup host, service hosts, machines that come and go. At that size the
thing that scales is not the module system, which NixOS already provides, but
**per-machine generated secrets and role-based inventory**: adding a machine
must be one declaration and one command, not a round of hand-generated keys,
hand-edited peer lists and `sops updatekeys`. The alternative to clan at eight
machines is writing clan badly — a homegrown roles-and-secrets library, which
is exactly the shape of the separate server repository and the failure this
record exists to end. Clan is also not a stranger's stack: its inputs are
sops-nix, disko, nix-darwin and nixpkgs, the very primitives the first version
of this record proposed composing by hand, and its maintainers are theirs. Its
service catalog (wireguard with generated keys and address allocation,
localbackup, sshd, trusted caches, emergency access, users) maps onto the
substrate table row by row, and its role model
(controller/peer) is the shape this fleet needs.

**Measured before deciding.** The existing consumer uses two of clan's
generators and none of its services; that is an argument about the past, not
the future, and it was set aside. Two risks were verified in clan's source at
the pinned revision: vars and secrets deploy on the darwin class (the same
clanCore and sops-nix darwin module; unverified on real hardware, which the
Mac's first update will settle), and the operator's Secure Enclave identity is
accepted (the key-file parser takes `AGE-PLUGIN-*` lines behind the recipient
comment the plugin writes; all crypto is delegated to the `sops` binary). A
spike folded the Mac and WSL into a clan on a branch: the NixOS-WSL toplevel
derivation is byte-identical to `main`, the Darwin system differs only in the
order of an unchanged package list, vars evaluate on both classes, the lock
grows by six nodes, evaluation costs one to three seconds, and clan's
"recommended defaults" (extra packages, networkd, mDNS, a hostId) are taken
back in four lines so policy stays this repository's.

**What clan does not do, accepted.** It is push-only; the converge floor and
push-on-green stay this repository's. Its darwin support is young: the machine
class exists, one service is darwin-aware. Standalone Home Manager hosts are
invisible to it, which under this record is fine. It is pre-1.0 and carries
deprecation notices; the pin bot and a red pull request are the tax. Its
default machine-key flow — `clan vars generate` mints a machine's key on an
operator device and keeps the private half in the repository encrypted to the
group, which `atyrode apply` then places — is taken as is: a mint-on-machine
ceremony (`atyrode identity init`) was built and then deleted,
because whoever holds the operator key can already read every value, so a
machine key encrypted to that same key added nothing but a ceremony, and a
rebuilt machine now needs no re-registration.

**The repository is reshaped first.** The same sweep restructures this
repository by role rather than by tool, so the fold lands on a clean layout
instead of adding to the mess: `bootstrap/`, `fleet/`, `modules/{nixos,darwin,
home,shared}`, `pkgs/`, `checks/` grouped by subject, `ci/`, `docs/`,
`secrets/`, `lib/`. The rules that keep it that way are `AGENTS.md`'s.

**Plaintext never reaches a remote.** Publishing ciphertext is safe by design
and topology is public anyway; the residual risk is a value pasted by hand.
A pre-commit hook on every machine scans the staged diff of every repository
with gitleaks, and the same scanner is a whole-tree lint in CI, which also
refuses any unencrypted file under `secrets/`.

**Open, with a date.** The other 97% of the separate server repository is a
self-hosted CI runner platform (ARC on Kubernetes, Clever fleet runners,
brokers, a qualification VM) that only the deleted `tyrode-ci-01` consumed.
Whether it lives as its own product repository or is archived is **decided
after the server has moved**, by 2026-10-01, and is recorded as decision 10
below when it is. Its GitHub App broker — short-lived, repository-scoped
tokens minted for local users — is the one platform piece with a fleet use and
is evaluated then.

## Decisions

1. One box with two slices — **yes**, because two systemd slices with a memory
   floor and a memory ceiling stop a development build starving a service,
   which is the only thing the second box ever bought.
2. Naming — **`tyrode-<role>-NN` for servers, `alex-<form>` for devices**, with
   architecture and platform as registry fields, never part of a name.
3. Ciphertext — **in this repository, encrypted**, because a reader learns only
   the names of secrets and which machines may read them, and a private input
   costs one more repository for nothing.
4. Second backup target — **a disk at home**, because it is independent of every
   provider, with the routine designed so the fleet starts the backup and nags
   for it and the only human step is plugging in.
5. Step 0's inventory — **begun immediately**, read-only, producing a manifest
   for review, because nothing may be deleted before every secret has a new
   home.
6. Where the operator's key lives — **one key per operator device**, the
   Mac's inside its Secure Enclave and a plain age file elsewhere, with the
   existing software key as recovery, because nothing about the fleet may
   depend on any one device — which is what the record as accepted ("the Mac's
   Secure Enclave") had quietly undone. *(Revised 2026-09-02 from the Mac
   alone.)*
7. The unpushed work on the old box — **stays on the old box for now**; the
   runbook lists it as the first thing that must leave before anything is
   deleted.
8. Clan's place, decided for the target fleet rather than today's three
   machines — **build on clan, folded into this repository**, with `atyrode` as
   the front door, because the alternative at eight machines is a homegrown
   roles-and-secrets library.
9. The repository's shape — **restructured by role**, in one move, before the
   fold, so the fold lands on a clean layout instead of adding to the mess.
10. The runner platform's fate — **open**, decided after the server has moved,
    by 2026-10-01, because only the deleted qualification VM consumed it and
    the fleet has no other claim on it yet. *(Status, 2026-12-21: no formal
    archive or spin-out record exists for the original ARC/Kubernetes/Clever
    runner platform, and it is absent from this repository. In practice, CI
    runners now live directly in this repository on `dev-01`, `ci-01`, `ci-02`
    and `ci-03`, and the GitHub App registrar broker landed at
    `modules/nixos/github-registrar-broker.nix` under `#1198`.)*
