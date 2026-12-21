# ADR 0015: Evaluate standard CI runner stacks against the custom runner fleet

- Status: Proposed
- Date: 2026-12-21
- Closes the open runner-platform decision deferred in [ADR 0008](0008-fleet-shape-and-substrate.md) (Decision 10, originally due 2026-10-01) once accepted.

## Context

This repository operates myParcelle's self-hosted GitHub Actions runners across
three host classes totaling 22 concurrent slots:

- **Dedicated CI hosts** (`ci-01`, `ci-02`, `ci-03`, listed in
  [`fleet/ci-hosts.nix`](../../fleet/ci-hosts.nix)): three identically sized
  machines (12 vCPUs, 32 GiB RAM each) running
  [`modules/nixos/myparcelle-ci-host.nix`](../../modules/nixos/myparcelle-ci-host.nix).
  `ci-01` and `ci-02` run 4 heavy slots + 2 light slots each; `ci-03` runs
  3 heavy slots (`ciHeavySlots = 3`) + 2 light slots (17 slots total).
- **`dev-01` operations runners**
  ([`modules/nixos/myparcelle-ci-runners.nix`](../../modules/nixos/myparcelle-ci-runners.nix)):
  2 heavy slots (`dev-01-ops-1` with `dev-01-ops-build`, and `dev-01-ops-2`) for
  deployment and preview jobs.
- **WSL2 burst pool**
  ([`modules/nixos/myparcelle-ci-wsl.nix`](../../modules/nixos/myparcelle-ci-wsl.nix)):
  up to 3 optional merge-queue burst slots on an operator-owned Windows PC.

### Inventory of the current implementation

Measured across the tracked files matching `modules/nixos/myparcelle-ci-*`
(35 files, 10,593 lines total, excluding the `dev-01` broker module
[`modules/nixos/github-registrar-broker.nix`](../../modules/nixos/github-registrar-broker.nix)):

| Surface | Files / lines | `writeShellApplication` call sites | Role |
| --- | --- | --- | --- |
| Dedicated CI hosts | [`myparcelle-ci-host.nix`](../../modules/nixos/myparcelle-ci-host.nix) (805 L) | 15 (13 active per host) | Rootless DinD slots, light slots, lease, egress, zram, canary tmpfs/mirror |
| `dev-01` ops runners | [`myparcelle-ci-runners.nix`](../../modules/nixos/myparcelle-ci-runners.nix) (335 L) | 5 | Local Dockerfile DinD ops slots, static token |
| WSL2 burst host | [`myparcelle-ci-wsl.nix`](../../modules/nixos/myparcelle-ci-wsl.nix) (1,331 L) | 7 (16 built executables via 10 `ci-burst-*` polkit wrappers) | Chrooted rootless DinD, dm-snapshot storage, bandwidth/cutoff shaping, attestation |
| Shared CI host helpers | [`slots.nix`](../../modules/nixos/myparcelle-ci-slots.nix) (119 L), [`images.nix`](../../modules/nixos/myparcelle-ci-images.nix) (46 L), [`job-weight.sh`](../../modules/nixos/myparcelle-ci-job-weight.sh) (81 L) | 0 | Slot labels/weights, pinned image digests, dynamic `CPUWeight` parser |
| Admission drain | [`drain.nix`](../../modules/nixos/myparcelle-ci-drain.nix) (94 L), `drain.bash` (380 L), `drain-registrar.bash` (76 L) | 1 | Safe host-change drain without killing running jobs |
| Registrar client | [`registrar.nix`](../../modules/nixos/myparcelle-ci-registrar.nix) (114 L), `registrar-command.nix` (78 L), `registrar-mint.nix` (76 L) | 1 | Tokenless SSH client to `dev-01` broker (`ci-03` Phase 1 canary) |
| Pull-through mirror | [`registry-mirror.nix`](../../modules/nixos/myparcelle-ci-registry-mirror.nix) (235 L), `registry-bridge.go` (103 L) | 0 | Localhost read-only Docker Hub proxy + static Go bridge (`ci-03` canary) |
| WSL companion scripts | 11 `.sh`, 5 `.py`, 1 `.ps1` (6,630 L) + `attest.nix` (67 L), `budget.nix` (14 L), `storage-budget.nix` (6 L) | 2 (in `attest.nix`) | `control.sh` (2,246 L), `autoscale.py` (1,241 L), `slots.sh` (999 L), `auto.sh` (577 L), `images.py` (334 L), `report.sh` (252 L), probes/canaries |

