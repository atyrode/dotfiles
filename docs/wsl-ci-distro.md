# The CI pool in its own WSL distro (design, not built)

Status: **design for review; no code yet.** Written 9 December 2026 for the operator's decision that his PC takes pull-request
work (`spec-pc-pr-work.md` § 3, with AuthFlowAudit's and DeliveryAuditor2's conditions). Nothing is routed to the PC for pull
requests until this is built, attested and reviewed, and the runner-group wall is enforced; the planner's gate
(`CI_PC_PR_WORK`) stays closed until then.

## What moves

| Part | Today | Target |
|---|---|---|
| Control plane: state machine, `ci-burst`, attestation, disk/route guard (`windows_storage`, the only PowerShell use), JIT registration (holds the GitHub token) | operator's distro `atyrode-nixos` | **stays there** (interop on; no job ever runs there) |
| Data plane: rootless engines in chroots, the privileged `dind`, `runner` containers, the nft table, the slot users | same distro | new distro **`atyrode-ci`** |

`atyrode-ci`: NixOS-WSL, default user a no-login service user, `wsl.conf` `[automount] enabled=false`,
`[interop] enabled=false, appendWindowsPath=false`; no `/mnt/c|d`; no operator key, `gh` login or home; no long-lived GitHub
credential of any kind.

## The one bridge

The control plane drives the CI distro from Windows → distro only, with an **absolute** `wsl.exe` and
`-d atyrode-ci -u root --exec <fixed entrypoint> <verb> <slot>`:

- verbs are an allow-list (`engine-start`, `engine-stop`, `status`, `net-on`, `net-off`, `wipe`); slot is `1..3`; any other word is refused;
- the JIT config is minted by the control plane and written to the slot over the verb's **stdin** (bounded size, single use, minutes of life); never logged, never in argv or env;
- nothing in the distro starts a Windows process or answers a return RPC; no shared file, mailbox or `/mnt/wsl` content carries control data;
- no shell interpolation, no job-controlled path, argument or environment;
- the disk and route guard measures the CI distro's VHDX (its `Lxss` registry entry) from the control side and **fails closed** when it, or the CI distro's isolation attestation, cannot be measured; the operator's hold and the packet cutoff are preserved.

## Honest limits

All WSL2 distros run in **one utility VM with one kernel**. The separation between `atyrode-ci` and `atyrode-nixos` is
namespace-level (own rootfs, no automount, no interop), not a VM boundary: a kernel escape, `/mnt/wsl` or `/mnt/wslg` (shared
tmpfs, present in every distro), WSL interop sockets or a cross-distro host service are residual paths. The distro masks or
hides them where feasible, publishes no trusted control file or credential there, and the probes below show a worker and its
privileged `dind` child cannot reach shared content. If containment after a kernel escape is required, the answer is a separate
Hyper-V VM, not this. The probe in the slot script (`/mnt/c`, `/mnt/d`, `/usr/lib/wsl/drivers`, `/run/WSL`) and the worker
checks of `/mnt/wsl`, `/mnt/wslg`, `/init`, interop env and `AF_VSOCK` exist today; they do **not** prove that executing Windows
binaries is disabled in today's distro, which is why the live probes below are required before rollout.

## Acceptance: benign live probes (results in the pull request)

