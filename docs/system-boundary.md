# Home Manager and system boundary

Home Manager owns the portable user environment in this repository. It can
install a client or shell and configure files below the user's home directory,
whether standalone or integrated into nix-darwin/NixOS. It cannot make a native
account database, daemon, device rule, privileged group, or package manager
operational. Those prerequisites belong to the corresponding system layer and
are checked separately.

Decision record: [ADR-0002](adr/0002-home-manager-primary-authority.md).

## Ownership matrix

| Concern | Standalone Home Manager on Linux | Home Manager through nix-darwin | Home Manager imported by NixOS |
|---|---|---|---|
| User packages and dotfiles | Home Manager | Home Manager | Home Manager |
| Zsh startup, Git, CLI and agent configuration | Home Manager | Home Manager | Home Manager |
| Home Manager generations | Home Manager | Home Manager inside the Darwin generation | Home Manager inside the NixOS generation |
| Account and login-shell selection | `atyrode apply` registers `$HOME/.nix-profile/bin/zsh` in `/etc/shells` and selects it with `chsh` using explicit privilege, reconverging after every activation | nix-darwin registers Zsh and sets the existing primary user's `UserShell` to `/run/current-system/sw/bin/zsh` during activation | The consuming infrastructure enables Zsh and sets `users.users.<name>.shell` |
| `sudo` authentication | Operating system/operator | nix-darwin manages `/etc/pam.d/sudo_local`, enabling Touch ID with password fallback and reattachment for tmux sessions | The consuming infrastructure |
| Nix daemon, store and service lifecycle | The system-wide Nix installation | nix-darwin | The consuming NixOS infrastructure |
| Nix trust, cache and optimisation policy | System Nix configuration; never a Home Manager `nix.conf` override. Bootstrap does not enrol custom caches; `doctor` checks the system-owned official-cache policy | nix-darwin | The consuming NixOS infrastructure |
| Container engine and privileged access | System/operator, using a rootless per-user engine | OrbStack runtime state, outside Home Manager | The consuming infrastructure |
| Android device access | System-owned udev policy | macOS per-device USB authorization | The consuming infrastructure's udev policy |
| Antivirus signatures and scanning | Unmanaged; ClamAV is intentionally absent | Unmanaged; ClamAV is intentionally absent | An infrastructure concern if the host elects to provide it |
| Homebrew installation and declared casks | Not applicable | nix-homebrew and nix-darwin; Homebrew retains native mutable state | Not applicable |
| Filesystems, networking, firewall, SSH, services, logging, updates, monitoring, backups and secrets | Operating system/operator | Operating system and nix-darwin where declared | The consuming infrastructure |

The Mac keeps Homebrew taps immutable and does not broadly upgrade declared
applications during activation. Zen Twilight is the deliberate exception:
activation upgrades that one greedy cask to the version in the pinned cask tap,
leaving every other application under the existing no-upgrade policy.

## Windows and NixOS-WSL

The home Windows machine deliberately has two ownership domains:

- NixOS-WSL owns the Linux guest, its system generation, the `alex` account,
  integrated Home Manager profile, and WSL interoperability settings.
  [Converge the guest locally](day-to-day.md#converging-a-machine); the
  Windows interop boundary does not include SSH administration.
- Native Windows remains outside Nix. `fleet/windows-packages.nix` is a reviewed
  package declaration consumed by `atyrode windows plan/apply`; the controller
  invokes the existing `winget.exe` as the interactive Windows user to
  reconcile the declared exact package IDs.
  The same phase manages one named native WireGuard tunnel for the
  [Tern workspace](tern-workspace.md). Its private key stays on Windows:
  WSL supplies public desired state, not a VPN configuration containing keys.
  It also previews and reconciles the interactive user's declared
  [Tern client settings and quota plugin](tern-workspace.md#shared-desktop-settings-and-quota-widget).
  The guest resolves Windows roaming application data through WSL interop.
  Plan reads the native profile without writing; apply reconciles the declared
  values and pinned plugin entry without recording a settings history.

`get.ps1` is the one native bootstrap boundary. Its default action is a
non-mutating plan. Apply requires PowerShell elevated as the Windows account
that owns or will own the distribution. It refuses to reuse an unmarked
distribution or non-empty install location. On first install it imports the
hash-pinned stock NixOS-WSL image, marks it pending, and builds the exact Git
revision. Before the guest switches, the candidate checks readiness of WinGet
and the reserved tunnel. If either blocks, the stock guest stays pending for a
retry without switching generations or changing native state. Bootstrap then
switches the same closure it checked. As the managed user, it applies the
declared guest and native settings without prompting and reconciles the
Windows packages and tunnel. An unreadable settings file does not block the
guest switch or native package and tunnel work, but bootstrap reports an
incomplete result after those steps. The activation marker at
`/etc/atyrode/wsl-host.json` identifies the managed guest, not the state of
post-switch reconciliation.

The reserved tunnel and native osquery need the Windows administrator token.
A routine `atyrode apply wsl` from a non-elevated terminal switches the guest and
reconciles packages and declared settings when the WireGuard client is already
installed, then reports the protected tunnel and osquery as not checked.
Without the WireGuard client it refuses before the guest switches. Use an
Administrator terminal to verify or reconcile either protected service; the
elevated phase also [installs the osquery credential](secrets.md#windows-automatic-placement)
from the guest.

The same elevated phase also places the attestation's
[firewall rule](#the-attestations-windows-firewall-rule); unelevated, it is
reported as not checked.

The guest switch and native reconciliation are separate. Nix generations can
roll back the WSL guest; they cannot roll back Windows state. A failed Windows
phase therefore reports the exact
`atyrode windows plan` / `atyrode windows apply` recovery path. Reconciliation
installs reviewed exact package IDs, but does not silently uninstall a
conflicting Zen channel.

Service-launched shells may start without the
Windows PATH inherited by a Windows Terminal login. The WSL module and the
CLI's pre-activation Windows check share `atyrode-wsl-path`: it locates Windows
under the configured automount root, asks `cmd.exe` for its PATH, and translates
it with upstream `wslpath`. This also lets a shell from an older generation
reach activation without first needing the new shell startup configuration.
No session's `WSL_INTEROP` socket is cached or substituted; an unset variable
can use WSL's distro interop server. Failure to discover or execute Windows
commands is diagnosed separately from a genuinely missing WinGet alias.

Apart from the dedicated tunnel, curated Tern defaults and plugin, and the
osquery flagfile, Windows application accounts, profiles, update services,
caches, and other mutable state remain application-owned.
In particular, Zen's Mozilla account,
sync tokens, cookies, sessions, and browser profile never enter the Nix store
or repository; Mozilla sign-in remains an interactive step on each device.

The repository-owned `wsl` configuration is the deliberate workstation
exception: it owns only the local WSL guest and imports the same capability
modules as every other host.

Starting the managed distribution while another WSL distribution is already
running can leave the guest without a systemd user session (`wsl: Failed to
start the systemd user session`, and `systemctl --user` cannot reach the user
bus). This is an upstream WSL defect rather than managed state:
[NixOS-WSL #888](https://github.com/nix-community/NixOS-WSL/issues/888) tracks
it against
[microsoft/WSL #13188](https://github.com/microsoft/WSL/issues/13188). Interop
commands, `atyrode doctor`, and Windows reconciliation still work without the
user session. Recovery is `wsl --shutdown` followed by starting
`atyrode-nixos` first; keep other distributions free of logon autostart
launchers so the managed guest boots alone.

Optional myParcelle CI capacity: as `alex`, run `ci-burst on`,
`ci-burst status`, or `ci-burst off` (immediate stop and hold at the console) without sudo.
`ci-shared` selects eligible work on WSL or the general-purpose slots of the
CI hosts (four each on `ci-01` and `ci-02`, three on `ci-03`); WSL and two slots per host also
carry `ci-compare`. The application workflows and planner decide what can use
those labels or GitHub-hosted runners. `ci-01-host` selects the dedicated CI
hosts (any of them), not WSL.
These are placement labels, not access control. The checked-in `merge_group`
routes are retained infrastructure, not the normal pull-request path.
The verifier attests the slots that fit, up to three by default. More free
disk does not increase the pool beyond that count without a new attestation.
Admission counts three logical CPUs per slot, 10 GiB RAM without swap, and a
fixed 22 GiB disk slice. The engines share one budget of 10 logical CPUs at a
low weight, and a slot may use up to 6 of them when the others are idle.
Admission reserves two logical CPUs, 5 GiB guest RAM,
and 15 GiB native disk in addition to the job slices (81 GiB free for three
workers, or 103 GiB when a replacement template is needed). The offline
verifier can resize older stores without moving the control filesystem.
If rolling back to an older generation that cannot use it, leave burst off.
The root-only verifier must first pass isolation checks and clone a public
repository with the bundled JavaScript action runtime. With WSL off,
only the consumer's other configured runner routes are available.
`ci-burst off` cuts the pool's traffic without waiting for GitHub and
abandons in-flight jobs. Shutting down the PC also fails those jobs.
While the pool is enabled or draining, `atyrode apply` on WSL refuses to
switch generations. From a terminal it drains the pool first and restores it
after the attestation ([procedure](wsl-ci.md#wsl-ci-apply-and-attest)); without
a terminal, run `ci-burst off` and wait for it to finish before applying.
Non-mutating previews still work.
To resume an enabled toggle at Windows sign-in without a terminal, configure
a Task Scheduler
**At log on** task owned by the Windows user who owns `atyrode-nixos`, with
program `wsl.exe` and arguments
`-d atyrode-nixos -u root --exec /run/current-system/sw/bin/ci-burst resume`.
If a post-apply attestation is waiting for a Windows session, that task
starts it instead, and the attestation restores the pool itself. The task
keeps the distribution running for the whole Windows session.

Agents may operate the already-attested pool from `dev-01` as `alex`. The
private key exists only there, owned by `alex` at mode `0600` in the private
`~/.ssh`; any process running as that account shares its toggle authority.
Use the separately verified WSL host pin:

```sh
ssh -F /dev/null -6 -T -i ~/.ssh/atyrode-wsl-ci-toggle -o IdentitiesOnly=yes \
  -o BatchMode=yes -o StrictHostKeyChecking=yes -o GlobalKnownHostsFile=/dev/null \
  -o UserKnownHostsFile=~/.ssh/atyrode-wsl-ci-toggle.known_hosts \
  -o KexAlgorithms=curve25519-sha256 wsl-ci-toggle@wsl.fleet status
```

Replace `status` with exactly `on`, `off`, `auto-on`, `idle-off`, `epoch`,
`button-on` or `button-off` when authorized (all but the first two are the
dev-01 controller's own; see below; the button verbs read `<epoch> <deadline>`
on standard input). The toggle key has no shell,
PTY, forwarding, or remote attestation verb (agent administration is a separate
[key and login](wsl-ci.md#wsl-agent-access)). The command and any refusal are
logged under `ci-burst-remote` in the WSL journal. SSH runs that helper directly
from the system closure; it is not installed on the operator's PATH.
The toggle's sshd session opens no logind session (`pam_systemd` is off for
`sshd`, which admits only this account), so a request answers without waiting
for a user manager, and its login shell is `dash`, which reads no system shell init
(that init calls Windows interop and can block); `checks.<system>.wsl-ci-toggle-ssh` runs the real endpoint
in a VM and requires an answer within 15 s. Follow the local
[apply and attestation procedure](wsl-ci.md#wsl-ci-apply-and-attest) after a verifier-policy change.
Attestation binds native TCP/UDP canaries only on the WSL virtual switch (NAT mode)
or on the loopback Windows shares with the guest (mirrored mode, see
[Networking mode: mirrored](wsl-ci.md#wsl-ci-apply-and-attest)) and uses a disposable guest namespace for LAN/overlay/metadata controls; it
opens no listener on the physical LAN. It checks all three runner/DinD slots
and publishes the new receipt only after both fixtures are cleaned up.
Only the final `OK` confirms the attestation passed and burst remained off.
Only arm the dev-01 controller after a successful attestation.
`ci-burst status` reports local pool state separately from GitHub runner
availability. `off` is an immediate stop, not the graceful apply drain.

#### The attestation's Windows firewall rule

The native canary is a positive control: the guest must reach the TCP and UDP
listeners that `powershell.exe` hosts on the WSL switch, or attestation fails
(`windows4` and `windows6` in `myparcelle-ci-wsl-control.sh`, which also
requires both protocols' listener counters to move). Windows Defender Firewall
blocks an application with no matching rule and asks the user once; accepting
leaves an app-wide inbound Allow rule for `powershell.exe`, and cancelling
leaves a Block rule that would fail every later attestation. A non-elevated
process cannot add a rule, so the elevated Windows phase of `atyrode apply wsl`
(the same phase and interop path that places the osquery credential) reconciles
two rules, one per protocol, named `Atyrode WSL CI attestation canary (TCP)`
and `(UDP)`, group `atyrode`:

- inbound Allow for `%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe`
  only, local port `45938` only (`attestationPort` in
  [`fleet/machines/wsl/address.nix`](../fleet/machines/wsl/address.nix));
- remote address `LocalSubnet`, a keyword Windows re-evaluates, so the rule
  needs no change when the NAT subnet changes; every profile, edge traversal
  blocked. There is no interface filter: the firewall stores one by adapter
  identity, which WSL recreates at each Windows boot, so the rule is stable
  across reboots by construction.

The same elevated apply removes the inbound rules named
`Windows PowerShell 5.1` whose program is that `powershell.exe` (the Allow and the
Block the Windows prompt creates) and no other rule. An unelevated apply or plan only
reports them. If the guest cannot reach the canary, the verifier says to run an
elevated `atyrode apply wsl`.

Under mirrored networking the canary listens on `127.0.0.1` only, and the same
two rules are scoped to `127.0.0.1` as local and remote address only (never
`::1`, which Windows rejects in a firewall rule and mirrored mode does not bridge
for IPv6 loopback between guest and host; `wsl-ci-firewall.ps1` takes the
declared networking mode), so the LAN is not
admitted by them at all; NAT keeps `LocalSubnet`. The first mirrored apply
reports the rules as `change` and an elevated apply rewrites them. Whether
Windows applies a rule to the guest's loopback traffic is only known from a live
attestation. The Windows phase also writes the networking mode to `.wslconfig`
and reads the Hyper-V firewall of the VM
([wsl-ci.md](wsl-ci.md#wsl-ci-apply-and-attest)).

Under NAT the rule is not what keeps the LAN out. The canary binds only the WSL gateway
and the vEthernet link-local address
(`myparcelle-ci-wsl-attest-native.ps1`, the `IPEndPoint` of each
`TcpListener` and `UdpClient`) and aborts when any active non-WSL interface has
weak-host receive enabled (the `$weakReceive` check), so nothing listens on a LAN
address and a LAN host cannot reach the gateway address.

Residual risk: any other PowerShell process on the PC that listens on port
`45938` on all addresses would be reachable from the local subnets (the LAN) while
the rule exists, never from beyond them. Job slots are blocked from the WSL side
by the guest's destination deny. Fleet's inbound scripting-host policy needs an
exception for exactly these two rules.

If the Windows Firewall prompt ever appears for PowerShell, choose **Cancel**,
not **Allow access**, then run an elevated `atyrode apply wsl`: it removes the
rules the prompt created and restores the managed ones.

The dev-01 `myparcelle-wsl-autoscale.timer` checks about every two minutes.
A TCP connection failure during the status probe (Windows asleep, WSL stopped)
still reads GitHub but requests no toggle. Other status probe failures report
an error. If SSH loses the reply after a toggle is sent, the outcome is unknown:
check `ci-burst status` before retrying.
Wake-on-pending: unless every PC slot is online and idle, each tick looks
through recent active eligible runs for a queued job this PC can take (labels
within `self-hosted, linux, x64, ci-shared, ci-compare`). The same finding on
two ticks in a row starts the attested PC pool (ci-01 has left the job
waiting, whether or not all its slots are busy); one finding is enough for a
dispatch on `release-check/<sha>`, whose jobs are never noise. A sleeping
Windows cannot be started from dev-01: the work waits and the outage line below
is the only signal. A start that brought no
slot up is retried after four minutes. Only protected refs wake the PC: a
push to `main`, a dispatch on `release-check/<sha>` naming its own commit, or a
pull request run, of the repository itself (never a fork). The workflow must, on `origin/main`
in the canonical myParcelle checkout, have a job asking the shared labels
without pinning a CI host (the PC is a plain runner of the shared pool, taking
what ci-01, ci-02 and ci-03 take, so a job's permissions or secrets do not
keep it from waking the PC). A run executes its own commit's workflow, scripts and local actions,
and only `main` has a ruleset, so a branch name proves nothing. GitHub must
therefore place the run's commit on `main` (a comparison with `main` reads
`ahead` or `identical`; a pull request's commit is not on it, so only its own
workflow copy and main's are tested), and the workflow file at that commit must
itself pass the same test for the run's event. On-request dispatches and every other
branch never wake it, and a pull request only while the repository variable `CI_PC_PR_WORK` reads exactly `1` (the operator's rollout gate, read fail-closed on each decision: unset, refused or unreachable means closed) and only for a queued job asking nothing but PC labels (the wake filter is not runner admission: the attestation still decides whether the pool may start); anything the controller cannot verify does not wake it either.
After twenty observed idle minutes the controller sends `idle-off`, at least
15 minutes after the previous toggle, never while an eligible `release-check`
run created in the last three hours is queued or in progress (the journal line
prints `release-active=`). Who started the pool is the PC's record, saved with
the pool's state under the hold lock: `on` (the console, even on a pool already
on) records manual; the controller's `auto-on` records automatic, and only for
a pool that was off; a resume or a restore keeps the record. `idle-off` stops
an automatic pool and answers `WSL burst on: kept, started by the operator` for
a manual one, in the same locked step as the cut, so an `on` saved while it
waited wins. The controller then stops asking until the pool goes off (the
journal line prints `mode=manual`, `mode=auto` or `mode=-` for not yet known).
A pool that stays on with fewer slots active than configured for twelve
minutes (six ticks; slots re-registering between jobs last at most five) gets
`auto-on` again, which starts the missing slots and leaves running ones and the
record alone.

Each change the operator should know of is one direct message through
admin.tyrode.dev's PC CI section (`POST /api/pc-ci/event`): started by the
controller (and why), started at the console, started or stopped by his
button, stopped for idleness, stopped on the PC (with or without a hold:
dev-01 sees the hold but cannot identify which command or guard stopped
the pool), unreachable for two ticks while on and
reachable again, slots restarted, a start refused (stale attestation, hold,
apply in progress, disk; never the PC's text). dev-01 sends only a cause from
the admin's fixed list and slot counts; the admin writes every word, and each
message carries one button for the opposite state.

A press of that button, once confirmed, is a request dev-01 claims on its
next tick (`POST /api/pc-ci/claim`, a separate key). Each reported state
carries, on dev-01 only, the PC's epoch read just before it (`ci-burst
epoch`: the PC's boot ID and its cut count, which every stop moves and a
reboot restarts). dev-01 hands the PC a request only if its
generation is the newest state it reported, the pool it reads right then is in
the state the button was offered for, and the request's absolute expiry has
not passed. The PC's `button-on`/`button-off` then read `<epoch> <deadline>`
on standard input and check the epoch, the pool state and the deadline again
under the hold lock every cut transition takes, at the transition itself: a
console stop then start in between, or a reboot, leaves a new epoch even when
the pool is in the same state, and the stale button does nothing. A button
cannot release a hold or bypass attestation or cutoff checks. The outcome goes to
`POST /api/pc-ci/result` (superseded, expired, refused with its cause, or
done); a command whose answer was lost, or that a tick ended under, is
reported unknown and never run again. A button stop returns the pool to
automatic mode. Nothing is claimed while the unit is disarmed (checked again
just before the PC is called) or unless every report of the tick was sent and
saved. The count of reports owed is saved with what the controller last saw
of the pool; a report owed but lost before it was queued disables every
button until the next report goes through.

The keys are `~/.config/atyrode/pc-ci-event.env` and `pc-ci-claim.env`
(`notify:plug --admin-variable PC_CI_EVENT_PUBLIC_KEYS` or
`PC_CI_CLAIM_PUBLIC_KEYS`, `--target file:…`), named only by the unit
(`PC_CI_EVENT_FILE`, `PC_CI_CLAIM_FILE`): a run by hand or a test prints its
notices, sends nothing and claims nothing. When a send fails, the messages
wait in `notify.json` in the state directory (the 20 newest) and the decision
is unchanged; `button.json` there holds a claimed request's outcome until it
is reported.
When work the PC can take has waited five minutes with no PC runner online (the PC
unreachable, a start that failed, a lost registration), the controller logs
one `PC wait outage: …` line and keeps `pending.json` in its state
directory until the work is taken. operator-alerts turns it into one direct
message per outage ([operator alerts](hosts.md#operator-alerts)). An
operator hold is not an outage. If GitHub, the checkout,
or WSL status cannot be read, it does not request a toggle. An exhausted API
quota, throttling, a GitHub server error or a network failure logs
`decision=wait; github unavailable (…)` and leaves the unit healthy; the
controller skips GitHub until the announced reset. The unit fails only when
GitHub stays unavailable for 30 minutes, or at once for a refused token,
a lost permission or an unreadable answer. Read decisions
on dev-01 with `journalctl --user -u myparcelle-wsl-autoscale.service`; an
observation uses at most eight GitHub REST calls on the operator's quota, and
an unchanged answer is a conditional read GitHub does not count against it.

When the SSH `status` call cannot connect, the line reads `wsl unreachable (<reason>)`
with OpenSSH's own final connect diagnostic: `connection refused` means the PC
answered over the fleet overlay while its toggle `sshd` is closed, whereas
`connection timed out`, `no route to host` or `no answer within the deadline`
mean the overlay carried nothing to the PC. This is a journal detail only; the
notices, `pending.json` and the decision still read `wsl unreachable`.

The dev-01 service is status-only until the operator's WSL attestation passes.
On dev-01, after receiving that receipt, create `armed` with mode `0600`
in `~/.local/state/myparcelle-wsl-autoscale/`. Removing it disarms the
controller without changing the PC pool.

If the PC stays on without a hold and dev-01 stays disarmed for an hour,
operator alerts warn once. Jobs can still run, but automatic scaling and
button requests are unavailable. Only a fresh heartbeat confirming the
controller is armed clears the warning. A gap of more than five minutes in
confirmed observations restarts the hour, not an already open warning.

For intentional status-only operation, create `planned-disarm` beside `armed`
before removing `armed`. Remove `planned-disarm` when maintenance ends.
It only suppresses the warning; it cannot start, stop or arm anything.

Before gaming, run `ci-burst off` in the local `atyrode-nixos` terminal.
This stops the pool immediately and persists the hold across reboots. Run
`ci-burst on` locally when the PC may take work again; it releases the hold and
starts the pool if the attestation and cutoff checks pass. To allow automatic
starts without starting jobs now, use `sudo ci-burst release`. `ci-burst status`
shows the hold. The dev-01 toggle key cannot set or release it.
A hold you set before `atyrode apply` stays set through the apply and its
[automatic attestation](wsl-ci.md#wsl-ci-apply-and-attest), even without a
terminal. Automatic attestation only releases a hold it or the apply took.
A drain record is honoured only while the hold it names is unchanged;
`ci-burst off` and `release` discard it.

## Installed is not operational

Package presence proves only that a program can be invoked. Operational
readiness also depends on state that Home Manager must not silently create:

- Zsh can be installed while the real account database still selects Bash, or
  while the managed path is missing from `/etc/shells`.
- The Docker client can be installed while no engine is reachable. On Linux,
  readiness means a rootless engine at `/run/user/<uid>/docker.sock`; membership
  in the root-equivalent `docker` group is forbidden. On macOS, readiness means
  the explicit `orbstack` Docker context is available.
- `adb` can be installed while Linux USB access has no suitable udev rule.
  Readiness requires an Android/ADB-identified vendor rule using `uaccess`, or
  a reviewed `adbusers` or `plugdev` group rule whose group the user actually
  belongs to. On macOS the
  check proves ADB is installed; macOS still grants device authorization at
  connection time, so it does not claim that a particular device is trusted.
- The Nix CLI can run while the daemon is unreachable or its effective trust
  and cache settings differ from policy.
- Declared Homebrew casks can be present while additional, undeclared Homebrew
  state has drifted outside the generated Brewfile.

Antivirus signature updates, scheduled scans, quarantine, and alert handling
are system-owned; no managed host declares that policy, so ClamAV binaries must
be absent.

## System diagnostics

Run the read-only readiness audit for the active host, or name a registered
host explicitly:

```sh
atyrode doctor system
atyrode doctor system wsl
atyrode doctor system macbook --json
```

The checks always appear in this order:

| Check ID | What it establishes |
|---|---|
| `login-shell` | The real account database selects the expected executable Zsh path and that path is listed as an allowed shell. |
| `nix-daemon` | The system-owned daemon store is reachable. |
| `nix-policy` | Trusted users match the exact host contract (`root` for portable Home Manager profiles; the declared list for integrated NixOS), only the official Nix cache and its signing key are configured, signatures are required, and the nix-darwin optimiser is scheduled on macOS. |
| `container-engine` | The selected container engine is reachable without Docker-group membership, or the capability is not selected. |
| `antivirus-data` | Verifies ClamAV binaries are absent while no host owns signatures/scanning; an unmanaged binary is drift. |
| `device-permissions` | Android access policy is ready, or the `mobile` capability is not selected. |
| `homebrew-drift` | The generated nix-darwin Brewfile matches Homebrew state, or Homebrew does not apply. |
| `bootstrap-residue` | macOS carries none of the states `bootstrap/install.sh` repairs before Nix exists: an unrestored `.backup-before-nix` shell rc, an `/etc` profile file where nix-darwin owns a link, an `/etc` link into a store path that is gone, a TLS anchor Nix cannot read, an `fstab` line mounting `/nix` from a volume that no longer resolves. Not applicable off macOS. |
| `background-jobs` | launchd has loaded every job the running generation declares. It lists them by name, which macOS does not: System Settings shows each one as "sh". Not applicable off macOS. |

Each row has a stable `id`, `owner`, `required`, `status`, `code`, `summary`,
`remediation`, `expected`, and `actual` shape. Status is one of:

- `ok`: the applicable readiness contract is satisfied;
- `incomplete`: installed capability or required system policy is not ready;
- `not-applicable`: the platform/capability does not require the check, or a
  deliberately unmanaged feature such as antivirus is being recorded.

JSON output has `schemaVersion: 1`, the canonical host, platform, system,
capabilities, ordered `checks`, an aggregate `ok`, and
`mutationBoundary: "read-only probes"`. It reports booleans and policy results
instead of raw Nix configuration values, so cache URLs containing credentials
cannot leak through the diagnostic.

The command exits `0` when no check is incomplete, `69` when remediation is
needed, `64` for invalid invocation, and `65` for an unknown or mismatched host
identity. Internal policy/schema failures use `70`.

Diagnostics do not start or restart services, change shells or groups, install
udev rules, update antivirus data, start ADB, or remove Homebrew packages. In
particular, the Android probe does not run `adb devices`, which could start a
daemon and create authentication state. The Homebrew probe runs `brew bundle
check` plus generated `brew bundle cleanup` with standard input closed and
without `--force` or `--zap`; it reports drift without offering the
activation-only reconciliation prompt.

## Login-shell convergence

Home Manager owns Zsh configuration but not the account's login-shell field.
Which layer closes that gap is exactly what the `login-shell` row reports as
its `owner`:

- On a portable Home Manager profile the owner is `atyrode`. After a successful Home Manager
  activation, `atyrode apply` verifies `$HOME/.nix-profile/bin/zsh`, registers
  it in `/etc/shells`, and selects it with `chsh` using explicit root or
  `sudo` privilege — each step only where the state is actually wrong — then
  reads the account database back. It never treats the inherited `$SHELL`
  environment variable as proof.
- Through nix-darwin the owner is nix-darwin. It declares the system Zsh path
  and updates only the already-existing primary user's `UserShell`. Activation
  refuses to invent a missing user.
- Under NixOS the owner is the consuming infrastructure, which owns both
  `programs.zsh.enable` and the user's system shell.

The field is re-derived on every apply rather than closed once, so an account
whose login shell is changed out from under the configuration is corrected by
the next apply with no separate command and no state to repair first.

Where `atyrode` owns the field and cannot converge it — no `chsh`, no
privilege to run it, an account database that does not read back — the
already-successful Home Manager activation stays complete rather than being
rolled back or relabelled as failed. Apply prints the reason it could not
converge and exits `69`. Where another layer owns the field, a mismatch is a
warning instead: rerunning apply cannot fix somebody else's activation, so
failing on it would only make a correct Home Manager generation look broken.

## Platform policy details

The reviewed Nix policy is deliberately narrow: the daemon store is
system-owned, portable Home Manager profiles trust exactly `root`, integrated NixOS hosts
trust exactly their declared non-secret `nixTrustedUsers`, the configured
binary cache is the official Nix cache with its signing key, and signatures
are required. nix-darwin also schedules store optimisation. Linux Home Manager
does not pretend to own
those settings; on a portable profile repairs belong to the system Nix
installation, and NixOS repairs belong to the consuming infrastructure.

### Binary cache policy

CI verifies host closures and platform checks without publishing a custom
binary cache. It substitutes from `cache.nixos.org` and builds paths that
the official cache does not provide. A green `ci-gate` confirms the selected
verification; it does not promise that a machine can download every custom
path without building locally. Development-image publication remains
separate and continues after successful main verification.

Main pushes and manual runs keep the full native matrix. Pull requests
with only explicitly allowlisted Linux paths (such as the CI hosts' NixOS
module) and documentation run both Linux legs. The changed paths come from
the pull request's merge checkout, relative to its first parent. Shared,
unknown, workflow, and classifier paths keep the full matrix. A
documentation-only pull request uses the documentation drift guard.
The [path classifier](../ci/classify-ci-paths.sh) owns the allowlist.

`fleet/system-boundary.json` names the official cache and its public signing
key. `modules/shared/binary-caches.nix` derives the single-entry lists used by
nix-darwin, NixOS-WSL and the development image. Signature verification and
the existing trusted-user restrictions remain enabled.

Standalone Linux daemon settings belong to the system Nix installation,
not Home Manager or a user `nix.conf`. Bootstrap no longer enrols additional
caches. Existing machines can retain older system cache entries until their
system owner reconciles them; changing repository policy does not rewrite
running machines. `atyrode doctor system` reports that drift without changing
the daemon configuration or trust policy.


### x86_64-linux outputs from the Mac

Outputs for `x86_64-linux` that the official cache does not provide are built
by CI on x86 runners; for the infrastructure repository's RAM installer image
and its VM test, that repository's own CI does it. The Mac declares no Linux
builder on purpose, and a Mac build of such an output fails closed with no
builder for `x86_64-linux`.

The alternatives were rejected: a `dev-01` remote builder needs a
root-readable builder key on the Mac, and `dev-01` has no `/dev/kvm`, so VM
tests would be emulated; the nix-darwin `linux-builder` is aarch64-native and
would emulate x86; building on the target does not cover outputs that are not
a host's own closure.

On macOS, nix-darwin owns the immutable list of Homebrew taps and casks.
Activation runs Homebrew Bundle with forced cleanup and zap: undeclared taps,
formulae, and casks are uninstalled and their support files purged, so
retiring a declaration removes the software from the machine on the next
apply with no bespoke removal code. Zap is deliberately data-destructive for
undeclared casks; native state worth keeping must be declared. Broad automatic
updates and upgrades remain disabled; Zen Twilight is the named exception
above. Homebrew's cellar and application state remain native mutable state.