Across the three primary NixOS modules (`ci-host`, `ci-runners`, `ci-wsl`),
there are **27 `writeShellApplication` call sites** (36 built executables
counting the 10 `lib.genAttrs` polkit wrappers in `myparcelle-ci-wsl.nix`;
`myparcelle-ci-host.nix` activates 13 of its 15 depending on
`registrar.enable`). Adding `drain.nix` (1), `registrar-command.nix` (1), and
`attest.nix` (2) brings the `myparcelle-ci-*` Nix files to 31 call sites.

### Requirements driving the current design

Every non-trivial piece of the current stack exists for a concrete operational
or security requirement rather than accidental preference:

1. **Per-job rootless DinD sibling isolation.** Under a dedicated
   `myparcelle-ci` system account (UID 940 on VPS/CI hosts; UID 941 on WSL) with
   a lingering rootless Docker user manager (`user@940.service`,
   `Delegate = "cpu io memory pids"`), every heavy job gets a fresh privileged
   `docker:28.5.2-dind` sibling container and a runner container sharing
   `--network container:<name>-engine`, isolated named volumes
   (`-work`, `-socket`, `-data`), and a per-slot Docker bridge
   (`myparcelle-ci-<slot>`, IPv6 disabled). Traffic between containers on one
   bridge never hits the egress filter, so slots never share bridges. Both
   containers and their volumes are deleted when the job exits.
2. **Ephemeral JIT registration without static tokens on CI hosts.** Every slot
   start calls GitHub's `generate-jitconfig` API for one job and de-registers
   on exit. On `ci-03` (Phase 1 canary,
   [`myparcelle-ci-registrar.nix`](../../modules/nixos/myparcelle-ci-registrar.nix)),
   the host holds **zero GitHub credentials**: a root-only Ed25519 key invokes
   a forced SSH command on `dev-01`'s
   [`github-registrar-broker.nix`](../../modules/nixos/github-registrar-broker.nix)
   (a separate instance of `github-agent-broker.py` holding the registrar App's
   private key, pinning labels and runner group server-side, capping requests at
   600/hour per socket). The single-use JIT config is passed on fd 3 / stdin to
   the downgraded `myparcelle-ci` process and unlinked immediately before
   `docker run`. The WSL burst pool uses the same tokenless model via
   `github-agent-broker.nix`'s `pc-pool` socket (UID 943). `ci-01`, `ci-02`,
   and `dev-01` still use static fine-grained tokens pending Phase 2 migration.
3. **Weighted slot taxonomy and label-based concurrency caps.**
   [`myparcelle-ci-slots.nix`](../../modules/nixos/myparcelle-ci-slots.nix)
   encodes the pool contract shared between CI hosts and the registrar broker:
   - Heavy slots 1–4 (1–3 on `ci-03`): `self-hosted`, `linux`, `x64`, `ci-01`,
     `ci-01-heavy`, `ci-01-small`, `ci-shared`, `ci-01-host`.
   - Slots 1–2 also carry `ci-compare` (capping advisory visual compares to 2
     per host without idling slots for ordinary work).
   - Slot 4 also carries `ci-01-production-image` with a `6g` DinD engine
     (versus `2560m` on slots 1–3) for Vite release builds; dropping slot 4 on
     `ci-03` keeps lower slot numbering and drops the largest memory ceiling
     (~18.9 GiB vs ~28.2 GiB total declared limits).
   - Slot 5 (`ci-01-light`, `ci-01-host`): `1g` / `0.5` CPU, no engine, for
     short protected joins and reports.
   - Slot 6 (`ci-untrusted-light`): `512m` / `0.5` CPU, no engine, no `ci-01*`
     labels, isolating short workflows dispatched from arbitrary refs.
   - `releaseFirstLabels` (`ci-shared`, `ci-release-first`) are pre-declared
     for future `-rf` registrar registrations.
