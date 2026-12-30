# The `atyrode` CLI

`atyrode` is the one front door to a machine: it applies and inspects these
dotfiles from the registry in [Hosts and capabilities](hosts.md) and wraps
`clan`, `nh` and `sops` so no machine needs a different command depending on
what it is. `atyrode --help` is the syntax reference and is not repeated here;
the commands of a normal week are in [Running the fleet](day-to-day.md). This
page records what the CLI promises: what `apply` may and may not do to a
running machine, what reaches the terminal, and where the identities and
surfaces it manages come from. Runtime capabilities (`atyrode runtime`) are a
separate, opt-in layer for large machine-local services that do not belong in
a Nix generation; applying the dotfiles never creates their state,
credentials, containers, or model downloads.

## Applying a configuration

The default host comes from a registered `ATYRODE_HOST`, then the managed host
identity file, then an unambiguous user/system/hostname match. Generated values
can outlive a rename in an existing login or user manager, so an unregistered
environment value requires a current managed identity or an exact hostname
match, never a guess from platform alone. An explicit host argument is
authoritative and an unknown one is refused. Apply resolves the host before
submitting its managed job and forwards that answer rather than rediscovering
it in the worker.

Without `--repo`, apply resolves the requested ref (default `main`) to an exact
commit with `git ls-remote`, so no checkout is involved and an apply
immediately after a merge selects that merge. A published CLI whose revision
differs first builds and invokes that commit's `atyrode`, before host
resolution or job submission: the target revision owns bootstrap, activation
and every follow-up probe, and the replaced CLI never interprets the new
generation. `--repo PATH` is for development -- activating work in progress
before pushing -- and additionally validates the checkout and reports a dirty
tree.

Read-only key inspection uses the CLI's packaged source, never an implicit
`~/nix-dotfiles` checkout. Commands that author repository state require an
explicit writable `--repo PATH`; normal apply does not become an authoring
operation when a required value is missing.

### The mutation boundary

Build and preview first produce an exact candidate closure. Activation
compares that closure against the current generation, including the Home
Manager units a system generation embeds, before any service stop is queued,
and switches the inspected store path rather than a newly evaluated branch. A
successful activation records the canonical host; failures and dry runs do not
touch that receipt.

The policy is `fleet/service-protection.json`. Session owners, SSH and Docker
are protected, and an owner can additionally declare
`X-Atyrode-SessionOwner`. Protected stops, restarts and reloads, unknown
effects, and changes outside an explicitly requested `--scope` refuse. A
retained owner (`keep`) stays running with its update pending.
`--expected-disruption` binds automation to a particular safe preview; it
cannot authorize a blocked report, and `--yes` is not a bypass. Apply
and rollback hold the same activation lock; `clean` does not, because the
activation candidate is garbage-collector rooted.
A NixOS-global user unit is inactive only if every
live user manager proves it; an inaccessible manager is unknown, not evidence
of absence. Owner-to-transport role changes refuse while the old owner remains
loaded, even if this activation would retain it, because the next activation
must not inherit permission to kill a process that still owns sessions.
Removing or masking NixOS OpenSSH listener units, dropping a socket's listen
endpoint, or revoking NixOS-managed SSH authorized keys refuses even if no SSH
service is currently running: the next login could be lost.

For an intentional retirement, run `atyrode apply HOST --ref REV --preview-json`
at the local console and inspect `.disruption.reasons`. If this is an SSH-only
refusal, it has an `.disruption.sshRemovalFingerprint`. Run
`atyrode apply HOST --ref REV --acknowledge-ssh-removal FINGERPRINT` with that
exact value instead of `--expected-disruption`. Scoped applies, an unrelated
refusal, unknown impact, or a changed generation cannot be acknowledged this way.

#### Maintenance prompts at a terminal

When a person is at the terminal (a live apply job with a terminal on stdin),
apply offers the maintenance a refusal would otherwise leave to them. Each
prompt defaults to no. Unattended runs, `--json`, `--preview-json`, `--plan`,
`--dry-run`, `--expected-disruption` and `--scope` never prompt: they refuse as
before, and a refusal ends with the exact commands to run.

