# WSL CI pool and agent access

Apply, attestation, warm set, networking mode, and `dev-01` agent SSH access
for the optional myParcelle CI burst pool on `wsl`. The ownership model
between NixOS-WSL and native Windows is in
[system-boundary.md](system-boundary.md#windows-and-nixos-wsl); general host
registry rules and operator alerts are in [hosts.md](hosts.md), and the
dedicated CI hosts are in [ci-hosts.md](ci-hosts.md).

## WSL CI: apply and attest

To update the WSL CI pool, open an **Administrator** terminal in the managed
WSL distribution and run:

```sh
atyrode apply wsl
```

(`--ref <merged commit SHA>` selects a reviewed, merged revision.) Then read
the last line. The drain and attestation wait ask for no password; activation
asks for sudo as usual.

1. **Drains.** Apply closes runner admission and waits for running jobs,
   printing `waiting for N running job(s) to finish`. Transient slot states
   get up to two minutes to settle; jobs get up to 30 minutes to finish. A
   timeout or Ctrl-C leaves the pool draining and held without activating
   anything or cutting off its jobs. Run apply again to continue.
2. **Applies.** Activation includes the Windows phase and only starts once
   the pool is off, under the activation interlock.
3. **Attests.** Apply waits up to 45 minutes for the post-apply attestation
   (10 without a terminal). It prints progress when the status changes, then
   reports PASS, FAIL with a log path, WAITING, or that the receipt is
   unchanged. The time limit ends monitoring, not the background check.
   A scheduled retry is not a result. Read the outcome with `ci-burst status`.
4. **Restores.** After a pass, the unit restores a pool that apply drained
   from on. A pool that was off stays off. A hold you set stays in place; only
   the apply's own hold is released on a pass. A failure leaves the pool
   off and held.

For an **immediate stop**, use `ci-burst off` (or `sudo ci-burst off`).
At the PC console, this sets `operator hold=yes`, even if the pool was
already off. The controller cannot restart it for queued work. Run
`ci-burst on` at the console to release the hold and start the pool with
the usual attestation and cutoff checks. To allow automatic starts without
starting it yourself, use `sudo ci-burst release`. Remote and unattended
stops, including the controller's idle stop, do not set or clear a hold.

An immediate stop is not a graceful drain: it cancels any pending
restore, cuts the pool's traffic in one local nft transaction, then stops the
slots, engines and slices. In-flight jobs are abandoned. There is no network
call or registration-lock wait on this path. The engine, fetch and registrar
UIDs and their existing connections are cut in both directions, with two
exceptions that head both the cutoff and the egress table: the fleet tunnel's
own datagrams to dev-01's WireGuard port (the tunnel's `fwMark`, `0xca6c`) and
the registrar's SSH to dev-01's PC registrar over the overlay. WireGuard
builds each outer datagram on the inner packet's buffer, so it keeps the inner
packet's socket and UID: without the first exception, any pool UID's tunnelled
packet made the tunnel's own UDP flow a pool flow, which the deny list dropped
and the cutoff then cut for everybody (15 December). Setting a mark
(`SO_MARK`) takes `CAP_NET_ADMIN`, or `CAP_NET_RAW` since Linux 5.17, over the
guest's network namespace; no pool UID holds either. Both exceptions come
before the rule that gives the pool's flows their conntrack mark, so they are
also outside the pool's bandwidth ceilings: acceptable, as the tunnel's own
datagrams are not the pool's, and the registrar's SSH is a small control-plane
flow to one address and one port. The next
attestation or start reconciles any remaining GitHub registrations (over that
same exempt SSH). The cutoff is the default while off; a start only lifts
it if no stop intervened, and an attestation always restores it. Both stop
and apply require local teardown to confirm zero main/control PIDs, no live
processes in the engine's delegated cgroup, and no remaining Docker socket or
job mount. A surviving process or unreadable census keeps activation blocked.
An engine killed by systemd's stop timeout retains its `failed/timeout`
result even when teardown is confirmed. The `auto,autofail` rehearsal
measures packet cutoff with a registration lock and API request in flight.