4. **`GATE_CORES` sizing and dynamic `CPUWeight`.** Slots are not CPU-pinned;
   `user-940.slice` holds `CPUQuota = 1200%` and `CPUWeight = 50`. Heavy
   runners pass `GATE_CORES` (`ciGateCores` default `3` on 4-slot `ci-01` and
   `ci-02`, `4` on 3-slot `ci-03`, eval-asserted so
   `ciGateCores * heavySlotCount <= 12`) so jobs do not size worker pools for
   all 12 host vCPUs while keeping `playwrightWorkers()` at `floor(4 / 3) = 1`.
   [`myparcelle-ci-job-weight.sh`](../../modules/nixos/myparcelle-ci-job-weight.sh)
   parses the Worker's initial `"Job message:"` JSON from container logs and
   applies runtime `CPUWeight` (`200` `full-check`, `25` `advisory`, `100`
   `ordinary`/`unread`) to both runner and engine `docker-<id>.scope` units.
   Parent-slice `cpu.max` and `cpu.stat` are bind-mounted read-only into
   `/run/myparcelle-ci/cgroup-parent/` without enabling `--cgroupns=host`.
5. **Deliberate lack of per-runner `memory.max` on dedicated CI heavy slots.**
   Unlike `dev-01` (`runnerLimits`: `1536m` / 2 CPUs; `engineLimits`: `1g` /
   2 CPUs), heavy runner containers on `ci-01..03` intentionally omit
   `--memory`. The application under test reads its cgroup's `memory.max`,
   counts page cache, and refuses heavy document work near it: a 4 GiB limit
   failed `plu-admin-questions-documents` (`cgroupBytes 2.9 GB`) without an OOM
   kill, and a 2.5 GiB limit OOM-killed the `types` lane (exit 137). Memory
   containment relies instead on `user-940.slice` (`MemoryHigh=28G`,
   `MemoryMax=29G`, leaving ~3 GiB for the host), `zramSwap` (`zstd`, 25% of
   RAM plus four tuned `vm.*` sysctls), DinD engine limits (`2560m` / `6g`),
   light slot limits (`1g` / `512m`), and an optional bounded `/tmp` tmpfs
   (`runnerTmpfsSize = "4g"` canary on `ci-03`).
