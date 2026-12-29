# Dedicated CI hosts

Configuration, registration, admission drain, and slot capacity for `ci-01`,
`ci-02`, and `ci-03` ([`fleet/ci-hosts.nix`](../fleet/ci-hosts.nix)).
General host registry rules, `dev-01` services, endpoint inventory, and
operator alerts live in [hosts.md](hosts.md); the WSL burst pool lives in
[wsl-ci.md](wsl-ci.md).

`ci-01`, `ci-02` and `ci-03` are the dedicated CI hosts, listed in
[`fleet/ci-hosts.nix`](../fleet/ci-hosts.nix): three NixOS machines of one size
(12 vCPUs, 32 GiB) that serve nothing but myParcelle's CI. Each
listens on SSH alone (no Caddy, no web ports;
`modules/nixos/public-web-edge.nix` and the edge modules are `dev-01`'s) and
carries `base`, `security` and `containers`. Each has its own machine key,
runner registration token, and osquery enrollment credential (registered in
Fleet with `atyrode fleet register-secrets`, which reads the list of CI hosts),
and has its own [operator alerts](hosts.md#operator-alerts) signing key.
None receives the operator's agent broker, archive, custody, Git
identity or fleet overlay secrets. Each is reached at its public name over SSH.
Every CI host imports [`modules/nixos/myparcelle-ci-host.nix`](../modules/nixos/myparcelle-ci-host.nix),
which declares six ephemeral runners (four engine-backed, two without an
engine) under a local `myparcelle-ci` account with a
rootless Docker engine; only the runner names (`ci-01-<slot>-…`,
`ci-02-<slot>-…`, `ci-03-<slot>-…`) and journal lines differ. The labels name the pool, not a
machine: the heavy slots of every host (1–4, see
[CI host capacity](#ci-host-capacity)) carry `ci-01`, `ci-01-heavy`,
`ci-01-small`, `ci-shared`, and `ci-01-host`, so every route naming them takes
any host. Slots 1 and 2 also carry
`ci-compare`, as does WSL. Slot 4 carries `ci-01-production-image` and has a
6 GiB engine for the release qualification's image build; engines on slots
1–3 are capped at 2.5 GiB. These declarations do not establish online capacity
or the application's merge policy. CPU is shared by cgroup weight under the
account's 12-core quota, not pinned per slot. When a heavy slot's runner
receives its job, the slot weighs the job's containers from the job message
the runner logs before any step runs: 200 for the release's full check
(`check.yml` dispatched on `release-check/<its own commit>` or `hotfix/<version>`
with no targeted, daily, burn-in or on-request input), 25 for advisory and on-request work (visual
compare, review-remote, post-merge advisory, the nightly and daily runs, an
on-request dispatch), 100 for the rest. The journal line
`myparcelle-ci: slot <n> <class> job: … CPU weight <w>` records each choice.
The class is a scheduling hint, never release authority: the ref's shape and
commit are what the dispatch says, not proof of protected ancestry.
Every slot's unit sets `restartIfChanged = false`: `atyrode apply ci-01` (or `ci-02`, `ci-03`)
updates the unit files without restarting a running job (the one exception is an apply that lowers
a host's heavy slot count, which stops a dropped slot still active; see [CI host capacity](#ci-host-capacity)),
and each slot mints its new labels, runner image and limits at its
next one-job restart. Verify the fresh registration and labels in the runner
list of `tyrode-dev/myParcelle`. An idle slot keeps its old registration until
it takes a job; to force turnover, [drain the host](#ci-host-admission-drain),
wait for its running jobs, apply, then end the drain: each slot then starts from
the applied definition. With the drain set a manual start or restart of a slot is
skipped (it exits 0 and the slot stays down), so slots cannot be restarted one
at a time under it.
Each heavy runner gets `GATE_CORES=3` (`4 × 3 = 12`, unless the host's entry in
`fleet/hosts.nix` says otherwise) so concurrent jobs size their workers for the
12 vCPUs together, not 12 each.
Runner containers have no memory limit of their own
(the application under test reads its cgroup limit and refuses heavy work near it);
the account's 29 GiB slice bounds them together. Every CI host enables compressed
swap in RAM (`zramSwap`, zstd, 25% of 32 GiB = 8 GiB uncompressed, plus the same
four zram `vm.*` sysctls used on `dev-01`) to absorb concurrent burst allocations
without disk swap. Heavy runner containers can opt into a bounded `/tmp` tmpfs
(`myparcelle.ciHost.runnerTmpfsSize`, capped at `4g`, requiring `zramSwap`, never
applied to the DinD engine or light slots). No host enables it (see [the two
trials](#two-trials-switched-off)). Each heavy runner also mounts only the parent account slice's
`cpu.max` and `cpu.stat` read-only at `/run/myparcelle-ci/cgroup-parent/` so
runner telemetry reads real throttling counters from `user-940.slice` without
opening `--cgroupns=host` or revealing sibling slots.
The fifth runner (slot 5) registers with `ci-01-light` and `ci-01-host`.
It has no engine and is capped at 0.5 CPU and 1 GiB. Workflows select it
with `ci-01-light` so small jobs need not wait for the other slots.
The sixth runner (slot 6) registers with `self-hosted`, `linux`, `x64` and
`ci-untrusted-light` only. It has no engine and is capped at 0.5 CPU and
512 MiB. It takes short jobs whose workflow file a dispatch may take from any
ref (myParcelle's runner planners), so they neither occupy slot 5, which
carries protected joins and reports, nor bill GitHub-hosted minutes. It
carries no `ci-01*` label, so no pool, light or protected route reaches it.
The labels distinguish capacity, not privilege. The count and budget are a
starting point to tune. Each slot runs one job in a fresh runner (with a
Docker-in-Docker engine on the heavy slots) on its own Docker network
(`myparcelle-ci-<slot>`), with no writable state that another job can mount.
Traffic between containers on one network would not meet the egress rule
below, so no two slots share one. Jobs use GitHub's ref-scoped cache, not a persistent
browser-build directory on the host. Fresh engines pull Docker Hub images
through the public registry mirror (`https://mirror.gcr.io`), or through the
host-local read-only pull-through cache ahead of it when
`myparcelle.ciHost.registryMirror.enable`
([`modules/nixos/myparcelle-ci-registry-mirror.nix`](../modules/nixos/myparcelle-ci-registry-mirror.nix),
enabled on no host, see [the two trials](#two-trials-switched-off)) is set. The mirror binds `127.0.0.1`
only with no firewall port opened, rejects HTTP writes and deletes with 405,
and is reached from DinD engines solely through a root-owned Unix socket relay
(`systemd-socket-proxyd` restricted to `127.0.0.1/32`) and a static bridge under
`libexec/atyrode/` so rootless Docker keeps the host's loopback hidden.
Docker Engine's `registry-mirrors` caches `docker.io` pulls only (`postgres`,
`mailpit`, `buildkit`, `oven/bun`, `node`), falling back to `mirror.gcr.io`
automatically; `ghcr.io` and `quay.io` pulls remain direct.
Jobs reach the public internet only: private ranges, link-local, every CI
host's addresses and dev-01's sshd (port 22) are refused for the CI
account. The registration token is the
root-only Clan var `myparcelle-ci-github-token` (until the registrar below is on). A slot persists a lease
before starting; it releases the lease only after verifying removal of all
its job containers and volumes. Failed verification logs a critical journal
entry and leaves the slot down: its start gate (an `ExecCondition`, which runs
on every start, plus a boot-time condition) skips while the lease exists, so
even the unit's automatic restart does not bring it back. An administrator
verifies cleanup, removes `/var/lib/myparcelle-ci-slot-<n>/lease`, and runs
`systemctl start myparcelle-ci-runner-<n>` again.
myParcelle's workflow labels route CI jobs here. To follow a new runner image,
bump its digest in the module.

### Two trials, switched off

`myparcelle.ciHost.runnerTmpfsSize` (a bounded `/tmp` in memory in the heavy job
containers) and `myparcelle.ciHost.registryMirror` (the host-local image cache)
were declared for `ci-03` as trials, with `ci-01` and `ci-02` as controls
([myParcelle#6267](https://github.com/tyrode-dev/myParcelle/issues/6267)), and
never ran there: `ci-03` was not applied after they merged. They are off on
every host, so that the three run alike and `ci-03`'s fourth slot can be judged
alone; `ci-host-runtime` asserts it, and still checks both on every host with
them switched on.

To try one later, set its option for the chosen host in
`lib/configurations.nix` (`runnerTmpfsSize = "4g";` or
`registryMirror.enable = true;`), change `trialsOff` in
`checks/fleet/ci-host-runtime.nix` to say which host has it, then drain that host
and apply it. Switch one on at a time and compare it with the other two. A
`/tmp` in memory counts against the account slice's 29 GiB, which four heavy
slots already reach.

### CI host registrar

`myparcelle.ciHost.registrar.enable` (default `false`; enabled on `ci-03` as
the Phase 1 canary, `ci-01` and `ci-02` move in Phase 2) moves
runner registration off the host's own GitHub token and onto dev-01's
[registrar](secrets.md#ci-registrar-github-app), for
[#1198](https://github.com/atyrode/dotfiles/issues/1198). It changes only the
host's side, in [`myparcelle-ci-registrar.nix`](../modules/nixos/myparcelle-ci-registrar.nix)
and the three places of
[`myparcelle-ci-host.nix`](../modules/nixos/myparcelle-ci-host.nix) that used
the token. When it is on:

- The host declares no `myparcelle-ci-github-token`. It declares the generated
  var `myparcelle-ci-registrar` instead: an ed25519 key (`private-key`, root
  0400; `public-key` is published with the vars and read by dev-01's
  `ci-reg-<host>` account). The host holds no GitHub credential at all.
- One command speaks to dev-01, `myparcelle-ci-registrar <verb>`, which runs
  `ssh ci-reg-<host>@dev-01.<domain> <verb>` with that key, dev-01's host key
  pinned (from [`fleet/machines/dev-01`](../fleet/machines/dev-01/ssh-host-ed25519.pub)),
  and a 30-second bound. Its exit status is 75 when no request was made: the
  connection to dev-01 fails, or the forced command cannot connect to the
  broker's socket. It is 124 when the bound passed or the broker was reached and
  did not answer whole (the request may have been made), and 64 for a refused
  command.
- A slot's start mints through `mint NAME`, with `NAME` =
  `<host>-<slot>-<epoch>`; the broker picks the group and the labels itself, so
  the host sends no label list. The runner's ID and JIT configuration land where
  they always did. A mint that fails leaves the unit to its own restart
  (`Restart=always`, 5 s, no start limit), as an unplaced token did. Except
  when no request was made (exit 75, retried at once), a failure first looks
  the name up with `find` and deletes any runner found, so a lost answer is
  cleaned up on a best-effort basis (the lookup itself needs the registrar), and
  then waits `min(5 * 2^n, 300)` seconds, `n` being the failures in a row, kept
  in the slot's state directory (`mint-failures`, cleared by a mint that
  registers): a looping slot would otherwise spend the socket's 600 requests an
  hour. The slot's stop deletes its runner with `delete ID` (404 ignored).
- The admission drain reads runners with `list` and removes them with
  `delete ID`; a runner the registrar does not list is never read as idle.
  `drain on` first asks for `list`: an unreachable registrar makes it exit 75
  with `registrar unreachable` before any change, as the PC does; a refusal
  exits 2. `status`, `wait` and `off` degrade or ask nothing. (The registrar's
  `drain ID`, which relabels a runner for the PC's pool, is not used.)
- The `-rf` (release-first) names the registrar accepts are not used yet; they
  belong to [#1196](https://github.com/atyrode/dotfiles/pull/1196).

The checks `ci-host-drain` (the declared vars, the mint, forget and drain
scripts, the drain against a fake registrar) and `ci-host-registrar-vm` (a host
with the registrar on, over real SSH, against dev-01's real registrar and a
fake GitHub: mint, find, list, forget, `drain on`, an unreachable sshd and an
unreachable broker, and a unit retrying with the slot's restart settings) cover it.

The follow-main rebuilds (`myparcelle-dev-follow`: two cores, weight 20) are
capped in their unit
([`modules/nixos/myparcelle-dev-account.nix`](../modules/nixos/myparcelle-dev-account.nix)),
so the development surface keeps its share of the twelve cores when CI and
rebuilds run at once.

[`modules/nixos/resource-shares.nix`](../modules/nixos/resource-shares.nix)
guarantees sshd 1 GiB of memory (`MemoryMin` on the service and on `system.slice`), so the host stays reachable
under memory pressure.

[`modules/nixos/dev-host-services.nix`](../modules/nixos/dev-host-services.nix)
turns off what dev-01 has no use for: the Home Manager Ollama service (a
default of the agent-tools contract on other hosts), systemd-resolved's global
LLMNR and mDNS responders (their sockets listen on every address even with the
per-link switches off) and systemd-oomd, because earlyoom (the host-wide
system service in `dev-memory.nix`) is the host memory guard.

### CI host admission drain

Checking that a CI slot is idle and then stopping it races an assignment: the
six slots mint one-job registrations independently and restart after teardown,
and a job can be assigned between the check and the stop. `restartIfChanged =
false` protects a running job, and the lease is a teardown safeguard; neither
stops new assignments. The drain does, on one host at a time. As root on the
CI host (the operator's own SSH access; no sudo or polkit rule grants it to
anyone else), run the helper at its fixed path, never on `PATH`:

```sh
/etc/myparcelle-ci/drain on        # stop admitting jobs
/etc/myparcelle-ci/drain status    # drain: on|off, then one line per slot
/etc/myparcelle-ci/drain wait --timeout 3600
/etc/myparcelle-ci/drain off       # resume
```

- `on` creates the root-owned flag `/var/lib/myparcelle-ci-drain/drain`, then,
  for each slot that holds a minted runner, reads that runner at GitHub with the
  root-only `myparcelle-ci-github-token` (read by root, sent to `curl` on stdin
  only, as `forgetRunner` does; with the [registrar](#ci-host-registrar) it
  reads the runner from the registrar's `list` instead, and exits 75 without
  changing anything if the registrar cannot be reached). A runner GitHub reports `busy` is never deleted:
  it is running a job and the slot is left to finish. Otherwise `on` deletes the
  registration. Only a 2xx answer counts as removed, and even then the slot is
  stopped only if its own runner log (the container's, read through the CI
  account's engine) shows no job reached it first (no `[WORKER ` line, the signal
  `myparcelle-ci-job-weight.sh` uses, and no `Running job: ` line); if one did, the slot is left to finish and
  reported, because that job may fail. Any other answer leaves the slot
  running: if a second read shows the runner busy it is running a job, otherwise
  `on` reports the slot, keeps the flag and exits 1. A 404 or a refusal is never
  taken as "gone", and a log that cannot be read rules nothing out. A removal
  `on` made but could not finish (the stop or the log read failed) is remembered in
  `/var/lib/myparcelle-ci-drain/removed-<slot>`, so repeating `on` finishes it
  although GitHub now answers 404. A slot still starting, with no registration
  yet, is waited for up to two minutes. `on` is safe to repeat.
- `status` prints `drain: on|off` and, per slot, `inactive-by-drain`,
  `inactive`, `quarantined` (its lease is present), `running-job`,
  `idle-registered`, `starting`, `restarting` or `other (why)`. Run as root,
  since the registrations are root-readable.
- `wait [--timeout SECONDS]` (default 3600) blocks until every slot is inactive;
  it exits 1 on timeout, naming the slots, and 2 if the flag is not set.
- `off` removes the flag and starts, without waiting, every slot that is
  inactive and has no lease. It also starts a slot an operator stopped for
  another reason, so check `status` first. The flag survives a reboot: slots stay
  down until `off`.

Turnover for a host change is: `on`, `wait`, apply, `off`. There is no per-slot
mode and no way to restart one slot under the drain.

How the flag stops a slot. systemd tests `Condition*=` only on a start from
inactive, never on the `Restart=always` restart after a job (that start begins in
`auto-restart-queued`, an activating state), so `ConditionPathExists` alone would
let every slot register again five seconds after its job. Each slot therefore
also carries `test ! -e <flag>` in its `ExecCondition` list, beside the same
test for its lease (#1189), which runs on every start and before
`ExecStartPre` can mint; a unit its `ExecCondition` skips is not restarted by
`Restart=always`. The `ConditionPathExists` entries stay for boot and manual
starts.

Why this is race-free: a job is assigned only to a registered runner. Once the
flag exists, a start whose `ExecCondition` runs afterwards is skipped, and one
that ran before is already in start-up, where `on` waits for its registration
and removes it. A registration that exists is removed in one call at GitHub,
which is expected to refuse a runner that already holds a job. The remaining
risk is GitHub's side: removals of runners that had just been given a job have
been reported as accepted
([actions-runner-controller#4736](https://github.com/actions/actions-runner-controller/issues/4736),
[#4756](https://github.com/actions/actions-runner-controller/issues/4756)), and a
job could still arrive between the log check and the stop. `on` narrows that
window (busy read first, log check after the deletion) but cannot close it; a job
lost that way fails with the runner's shutdown signal and needs a re-run.

Verified by the checks, not on a host: `ci-host-drain` runs the helper against a
fake GitHub and `systemctl` (busy, refused, unreadable, job-in-log, repeat,
status, wait, off, lock, token never in argv or environment) and asserts every
slot of every CI host carries both gates. `ci-host-drain-systemd` boots a VM
with a slot-shaped unit under the shipped gates and the shipped helper: a job
ends with the flag set and the slot stays down without minting again, a manual
restart and a reboot leave it down, `off` starts it. It does not run Docker, the
runner, the real token or live GitHub.

Not verified: that GitHub refuses to delete a runner that is running a job (HTTP
422 is expected, but the code relies only on "2xx means removed, anything else
means not removed"); that the runner read reports `busy` as soon as a job is
assigned; that the Worker log line appears before the removal can be accepted;
and everything about the real hosts' units, Docker and token. `on` has no
per-slot mode, so rehearse at host level before relying on it for the #1174
rollout: pick one host in a quiet window (the others carry the same labels, so
work continues) and

1. confirm `systemctl cat myparcelle-ci-runner-{1..6}` shows the `ExecCondition`
   and both conditions, `status` reports `drain: off`, and note each slot's
   runner id;
2. get one slot to `running-job` (a disposable long job) and one to
   `idle-registered`;
3. run `on`: expect exit 0; record the HTTP codes and `busy` reads: the idle
   runner deleted (2xx) and its slot stopped, the busy runner not deleted and its
   job still running (if GitHub removed a busy runner, stop: that is a blocker);
4. when the job ends, within 30 s `systemctl show -p
   ActiveState,SubState,Result,ConditionResult,NRestarts` shows the slot inactive
   (record `Result` and `ConditionResult`), the journal shows the skip, no new runner
   `<host>-<slot>-<epoch>` appears for 10 minutes or more while jobs are queued,
   and `wait --timeout 900` exits 0;
5. after `off`, restart one slot and run `on` while it is still starting:
   expect `on` to wait, then delete and stop it or leave it busy;
6. if a reboot is permitted, reboot with the flag set: every slot returns
   `inactive-by-drain`;
7. run `off`: the flag and any `removed-<slot>` markers go, slots without a lease
   start and register with the expected labels;
8. check that the drain's output and the runner journals over the window do not
   contain the token.

The WSL pool (`ci-burst`) has its own, unrelated drain.

### CI host capacity

Every CI host runs four heavy (engine-backed) slots at `GATE_CORES=3`
(`4 × 3 = 12`, within the `1200%` account slice quota). A host can run fewer:
`ciHeavySlots` on its entry in [`fleet/hosts.nix`](../fleet/hosts.nix) (default
four, one to four), read by
[`modules/nixos/myparcelle-ci-host.nix`](../modules/nixos/myparcelle-ci-host.nix)
and by dev-01's registrar, drops the highest-numbered heavy slots, so the slots
that remain keep their number, network (`myparcelle-ci-<slot>`), lease, state
directory (`/var/lib/myparcelle-ci-slot-<slot>`) and runner names. The two light
slots (5, 6) are unchanged. `ciGateCores` (default 3) sets what each remaining
heavy slot gets; evaluation rejects any host whose `ciGateCores × ciHeavySlots`
exceeds 12, and myParcelle's `playwrightWorkers()` is `floor(GATE_CORES / 3)`.

A host with three heavy slots loses slot 4, the only slot with the
`ci-01-production-image` label and the 6 GiB engine (about 18.9 GiB of declared
limits remain, against about 28.2 GiB with four), and can no longer build a
release image. `ci-host-slot-capacity` pins each host's count, and that at least
two hosts keep a production-image slot and every host keeps `ci-compare` on
slots 1 and 2.

#### Changing a host's slot count

A change of count is one change in three places, merged together:

1. `ciHeavySlots` and `ciGateCores` in `fleet/hosts.nix`, and the host's rows of
   `expectedHeavy` and `expectedGateCores` in
   `checks/fleet/ci-host-slot-capacity.nix`;
2. the host's row of `CI_HOST_SLOTS` in myParcelle's `scripts/ci/ci-hosts.ts`,
   which its runner planner and health reports count by;
3. for a host that registers through the [registrar](#ci-host-registrar),
   dev-01's slot list, which is rendered from the same entry: **dev-01 must be
   applied too**, not only the host.

**Adding a slot:** apply dev-01 first, then the host. A host applied first is
refused the new slot's mint (`<host> has no slot <n>`) and that slot retries with
back-off until dev-01 has the list.

**Removing a slot:** apply the host first, then dev-01, so the registrar still
accepts the slot's mint while it exists.

On the host, drain first with the [admission drain](#ci-host-admission-drain):
`/etc/myparcelle-ci/drain on`, then `wait`. Apply (`atyrode fleet apply <host>
--repo PATH` from another machine, or `atyrode apply` on it), then `drain off`,
which starts every slot of the new generation, an added one included.

A removed slot is stopped by the drain, and its `ExecStopPost` removes its runner
and engine containers and volumes, its lease and its unused registration. NixOS
then has nothing to stop at the switch. If the host was not drained, or `wait`
timed out, the switch stops the dropped slot itself, even though
`restartIfChanged = false` spares the units that remain: a job running there is
killed after the 90 s stop timeout. The apply leaves behind the empty
`/var/lib/myparcelle-ci-slot-<n>/` and the Docker network `myparcelle-ci-<n>` in
the CI account's engine, which an administrator may remove; if cleanup
verification failed, the lease is still there and the journal has the critical
`quarantined` line. Afterwards the runner list of `tyrode-dev/myParcelle` must
show no online runner of that slot.

**Way back** from a change of count: set the previous `ciHeavySlots` and
`ciGateCores` again, with the two check rows and `CI_HOST_SLOTS`, in new
commits, then follow the order for adding or removing a slot. Do not revert the
change that brought ci-03 back to four slots (atyrode/dotfiles#1310) as a whole:
it also switched the [two trials](#two-trials-switched-off) off, and a revert
would switch them on. `sudo atyrode rollback <host>` on the drained host restores its
previous generation at once, but leaves dev-01's list and myParcelle's count as
merged until they are reverted too.