A command an agent runs is never at a terminal, although its shell often has a
pseudo-terminal: nobody sees or answers what it prints. An agent context is an
agent environment marker (`OMPCODE`, `OMP_BASH_SESSION`, `PI_TOOL_CALL_ID`,
`PI_SESSION_ID`, `CLAUDECODE`, `CLAUDE_CODE_ENTRYPOINT`, `CODEX_SANDBOX`,
`CODEX_THREAD_ID`, `GEMINI_CLI`, `ANTIGRAVITY_AGENT`, `AGENT`) or an `omp`,
`claude`, `codex`, `agy`, `gemini` or `aider` process among the ancestors, and
every prompt below is decided as if there were no terminal: the settings
question, the offers to stop protected services, accept an SSH removal, reboot
and run provisioning, and the handoff of a terminal to the apply job, which
runs detached with its output captured. `fleet register-secrets` shares the
detection and refuses outright. In an agent context a mutating apply must also
choose its settings behavior; see [After activation](#after-activation).

- **Protected services.** When the report is blocked only because protected
  units would be stopped, restarted or reloaded (nothing unknown, no scope
  violation, no SSH removal, no unit that cannot be stopped without cutting
  the operator off, such as `sshd`), apply lists each unit with one sentence
  on why it is protected and what stopping it interrupts. The sentence is the
  `impact` of its entry in `fleet/service-protection.json`; a unit that only
  declares `X-Atyrode-SessionOwner=true` gets the policy's `sessionOwnerImpact`.
  `Stop them now so the update can restart them? [y/N]` stops exactly those
  units (system units through sudo, with the `.socket` that activates them;
  user units with `systemctl --user`), previews again and requires `safe`, then
  activates against that report's fingerprint. Afterwards each stopped unit the
  new generation wants and that is not running is started again, and apply
  reports what was stopped and started. If anything fails after the stop (the
  new preview is not safe, activation fails, Ctrl-C or SIGTERM), the exit path
  starts the stopped units again and says which were started and which could
  not be, with the command for the latter.
- **SSH access removal.** The removal reasons are shown and
  `Remove this SSH access? [y/N]` proceeds exactly as
  `--acknowledge-ssh-removal` with the report's own fingerprint. The flag
  remains for non-interactive use.
- **Reboot.** On NixOS, when `/run/current-system/kernel` differs from
  `/run/booted-system/kernel` after activation, apply ends with a line saying a
  reboot is needed to run the new kernel and, at a terminal, asks
  `Reboot now? [y/N]`. It never reboots unattended. A WSL guest runs the
  Windows kernel, so it is not checked.

On the WSL CI host, an apply from a terminal drains a running pool itself
(waiting for running jobs), applies, waits for the post-apply attestation and
restores the pool; see [WSL CI: apply and
attest](hosts.md#wsl-ci-apply-and-attest). Without a terminal it never drains:
apply refuses while the burst is on and the message says to run `ci-burst off`
and apply again.

Context rendering re-enters the inspected candidate's CLI, never an unrelated
global profile. These checks prevent accidental disruption through supported
tools, not raw commands run outside them by an unrestricted account.

Activation success and apply completion are distinct. A failed settings step
or provisioning ceremony, login-shell convergence, timer start, or context
render produces a nonzero exit and an incomplete apply verdict, including
in the supervised job result. `atyrode apply wsl` also exits 69 when the
post-apply WSL CI attestation it waited for reports FAIL; the activation
verdict and supervised job result above it are unchanged. Optional surfaces left unconfigured are listed as
outstanding rather than labelled a complete apply; explicitly declining an
optional surface is not a failure.

On `wsl`, the selected closure's CLI checks WinGet package conflicts and the
reserved native tunnel before the guest switches. A plan that cannot verify
protected Windows state because of a package conflict or an unreadable status
blocks apply. A foreign or corrupt tunnel profile and a missing identity are
detected, and block, only from an Administrator terminal: a non-elevated plan
reads `inspect` and does not check them. A non-elevated apply therefore
proceeds only when the declared WireGuard client is already installed (the
plan's `canApply` is then true while `tunnel.status` still tells a tunnel that
was not checked from a verified one); without the client it refuses before the
guest switches and says to retry from an Administrator terminal.
`atyrode windows plan` still reports what it can read; its JSON `canApply`
field distinguishes a readable plan from readiness to apply.
`atyrode apply --plan` does not build the candidate, so unless a built closure
is supplied with `--candidate`, it shows the invoking CLI's Windows plan.

After the guest switches, the candidate installs the reviewed WinGet packages,
reconciles the [`atyrode-tern` WireGuard tunnel](tern-workspace.md#first-provision),
and reconciles declared native Tern settings and the pinned plugin entry.
The tunnel step distinguishes a working local tunnel from a public key not yet
enrolled on the server. A settings error does not stop package or tunnel work.
The tunnel, native osquery, and the WSL CI attestation firewall rules need a
Windows administrator token. With the WireGuard client installed, a
non-elevated apply can switch the guest and reconcile packages and declared
settings, but reports those protected surfaces as not checked. That deferral
alone is not an error. For first provisioning or to verify or reconcile
those surfaces, open Windows Terminal as Administrator, run
`wsl -d atyrode-nixos`, then `atyrode apply wsl`. WSL `sudo` does not elevate
the Windows token. See [the Windows boundary](system-boundary.md#windows-and-nixos-wsl).

If only the native phase failed after the switch,
`atyrode windows apply` retries it without switching WSL again.
If a retained Tern profile reports `client-missing`, run `atyrode windows apply`
from that elevated session before retrying the guest switch. It reinstalls
the declared WireGuard package if WinGet reports it missing, then verifies
the retained identity before applying any other Windows changes.

### What the CLI shows while it runs

Every verb that changes this machine is a command an operator waits on, so it
narrates itself rather than going quiet between builds. Five things reach the
terminal.

**A plan first.** The steps that will change this machine, numbered, before
any of them run; `--plan` prints exactly that list and stops.

**The argv of anything that acts.** Every command that changes the machine,
reaches the network, prompts, or takes real time is printed before it runs,
shell-quoted so the line can be pasted back to repeat that step by hand:
for example, the switch backend, the `git ls-remote` that resolves a ref,
provisioning commands, rollback, and the build, copy and activation steps of
a remote deployment. Narration goes to stderr, leaving structured stdout
usable with `--json` and `--preview-json`. It is an action transcript, not
shell tracing: `set -x` would expose secret-bearing expansions and is not a
verbosity mode.

Read-only probing stays silent, because printing every `command -v` would bury
the handful of commands that act. So does the shell's own bookkeeping -- a
`mkdir`, a `chmod`, the `mv` that installs a rendered file atomically -- and
where one of those writes something persistent, the path is named in prose
instead. Two commands are deliberately described rather than quoted:
`systemd-run` carries the machine's whole forwarded `PATH`, so the terminal
gets the unit name and the log gets the argv; and no announcement may print a
secret, so a credential travels in a file and what reaches the terminal is a
verb, an id, and a path.

**Whose password prompt it is.** nix-darwin and NixOS activate as root and the
backend elevates for that itself; the step says so before the backend runs,
so a `sudo` prompt never reads as the dotfiles asking for root out of nowhere.

**A verdict per step**, with the declaration or diagnosis that made it
necessary (`why fleet/system-boundary.json declares ...`). A step never ends in
silence, because a silent step is indistinguishable from a hung one, and a run
that aborts still owes a verdict on the steps it promised:

```
1/5 Rebuild and switch macbook through nh-darwin
  $ env LC_ALL=en_US.UTF-8 nh darwin switch ...
  failed nh-darwin did not complete, and nothing was activated: this machine is unchanged

2/5 Record macbook as the activated host
  not attempted
```

That verdict is read rather than guessed. The backend builds the closure
before it switches, so most failures there never reached the machine at all;
the profile link says which happened, and an exit code cannot. NixOS runs the
new system before it moves that link, so there the running system is read too:
a failure in between is reported as a machine that runs the new system and
boots the previous one.

**A durable log.** Every run of a mutating verb writes a timestamped, mode-600
transcript of the same story to
`$XDG_STATE_HOME/atyrode/logs/<UTC>-<verb>.log`, named in the closing summary
and again on any failure. The terminal is for the operator watching; the log
is for the diagnosis three weeks later. It is the same contract and file
layout as the bootstrap's own run log ([bootstrap.md](bootstrap.md#run-logs)),
because the two narrate the same machine. A supervised apply writes two, and
the pair is the chain: the submitting shell's `-apply.log` records the
handoff, including the `systemd-run` argv kept off the terminal, and the
worker's `-apply-job.log` records the run itself.

### Supervised applies

On Linux with a systemd user manager, a mutating apply runs in its own transient
service so that replacing a terminal-hosting service cannot terminate the
activation. Job metadata, progress, output, and the atomic final result live
under `$XDG_STATE_HOME/atyrode/apply-jobs`. From a terminal, prompts are
answerable in place, but closing that terminal does not reliably end its
worker: it can remain waiting for an answer. Live output is streamed rather
than copied, so status does not promise a transcript it never captured.

Without an interactive terminal, apply skips optional provisioning questions
and prints the commands to run later. Use `ssh -T` for unattended applies;
forcing a pseudo-terminal with `ssh -t` enables the interactive path.
A command an agent runs is always treated as having no terminal, whatever its
shell provides.

`atyrode apply-status [JOB] [--json]` reports the current step, whether it is
waiting for input, the originating terminal, and whether activation completed.
If that terminal is gone, inspect the named job and explicitly cancel it with
`atyrode apply-status JOB --cancel`, then start a new apply. Cancellation stops
only that job's service; it never rolls activation back and can leave partial
activation if the switch was still running. There is no timeout that kills
work automatically. Historical jobs from the shared-unit implementation can
be inspected but cannot be cancelled by job ID, since that name could belong
to a newer worker.

Read-only plans and dry runs stay terminal-bound, and platforms without a
user manager keep the direct, interactive activation path.

### After activation

Apply reconciles [declared plain-OMP settings](agent-tools.md#declared-plain-omp-settings)
and [Tern settings and the pinned quota plugin](tern-workspace.md#shared-desktop-settings-and-quota-widget)
using the selected closure after activation. Bare rebuilds and Home Manager
activation do not write these settings. `--dry-run` and `--preview-json`
show the changes without writing, regardless of `--settings`;
`atyrode windows plan` previews the same changes for native Tern.

Each changed key shows its live and declared values, including missing keys,
except that arrays on both sides show only removed and added entries or
report a reorder. The Tern plugin entry is one row. On a terminal, apply
asks once before writing these changes: press Enter or `y` to accept, or `n`
to leave them alone. Skipping is not an error and creates no saved exception:
the changes will appear on the next apply. Without a terminal, apply writes
the declared values and lists what it overwrote. An unattended run that no agent
started, such as a timer or CI, keeps that default.

An agent never counts as a terminal, and overwriting live settings unasked is
not a default it may take silently. An apply from an agent context that would
activate (not `--plan`, `--dry-run` or `--preview-json`) and has no explicit
`--settings declared|keep` refuses with a usage error during validation, before
anything is built, naming `--preview-json` to read `settingsChanges` and
`--settings declared|keep` to choose.

- `--settings declared` writes the declared values without asking, even at a
  terminal.
- `--settings keep` leaves live settings in place, lists each difference,
  and continues with the remaining steps. It also keeps native Tern settings
  on WSL; it does not skip other native Windows work.

If `--preview-json` shows non-empty `settingsChanges` unrelated to the work,
use `--settings keep` and report those differences to the operator. Malformed
or read-only settings fail the settings step without replacing the file.

The obsolete `$XDG_STATE_HOME/atyrode/omp-plain-seed` and
`$XDG_STATE_HOME/atyrode/tern-seed` directories (default state root:
`~/.local/state`) and Windows `%LOCALAPPDATA%\atyrode\tern-seed` directory
can be deleted.

After activation, apply reviews the provisioning surfaces listed in
`fleet/provisioning.json`, which records each surface's command and what it
does. A CLI-owned ceremony can be offered in the terminal; an action that
belongs elsewhere is reported with the relevant command, for example
`clan vars generate HOST` on an operator device followed by apply.
`doctor provisioning` also reports diagnostic-only rows for osquery,
memory pressure, and nixpkgs input drift.

Declining a surface marked `declinable` is recorded per machine and per
surface, so it is not offered again -- asking twice is how a prompt becomes
noise -- and the way back in is the command the offer named, which clears the
record as a side effect of the surface becoming configured; declining any
other surface prints the reminder unchanged. Off a terminal both are stated
without a question, since there is nobody to answer. Session-archive readiness first
requires readable, nonempty environment and repository-password
files: a previous success stamp cannot hide incomplete placement. Only then
does the probe judge whether an archive has ever succeeded or is older than
48 hours (see [Agent tools](agent-tools.md#session-archive)). None of this can fail the activation:
a machine that declines to provision is still a machine that activated.

When an accepted ceremony stops, the follow-up names the failure and remedy.
Machine-key generation
requires `atyrode provision machine-key --repo PATH`; apply does not guess a
writable checkout and repeat the same failed ceremony.

### What is waiting on main

`atyrode changelog` compares the revision this CLI was built from with the
head of `main` (one `git ls-remote`), then reads GitHub's compare and
check-runs for the commit list and whether `ci-gate` passed. Green means the
required verification passed, not that custom binaries were published:
`apply` substitutes from the official Nix cache and builds missing paths
locally. Offline it says so rather than guessing; a development build has no
revision to compare and refuses. Nothing is activated: an update is a prompt,
and `atyrode apply` is the answer. `--record` writes
`~/.local/state/atyrode/update.json`, and every new interactive shell on a
terminal prints one muted line from that record while it names a revision this
CLI is not, on every shell until the machine runs `main`; `doctor
provisioning` reports the same drift under `convergence`. The hourly timer and
the shell hook are declared in
[`modules/home/atyrode`](../modules/home/atyrode/default.nix).

### What a clean would reclaim

Cleanup is separate from apply. A daily user timer measures the unreferenced
part of `/nix/store` (no root needed; it can take a minute on a store with
tens of thousands of dead paths) and the fullness of the disk holding it,
and records both in `~/.local/state/atyrode/store.json`. A failed look leaves
the previous record in place. Every new interactive shell prints one muted
line from that record when at least 50 GB would be reclaimed or the disk is
over 85% full, naming `atyrode clean --dry-run` to review and `atyrode clean`
to take it. The notice never collects anything. The
[headless server schedule](day-to-day.md#keeping-the-machine-small) is separate.

## Deploying another machine

`apply` converges the machine it runs on; `fleet apply` transfers an exact
built closure and asks the target's CLI to preview its local transition. Only
a safe report permits vars upload and fingerprint-pinned activation of that
same candidate, and after activation the machine is asked who it is, and the run fails unless
it reports the registered host. That check is an identity check: it does not
compare the running generation with the deployed closure. The target needs no checkout. Both verbs refuse targets that must
converge locally, including WSL, and name the local apply command. For a
deployable host, the run stops before touching the machine when its vars are
not generated (the remedy names `clan vars generate <host>`) or when it does
not answer a strict-host-key check.
The initiating operator explicitly selects the checkout with `--repo PATH`;
the plan reports its revision and whether it is dirty.

Deploying reaches outside this repository for nothing: the machines are this
flake's, the operator identity is the device's own age key rather than a
session opened per run, and where a machine is reached is its own
`clan.core.networking.targetHost` rather than a separate enrollment
inventory.

`fleet register-secrets --repo PATH` registers every osquery enrollment secret
the checkout declares on the Fleet server: the shared `fleet-osquery` one and
each CI host's own, one per entry of [`fleet/ci-hosts.nix`](../fleet/ci-hosts.nix).
It reads them with `clan vars get`, adds the missing ones to Fleet's list while
keeping every value already there, validates the result with Fleet before
writing it and reads it back. It authenticates with Fleet's API-only
administrator token (`~/.local/state/fleet-handoff/gitops-token`, mode 600, or
`--token-file PATH`), prints each secret's name with ok or fail, never a value,
and refuses to run without a terminal or from an agent. A second run changes
nothing. See [osquery enrollment](secrets.md#osquery-enrollment).

## Agent context

`context render` writes the static personal policy embedded from
`modules/home/agents/AGENTS.md` plus a timestamp and CLI revision. It does not
resolve the host, inspect authentication, enumerate secrets, inspect the Nix
cache or contact the network. The generated startup file contains none of that
dynamic inventory. Shared repository engineering policy belongs in repository
instructions, not this personal context.

The target is `$XDG_CONFIG_HOME/agents/AGENTS.md` (default
`~/.config/agents/AGENTS.md`): an atomically replaced regular file, mode 0644.
If the policy, revision and file permissions already match, rendering leaves
the file and its original timestamp unchanged.
Rendering returns nonzero if it cannot read the policy or create, secure and
publish the replacement; it preserves the previous document on failure and does
not announce a successful write. Temporary-file cleanup is scoped to that render.
Home Manager activation renders it through `modules/home/agents/default.nix`;
`atyrode apply` also renders as its last step using the inspected generation's CLI
when available, otherwise the invoking CLI. Home Manager owns the out-of-store
links from the default OMP user file `~/.omp/agent/AGENTS.md` and the optional
Claude/Codex/Antigravity adapters to that snapshot. On the next OMP startup, its instruction
loader reads the personal document through the default user link and discovers
the current repository's instructions separately. Thus normal apply/activation
deploys startup guidance automatically; no separate manual render is required.
The default link does not cover arbitrary named OMP profiles or custom
`PI_CODING_AGENT_DIR` roots. Edit the authored policy, not the deployed snapshot.
Apply's final `agent-context` verdict follows that selected writer's result,
including when a development launcher and the candidate embed different policies.
It does not recheck new candidate bytes against the old launcher's policy;
a failed render leaves apply incomplete rather than clearing the context failure.

`context [show]` is an independent, explicit, read-only diagnostic display. It
needs no previous render and does not read the startup file: absent, stale or
corrupt deployed content does not affect its diagnostics. It displays the CLI's
embedded personal policy first, then live host/platform/capabilities, fleet
roster, authenticated CLI accounts and login commands, readable clan-var names
and paths. `context [show] --json` retains the public inventory fields, including
`schemaVersion`, `command`, `generatedAt`, `revision`, `target`, `host`, `fleet`,
`authentication`, `secrets`, `cloneRoot`, `dotfilesCheckout` and `nixpkgsDrift`.
The drift entry compares the running generation's nixpkgs lock (via
`/etc/atyrode/declared-inputs.json`) with the public lock on `main` (a read
bounded to 20 seconds). The input revisions and UTC dates are independent of
the invoking CLI revision. A positive `ageGapDays` means the host is behind;
missing inputs and unavailable comparisons are `null`. The doctor's matching
`nixpkgs-drift` warning points to the [upgrade-first rule](hosts.md#upgrade-first).
Neither form prints secret values or writes the startup file. Authentication
checks may contact providers: GitHub status is bounded to 10 seconds, and Clever
status/profile to at most two calls of 15 seconds each. This is diagnostic
evidence, not authorization. No registry field declares a clone root or checkout;
both JSON fields remain null even if `~/nix-dotfiles` exists. Repository-authoring
commands require an explicitly selected `--repo PATH`.

Secret discovery is bounded to `/run/secrets/vars/<generator>/<file>`. It follows
sops-nix's generation and placement symlinks and includes only regular files
readable by the invoking account, preserving the placed path rather than the
generation's resolved target. Because sops directories can allow path lookup
without directory listing, the CLI also probes secret names published under
Clan's shared and per-machine vars at its own revision. This embedded inventory
uses directory names and ciphertext presence only, never secret contents.
Dangling links, unreadable files and undeployed vars are omitted; other credential
locations are not scanned.

Neither `context render` nor `context show` reloads instructions in an existing
agent session. Rendering changes the file for a subsequent startup; showing
diagnostics only prints evidence and is not an instruction-loading step.

`doctor provisioning` carries the matching `agent-context` surface: `ok` when
the complete file matches this CLI's personal policy and known published revision,
ignoring the generation time; `degraded` with remediation `atyrode context render`
for changed policy, a different published revision, retired inventory or a missing
stamp; and `incomplete` when the file is absent. An old timestamp alone is not drift.
Development builds without a published revision still compare the complete policy
and provenance layout, but cannot establish whether a recorded revision is current.

## Sessions and `ovnfs` checkout cleanup

`atyrode ovnfs checkout NAME --origin URL [--repo PATH] [--branch BRANCH]` is
the way to open a checkout of a repository: it checks the folder's fetch URL,
fetches the default branch and prints the path of checkout `NAME` at it,
detached or on the new `BRANCH`.

The ovnfs daemon keeps in memory, for every capture, a record of the folder's
ignored files (about 8 MB for a large JavaScript repository), and every
`ovnfs new --rev` is a capture of its own. So the command keeps one template
per folder and UTC day, `tpl-FOLDER-DATE`, and `NAME` is an `ovnfs fork` of it:
all of a day's checkouts share one record. Then it moves the fork to the branch
it just fetched, which writes into the fork the files that changed since the
template was made.

- Nobody works in a template. The name `tpl-*` is refused as `NAME`. How a
  template looked when it was finished (id, commit, `touched` time) is recorded
  under `~/.local/state/atyrode/ovnfs-templates`, and it is forked only while it
  still looks so (ignored writes move `touched`), is clean, detached on the
  default branch and holds no commit the folder lacks. An unusable one is
  removed when nothing wrote through it and `ovnfs clean`'s checks let it go,
  and is named otherwise.
- A call makes at most one template. If none can be forked, `NAME` opens on a
  capture of its own, as `ovnfs new --rev`, and one line says why.
- Callers at the same time make one template: the daemon gives a name to one
  of them, and the others wait for it.
- A fork's source is the folder, not the template, and a fork does not need its
  template once made. The command removes the folder's untouched templates of
  earlier days that pass the same checks, then the snapshots their forks left once
  nothing sits on them. A written template is kept.

`atyrode session NAME --origin URL` opens its checkout the same way and launches
OMP inside it, with `ATYRODE_ORIG_PATH` restored so the child session keeps the
caller's `PATH` (rather than the CLI wrapper's `gitMinimal` prefix). When OMP
exits, `atyrode session` leaves the checkout directory and runs the same safe
cleanup helper as `atyrode ovnfs clean`, preserving OMP's exit status.
It does so only when OMP ended with status 0 and the command itself got no
`HUP`, `INT` or `TERM`. Otherwise (OMP stopped by a signal, a closed terminal, a
failure, `SIGKILL`) it keeps the checkout and prints where it is and how to go
back into it.

`atyrode ovnfs clean [--dry-run] [--min-age-hours N] [--check-logs]
[--source DIR]...` (default minimum age: 24 hours) removes eligible checkouts
only when every safety guard passes. `--source` limits the run to the checkouts
of the folders named; `--check-logs` adds the last guard of the list below:

- The checkout is not a template of today.
- The daemon responds to `OVNFS_NO_AUTOSTART=1 ovnfs status` (preventing
  autostart stalls).
- The checkout is a Git checkout with an existing mount path and valid `id` and
  `touched` metadata, and is at least `--min-age-hours` old.
- No active process holds a cwd or open file descriptor inside the checkout
  (`libexec/atyrode/ovnfs-procs`, using `/proc` on Linux and
  `/usr/sbin/lsof -u <uid> -F pn` on macOS, never `lsof +D`).
- Every Git read passes `GIT_OPTIONAL_LOCKS=0` so `.git/index` is never
  touched; the working tree has no tracked or untracked changes, and `HEAD` is
  reachable from a concrete remote-tracking branch (excluding `*/HEAD`).
- The checkout has no stash of its own. It starts from a copy of the source
  folder's `.git`, stashes included, so every commit in its stash list must also
  be in the source folder's (both read over the whole reflog). A source that
  cannot be read keeps the checkout, as does a copied stash since dropped there.
  The changes the git guard saves before a command discards them
  (`refs/omp/discarded`, reason `discarded-saves`) are compared the same way.
- It has no commit of its own (`unpushed-branch`): every commit of `HEAD` or of
  any ref that no remote-tracking branch holds is reachable from a ref of the
  source folder. `refs/remotes/ovnfs/*` name other checkouts and count on neither
  side. A source that cannot be read keeps such a checkout.
- Nothing is hidden from `git status`: no file marked `skip-worktree` or
  `assume-unchanged` (`hidden-changes`), and nothing an unfinished rebase or
  merge has put aside (`rebase-merge/autostash`, `rebase-apply/autostash`,
  `MERGE_AUTOSTASH`; reason `autostash`).
- It has no linked worktree (`linked-worktree`): a worktree has an index of its
  own, which no check here reads.
- It has no ignored file of its own (`own ignored files`, with their number and
  size), since removal destroys ignored files too. An ignored file the source
  folder holds with the same size and modification time came with the copy; no
  file is opened. Not counted, because any run writes them again:
  `node_modules`, `dist`, `.cache`, `__pycache__`, `.pytest_cache`,
  `.mypy_cache`, `.ruff_cache`, `.turbo`, `.next`, `.nuxt`, `.gradle`,
  `.direnv`, `var/tsgo`, and in `test-results/` only `gate.json`, `gate/*.log`
  and `verify-receipt.json`. The folder names do not apply under `var/` and
  `test-results/`. Everything else, unknown folders included, counts.
- It is not the last holder of a commit under its remote-tracking refs
  (`last copies`, with the ids). A checkout copies the folder's mirrors of other
  checkouts (`refs/remotes/ovnfs/*`) and names of branches GitHub may since have
  dropped. Those commits must be reachable from a name of the folder
  (remote-tracking ones aside: a fetch or a removal drops them), the checkout's
  own branches and tags included, or from a branch, tag or pull request head the
  origin serves now, fetched into `~/.cache/atyrode/ovnfs-remote`. An origin
  that cannot be asked keeps the checkout (`remote-unknown`). The checkout's
  names are read again after anything was fetched. Without `--check-logs`, a
  commit that only the reflog of `HEAD` or of a branch holds (amended, reset or
  rebased away) is not looked for, and goes with the checkout.
- With `--check-logs`, the same holds for every commit a reflog or a `*_HEAD`
  file of the checkout names (`last copies`, or `logs-unreadable`).
- Removal runs `ovnfs rm --if-id <id> --if-touched <ts> -- <name>`, never
  `--force` and never `ovnfs prune`.

Any failed or unreadable probe fails closed and keeps the checkout.

### Daily removal of idle checkouts

On `dev-01`, the user timer `atyrode-ovnfs-daily-clean` saves and then removes
idle checkouts of `~/myParcelle` once a day
([`daily-clean.py`](../modules/home/ovnfs/daily-clean.py), unit in
[`daily-clean.nix`](../modules/home/ovnfs/daily-clean.nix)). Checkouts of other
folders are left alone. **It is off until somebody switches it on:** activating
a configuration installs the timer, and every start is skipped while
`~/.config/atyrode/daily-clean` does not exist.

```sh
touch ~/.config/atyrode/daily-clean              # switch it on
rm ~/.config/atyrode/daily-clean                 # switch it off
journalctl --user -u atyrode-ovnfs-daily-clean   # saved, removed, kept and why
```

1. **Save.** Every commit that the folder or one of its checkouts holds under a
   name, a reflog or a `*_HEAD` file, and that neither a name of the folder nor
   GitHub keeps for good (`main`, `ci-metrics` or a pull request head), is
   copied into the folder. A branch on GitHub with no pull request does not
   count: deleting it would drop the commit.
2. **Name.** `refs/saved/last-copies` in the folder moves, from the value read
   before saving, to a commit that descends from that value and from every saved
   commit. It moves only when every saved commit and every file under it is
   proven present, read from the objects and not from git's commit graph.
3. **Remove.** `atyrode ovnfs clean --check-logs --source ~/myParcelle`.

Never saved: files that were not committed (their checkout is kept), and commits
that no name and no log knows.

A checkout that cannot be read, a left-over `.lock` under `refs/saved/` (reported,
never deleted), a full disk or a failed proof ends the run before anything is
removed, and the unit fails, which [operator alerts](hosts.md#operator-alerts)
report. It also fails when ovnfs refuses every removal it was asked for. A slot
with less than 16 GiB of memory available, no answer from GitHub or ovnfs, or
the name moved by another run removes nothing and leaves the day to the next
slot (03:00 UTC and every four hours), and so does a daemon that stops before or
during the removal; the unit fails only after three days without a completed
run.

An apply leaves a run in progress alone, and the next slot uses the new version.

Two limits:

- Nobody is told if the timer itself never fires: the three-day alarm counts
  only when the unit runs.
- A checkout with its own unpushed commit checked out stays (`unpushed`),
  although the commit is saved.

An empty file in a checkout's root keeps that one: it counts as untracked.

**Never `git push --mirror` from `~/myParcelle`**: it sends the name and every
saved commit. Checkouts opened while the name exists carry it too. Undo with
`git -C ~/myParcelle update-ref -d refs/saved/last-copies`; the objects stay
while `git gc` stays off there, and checkouts that already carry the name keep
their copy of it.

## Identities

Two age keys pass through the CLI and neither is ever printed, placed in argv,
or written to the run log. The **machine key** is the one clan vars are
decrypted with at activation, this machine's own and never the operator's;
`clan vars generate <host>` mints it on an operator device and `apply` places
it before the switch, so the activation
that follows decrypts the machine's vars. `provision machine-key --repo PATH`
is the same generation run from the machine itself when it is an operator
device, and the only `provision` verb. The **operator identity** is the key that edits
secrets, one per device, minted where it is used (inside the Secure Enclave on
a Mac) by `operator init`, which never replaces an existing
`~/.config/sops/age/keys.txt`; both `operator` verbs refuse on a portable
profile with exit 65, and the platform branch reads the registry's system
rather than `uname`, so its branch is exercised from a Linux sandbox.
`apply` offers operator identity initialization when needed, but leaves
machine-key authoring to an explicit checkout. `doctor provisioning`
carries them as the `machine-key` and `operator-identity` surfaces
(`not-applicable` on a portable profile; `incomplete` with no key; `degraded`
when the key exists but is not placed, or not registered, with the exact
commands as the remedy; `ok` otherwise). The custody model, both enrolment
ceremonies step by step, and what a lost device costs are in
[secrets.md](secrets.md).

## Inspection and diagnostics

The Git identity has no verb of its own: its authentication and signing keys
are a clan var generated on an operator device and placed by activation, and
Git and `ssh` read them directly; `doctor provisioning` reports the
`git-identity` surface as `not-applicable` on a portable profile, `degraded`
while the key is not placed (with `clan vars generate <host>` on an operator
device, then `atyrode apply`, as the remedy), and `ok` once it is. The custody
model is in [secrets.md](secrets.md#git-identity).

`atyrode runtime run local-qwen` starts OMP with a dedicated profile and local
configuration. Each process holds its own session lease. Ten minutes after the
final session closes, the WSL idle reaper verifies that vLLM
has no active or queued requests and no new token activity, then stops the
container and releases its GPU memory. A new session or direct API activity
resets the deadline; stale leases from crashed processes are discarded.

Diagnostics use stable non-zero exits for invalid input, missing files or
tools, identity mismatches, and activation failure, and never expose
credentials. `doctor system` audits the boundary that package installation
alone cannot satisfy, including on macOS the residue of an interrupted or
superseded Nix installation: that is the state
[`bootstrap/install.sh`](../bootstrap/install.sh) repairs before Nix exists,
so repair stays in the installer while detection is shared, and a machine that
installed successfully years ago is re-examined on every `atyrode doctor` and
told which command repairs what it carries. Its check IDs, row schema,
statuses, exits, and read-only probe contract are in [Home Manager and system
boundary](system-boundary.md). `doctor git` separately audits author identity,
signing trust, SSH key selection, forge protocols, credential helpers and
`gh` token storage. It stays offline unless invoked as `atyrode doctor git
--online`, which checks the selected authentication key against the `gh`
account's GitHub registrations. An unavailable or malformed API response is
unknown, never proof that registration is missing. Custom SSH commands are
not executed. `failed` checks return 69; `warning` rows remain visible without
failing the report. JSON contains classifications, paths and fingerprints,
never key material, tokens, helper arguments or remote URLs. See
[secrets.md](secrets.md#git-identity) for the diagnostic boundaries.

With `--online`, the token-storage check may also ask `gh auth status` about
github.com; offline it only inspects local files and environment metadata.
