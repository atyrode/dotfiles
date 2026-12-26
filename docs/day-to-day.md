# Running the fleet

The commands that come up in a normal week, and the one thing each of them is
for. Everything here is `atyrode`: it is the only front door, and it wraps
`clan`, `nh`, `home-manager` and `sops` so that a machine never needs a
different command depending on what it is.

Concepts live elsewhere and are linked where they matter: what a machine is
made of is [hosts.md](hosts.md), who can read a secret is
[secrets.md](secrets.md), and the reasoning behind the fleet's shape is
[ADR 0008](adr/0008-fleet-shape-and-substrate.md).

## Starting an OMP session

```sh
atyrode session fix-import --origin https://github.com/owner/project.git --repo ~/project
atyrode session review-import --origin https://github.com/owner/project.git -- --preset deep
```

Omit `--repo` to use the repository containing the current directory. Supply
its expected fetch URL, in the same form Git uses after any URL rewrites
(`git remote get-url origin`). The command refuses a mismatch before
contacting the remote. It fetches the remote's current default branch and
starts OMP in a fresh [ovnfs checkout](agent-tools.md#isolated-checkouts),
without switching or editing the source tree. Put OMP options and prompts
after `--`; `--cwd` is not allowed because the checkout is the session's cwd.
Choose a new name for each checkout. When OMP exits, `atyrode session` removes
the checkout automatically only if it is idle, clean (no tracked edits,
untracked files, or stash the source folder does not also list), and its `HEAD` is pushed to a remote; otherwise it
leaves the checkout in place and prints why. Run `ovnfs rm NAME` once you no
longer need a kept checkout, or sweep stale eligible checkouts with:

```sh
atyrode ovnfs clean --dry-run            # preview eligible checkouts (default age: 24h)
atyrode ovnfs clean --min-age-hours 0    # remove idle, clean, pushed checkouts immediately
```

`atyrode ovnfs clean` checks daemon liveness without autostarting, reads Git
state with `GIT_OPTIONAL_LOCKS=0`, verifies no active process holds a cwd or
open file descriptor inside the checkout, and removes only via
`ovnfs rm --if-id --if-touched` (never `--force` or `ovnfs prune`).

On `dev-01` a [daily run](atyrode.md#daily-removal-of-idle-checkouts), once
switched on, saves and removes idle `~/myParcelle` checkouts by itself.

A session whose OMP did not end by itself (stopped by a signal, its terminal
closed, or failed) keeps its checkout whatever it holds, and prints the command
that goes back into it.

Run `atyrode session --help` or `atyrode ovnfs --help` for the syntax.

## Converging a machine

```sh
atyrode apply            # this machine, from the latest published main
atyrode apply --plan     # what it would do, without doing it
```

`apply` is the whole of routine operation. It activates the published flake,
so no checkout is needed and the command behaves the same from any directory
on any machine. It prints a numbered plan, then walks it: every command that
changes something is shown as its argv before it runs, and every step ends in
one verdict. Nothing else is expected to be run by hand on a normal day.

A remotely deployable machine can converge over SSH:

```sh
atyrode fleet plan dev-01 --repo ~/nix-dotfiles     # vars, reachability, evaluation
atyrode fleet apply dev-01 --repo ~/nix-dotfiles    # build here, activate there, verify
```

`fleet apply` builds the closure on the machine running the command (the
target's own platform only: see
[x86_64-linux outputs from the Mac](system-boundary.md#x86_64-linux-outputs-from-the-mac)),
copies it to the target, has the target read it against its own running generation,
and activates through the target's own `atyrode apply --candidate`, so the
target needs no toolchain and no checkout. Where it is reached is the
machine's own `clan.core.networking.targetHost`: a deployment cannot be aimed
somewhere the reviewed configuration does not name. `dev-01` names its public
address.

WSL system administration is local-only: run `atyrode apply wsl` from a
local WSL terminal. Its `wsl.fleet` overlay name serves the
[private Tern endpoint](tern-workspace.md#wsl-host-picker) and a
[forced CI toggle command](system-boundary.md#windows-and-nixos-wsl),
not login or deployment.

### Knowing when to apply

An update is a prompt, never something that happens behind your back: what
changes on a machine is yours to time, read and watch. So the machinery is
read-only. Every hour a per-machine timer runs `atyrode changelog --record`,
which asks GitHub what `main` has that this machine does not, and every new
interactive shell then prints one muted line while an update is waiting:

```text
atyrode: 3 commit(s) waiting on main (9d09992e6afc, CI green) -- read: atyrode changelog; take: atyrode apply
```

It repeats on every shell -- a shell an agent opened and closed must not be
the one that dismissed it -- and stops the moment the machine runs `main`.
`atyrode changelog` lists the commits, oldest first, and says whether CI has
passed that head. Green confirms verification, not published custom binaries:
`apply` downloads available paths from the official Nix cache and builds the
rest locally. `atyrode doctor` reports the same drift. Then `atyrode apply`,
in front of you.

## Asking a machine what is wrong

```sh
atyrode doctor           # every family, one verdict
atyrode doctor --json
```

`doctor` inspects five families without changing the machine: host identity,
the system boundary, Git identity and signing, capability tools, and
provisioning (including generated agent context). Exit 69 means a required
check is incomplete; identity mismatches use 65, and an unavailable report
can return 70. Read the rows for individual findings: an unconfigured
optional surface can be reported even when the aggregate exits successfully.
Use `--json` for a structured report with these same families.

`atyrode apply` reviews provisioning after activation. In a terminal it
offers ceremonies the CLI owns and names the separate operator actions for
the others.

## Adding a machine

1. Register it in [`fleet/hosts.nix`](../fleet/hosts.nix): a name that says
   what the machine is, its system, activation and capabilities. A headless
   NixOS machine also gets a directory under `fleet/machines/<name>/` for its
   disk, boot, network and hardware report.
2. Open a pull request. CI verifies the applicable host closures and platform
   checks; it does not publish custom binaries. The machine substitutes
   available paths from the official Nix cache and builds the rest.
3. On an operator device, in a checkout: `clan vars generate <name>`. This
   mints the machine's age key and its declared secrets and commits the
   encrypted output. `atyrode provision machine-key --repo PATH` runs it from
   an explicitly selected checkout on an operator device. Publish the result
   before applying it.
4. On the machine, `atyrode apply` places the machine key before activation
   so that it can decrypt the machine's vars. For a remote-deployable
   machine, use `atyrode fleet apply <name> --repo PATH` instead.

For a fresh installation use [Mac or portable Linux bootstrap](bootstrap.md),
the [headless NixOS procedure](hosts.md#installing-a-nixos-machine), or
[native Windows bootstrap](system-boundary.md#windows-and-nixos-wsl).

## Adding a device you edit secrets from

Every fixed machine can be an operator device; none is special.

```sh
atyrode operator init    # mint this device's key, print the two clan commands
```

The key is minted where it is used — inside the Secure Enclave on a Mac, an
age file elsewhere — and never leaves the machine. The command prints the two
`clan secrets` lines that register the device as a user in the `admins` group;
run them in a checkout and commit. From then on every value in the repository
is readable by that device, because everything is encrypted to the group.

`atyrode operator show` says whether this device is registered, and
`atyrode doctor provisioning` carries the same as a surface.

## Adding a secret

A secret is an output of a `clan.core.vars.generators.<name>` entry in a
machine's Nix configuration: a script, its inputs, and the files it produces,
each marked secret or not. Declare it, then on an operator device run
`clan vars generate <machine>` and commit; `atyrode apply` on the machine
places its deployed outputs at activation. The details, including what may
read what and how to run Clan writes on Linux, are in [secrets.md](secrets.md).

## Losing a device

```sh
clan secrets users remove alex-<device>
```

Clan re-encrypts every value the group could read without that device and
commits, so from that revision on the device can decrypt nothing new. What it
already read is what a leaked laptop always costs; rotate the values that
matter. The machine keys are unaffected, because a machine key is the
machine's, not the operator's.

## Break-glass

Bitwarden is not part of routine operation, and nothing in `atyrode` opens
it. It holds exactly one thing this fleet depends on: the `alex-recovery` age
key, the recovery identity registered in `admins` alongside every device, so
a fleet whose devices are all lost is still readable. When that day comes the
note is read by hand with the `bw` CLI, which the development profile still
installs, and the key is written to `~/.config/sops/age/keys.txt` on whatever
device is doing the recovery. No machine's Git identity, archive document,
broker token, or any other secret lives there any more; those are clan vars.
`atyrode doctor` mentions Bitwarden nowhere, and `bw status` may read
`unauthenticated` on every machine without anything degrading.

## Keeping the machine small

```sh
atyrode clean --yes      # collect what nothing points at
atyrode rollback         # the previous generation, activated
```

Nothing collects on its own on a workstation; the machine tells you when it is
worth doing. The headless NixOS servers are the exception: a weekly `nh clean`
keeps their newest ten generations and anything newer than two weeks, since
nobody is logged in to run it
([ADR 0007](adr/0007-explicit-generation-cleanup.md)). Once
a day a per-machine timer records how much of `/nix/store` a clean would
reclaim (unreferenced build and `nix-shell` outputs mostly pile up, not old
generations) and how full its disk is. Every new interactive shell then prints
one muted line when that is 50 GB or more, or the disk is over 85% full:

```text
atyrode: ~120 GB reclaimable in /nix/store (disk 91% full) -- review: atyrode clean --dry-run; take: atyrode clean
```

The line reads that record only, so it costs the prompt nothing, and it is
silent while both numbers are low. `atyrode clean --dry-run` shows the plan and
`atyrode clean` takes it; the look itself never deletes anything. NixOS
machines also hard-link identical store files as they are written
(`auto-optimise-store`), which keeps the store smaller between cleans.

Rollback is why flipping something off is cheap: the old generation is still
there until it is collected, so a change that turns out wrong is one command
away from undone.

### Occasional tools

Software worth having a few times a year is launched, not declared: `comma`
(enabled in `base`) runs any nixpkgs attribute without installing it, as in
`, difftastic`, and the next `atyrode clean` reclaims it. The names worth
remembering:

- `bpftrace` — trace what the kernel is doing to a process without building a probe (Linux only)
- `difftastic` — diff two files by syntax when a line diff is unreadable
- `graphviz` — render a dot graph to an image
- `hyperfine` — benchmark two commands against each other with real statistics
- `imagemagick` — convert, crop, or resize an image from the shell
- `pandoc` — convert a document between markup formats
- `powertop` — find out what is draining a laptop battery (Linux only)
- `qrencode` — turn a string into a QR code a phone can read
- `tcpdump` — capture packets when a service is silent and the logs are not
- `tokei` — count the lines of a tree by language
- `yt-dlp` — download a video or its audio track for offline use