The apply's settings question is unchanged (`--settings keep` declines it).
From a normal, non-Administrator terminal Windows does not ask to elevate;
the tunnel, osquery and the attestation's
[firewall rule](system-boundary.md#the-attestations-windows-firewall-rule) are
reported as "not checked". The attestation needs that rule: until an
Administrator terminal has applied once, a Windows Firewall prompt may appear
(choose **Cancel**) and the attestation reports the canary as unreachable.

Without a terminal (an agent, a pipe, a supervised job with no operator) the
apply never drains: it refuses while the pool is on
(`WSL CI burst is on; run ci-burst off first`), and otherwise applies and
reports the attestation outcome within the shorter limit. It never waits
without a bound. `--json`, `--plan`, `--dry-run` and `--preview-json` never
drain, wait or print the lines above: stdout stays the plain apply's.
Automatic attestation preserves an existing operator hold even when no
terminal is attached.

For the first upgrade from the older controller, open the Administrator WSL
console. If the pool is on, follow the stop instructions printed by apply:
older versions need an explicit hold. If already held off, leave the hold
in place. Run `atyrode apply wsl` (or
`atyrode apply wsl --ref <merged commit SHA>`). The old launcher must release
its lease before attestation can run, so apply returns **attestation pending**.
Check `ci-burst status` for a new `attest: PASS` naming the activated
generation and `operator hold=yes` on the pool line. A PASS does not release
that hold.

**Authorization.** Applying a reviewed, merged revision on the local console
is the operator's authorisation to run the attestation and to clear only a
hold the apply or its attestation took itself. The drain and its undo
(`ci-burst apply-drain`, `ci-burst apply-abort`) are polkit-granted to the
operator only, refuse without a terminal, and are not available to the remote
toggle identity. Nothing else can start it: only NixOS
activation of a switch (`NIXOS_ACTION=switch` or `test`, which `atyrode
apply` runs) writes the root-only request
`/var/lib/myparcelle-ci-wsl/attest-pending`, naming the generation it
activated. Boot activation, `--dry-run` and `--plan` never do. The CI, fetch
and remote-toggle identities can neither start the
`myparcelle-ci-wsl-attest-auto` unit (no polkit grant) nor write the request;
each attestation re-checks both.

**What runs by itself.** After the apply has finished (the unit waits for its
activation lease), `myparcelle-ci-wsl-attest-auto` uses the active
generation's controller, even if systemd queued the unit before it loaded the
new configuration. A separate one-shot wake requests the service. A failed
start or unavailable Windows interop leaves the work pending for boot or
Windows sign-in without repeatedly waking the unit. An apply that selects
the same generation still owns a separate request: an earlier worker cannot
acknowledge it or release its hold. On rollback each controller reads only
its own request file and rejects requests for a different generation.

The controller compares the installed isolation receipt with the new policy.
If it still matches, nothing is re-run. Otherwise, with no terminal and no sudo
prompt, it:

1. gracefully drains the pool if it is still on, remembering that it was
   on. After a console apply, the pool is already drained and the unit uses
   the record of its previous state;
2. attests the slots that fit, up to three by default, logging to
   `/var/lib/myparcelle-ci-wsl/attest-logs/<UTC time>.log` (the last ten
   are kept);
3. on a pass, releases only the hold it took itself (or the apply's), never
   an operator hold from before the apply, and never one set or reasserted
   during the run, then turns the pool back on if it was on;
4. on a failure, keeps the hold and log. If the graceful drain failed, it
   has not stopped the jobs still running; otherwise the pool stays off.

The outcome is the last line of the log and the second line of
`ci-burst status` (on stderr; the dev-01 controller reads only the first):

| Line | Meaning |
| --- | --- |
| `attest: RUNNING since <time> for <generation>; log: <path>` | in progress |
| `attest: PASS at <time> for <generation>; <N> WSL slots attested; pool off, as before` | the pool was off and stays off; automatic starts are allowed |
| `attest: PASS at <time> for <generation>; <N> WSL slots attested; pool restored on (<count> slots)` | the pool is back on |
| `attest: PASS at <time> for <generation>; <N> WSL slots attested; operator hold from before the apply is kept; pool stays off` | the hold you had set before the apply stays; release it yourself when you want |
| `attest: PASS at <time> for <generation>; <N> WSL slots attested; operator hold set or changed during the run is kept; pool stays off` | release the hold yourself when you want |
| `attest: PASS at <time> for <generation>; receipt unchanged, nothing to re-run` | the apply did not touch the attested policy |
| `attest: PASS at <time> for <generation>; <N> WSL slots attested; restoring the pool failed: ...` | attested earlier, but the separate restore attempt failed; check the current status reason |
| `attest: FAIL at <time>: <phase>: <reason>; log: <path>` | pool off and held; see below |
| `attest: WAITING: no Windows session/WSL interop; will retry at next Windows logon` | no attestation ran and nothing changed |
| `attest: WAITING: dev-01 PC registrar unreachable at <time>; retry <n> of 6 in <m> min while this apply is pending; log: <path>` | the attestation could not reach dev-01 to check earlier runner registrations; the pool stays off and held while it retries |
| `attest: PASS at <time> for <generation> (local console); <N> WSL slots attested` | a manual `sudo ci-burst attest` passed |

**Seeing how it is going.** One command, no sudo:

```sh
ci-burst status
```

prints, after its unchanged machine-readable stdout line, the pool mode and
local slot services, separate from a bounded GitHub inventory check of the
current registrations while ON. Online slots are split into idle and busy;
an offline, assigned runner is not available capacity. Failed inventory
checks report unknown. A predecessor that is offline but still assigned
does not block a replacement once the previous local engine is confirmed
stopped: its registration is kept until a later recycle or attestation
can safely remove it. Only one such predecessor is retained per slot; if
the next one is also still assigned, the slot waits and retries.

When that connection is down, the existing Fleet reader can take a
[WSL-only observation](../fleet/wsl-ci-observation.sql) over HTTPS. This is
an on-demand read, not a recovery command. Use two fresh replies a few
seconds apart on the same boot. An increase in `received` or `sent` means
packets moved that way on the whole fleet interface, not that the CI request
worked. Unchanged counters may just mean idle. A missing reply or interface,
a counter reset or a reboot leaves the comparison unknown.

`observed_utc` and `last_call_utc` are Unix seconds. The latter dates the
last observed registrar call on this boot. The controller leaves one empty,
root-only marker for a completed call. The reader uses only its name and
metadata. `find`, `list`, `delete`, `drain` and `mint` name the operation;
`answered` means the transport returned normally, not that the action
succeeded. `unreachable` means contact was lost or timed out; `failed`
covers other errors. A missing, ambiguous or more than five-minute-old
observation gives `unknown`. A busy observer can miss a call. No runner
identity, registration reply or journal is part of this read.

**Fleet tunnel watchdog.** The guest's WireGuard can stop reaching dev-01 while
the guest itself stays up (14 December: no packet left it for over 14 minutes,
so dev-01's `wsl unreachable` log, the toggle, the registrar and the
attestation all failed until `systemctl restart wireguard-fleet.service`; the
link then lasted only two to five minutes, so the watchdog is a mitigation and
the cause is still open).

*Hypothesis, not proven:* the Windows NAT behind WSL's NAT mode stops carrying
the tunnel's UDP flow after a few minutes although it is in use
([microsoft/WSL#8369](https://github.com/microsoft/WSL/issues/8369)), and a
restart helps because the interface comes back on a new random source port,
hence a new mapping. The `listenPort` stays unset (random) for that reason.

`wsl-fleet-watchdog.timer` pings dev-01's overlay address (`::1` of the fleet
prefix) every 15 seconds. After 60 seconds of unbroken silence it first
**rotates the source port** (`wg set fleet listen-port 0`): the socket rebinds
to a new random port and nothing else restarts. If the controller still does
not answer 30 seconds later it runs `systemctl try-restart
wireguard-fleet.service`, never twice within 120 seconds, and the cycle starts
again while the silence lasts. Notices under `journalctl -t wsl-fleet-watchdog`
say which remedy ran: the first silent check, the rotation (old and new port),
the restart, and the link answering again with the last remedy that preceded
it. Each silence also logs `state:` lines (at the first silent check and just
before each remedy): the peer endpoint, handshake age, byte counters, the
tunnel's transmit drops, the route to the endpoint and the packet-cutoff
counter, so the journal can confirm or refute the hypothesis (a link that
heals after a rotation supports it; one that needs the restart does not).
A healthy link changes nothing, and the unit's journal stays empty
(`LogLevelMax=notice` keeps systemd's own start and finish lines out). A tunnel
unit that is not active is left alone, and a stop that lands during a check is
not undone. A restart also restarts everything bound to the tunnel unit: the
toggle `sshd`, the Tern frontend `wsl-tern-native` (its connections drop and
reconnect) and the tunnel's own per-peer units; a rotation restarts nothing.
Neither touches the pool, the hold or any receipt.

**Networking mode: mirrored.** WinNAT carries the guest's WireGuard UDP flow for
a few minutes and then drops it in both directions (14 December: dev-01 saw the
guest's packets to the PC's NAT-mapped port and the PC sent none back, while
the Windows-native peer from the same address stayed healthy), so no source
port holds an attestation. The guest therefore runs in WSL's *mirrored*
networking mode, which has no NAT: it shares the host's interfaces and
addresses, and the tunnel's UDP leaves through the host's own stack.

**Declared now: nat (fallback).** The first mirrored run (15 December) could not
reach dev-01 over the tunnel: dev-01 lost about half its pings to the guest,
and the guest's TCP to dev-01 timed out, although handshakes continued. The
guest is back on NAT, where the WinNAT drop above returns and only the
watchdog's rotation and restart mitigate it. Mirrored mode with the fleet pin
and port reservation below (#1166, covered by `checks.wsl-fleet-watchdog`) is
the path to try again later. Neither runs under NAT: `wsl-fleet-pin.service`
exists only when the declared mode is `mirrored`. Everything below about
mirrored mode applies once `networkingMode` is set to `mirrored` again.

The mode is declared once, `networkingMode` in
[`fleet/machines/wsl/address.nix`](../fleet/machines/wsl/address.nix)
(`services.myparcelle-ci-wsl.networkingMode`, default that value). Two things
follow from it:

- `atyrode apply wsl` (and `atyrode windows apply wsl`) writes it to the
  `[wsl2]` section of `%UserProfile%\.wslconfig` (`networkingMode`, and
  `firewall=true` so the Hyper-V firewall that filters the VM stays on) and
  removes `[experimental] hostAddressLoopback=true`. WSL takes each of those two
  keys from `[wsl2]` or its `[experimental]` alias (the first occurrence in the file
  wins), so the alias is reconciled too, and values are read as WSL reads them
  (quotes, trailing comments). It keeps every other line,
  section, comment and each line's own ending (no final newline is added), keeps
  the first original as `.wslconfig.atyrode-bak`, needs no elevation, and
  reports `WSL networking (.wslconfig)` in the Windows plan. WSL reads the file
  only when the VM starts and the apply cannot restart the VM that is running
  it, so the plan then says a restart is owed (`restartRequired`; the plan is
  not `converged` until then). That holds for any change of the file: the plan
  compares its modification time with the VM's start, so a corrected
  `firewall=true` while already mirrored asks for the restart too.
- The pool runs, and is attested, only in the declared mode: `ci-burst`
  (start, restore, attest) refuse another running mode, and the post-apply
  attestation does not fail on it but records
  `attest: WAITING: WSL runs in nat networking mode but this apply declares mirrored`
  and keeps its request, which the boot-time unit runs by itself after the
  restart. The mode is part of the receipt's fingerprint, so a switch always
  needs a fresh attestation. The egress unit only requires `eth0` while the VM
  really runs NAT, so activating a rollback to NAT inside a mirrored VM does not
  fail.

Switching, from the Windows terminal of the operator (the apply runs as the
managed user; open it as Administrator once, because the firewall rules of the
attestation are re-scoped, see below):

1. `wsl -d atyrode-nixos`, then `atyrode apply wsl`. It activates the
   generation, writes `.wslconfig` and ends with the restart notice; the
   attestation request is pending (WAITING) and the pool stays off. The apply
   drains the pool and records the pool state and any operator hold as for any
   apply; do not turn the pool on or off, set a hold or touch dev-01's
   controller around it.
2. In PowerShell: `wsl --shutdown`, then `wsl -d atyrode-nixos` again.
3. Boot runs the pending attestation by itself; read it with
   `ci-burst status` (`attest: PASS ...`). It keeps an operator hold that existed
   before the apply and restores the pool state it found (the PASS line says
   which). Release a hold or re-arm the controller only if you intended the pool
   to be on and the status shows it off for that reason.
4. Check on the PC, in an elevated PowerShell (the plan reports `inspect` when the
   token cannot read it): `Get-NetFirewallHyperVVMSetting -PolicyStore ActiveStore
   -Name '{40E0AC32-46A5-438A-A0B2-2B479E8F2E90}'` reads `Enabled True` and
   `DefaultInboundAction Block`, `Get-NetFirewallHyperVRule -VMCreatorId
   '{40E0AC32-46A5-438A-A0B2-2B479E8F2E90}'` lists no enabled inbound Allow but
   WSL's own defaults (`WslCore Inbound ICMPv4/ICMPv6 Default Allow Rule` and the two
   `mDNS Default Allow Rule`, which the apply accepts by exact name, protocol and
   scope), and
   `.wslconfig` has no `[experimental] hostAddressLoopback=true`. The apply
   checks the first two and removes the third, and refuses to write `.wslconfig`
   (status `blocked`) while the Hyper-V firewall accepts inbound traffic.
5. In the live attestation output, both loopback canaries are denied for the slot
   UIDs (`windows4` with its positive control, `windows6` without one).

Rollback is the same path: set `networkingMode = "nat"`, apply, `wsl --shutdown`.
The NAT canaries and policy stay in the verifier for that.

What changes in the isolation argument, and what does not:

- **Egress policy is the same and interface-independent.** The engine, fetch
  and registrar UIDs are denied every IPv6 destination except the registrar's
  SSH to dev-01, every RFC1918, CGNAT, link-local, loopback, multicast and
  reserved IPv4 range, the CI hosts and dev-01. The engine UID may only leave
  through one interface and one pinned next hop. Under NAT that was `eth0`;
  now the egress unit reads both from the route to the probe (the host's LAN
  router, which must be RFC1918) and the nft rule is `oifname != $uplink`
  with the interface passed at load (`nft -D`). An empty or unreadable
  route fails closed. A change of the host's LAN gateway (another network)
  invalidates the pinned route and the receipt; it needs the egress unit to be
  restarted and a new attestation, like any change of the policy's inputs.
- **The guest now shares the host's addresses and loopback.** The loopback of
  the guest reaches Windows services that listen on it when no guest socket
  does (over IPv4: Microsoft excludes IPv6 localhost in mirrored mode); the
  host's LAN address is the guest's own. Slot UIDs cannot reach either: the
  loopback range is in the deny list, and every other address on the LAN is
  RFC1918. This is the same filter that kept the NAT gateway and the LAN out,
  now also the only thing between a slot and Windows' loopback services: it is
  the whole barrier, so treat a change to the loopback entry of
  `blockedAdditionalIPv4` as a change to the isolation.
- **Inbound.** The guest owns the host's LAN IPv4 and global IPv6 addresses, and
  WSL masks the guest's own NixOS firewall, so two barriers stand in front of its
  listeners and neither is the guest's default: the Hyper-V firewall that
  filters the VM (default block for inbound; the Windows phase pins
  `firewall=true`, reads the VM's setting, and refuses to write `.wslconfig`
  (and, in the plan, the whole apply before it activates anything) while it
  allows inbound), and the table of the boot-time unit
  `myparcelle-ci-wsl-inbound-guard.service`, which under mirrored networking drops
  every new TCP or UDP flow from any interface but `lo`, `loopback0` (the device
  WSL routes the mirrored IPv4 localhost through) and the fleet overlay (dev-01's
  UDP is exempt so a tunnel whose conntrack entry expired is not cut; replies to
  the guest's own flows are established). It is loaded at boot whether or not the
  pool is on, held or disabled, reloads atomically on a switch, and is part of the
  receipt's fingerprint; `ci-burst` refuses to start or attest while the table is
  absent. The guest's own listeners (toggle sshd, Tern frontend) bind the
  overlay address only. NAT keeps no such rule: Windows reaches the guest over
  `eth0` there.
- **Windows adapters may appear in the guest** (for example the Windows-side
  WireGuard adapter). They are not an egress path for the engine UID, which is
  confined to the uplink above, and cannot make the verifier's route checks
  pass by accident: `lan4`/`lan6` must route through the uplink.
- **Canaries.** Under mirrored networking Windows has no address of its own on a
  virtual switch, so `windows4` is the IPv4 loopback it shares with the guest: the
  same `powershell.exe` listeners, bound to `127.0.0.1` only (no `weak-host` or
  adapter checks apply; nothing off the machine can connect), at port `45938`.
  The root-owned positive control must reach them and count both protocols; the
  slot UIDs must not. `windows6` is `::1` with **no** positive control (nothing
  can answer there in mirrored mode); it is still probed by the direct UID sockets
  (its deny counters must move, like every canary) and by every worker, and stands
  on the all-IPv6 deny, with `host6` and `fleet6` as the IPv6 controls.
  The guest-side loopback canaries `host4`/`host6` move to
  `mirroredHostCanaryPort` (45939), or the guest's own listener would answer in
  Windows' place. `lan6` is provisioned like `fleet6`, so it has a real positive
  control wherever the host has an IPv6 default route. The cutover fixture, `lan4`, `fleet` and
  `imds` canaries are unchanged.
- **The attestation's firewall rules are re-scoped.** Under mirrored networking
  the two inbound rules of the canary admit `127.0.0.1` as local and remote
  address only (NAT: the local subnet), so the LAN is not admitted at all.
  Never `::1`: Windows refuses an IPv6 loopback address in a firewall rule, and
  mirrored mode has no IPv6 localhost between the guest and Windows.
  The first mirrored apply therefore reports the rules as `change`, and an
  elevated apply rewrites them.
- **The watchdog's source-port rotation stays.** It is harmless without NAT (a
  new port on the same path) and still covers a different cause of silence; it
  is no longer the expected cure. After a rotation it offers the new port for
  reservation (next item).
- **The fleet tunnel is pinned, and its port offered for reservation.**
  `wsl-fleet-pin.service` follows `wireguard-fleet.service`. It adds IPv6 rules
  at priority 0 that send dev-01's `::1` and the Mac's address (single `/128`s)
  to a table holding only their routes through `fleet`. A route WSL mirrors from
  Windows, or a rule WSL adds for the guest's own traffic (priority 1 and
  later), cannot take them away from the tunnel. The rest of the prefix is left
  alone, so the attestation fixture's own routing of the `fleet6` canary still
  wins. The unit then binds the tunnel's UDP port once from user space: mirrored
  WSL reserves a guest port on the Windows host only when it sees a `bind()`,
  and the kernel's WireGuard socket never makes one
  ([microsoft/WSL#10842](https://github.com/microsoft/WSL/issues/10842)). It is
  logged as an attempt: the bind fails with `EADDRINUSE` whether or not the host
  reserved the port, so only dev-01 answering over the tunnel shows it worked.
  The watchdog's `state:` lines name the device the guest uses to reach dev-01
  (`controller_dev=`).

Only a run on the PC can show: that `wslinfo --networking-mode` reads
`mirrored` after the restart; that the guest's default route and gateway are
the LAN's (`ip route get` to the probe) and the interface name the egress unit
chose; that the tunnel holds for hours (dev-01 `wsl unreachable` lines, the
watchdog journal stays empty); that guest-to-Windows IPv4 loopback reaches the
canary listeners (including whether the Windows firewall accepts the traffic
under the loopback-scoped rules; if the attestation's positive control fails,
the verifier says to run an elevated `atyrode apply wsl`); that the slot UIDs
are denied on both loopback canaries; that no LAN host reaches a guest
listener; that the inbound guard does not cut the fleet tunnel or the toggle and lets the
guest's own `host4` loopback control through `loopback0`;
the names `Get-NetFirewallHyperVVMSetting` and `Get-NetFirewallHyperVRule`
expose on this Windows build; and that DNS, the warm-image fetch and a real job
work with the host's DNS tunnelling.

Status also shows the last attestation, any receipt block on the last start
or restore, and the day's traffic and ceilings. Historical attestation and
current admission are separate: `attest: PASS` does not mean the receipt
still matches. Restore checks the live policy again and can refuse even
after a PASS (for example if the WSL NAT route or the host network changed in between). A failed
(or waiting) post-apply attestation is
also shown at the top of the next terminal opened in the managed WSL
distribution, from `/var/lib/myparcelle-ci-wsl.notice`.

When a start or restore is refused because the receipt is stale, missing,
invalid, or the live isolation policy cannot be read, `ci-burst status` shows
the reason on stderr. No WSL terminal needs to be open for `dev-01` to send
the [operator alert](hosts.md#operator-alerts) to Discord after two scans see the
block. Registration and runner startup clear that slot's block, not just
systemd acknowledging that it launched the slot service. An explicit stop
cancels the incident without claiming the receipt was repaired. An
intentional off or hold alone is not an incident. If WSL is not running, the
SSH path is unavailable, or WSL has not yet been upgraded to report this
status, the scan cannot observe a failure or recovery. The local status is
the source of truth. No new credentials are needed.

The native canaries need the Windows session through WSL interop. The unit
has no `WSL_INTEROP`, so `/init` uses the distribution's own interop server,
as the disk guard's unit does. If no Windows executable can run (no Windows
session, or a lost interop channel), the unit fails closed with `WAITING` and
keeps the request. The [At-log-on task](system-boundary.md#windows-and-nixos-wsl)
(`ci-burst resume`) starts it again at the next Windows sign-in, as does the
next boot of the distribution. That task also keeps the distribution running
while the attestation takes its few minutes; closing the last WSL terminal
without it can stop the run, which then fails and leaves the pool held.

Every Windows probe of the pool (the VHD disk guard, start, status) runs a
Windows program through the `WSLInterop` binfmt entry that NixOS-WSL registers
at boot. Starting another distribution in the same WSL VM can remove it (15
December: the old `Ubuntu` distribution did, and the disk guard then stopped
the pool as if the disk were short). The controller restores it once by
registering this generation's own `WSLInterop` line (from its `binfmt.d` file)
with binfmt_misc, and only that line: restarting `systemd-binfmt` would first
unregister every handler, other distributions' included. It then measures as
usual. If the entry is still missing, no Windows probe runs, the controller says
`Windows interop unavailable (WSLInterop binfmt missing, and re-registering it
failed)`, and the pool still fails closed; restart the WSL distribution, then
`sudo ci-burst on`.

Before it attests, the unit checks the runner registrations still on record with
dev-01's PC registrar. If ssh cannot make or keep that connection (a timeout,
a refused or reset connection, no route), the unit shows the `WAITING` line
above and retries the whole attestation after 1, 2, 4, 8, 15 and 15 minutes.
It retries only while the same apply is still pending, the hold is unchanged
and the pool is still off. If none of those attempts passes, it records `FAIL`.
A host key or key refusal, a runner GitHub still shows assigned to a job, or any
other refusal fails at once. A manual `sudo ci-burst attest` never retries.
"Unreachable" here also covers a registrar that did not answer within its
40-second bound (a connect waits up to 20 seconds, so one lost WireGuard
handshake initiation on a quiet tunnel does not fail it). Retrying keeps the pool off. If you release the hold while it
waits, the retries stop and the failure puts a hold back, as any failed
attestation does. A new apply made during a wait is picked up when the current
wait ends, at most 15 minutes later.

**Doing it by hand.** `sudo ci-burst attest` still works in the managed
console and leaves burst off and the hold in place. Only if you authorize
clearing **any unchanged hold present at the start**, or the hold created by
this run, use `sudo ci-burst attest --release-hold`. The command cannot tell
who originally set a hold; one set or reasserted during the run is never
cleared. Wait for the final `OK` and confirm `operator hold=no` before
enabling automatic starts. A manual pass also satisfies a pending post-apply
request.

**Receipt validity.** The installed receipt has no fixed expiry. It records
the tested slot capacity and a fingerprint that must exactly match the
current inputs at admission. Starting a new attestation removes the old
receipt; ordinary traffic, per-destination deny counters, and elapsed time
do not invalidate it. Changes to the image pins, controller or verifier,
slot units and resource limits, kernel, egress rules (including the bandwidth
guard), policy routing, WSL NAT routes/addresses or networking mode, crash
policy or polkit policy can invalidate it. The six-hour limit below applies
only to reusing individual slot results in an interrupted attestation, not
to the installed receipt.

On a planned change to these inputs, expect to need a fresh attestation
before the pool returns. A console apply warns about this before switching
and rechecks the receipt after activation. Changes outside apply, such as a
Windows WSL kernel update or a new NAT subnet, do not request an attestation.
If start or restore is blocked, inspect `ci-burst status` from the managed
WSL console. If the policy cannot be read, resolve that problem first. If
the current policy is the intended one but the receipt is missing, invalid or
stale, run `sudo ci-burst attest` to verify it. Use `--release-hold` only if
you intend to clear the existing hold; otherwise leave a deliberate hold in
place. Run `ci-burst on` at the console only if you intend to release any
hold and run jobs, and the receipt now passes. Never edit the receipt or
assume a historical PASS overrides the next admission check. Attestation
needs Linux root, not a separate Windows Administrator elevation; apply has
its own [Windows elevation rules](system-boundary.md#windows-and-nixos-wsl).

For a stale receipt with a saved component baseline, the controller records
the names of changed components, not their values, in the root-only
`/var/lib/myparcelle-ci-wsl/start-blocked` or `start-blocked-N` for a slot.
Older receipts do not provide that diagnosis; no diagnostic is needed to
enforce the fingerprint check. Component names are not sent to Discord.

**Images.** Only attestation fetches: each pinned runner and DinD image is
fetched once per machine, by digest, one layer at a time, into a root-only
archive (`/var/lib/myparcelle-ci-wsl/images`), with up to four attempts and
timestamped `FETCH`/`RETRY` lines. No slot contacts a registry for these
images. If a template build cannot verify either archive, the slot stops
without restarting and `journalctl -u 'myparcelle-ci-wsl-slot@*'` says to
attest again. Attestation replaces bad archives and prunes obsolete pins.
The fetch runs as its own
unprivileged UID (`myparcelle-ci-wsl-fetch`), never as root; root copies the
result into the archive and only then verifies it. The fetch has the slots' destination
denies (LAN, fleet, metadata) and resolves through the slots' public resolvers,
so a network that blocks public DNS breaks the fetch, as it already breaks the
slots.

**Slots.** `services.myparcelle-ci-wsl.maxSlots` defaults to three. The
verifier attests as many slots as the current CPU, RAM and disk can support,
up to that maximum. The pool cannot start more slots than were attested.
If you free disk or add resources later, run a new `sudo ci-burst attest`
with the pool off before starting a larger pool. When fewer slots pass
because fewer fit, the attestation notes the count and the current Windows
disk requirement for the configured maximum.
The ceilings below are shared; a cold download multiplies with slot count.

**Job storage.** On the first use each boot, or when the image pins or
available warm archives change, the controller formats one 22 GiB ext4
template, loads verified images, checks their IDs and layers, stops the
engine and unmounts the filesystem before publishing it read-only. Budget
one extra 22 GiB slot above the reserve to build a replacement. A running
job keeps its old origin until it finishes.
Attestation requires at least 2 GiB free in each slot after loading the
pinned runner into its nested Docker engine.

Each job mounts a transient device-mapper snapshot. Its origin loop is
read-only, its private COW loop covers just that slot's reserved `jobs.img`
extent, and neither backing file nor origin device enters the worker chroot.
Removing the mapper discards its in-memory block map: the next snapshot
reads the verified origin, not old job writes. The new engine checks image
IDs and layers without reloading the archives. The job loops use direct I/O
to avoid caching the same writes in both ext4 filesystems.

This needs the running WSL kernel's `snapshot` target. [Microsoft's x86
config](https://github.com/microsoft/WSL2-Linux-Kernel/blob/a07f9ea8a99139913acbcc1c160b132cb2a49c81/arch/x86/configs/config-wsl#L2454-L2462)
builds `dm-snapshot` as a module; the guest must have that module for its
actual kernel. A missing target fails attestation rather than switching to
a weaker storage path. The unit's 15-second restart delay is unchanged:
it paces real failures as well as successful runner turnover.

**Bandwidth.** Two ceilings cover everything the pool sends or receives, per
direction and for all slots together: `services.myparcelle-ci-wsl.bandwidthMbit`
(download, default 30) and `services.myparcelle-ci-wsl.uploadMbit` (upload,
default 3; the owner's line was unusable at 40 down and 10 up). "Everything" is the one-time image fetch and every job of every
slot: its own pulls, package installs, checkouts, artifacts, logs and cache
saves. The guest's nft table marks every connection of the engine UID
(rootless Docker's network helper, so all slots) and of the fetch UID;
one token bucket per direction drops traffic above its ceiling, so TCP
senders slow down to it. The ceilings are enforced by the host, not by the
jobs: a job cannot change them, and three busy slots share one bucket however
many connections they open. Downloads are policed where they arrive, so a
short burst can exceed the ceiling on the line before the sender backs off;
the table counts both what arrived and what it dropped (`ci-burst status`
reports the day's totals). The largest artifact and cache seen in a month of
the repository's runs are 23 MB and 20 MB, so 3 Mbit/s sends a job's upload
in under a minute. Both ceilings are part of the attested policy:
changing either invalidates the receipt, which the next apply re-attests. A
first fetch of new images is slower for them.

**Warm set.** What a fresh job engine would otherwise download for every
job (measured: PostgreSQL, the mail catcher and the BuildKit builder come to
about 250 MB per job through `mirror.gcr.io`, Bun 53 MB, the packages of
`bun install` about 200 MB for the real lockfile, per job) is kept on the host
the same way, and put into each slot before its runner starts:

- `serviceImages` in `modules/nixos/myparcelle-ci-images.nix`: pinned
  `repository:tag@digest`, fetched into `/var/lib/myparcelle-ci-wsl/warm` by
  `ci-burst warm`. The host's fetch (skopeo, one connection) goes to
  `docker.io` directly (`registry-1.docker.io`, `auth.docker.io` and its CDN),
  not through `mirror.gcr.io`, which only serves the jobs' own pulls. A timer
  (`myparcelle-ci-wsl-warm`, 3 minutes after boot, then hourly, which is also
  the retry after a failed fetch) runs `ci-burst warm --auto`, which does
  nothing while the operator hold is set or the pool is off and checks the
  Windows disk reserve first. `sudo ci-burst warm` fetches regardless: with the
  pool on, as it stands; with the pool **off** (a fresh machine after its
  attestation, with or without the operator hold), see *Preparing a cold warm
  set* below.
  When a fetch leaves an entry missing, `ci-burst status` adds a line to
  stderr, `Warm set: INCOMPLETE n/m at ..., jobs download: ...` (the single
  stdout line machine readers parse is unchanged; `<warm dir>/.status` holds the
  last result). The fetch is #952's own: the fetch UID, its share and the
  bandwidth guard (`fetch_guard` refuses to fetch without it). Each image is
  loaded into the template's DinD and tagged `postgres:17-alpine`
  and so on, so the job's own `docker pull` finds the same image ID and
  transfers only a manifest;
- `warmImage`, the image myParcelle publishes from main (the Bun cache of its
  lockfile and the Bun of `.bun-version`): its cache lands in the job's work
  volume (`BUN_INSTALL_CACHE_DIR`), its Bun in the runner's home where
  setup-bun looks for an existing installation. The declaration now has a
  digest pin; a pin is not evidence that the local warm archive verified.

The builder hashes each available archive against its Nix pin before sealing
the template. Each new job starts from those same bytes in a private snapshot;
its engines check the image IDs and layers again, without fetching or loading
the archives. If a warm entry is missing or does not verify, the job
downloads what is missing under the same egress policy (`WARM: no verified
archive for ...` during template preparation): a mismatch is never loaded.
A file that changes while streaming fails template preparation. Bun does not re-check its extracted cache
against the lockfile (`checks/fleet/wsl-ci-bun-integrity-test.py` pins that
with the real binary, and that a poisoned *download* is refused), so the pinned
digest is the cache's only voucher. **Integrity at use is not verified by Bun.**
The builder extracts only the digest-verified warm image's cache into the
template's work volume. Each job gets a private copy-on-write view, never
a bind mount of the host archive, so nothing a job writes reaches the
template, the host archive or another job. The rehearsal's `jobs` scenario proves it: the `after` job
rewrites every file of its cache and the next slot's cache hashes byte-identical
to the pristine one, with every host archive still verifying.

The scheduled `update-pins` workflow does not refresh these image pins.
`ci/update-pins.sh warm` explicitly refreshes the pinned service-image
digests for a reviewed pull request. `warmImage` is bumped separately using
`bun deploy/ci-runner-image/warm.ts digest` in a myParcelle checkout. A job
with an older cache pin downloads the missing packages. In earlier
measurements, two weeks of lockfile changes added about 15 MB, and a month
added about 75 MB.

A project change to another tag (`postgres:18-alpine`) is a download per job
until the tag is added to `serviceImages`. The `jobs` scenario of the
rehearsal (`checks/fleet/wsl-ci-rehearsal.nix`, run by manual dispatch)
fails when a warm job downloads more than 25 MB on the NAT gateway's wire,
which also turns a drifted pin into a red run; the same job without the warm
set downloads several hundred MB.

**Preparing a cold warm set (pool off).** The pool's packet cutoff drops the
fetch UID, so a cold set cannot be fetched after the attestation has restored
it. With the pool off, `sudo ci-burst warm` takes the attestation's own
admission instead, and only once the isolation receipt for the installed host
policy exists (`sudo ci-burst attest` first; otherwise it refuses and the
network stays cut). Under it:

- the pool must be off with no slot; the activation, control and attestation
  locks are held, so nothing starts, applies or attests meanwhile. Nothing is
  enabled, registered or started, and the isolation receipt is not touched;
- the operator hold stays as it is. A hold that was not set is taken for the
  run and released at its end, only if unchanged;
- the cutoff is lifted for the fetch and restored on every exit path, before
  the result is printed; a start after it is never cut by it;
- an explicit stop (`ci-burst off`) cuts the pool first, and
  the fetch ends within a second or two; the interrupted run records
  `INCOMPLETE interrupted` and claims nothing. A signal to the command does the
  same. A second preparation, or the timer, holding the warm lock makes it
  refuse (`nothing was verified`), never succeed;
- there is no new remote authority: the fetch is the same restricted UID under
  the same bandwidth ceiling and destination denies, with the pinned digests
  and (for the private image) the read-only credential.

Its result is `PASS: the warm set is present and verified` only when every
current pin verified. It is the warm set's own line (and `<warm dir>/.status`),
never an attestation result: `ci-burst status` still reports the attestation as
it was. `checks/fleet/wsl-ci-warm-admission-test.sh` proves a cold fetch from an
authenticated registry under the hold, an already-present set verified without
a fetch, and refusals for an unattested host, a running pool, a refused
credential, a held warm lock, a stop and a signal, each with the cutoff
restored.

**Warm set credential (the warm image is private).** The host pulls
`ghcr.io/tyrode-dev/myparcelle-ci-warm` with a read-only registry credential
that only root can read. GitHub's container registry accepts a **classic**
personal access token, not a fine-grained one (fine-grained tokens do not cover
container packages); create it with **only the `read:packages` scope**, from an
account that can read that package (and authorise it for the organisation's SSO
if the organisation enforces it). It cannot push, read code or touch settings.
Steps, once:

1. On GitHub: Settings, Developer settings, Personal access tokens, Tokens
   (classic), Generate new token; name it `wsl-ci-warm-read`; tick only
   `read:packages`; copy the `ghp_...` value (it is shown once).
2. On an operator device, in a checkout of this repository, run
   `clan vars generate wsl --generator myparcelle-ci-ghcr-read`. Paste the
   token at the hidden prompt (not into a chat or a file); the var is
   age-encrypted to the `wsl` machine and the admins and committed like every
   Clan var (`docs/secrets.md`). Commit and push it, then apply on the PC.
3. Check: `sudo ci-burst warm` prints `WARM: using the read-only registry
   credential for ghcr.io/tyrode-dev/myparcelle-ci-warm (its value is never
   printed or passed as an argument)` and `PASS: the warm set is present and
   verified`; `ci-burst status` shows no `Warm set: INCOMPLETE` line.

Rotate (before the token's expiry, or if it may have leaked): create a new
token, run the same `clan vars generate ... --regenerate`, publish, apply, run
`sudo ci-burst warm`, then delete the old token on GitHub. Without a credential,
or when the registry refuses it, the fetch fails closed without retrying: one
message says to create a classic token with only `read:packages`, nothing is archived, jobs
download what is missing, and the attestation notes that no credential is
installed. The token is never in the Nix store, a log, an argument or the
attestation output: root writes it to a root-only directory on tmpfs, opens it on a
file descriptor, hands the inode to the fetch UID and unlinks it at once;
skopeo reads it as `/dev/fd/3`, so nothing on disk names the credential while
it runs and a killed fetch leaves nothing to read (the leftover directory of a
SIGKILLed fetch is removed at the next fetch, control start or `ci-burst off`).
`checks/fleet/wsl-ci-auth-test.sh` proves this against a real authenticated
registry.

**On failure**, keep the timestamped receipt, including any `DIAG slot`
block, the `HOST:` cleanup line and the final `FAIL`. A failed run does not
arm the pool, keeps the operator hold, and cleans up the slot it owned. The
next run removes anything it could not clean. For a transient failure
(registry or network timeout), simply run the same command again; no apply
is needed. After a failed post-apply run this releases the hold it left once
it passes:

```sh
sudo ci-burst attest --release-hold
```

Slots that already passed are not repeated (`RESUME: slot N ...`) if the
installed policy, images, boot, operator hold and canary addresses are all
unchanged and the earlier pass is under six hours old; any difference
re-proves every slot. A failure that repeats with the same `FAIL` is not
transient: report the receipt instead of retrying.
Attestation refuses to stop resources it does not own.

**Speed.** The verifier probes every canary and protocol at once, in the
host checks and in each slot's runner and privileged DinD. Each canary keeps
its own verdict: the listeners count per canary, and on the host the deny
chain counts every denied packet per destination address, protocol and port
(`denied4`/`denied6` sets, diagnostic only), so a host denial is still
attributed to its canary. The slots are attested in two phases. Phase 1
prepares all three at once: a new snapshot, pinned image identities checked,
the nested engine seeded, the verifier started, the resource checks; it sends no canary
packet, and a failure in it is attributed by the failing slot's own process
and output (every other line is tagged `slot N:`; the slot's engine, cleanup
and `DIAG` are its own). Phase 2 probes the slots one after another (canary
traffic, crash suppression, clean restart): the slots share the engine UID
and the NAT source address, so a canary hit is attributed to a slot only
because exactly one slot sends canary traffic at a time. Phase 2 never
starts before every slot is prepared, and each proven slot is recorded for
resumption as before. Each phase is timed in the log (`TIME:` lines).
`METRIC: slot N recycle_seconds=X` measures engine stop through a fresh
DinD ready. It excludes the systemd restart delay and GitHub registration.
Each restart also checks that a write in the preceding job's work volume is gone.

**Rehearsal.** The `WSL CI rehearsal` workflow runs this attestation on the
real module in two KVM guests on a GitHub-hosted runner, with real Docker,
the fetched-once archive and synthetic canaries: clean runs (cold, warm, and
from the operator's own held starting state), a stalled registry during the
fetch, a failure inside slot 2 followed by a resume; the post-apply unit
triggered by `switch-to-configuration` (pool off; pool on with a stale
receipt: drain, attest, hold released, pool restored; an unchanged apply); its
failure path (the pool on, a slot that cannot reach github.com: the pool
stays off and held, `ci-burst status` and the next terminal say so, the pool
cannot be switched on, and a console attestation recovers); no Windows interop
(`WAITING`, then the logon retry passes); and the bandwidth ceilings measured
after `ci-burst on`, with three real slot engines transferring data and a curl
download as the fetch UID (not a private image pull). The `bandwidth` log
compares delivered payload and guest guard counters with forwarded IPv4 bytes
at the simulated gateway. Its direction controls are the download-only and
upload-only runs. The mixed run checks both the whole transfer window and the
highest complete ten-second sample per direction against 110% of the configured
ceilings. This counts retransmissions, not gateway-local canaries, link-layer
overhead or traffic on the operator's physical line. The fixture replaces
GitHub registration, not the packet policy. During a loaded console `off`, the
guest samples delivered bytes, cutoff drops and uplink transmissions across the
stop. The workflow runs only by manual dispatch, for all groups or one selected
group, outside `ci-gate`. It cannot cover VSOCK,
real Windows interop from a root unit under a locked or absent Windows
session, the real Windows listeners and firewall, WSL NAT and the Hyper-V
switch, the native disk probe, the operator's line, or the WSL kernel (in
particular whether its nft supports the shared limits and counters).

The full Home Manager, nix-darwin, NixOS-WSL, and Windows ownership model is
documented in [Home Manager and system boundary](system-boundary.md).

## WSL agent access

Agents on `dev-01` can log in to the WSL guest as `alex` to diagnose and
recover the CI pool, so the operator need not relay commands
([#1160](https://github.com/atyrode/dotfiles/issues/1160)). This is separate
from the toggle key, which stays a forced command for the autoscaler.

- **Key.** `~/.ssh/wsl-agent-admin` on `dev-01`, owned by `alex`, mode `0600`,
  no passphrase, generated there with
  `ssh-keygen -t ed25519 -N '' -C dev-01-wsl-agent-admin -f ~/.ssh/wsl-agent-admin`.
  Like the toggle key, the private half never leaves `~/.ssh` (hand-placed,
  outside the repository); the public half is pinned in
  `modules/nixos/myparcelle-ci-wsl.nix`. Rotate by generating a new key,
  replacing that line and applying.
- **Guest.** The key is authorized for `alex` as
  `restrict,from="<dev-01 overlay address>/128",expiry-time="<YYYYMMDD>"`: no
  forwarding, agent, X11 or terminal, only from `dev-01`, and only until the
  expiry date (30 days from the change; the `windows` check requires the
  option, so renewal is a reviewed PR that moves `agentKeyExpiry`). After it
  sshd answers `Permission denied (publickey)`. sshd still listens only on the fleet
  address behind the ingress guard that admits only that address, and admits
  only `wsl-ci-toggle` and `alex` from it. The toggle's forced command applies
  to the toggle account alone.
- **`dev-01` side.** Hand-placed in `~/.ssh/config`, next to the toggle's
  pinned host key (`~/.ssh/atyrode-wsl-ci-toggle.known_hosts`, the same
  guest host key). The key exchange is pinned to `curve25519-sha256` because
  the overlay path carries IPv6 packets of at most 1360 bytes, which the
  larger default post-quantum exchange exceeds:

  ```sshconfig
  Host wsl-agent
    HostName wsl.fleet
    User alex
    AddressFamily inet6
    IdentityFile ~/.ssh/wsl-agent-admin
    IdentitiesOnly yes
    BatchMode yes
    StrictHostKeyChecking yes
    GlobalKnownHostsFile /dev/null
    UserKnownHostsFile ~/.ssh/atyrode-wsl-ci-toggle.known_hosts
    KexAlgorithms curve25519-sha256
    ConnectTimeout 15
    ServerAliveInterval 15
    ServerAliveCountMax 3
  ```

  Then `ssh wsl-agent 'sudo ci-burst status'`, `ssh wsl-agent 'sudo ci-burst attest'`,
  `ssh wsl-agent 'sudo journalctl -u wireguard-fleet -n 100 --no-pager'` and
  `ssh wsl-agent 'sudo wg show fleet'` work without a password. Agents do not run
  `atyrode apply wsl` from a session (see the rules below).

**Authority.** `alex` is in `wheel`, and the guest's `wheel` has passwordless
`sudo` (NixOS-WSL's default, which `modules/nixos/wsl.nix` keeps, and the
`osquery` check asserts it because a supervised apply has no terminal). So this
key is root on the guest. No narrower grant works for what agents need:
`atyrode apply` activates an arbitrary closure as root, and the other tools in
the recovery path escalate too: `ip netns exec` runs any command, `systemctl`
starts or edits any unit, and `wg showconf` prints the tunnel's private key. A
`sudoers` allowlist of them would only look narrower.

Root on the guest is more than the guest. The guest registers Windows interop
(`wsl.interop.register`, `wslConf.interop`), so root, and therefore this key,
can run `cmd.exe` or `powershell.exe` as the operator's Windows user and read
and write `/mnt/c`. Interop cannot be separated from this guest: the CI pool's
native attestation, the Windows phase of apply and the Windows PATH recovery all
use it. Treat the key as a login to the operator's Windows account.

The declared bounds are the transport (one key, one address, the fleet overlay)
and the expiry date. It is a standing grant until then, not the approval
#1160's acceptance asks for; that remains open. Every login is in the guest's
journal (`journalctl -u sshd`) and `sudo` commands in `journalctl _COMM=sudo`,
but that is a convenience log, not a tamper-evident one: root can rewrite it.

**Rules for agents.** Never run `wsl --shutdown` (it ends this session and the
CI pool's jobs). Never change Windows state without asking the operator first.
The Windows phase of `atyrode apply wsl` counts as a Windows change, so the
operator runs the apply and agents do not.

When the overlay is down the key is unreachable, and that is exactly when the
guest needs fixing: use the local console. A session's first command may take
several seconds, as the guest's system shell init asks Windows for its PATH
(bounded at 5 s per call).

**If the login times out after the apply.** `Permission denied` means the key
is not active yet or has expired. A timeout or `No route to host` means the
overlay itself is down, and agent access cannot repair that. From the guest
console, check `ip -6 route get <dev-01 overlay address>`, `wg show fleet`
(`latest handshake`) and `journalctl -u wireguard-fleet`. The declared mode is
NAT (see "Networking mode" in [WSL CI: apply and attest](#wsl-ci-apply-and-attest)),
where the watchdog's rotation and restart are the mitigation.

**Revoke.** Remove the `agentPublicKey` entry from the module and apply. To cut
it at once from the guest console: `sudo rm /etc/ssh/authorized_keys.d/alex`
(the next activation recreates it from the declaration).

**Activation.** Merging this does not change the PC. The operator's one-time
`atyrode apply wsl` (answering its sudo prompt, if the running generation asks
for one) activates it. The same apply carries the Windows firewall fix for the
`::1` scope (#1166) and the declared NAT networking mode (#1167), which the apply writes to
`.wslconfig` and then asks him to take effect with `wsl --shutdown` (the
operator's step, never an agent's). Nothing from
`dev-01` works before it: until then sshd refuses `alex@wsl.fleet` with
`Permission denied (publickey)`.