6. **`nftables` `meta skuid` egress isolation.** On `ci-01..03`, rootless
   Docker's userspace networking emits job traffic under UID 940; an
   `inet myparcelle-ci-egress` table rejects private, CGNAT, link-local
   (including the metadata endpoint), all CI hosts' public addresses, and
   `dev-01` TCP port 22 (preventing failed-login penalties from locking out the
   host's SSH registrar client). Loopback stays untouched because rootless
   `slirp4netns` already hides host loopback. On WSL (a shared developer PC),
   `myparcelle-ci-wsl.nix` adds stricter controls: chrooted rootless Docker
   (`RootDirectory = engineRoot`, `ProtectProc = "invisible"`, `~io_uring_*`
   seccomp), dm-snapshot copy-on-write ext4 slot images, `skopeo`
   digest-verified offline image archive and warm set, shared token-bucket
   bandwidth limits (`30 Mbit/s` down, `3 Mbit/s` up), atomic `cut_in`/`cut_out`
   kill-switch chains, WireGuard `fwMark = 0xca6c` tunnel exemption, `mirrored`
   inbound guard, pinned-next-hop policy routing, `wsl-ci-core` coredump
   filtering, and live post-apply canary attestation.
7. **Quarantine leases, admission drain, and pull-through mirror.** Dedicated
   CI hosts persist `$STATE_DIRECTORY/lease` before job state can exist, verify
   container/volume absence within 45 s on both pre-start and stop
   (`verifyCleanup`), gate every `Restart=always` cycle with `ExecCondition`
   against both `!lease` and `!drain`, set `restartIfChanged = false`, and
   expose `/etc/myparcelle-ci/drain`
   ([`docs/hosts.md`](../hosts.md#ci-host-admission-drain)). `ci-03` also
   pilots a localhost-only read-only Docker Hub pull-through mirror
   ([`myparcelle-ci-registry-mirror.nix`](../../modules/nixos/myparcelle-ci-registry-mirror.nix)).

### Drift and duplication debt in the current stack

While the dedicated CI host contract is coherent, the repository now carries
two diverging copies of the VPS/host runner logic plus a large shell-based WSL
controller:

- `myparcelle-ci-runners.nix` (`dev-01`) duplicates the `myparcelle-ci` account,
  rootless Docker engine, DinD launch, `mintRunner`, `forgetRunner`,
  `removeJob`, and `prepare` scripts from `myparcelle-ci-host.nix`, yet lacks:
  cleanup verification and quarantine leases, admission drain, `jitconfig`
  delivery over fd 3 with root-side unlink, registrar broker auth, pinned
  `myparcelle-ci-runner` images (it builds a local `Dockerfile` pinning
  `actions-runner:2.338.2`, `compose-bin:v2.40.3`, and `playwright@1.60.0`),
  `nftables` `skuid` egress rules, and `restartIfChanged = false` on
  `myparcelle-ci-prepare` (changing the image/networks stops both active deploy
  and preview slots).
- `myparcelle-ci-host.nix` embeds 324 lines (lines 238–561) of inline Bash
  lifecycle definitions plus `drain.bash` (380 L) and `job-weight.sh` (81 L).
- The 11 companion `myparcelle-ci-wsl-*.sh` files add 4,683 lines of
  Bash (`control.sh` 2,246 L, `slots.sh` 999 L, `auto.sh` 577 L, etc.), and
  `AGENTS.md` already flags `/run/current-system/sw/bin/ci-burst` as existing
  debt rather than precedent.

### Options evaluated

#### Option A: NixOS native `services.github-runners`

Inspected against the pinned `nixpkgs` module
(`nixos/modules/services/continuous-integration/github-runner/{options,service}.nix`):

- **Execution model.** Runs `Runner.Listener run --startuptype service`
  directly on the host (with systemd hardening such as `DynamicUser`,
  `PrivateUsers`, `ProtectSystem = "strict"`). It provides no OCI runner
  image, no per-job Docker-in-Docker sibling engine, no per-slot bridge
  isolation, and no automatic container/volume teardown.
- **Authentication model.** Accepts only a local `tokenFile` or local
  `githubApp.privateKeyFile` on the runner host. It does **not** support
  `generate-jitconfig` (`ACTIONS_RUNNER_INPUT_JITCONFIG`) or remote SSH broker
  registration. In `tokenFile` mode, the root `ExecStartPre` copies the token
  to a mode-`0666` file inside the `0700` state directory so the runner
  process can read it; in `githubApp` mode, the host itself holds the App
  private key and calls `github-runner-remove` in `ExecStopPost`.
- **Lifecycle mismatch.** Uses `Restart = "on-success"` in `ephemeral` mode
  (plus `RestartForceExitStatus = [ 2 ]`), with no durable cleanup lease,
  quarantine gate, admission drain, or dynamic per-job `CPUWeight`.
- **Could light slots (5 and 6) use `services.github-runners`?** At first
  glance slots 5 and 6 lack DinD engines, making them the most plausible
  candidates. In practice, migrating them regresses the design:
  - Slot 6 (`ci-untrusted-light`) executes workflows from arbitrary refs on
    the same host as protected slots 1–5; moving it out of a pinned container
    and dedicated bridge reduces isolation and ties its runtime toolchain to
    NixOS generations instead of `myparcelle-ci-runner`.
  - Both slots would force a local GitHub credential back onto `ci-03`
    (breaking the tokenless registrar goal) and introduce a second lifecycle,
    logging, and drain mechanism on the same host.
  - Where `services.github-runners` *would* fit: a separate, trusted,
    Nix-native runner host with no untrusted PR refs, no container/browser
    image requirement, and an acceptable host-local GitHub App key. That is
    not this fleet today.

#### Option B: Standard autoscalers (`actions-runner-controller`, `runs-on`, `philips-labs`)

- **`actions-runner-controller` (ARC) / Actions Runner Scale Sets.** Requires
  Kubernetes. For a static pool of 3 single-size VPSes (12 vCPU / 32 GiB each),
  2 ops slots on `dev-01`, and 1 WSL2 burst node, running Kubernetes adds an
  entire control plane (API server, etcd, CNI, CSI, cert-manager, ARC
  operator, upgrade cadence, and DinD/Sysbox pod-security configuration) that
  consumes scarce RAM on 32 GiB boxes, introduces a second convergence engine
  outside NixOS/Clan, and provides zero elastic scaling value on fixed
  hardware. Notably, [ADR 0008](0008-fleet-shape-and-substrate.md) already
  records a prior ARC-on-Kubernetes runner platform in the retired server
  repository as unowned operational weight.
- **`runs-on` and `philips-labs/terraform-aws-github-runner`.** Both are
  purpose-built for elastic AWS EC2 ephemeral VMs (VPC, IAM, Launch Templates,
  CloudFormation/Terraform state, webhook queues). Adopting them would replace
  fixed, provider-independent NixOS machines (conflicting with ADR 0008's
  provider-independence boundary) with cloud-vendor lock-in and external IaC
  state solely to manage 22 predictable slots.

#### Option C: Consolidate the custom runner fleet (shared NixOS module + typed Python controller)

Keep the rootless DinD, tokenless registrar, `nftables` `skuid` egress, and
ephemeral JIT security model intact, while removing the accidental complexity
created by copy-pasting Nix modules and growing Bash orchestration scripts:

1. **One shared parameterized NixOS runner-pool module** covering `ci-01..03`
   and `dev-01` (explicit options for slot specs, `engineMemory`, optional
   per-runner limits, `gateCores`, `authMode` for registrar vs legacy token,
   `imageSource` for pinned image vs local Dockerfile, `registryMirror`,
   `runnerTmpfsSize`, `egressPolicy`, and `admissionDrain`).
2. **One small, typed Python 3 runner-slot controller** under
   `libexec/atyrode/` (never on `PATH`, matching `AGENTS.md` and
   [`github-agent-broker.py`](../../modules/nixos/github-agent-broker.py))
   replacing the growing Bash lifecycle glue in `myparcelle-ci-host.nix`,
   `myparcelle-ci-drain.bash`, and `myparcelle-ci-job-weight.sh` with typed
   state transitions, structured logging, explicit timeout/exit handling, and
   fast unit tests. Python 3 matches the existing `github-agent-broker.py` and
   `myparcelle-ci-wsl-autoscale.py` runtime with zero extra build toolchain
   cost on NixOS hosts; static Go stays reserved for
   [`myparcelle-ci-registry-bridge.go`](../../modules/nixos/myparcelle-ci-registry-bridge.go),
   which must execute inside Alpine `docker:dind` without Nix-store paths.
3. **Keep `myparcelle-ci-wsl.nix`'s Windows/WSL-specific hardening decoupled.**
   Its dm-snapshot storage, bandwidth shaping, `cut_in`/`cut_out` kill switch,
   WireGuard `fwMark`, mirrored inbound guard, coredump filter, and live
   attestation exist solely because untrusted CI runs on a shared Windows PC.
   Do not fold those 6,630 lines into the VPS module; share only the slot,
   image, and registrar-client contracts.

## Decision

**Decline** replacing the custom runner stack with NixOS
`services.github-runners`, Kubernetes/ARC, or AWS-specific autoscalers
(`runs-on`, `philips-labs`). Adopting `services.github-runners` on `ci-01..03`
would regress per-job DinD isolation, untrusted-slot sandboxing, and tokenless
registration; adopting Kubernetes/ARC or EC2 autoscalers would add heavy
control-plane overhead or cloud lock-in disproportionate to 3 static VPSes,
`dev-01`, and 1 WSL2 burst node.

**Adopt** incremental consolidation of the existing NixOS-managed runner fleet
around Option C, in order of risk reduction and complexity saved:

1. **Finish Phase 2 registrar rollout** (move `ci-01` and `ci-02` onto
   `myparcelle.ciHost.registrar.enable = true`), then delete
   `tokenMintRunner`, `tokenForgetRunner`, and the `myparcelle-ci-github-token`
   generator from `myparcelle-ci-host.nix` and the token branch from
   `myparcelle-ci-drain.nix`.
2. **Extract a shared parameterized CI-pool NixOS module** used by both
   `ci-01..03` and `dev-01`: eliminate duplicated user/engine/DinD/JIT
   definitions, fix `dev-01`'s `myparcelle-ci-prepare` `restartIfChanged`
   hazard (killing active deploy/preview jobs on image change), add cleanup
   verification and fd-3 JIT delivery on `dev-01`, and align `dev-01` on a
   pinned runner image or brokered auth where appropriate.
3. **Replace the CI host Bash orchestration** (slot reserve/verify/start/stop,
   `drain.bash`, `job-weight.sh`) with a single typed Python 3 helper under
   `libexec/atyrode/`, keeping existing `ci-host-drain`,
   `ci-host-registrar-vm`, `ci-host-runtime`, and `ci-job-weight` checks as
   behavioral regression gates.
4. **Decouple, then trim WSL separately.** Leave `myparcelle-ci-wsl.nix`'s
   isolation primitives separate from the VPS module; migrate
   `myparcelle-ci-wsl-control.sh` (2,246 L) only if maintenance cost warrants
   it, and drop `/run/current-system/sw/bin/ci-burst` from `PATH` when moving
   it under `libexec/atyrode/` (per `AGENTS.md`).
5. **Preserve the explicit non-regression invariants:**
   - Do **not** add per-runner `memory.max` to heavy slots on `ci-01..03`
     without first changing myParcelle's cgroup memory-budget reader.
   - Keep `ciGateCores * heavySlotCount <= 12`, per-slot Docker bridges,
     `restartIfChanged = false`, durable cleanup leases, and `nftables`
     `meta skuid` egress filtering.
   - Do **not** place GitHub credentials back on `ci-03` (or `ci-01`/`ci-02`
     after Phase 2).
6. **Revisit autoscalers only on a concrete trigger:** dedicated CI capacity
   exceeding roughly 6–8 static hosts, multi-organization/multi-tenant runner
   isolation needs, or sustained queue saturation that static VPSes plus the
   WSL2 burst pool cannot absorb.

### Tradeoffs at a glance

| Option | Isolation & tokenless auth | Operational overhead (3 VPS + WSL) | Provider independence | Verdict |
| --- | --- | --- | --- | --- |
| Current custom Bash + NixOS | Strong (DinD, `skuid`, lease, registrar canary) | Medium–high (27 `writeShellApplication` call sites, duplicated `ci-host`/`ci-runners`, 4.7k L WSL Bash) | Yes | Baseline to simplify |
| `services.github-runners` | Regresses (host execution, local token/`githubApp`, no JIT broker) | Low | Yes | Decline for myParcelle CI |
| ARC / Kubernetes | Strong (with Sysbox/DinD pods) | High (K8s control plane on 32 GiB hosts, second convergence engine) | Yes | Decline until scale trigger |
| `runs-on` / `philips-labs` | Strong (ephemeral EC2 VMs) | Medium (Terraform/CFN + IAM + webhooks outside repo) | No (AWS-only) | Decline until cloud burst needed |
| Shared NixOS module + Python controller | Preserved (and brought to `dev-01`) | Low–medium (one module, typed/tested helper, zero new runtime) | Yes | **Recommended** |

## Consequences

- **No security or reliability regression:** rootless DinD sibling containers,
  per-slot bridges, `meta skuid` egress rules, durable cleanup leases,
  `ci-03`'s zero-token registrar model, and the intentional lack of per-runner
  `memory.max` remain intact.
- **Concrete simplification without a flag-day rewrite:** Phase 2 removes the
  dual token/registrar code paths; extracting one shared module removes the
  `ci-host`/`ci-runners` drift and hardens `dev-01`; the Python 3 controller
  replaces fragile Bash parsing/quoting with typed, unit-tested code.
- **Accepted maintenance cost:** this repository continues to own a small
  custom runner orchestration layer (~hundreds of lines of typed Python plus
  shared NixOS module definitions) and its VM/runtime checks, rather than
  delegating to an upstream Kubernetes or EC2 runner operator.
- **Explicit gap noted for `dev-01`:** moving `dev-01` ops slots onto the
  shared module still leaves its deliberate differences (per-runner `1536m`
  limit, `dev-01-ops-build` label, and lack of `nftables` `skuid` egress rules
  on `dev-01`) as explicit module options to be reviewed separately rather than
  changed silently.
- **Index follow-up:** once accepted, update `docs/adr/README.md` (and the
  Decision 10 row of [ADR 0008](0008-fleet-shape-and-substrate.md)) to record
  this decision; those files are intentionally left unchanged by this draft
  ADR.