The **positive** in-job probes run through the review-approved pinned workflow in the restricted organisation runner group (`pc-pool.yml@main`); an unrelated throwaway workflow serves only for the negative probe (it must be refused by the group). Before pull requests are enabled: the group lists the PC's registrations and **no old repository-scoped PC runner remains** (zero), and on the first live caller run the runner-group field of a called workflow's queued job is checked (`0`/`""` expected; null shows as the journal's `runner group not filled` line).

From inside a job **and from its privileged `dind` child**, with positive public controls where noted:

1. `/mnt/c`, `/mnt/d`, `/run/WSL` and host sockets (interop, vsock, cross-distro services) absent or unusable; `/mnt/wsl` and `/mnt/wslg` listed, nothing of them mounted in the job, no trusted file in them;
2. starting `cmd.exe`, `powershell.exe` and a known Windows binary fails ("no native exec bridge even with a binary within reach"); `wsl.exe` cannot be started from the CI distro or a job;
3. no file under any home but the runner's; no `gh`/SSH/GitHub token readable;
4. the bridge refuses every command but its fixed verbs (a refusal test);
5. egress: GitHub and the package registries reachable (positive controls); the home network, the Windows host, the overlay and the metadata addresses refused from the job and from nested `dind` (the nft table is today **denied sets plus a packet cutoff**, not an allow-list; to be stated and shown);
6. **packet cutoff and fail-closed on control loss** and on a worker restart (the cutoff holds, the pool stops, nothing runs unattested); privileged nested probes (`dind`) and clean reuse after both;
7. a second job finds nothing the first wrote (workspace and the Bun cache), and **no cache a PR job can write is trusted by a release check** (the warm Bun cache under `_work` and the image stores are separated by job origin).

## The operator's steps (to be confirmed against the code when it lands)

Each step says what you should see.

1. **Merge the dotfiles pull request** that carries this design's code. *See:* the dotfiles CI green; nothing changes on the PC yet.
2. **Rebuild dev-01** (`atyrode apply dev-01`; run its `--preview-json` first, apply only if `disruption.status` is `safe`). Safe before the distro exists: the planner's gate is closed, so no pull-request job asks the PC's labels, and the autoscaler's new pull-request wake needs a queued job asking exactly them. *See:* the autoscaler unit restarts; `journalctl --user -u myparcelle-wsl-autoscale.service -n 3` shows a normal pass.
3. **On the PC, build and import the CI distro** (command to be written with the code: a NixOS-WSL tarball for the new host, then `wsl --import atyrode-ci <folder> <tarball> --version 2`). *See:* `wsl -l -v` lists `atyrode-ci` Stopped, `atyrode-nixos` unchanged.
4. **From here until step 5 passes, the PC serves no CI at all** (full checks of main included: the old attestation no longer covers the new pool, so the pool refuses to start and jobs wait for `ci-01`/hosted). Do steps 4–5 in one sitting, not before a release check. **Rebuild the operator distro** (`atyrode apply wsl` from `atyrode-nixos`): the control plane learns the bridge. *See:* `ci-burst status` names the CI distro and `attest: none` (the old attestation no longer covers the new pool).
5. **Attest** (`sudo ci-burst attest`). *See:* the final `OK` and `attest: PASS … 3 WSL slots attested`, with the isolation probes' report for `atyrode-ci`.
6. **Only then** `sudo ci-burst on` or let the dev-01 controller wake it. *See:* `wsl-merge-*` runners online in the repository's runner list, started from `atyrode-ci` (the operator distro runs none).
7. **Create the restricted organisation runner group** limited to `pc-pool.yml@refs/heads/main` and move the PC's runners into it (exact clicks and expected list: the wall's steps, dotfiles #1098). *See:* the group lists the PC's `wsl-merge-*` registrations and **no repository-scoped PC runner** remains.
8. The pull-request routing opens in a separate myParcelle pull request (deleting the gate), after AuthFlowAudit's review of the probes' output and the runner-group wall.

### Going back to today's pool

If step 5 fails or you want out: (a) `sudo ci-burst off --hold` *(see: `ci-burst status` shows burn off, hold=yes)*; (b) in the operator distro, `atyrode apply wsl` from the previous generation (`nixos-rebuild --rollback` equivalent: re-apply the last merged pre-change dotfiles commit) *(see: `ci-burst status` names the engines in `atyrode-nixos` again)*; (c) `sudo ci-burst attest`, final `OK` *(see: `attest: PASS … 3 WSL slots attested`)*; (d) `sudo ci-burst attest --release-hold` or let dev-01 wake it *(see: `wsl-merge-*` runners online)*; (e) optional, **destructive**: `wsl --unregister` deletes a distro's whole disk by name, and with `atyrode-nixos` it would destroy your system. The code PR provides a wrapper that accepts only `atyrode-ci` and refuses any other name; until it exists, do not run this step by hand (*see:* `wsl -l -v` without `atyrode-ci`, `atyrode-nixos` still listed). The gate never opened, so pull-request work is unaffected by going back.

**For this pull request** nothing else is asked of the operator. The runner group and the pinned-workflow wall are also his to set up: see the wall's own steps (dotfiles #1098, RunnerWall3) before the routing opens.

**Order against other changes:** this change and #1098 (and the cutover) all rewrite `myparcelle-ci-wsl-control.sh`; the first to land wins, the others merge main (the control/data split is a mechanical move of verbs, so conflicts are expected; whoever lands second resolves them and re-runs the attestation tests). Proposed order: #1098 (registration side) first, then this split.

## Not decided here

- The runner-group wall (organisation group, `pc-pool.yml@main` callers): RunnerWall3 (dotfiles #1098 is the registration side).
- Whether outbound is narrowed to an allow-list in a day: if not, the denied sets and what each denies are stated to AuthFlowAudit.

## Conditions on the code pull request (DeliveryAuditor2)

- the unregister wrapper above, with its refusal test;
- « re-apply the previous generation » gets the exact command and the commit it names;
- every command in the steps confirmed against the code with real output before the steps go to the operator;
- one line says whose procedure step 7 belongs to (the wall's, RunnerWall's), so the operator has one owner per step.
