# Hosts and capabilities

`fleet/hosts.nix` is the authoritative registry for fixed machine identities.
A host entry contains stable, non-secret facts: its canonical configuration ID,
description, system, platform, activation owner, user, home directory, optional
hostname, selected capabilities, and optional declared Nix trusted-user
boundary.

Decision record: [ADR-0001](adr/0001-capability-based-host-composition.md).

`fleet/bootstrap-profiles.nix` defines account-portable Linux bootstrap profiles.
These contain system, platform, activation, description, and capabilities, but
never a username or home directory. `atyrode` validates the invoking non-root
account and materializes those identity fields locally for Home Manager.
`fleet/hosts.tsv` projects both bootstrap target kinds for `get.sh` before
Nix exists. NixOS and NixOS-WSL identities remain excluded from that Unix
picker, because a machine whose system is owned by this flake is installed and
updated by clan rather than picked by a bootstrap script; the registry check
keeps the projection honest.

Every registered host is a clan machine: `lib/configurations.nix` derives
clan's inventory from the registry, one machine per host with its class
(`darwin` or `nixos`) and the activation and platform as tags, and clan-core
builds its configuration ([ADR 0008](adr/0008-fleet-shape-and-substrate.md),
amended). Adding, renaming, or retiring a host is still a registry edit; clan
learns it from there, and the `host-registry` check asserts that clan names
exactly the registry's hosts. A machine's key and its registration with clan
are in [secrets.md](secrets.md).

Capabilities are declarative Home Manager modules, not imperative `nix
profile` state. Home Manager generations remain activation history and rollback
points; OMP profiles and Codex's `~/.codex` remain harness-specific mutable-state boundaries.

## Upgrade first

Before a targeted change, check the target host with `atyrode context show`
or `atyrode doctor provisioning`. The nixpkgs gap is the difference between
the UTC dates of the running generation's input and the input pinned on
`main`, not the time since activation. Doctor warns when the running input is
more than 30 days behind. A month leaves room to schedule routine updates
without silently combining months of package and service changes with a fix.
If the gap is unknown, check again with GitHub reachable or inspect the two
locks before treating the transition as small.

On a host that far behind, preview the nixpkgs upgrade as its own change.
Use a reviewed revision on `main` that contains the upgrade but not the
targeted change: `atyrode apply HOST --ref REV --preview-json` on the target.
Review the package and service changes, schedule a maintenance window, and
pause any workloads that the preview says need to stop. After the upgrade,
verify the affected services and preview the targeted change separately.
All hosts still use the same lock; do not pin nixpkgs per host to bypass this
review.

Run the diagnostic on each managed host. `atyrode fleet` plans or deploys a
named target; it does not collect fleet inventory. The signed fleet reporter
runs on dev-01 only and does not report other hosts' active locks.

## Current capabilities

- `base`: shell, Git/GitHub, search, direnv/nix-direnv, mise, on-demand lookup,
  diagnostics, and Home Manager itself.
- `development`: cross-repository Nix, shell, and workflow quality tools, not
  project language runtimes.
- `agent-tools`: Codex and OMP, their configuration declarations, and shared personal instructions and skills.
- `desktop`: operator-selected graphical applications.
- `mobile`: Android device tooling.
- `media`: audio/video conversion and inspection.
- `containers`: container clients and inspection tools; the daemon is
  system-owned.
- `security`: network diagnostics and `sops`, the reader of what activation
  decrypted and the crypto behind clan; the Mac additionally carries
  `age-plugin-se`, which holds the operator's daily identity in its Secure
  Enclave, and every clan machine carries the `clan` CLI
  ([secrets.md](secrets.md)). ClamAV is intentionally absent because no
  registered host owns signature updates or a scanning workflow.
- `server`: marks a Linux-only headless composition. The reviewed portable
  server selection combines it with `base` and `agent-tools`.

The same descriptions are one sentence each in `fleet/capabilities.nix`
(checked to cover the capability set exactly), surface in
`atyrode capabilities list` — which marks the resolved host's active
capabilities — and in `atyrode capabilities show`, and export to flake consumers
as `lib.capabilityDescriptions`. Adding a capability to a machine is a registry
edit: extend the host's `capabilities` list, merge, and run `atyrode apply` on
that machine.

Project compilers and runtimes are owned by committed dev shells, `mise.toml`,
and native manifests; `checks/fleet/system-boundary.nix` holds the package
assertions each capability must satisfy.

Each activated Home Manager configuration exposes its target identity in
`$ATYRODE_HOST`, its comma-separated capability set in
`$ATYRODE_CAPABILITIES`, and a non-secret JSON projection at
`~/.config/atyrode/host.json`. Fixed identities are available to flake consumers
as `lib.hostRegistry`; account-portable profiles are in
`lib.bootstrapProfiles`; `lib.targetRegistry` combines both.
`lib.capabilities` lists valid capability names.

A NixOS machine this repository owns keeps its own hardware and network facts
in `fleet/machines/<host>/`: the disk layout disko writes, the boot loader, the
`systemd-networkd` configuration of its uplink, the `nixos-facter` report of
what the machine actually contains, and the address clan deploys to. Those
facts are public here on purpose. An address is not what protects a machine
that answers on the internet, resolves publicly, and is scanned continuously;
key-only SSH, no root login, and a firewall open on the ports it serves are,
and they are public here too. Declared hardware and network configuration
supports rebuilding from this repository and its locked inputs
([source boundary](../AGENTS.md#boundaries)); it is not proof of a timed recovery.
The provider is a different kind of fact and
stays out of every file; `checks/lints/production-facts.nix` enforces both
halves of that rule. `dev-01`, the persistent development VPS, is the
first machine of this shape: `modules/nixos/vps.nix` is its policy — SSH plus
the web ports of exactly the vhosts
`modules/nixos/myparcelle-dev.nix` names (the parcel fronts), with upstreams bound to loopback,
TCP 25565 for the operator's Minecraft test server,
declarative root-owned SSH keys drawn from the reviewed fleet key registry,
passwordless sudo for the operator's account alone (plus the one scoped preview
wrapper for the account below), and rootless Docker — and
clan refuses to deploy it unless the operator names it.

`dev-01` keeps the static `00-uplink` separate from the Clan fleet WireGuard
network. nixos-facter's automatic DHCP is disabled; an assertion admits only
the static uplink and the WireGuard files generated by NixOS. A new `.netdev`
can restart `systemd-networkd`: review `atyrode apply dev-01 --preview-json`
before activation, even when the uplink file itself is unchanged. If the
private route is missing, check `networkctl status fleet` and
`journalctl -u systemd-networkd`.

`dev-01` enables `nix-ld` for Stencil's Tern executable. Tern's SSH setup
still owns the administrator's separate per-user remote service. The
[private Tern workspace](tern-workspace.md) runs as `tern-workspace`.
Its HTTPS and native QUIC frontends share a local daemon socket. Clients
reach them through the workspace's own WireGuard tunnel, not the public
Caddy edge or fleet admin VPN. Desktop clients add the host without SSH setup.
The `wsl` guest runs its own, separate Tern host (`wsl-tern-daemon` and
`wsl-tern-native`, `alex@wsl.fleet:944`) over the fleet WireGuard overlay,
for the Mac only; it needs the operator's own Linux Tern 0.9.30 in WSL. See
[its operating contract](tern-workspace.md#wsl-host-picker).

`dev-01` runs the [fleet reporter](https://github.com/tyrode-dev/fleet-reporter)
([`modules/nixos/fleet-status.nix`](../modules/nixos/fleet-status.nix)): every
60 seconds it reports the `fleet` and `wg-tern` tunnels and their named peers,
the Tern workspace host with session names and client device labels, and only
the two units this repository singles out (`sshd`, protected, and
`tern-workspace-daemon`, the session owner), as a signed snapshot to the
admin's fleet page. Other machine and service facts come from the fleet's
inventory. It signs with the key at `/var/lib/fleet-status/signing-key`
(`dev-01-1` in the admin's `FLEET_INGEST_PUBLIC_KEYS` and
`FLEET_INGEST_SESSION_NAME_KEYS`, the website's `admin/RUNBOOK.md`, step 10).
The reporter adds units, a timer and a tmpfiles rule and restarts nothing that
exists. A missing key is logged as `stage=sign reason=key-missing`, a refused
post as `stage=send reason=rejected` (`journalctl -u fleet-status-send`).

A rebuilt machine has no key: create one, root-only, outside the store and
this repository (`openssl` is not on the machine's PATH; `set -C` refuses to
replace a key that exists):
`openssl=$(nix build --no-link --print-out-paths nixpkgs#openssl.bin)/bin/openssl`, then
`sudo sh -c "umask 077 && set -C && $openssl genpkey -algorithm ed25519 > /var/lib/fleet-status/signing-key"`;
register its public half
(`sudo "$openssl" pkey -in /var/lib/fleet-status/signing-key -pubout -outform DER | tail -c 32 | base64`)
under a new key id.

### Machine metrics

`dev-01`, the CI hosts and `wsl` run
[`modules/nixos/machine-metrics.nix`](../modules/nixos/machine-metrics.nix):
at half past every minute, `machine-metrics.service` posts one signed sample to
the admin's machines page (`https://admin.tyrode.dev/machines`, website
`admin/pages/machines`), which keeps the history and shows when a host last
reported. A sample holds CPU (over the whole minute, from the previous run's
counters in `/var/lib/machine-metrics`), load, memory and swap, real
filesystems, traffic of the machine's own links, the busiest processes grouped
by short name (never a command line), the myParcelle runner units
(`myparcelle-ci-runner-*`, `myparcelle-ci-wsl-slot@*`) and, on `wsl`, the GPU
through WSL's `nvidia-smi`. On `dev-01` it adds counts read from the CI-status
relay's `status.json`; it never calls GitHub.

Each machine signs with its own Clan var `machine-metrics` (private half at
`/run/secrets/vars/machine-metrics/private-key`, public half committed under
`vars/per-machine/<host>/machine-metrics/public-key`), registered in the
admin's `MACHINES_INGEST_PUBLIC_KEYS` as
`<host>-metrics:<host>:1:<public key>`. A failed post loses that minute only
and is logged as `sample not sent: <type> <status>`
(`journalctl -u machine-metrics`); the unit still succeeds, so the page, not
an alert, shows a silent host. `--dry-run` after the configuration path
prints the sample instead of sending it. For a live, on-host view, `btop`
comes with the base profile (`modules/home/profiles/base.nix`).

### State backup on dev-01

[`modules/nixos/dev-01-state-backup.nix`](../modules/nixos/dev-01-state-backup.nix)
backs up, hourly, what a rebuild cannot recreate to a dedicated bucket through
nixpkgs' `services.restic.backups.dev-01-state`: the SSH host key, the Tern
workspace state and native host key, ACME and Caddy state, the fleet-status
signing key, systemd's `credential.secret` with the sealed production dumps it
opens, `sqlite3 .backup` snapshots of the OMP and Mnemopi databases (never the
live files, retaken daily), and the hand-placed credentials: `~/.ssh`, the
Cloudflare Access token, `~/.config/myparcelle`, the myParcelle env files in
`~/.config/atyrode`, the unmanaged user units and their secret drop-ins in
`~/.config/systemd/user`, `~/.posthog/credentials.json` and the CI runner
tokens. Out: tool logins, caches and sessions (the [session
archive](agent-tools.md) covers sessions), and the hosted-dev Keycloak
database, whose realm `hosted-dev-identity.mjs` provisions from the myParcelle
repository. The CI hosts have no state worth a backup: their host keys are
minted again at install, as for any rebuilt machine.

The backup credential cannot delete data, and no key on a fleet machine can
delete the backup. Cellar has no per-key scopes, but it enforces S3 bucket
policies that name another add-on, and an add-on's own key opens every bucket
it owns. So three add-ons are involved: the existing one that holds the session
archive is not touched; a new **owner** add-on owns the bucket, and its key
stays with the operator, offline (a password manager), and never enters clan or
any machine; a new **writer** add-on is the one dev-01 holds. restic's backup
takes and releases a lock, so the writer may delete only under `locks/`; the
bucket is versioned, so that leaves a delete marker, and `DeleteObjectVersion`
stays denied. The jobs never run `forget`, `prune`, `unlock` or `init`.

One-time operator setup, in this order, before the change is merged:

1. Create two Cellar add-ons, the owner and the writer, and note the writer's
   `Real ID` (`clever addon list --format json`, `realId`). It already begins
   with `cellar_`; the policy principal is `arn:aws:iam:::user/<realId>`
   ([Clever's grant-access guide](https://www.clever.cloud/developers/doc/deploy/storage/cellar/#grant-access-to-another-add-on)).
2. With the owner's credentials, create the bucket `tyrode-dev-01-state` with
   versioning (`aws s3api create-bucket`, then `put-bucket-versioning
   --versioning-configuration Status=Enabled`) and apply this policy
   (`put-bucket-policy`), with the writer's `realId`:
   `{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"AWS":"arn:aws:iam:::user/<realId>"},"Action":["s3:ListBucket","s3:GetBucketLocation"],"Resource":"arn:aws:s3:::tyrode-dev-01-state"},{"Effect":"Allow","Principal":{"AWS":"arn:aws:iam:::user/<realId>"},"Action":["s3:GetObject","s3:PutObject"],"Resource":"arn:aws:s3:::tyrode-dev-01-state/*"},{"Effect":"Allow","Principal":{"AWS":"arn:aws:iam:::user/<realId>"},"Action":"s3:DeleteObject","Resource":"arn:aws:s3:::tyrode-dev-01-state/v1/locks/*"}]}`
3. `clan vars generate dev-01`: paste the writer's `clever addon env <writer>
   --format json` when prompted (the password is minted by its own generator,
   so renewing the writer's secret and running `clan vars generate dev-01
   --generator dev-01-state-backup --regenerate` never changes it; a bare
   `--regenerate` would also mint a new password and orphan the repository). Commit
   the encrypted vars on the change's branch; applying dev-01 needs them.
4. After the apply, once on dev-01: `sudo restic-dev-01-state init`.

Operating it: `systemctl list-timers restic-backups-dev-01-state` and
`journalctl -u restic-backups-dev-01-state` show the hourly run, and the
[operator-alerts](#operator-alerts) scan reports a failed backup or check unit. A
weekly `restic-check-dev-01-state` runs `restic check` over a tenth of the pack
data. The repository is never pruned: the set is about 330 MB today, mostly the
sealed dumps, and a new dump adds about its own size because encrypted data does
not deduplicate; databases add about 13 MB a day, so roughly 5 GB a year. If listing `v1/locks/` ever slows, the owner can add a
lifecycle rule there (`NoncurrentVersionExpiration` and
`ExpiredObjectDeleteMarker`) to drop the old lock versions and markers.
Restore drill, quarterly and after any change here, one file into a scratch
directory:

```sh
sudo restic-dev-01-state restore latest --no-lock --target /tmp/restore \
  --include /var/lib/fleet-status/signing-key
sudo cmp /tmp/restore/var/lib/fleet-status/signing-key /var/lib/fleet-status/signing-key
sudo rm -rf /tmp/restore
```

On a rebuilt machine, restore the host key, `credential.secret`, the workspace
directories and the signing key the same way with `--target / --ownership-by-name`
(the workspace and ACME accounts' numeric IDs are not fixed) before the first
apply, with the password from `clan vars get dev-01 dev-01-state-backup-password/password`.
A restored database snapshot is `/var/lib/dev-01-state-backup/sqlite/<name>.db`.

The parcel development edge serves `myparcelle.tyrode.dev` from port 4173
and `auth.myparcelle.tyrode.dev` from port 8082. Caddy owns TLS; the
application checkout owns the development runtime and identity database.
Only the `myparcelle` realm and theme resources are public on the auth host:
Keycloak administration stays on loopback. The application edge adds nothing
but TLS and compression: caching and the admin gate on `/storybook/` are the
application's, exactly as on production, so a reviewer sees on the
development surface what production would show.
Its pull-request previews are `pr-<n>.preview.myparcelle.tyrode.dev`, one
wildcard vhost forwarded whole to the loopback router on port 4300 that
myParcelle's `scripts/preview/` tooling generates as previews come and go
(its `deploy/README.md` § Pull-request previews).
Their certificates are issued on demand. Caddy's
on-demand permission is one global `ask` endpoint, so
[`modules/nixos/caddy-on-demand-ask.nix`](../modules/nixos/caddy-on-demand-ask.nix)
owns it: a loopback dispatcher on 7899 forwards each question to the router
of the zone that owns the name, one label deep, and refuses everything else.
A tier registers its zone there instead of setting `on_demand_tls` itself;
`nix build .#checks.x86_64-linux.caddy-on-demand-ask` exercises the deployed
dispatcher through real Caddy. The extra `preview.` label keeps the wildcard
off `auth.myparcelle.tyrode.dev`, whose managed certificate a covering
wildcard site would suppress.

PID 1 owns the development preview build/runtime templates, the isolated
slice, and a per-generation Unix ingress relay (`systemd-socket-proxyd`).
The receiver (the `myparcelle-dev` account below, through the preview deploy key's
forced command) can start or stop only the fixed units through
`myparcelle-preview-unit`; candidate services run under disposable UIDs.
Its `retire stage INSTANCE` operation removes only that generation, after
all four units are inactive and the stage has no host mounts. A unit left
`failed` by a candidate that exited non-zero counts as stopped: retirement runs
`systemctl reset-failed` for exactly that validated unit, then re-checks that it
is inactive; active, activating or deactivating units still refuse. Candidate
stdio stays `/dev/null`, so the journal never carries candidate-written text.
Start and stop through the wrapper; do not change generation mounts during retirement.
One root-managed IPv4 network namespace serves all preview generations. Its
veth and nftables rules deny unsolicited IP ingress and local/private egress;
the only local exception is TCP port 443 on the public edge for OIDC. No
Caddy site may grant trust based on source address. Preview-to-preview IP
and abstract socket isolation is not a goal. The mount view hides host
pathname sockets and other generations' backend sockets, and the relay
cannot transfer file descriptors between peers.
The VM check is `nix build .#checks.x86_64-linux.myparcelle-preview`; the
deployed receiver's credential-free proof remains required before admitting
normal previews.

Source delivery does not authorize activation: any future activation needs
an independently reviewed service-disruption plan.

[`modules/nixos/myparcelle-dev-account.nix`](../modules/nixos/myparcelle-dev-account.nix)
runs everything of myParcelle's that executes `main` without a human as the
dedicated `myparcelle-dev` account, not as the operator: the follow-main timer
(every minute; a clean `main` is fast-forwarded and the surface rebuilt, capped
at two cores and weight 20 so the surface keeps its share of the twelve), the
development surface itself, the watcher (every five minutes), the preview router
on loopback 4300 and the preview receiver. The account has no sudo apart from
`myparcelle-preview-unit`, is not a Nix trusted user, holds no operator login
(`gh`, `clever`) and cannot read the operator's home or the fleet age key; it
lingers, with its own rootless Docker engine (the development Keycloak and its
database) and its own checkouts `~/myParcelle-preview` and
`~/myparcelle-previews/tooling`. A bad merge or a stolen deploy key reaches this
account's data, never root. Caddy, ports and the vhosts are unchanged (loopback).
The one thing it reads of the operator's is `/var/lib/myparcelle-release-proposal`
(`2750`, the operator's, this account's group): the release proposal's heartbeat,
so the watcher hears when the operator's proposal timer stops.
The units are declared in the module with store paths from this repository, so a
rebuilt host has them (`ConditionUser` keeps every other user manager from
running them, and a unit of the same name in a user's `~/.config/systemd/user`
still wins until it is removed). Each is skipped, not failed, until what it
needs exists: the checkout (the surface, `myparcelle-dev-follow`), the identity
file, the router's Caddyfile. The watcher is the exception: it has no condition,
because a skipped run is neither failed nor reported. Without its checkout or its
`tyrode-notify.env` its run fails, so the account's `systemctl --user --failed`
lists it and operator-alerts reports it.

The account's secrets and state are not declared: they stay in its home at the
paths myParcelle validates (owner-only files and 0700 directories, which its
tooling checks against its own uid, so root-owned copies would be refused):
`~/.config/atyrode/myparcelle-dev.env`, `myparcelle-google.env`,
`myparcelle-dev-cellar.env`, `myparcelle-dev.mode`, `myparcelle-dev-vite/` and
`dev-browser/`; `~/.config/myparcelle/tyrode-notify.env` and
`posthog-application-reader.env`; the drop-ins `openai-key.conf`,
`production-snapshot.conf`, `analytics-reader.conf` and `agent-alex.conf` in
`~/.config/systemd/user/myparcelle-dev.service.d/`; and its GitHub credential,
`~/.config/gh/hosts.yml` (below). The CI-status relay stays with the operator's account (its unit
is declared here too, for the operator only): its state directory is shared with
every agent's `gh` guard and it polls under the operator's `gh` login.
The GitHub credential is one fine-grained token limited to
`tyrode-dev/myParcelle` (Contents, Actions and Metadata: Read), stored by the
operator with `gh auth login --with-token` as the account; the module makes git
ask `gh` for it (an `includeIf` on repositories under the account's home), and
both checkouts use `https://github.com/tyrode-dev/myParcelle.git`. It is not a
deploy key because the GitHub enterprise policy for `tyrode-dev` disables them.
The first clone has no repository yet, so it passes the helper itself:
`git -c credential.https://github.com.helper='!gh auth git-credential' clone …`.
That hand-placed helper line may remain in the account's `~/.gitconfig` from
before the module declared it; after applying, remove it and check with
`sudo -iu myparcelle-dev git -C ~/myParcelle-preview config --show-origin --get-all credential.https://github.com.helper`,
which must show only the store include. The backup holds the account's
`~/.config/gh/hosts.yml`, not its `.gitconfig`.
The token expires: renew it before then with one disposable script the operator
runs in their own terminal, which reads the new token at a hidden prompt and
pipes it on stdin into `gh auth login --with-token` run as the account (no
argv, file or second handover), and checks it by HTTP status alone (a read of
the repository returning 200), never by printing it. An expired token stops
follow, the receiver and the watcher's daily Clever-login check at once. To
mask a service together with its timer (`systemctl --user mask --now`), mask
the timer first, or `reset-failed` it afterwards: a live timer that fires at a
masked service fails, leaving the timer `failed`.
Drive the surface as the account, never by running scripts from its checkout as
the operator: `sudo systemctl --user -M myparcelle-dev@ status myparcelle-dev`,
`sudo journalctl _UID=$(id -u myparcelle-dev) _SYSTEMD_USER_UNIT=myparcelle-dev-follow.service`, or myParcelle's
`bun run dev:hosted:as -- <command>`.

myParcelle's deployment and preview jobs run here:
[`modules/nixos/myparcelle-ci-runners.nix`](../modules/nixos/myparcelle-ci-runners.nix)
declares two ephemeral self-hosted GitHub Actions runners (`dev-01-ops-1-…`
and `dev-01-ops-2-…`) with labels `self-hosted`, `linux`, `x64`, `dev-01`,
and `dev-01-ops`. Only slot 1 also carries `dev-01-ops-build`. Once myParcelle's
`deploy-preview.yml` requests that label for builds, builds cannot occupy both
slots and crowd out stop and deploy jobs.
Both use the `myparcelle-ci` system account and its own rootless Docker engine.
Each job runs in a fresh Docker-in-Docker engine (pulling Docker Hub images
through `mirror.gcr.io`, as on `ci-01`) and runner container pair on the slot's
own Docker bridge. Each pair has the same container limits; the shared account
slice caps the pool at 4 CPUs and 6 GiB. The pair is deleted when the job ends;
each start mints a single-use runner configuration from the same root-only token at
`/var/lib/myparcelle-ci-runners/github-token` (a fine-grained token on that
one repository, Administration: write). Until the file exists the runners
wait and retry. A switch that changes only the slot units restarts neither
slot (`restartIfChanged = false`): a running deploy or preview job finishes,
and each slot picks up the new definition at its next one-job restart. Both
slots `Require` `myparcelle-ci-prepare.service` (the runner image and the slot
networks), which keeps the default restart on change: a switch that changes
it, for example a runner image update, restarts it, and its stop stops both
slots and kills a running deploy or preview. Apply such a change only in a
window with no deploy and no preview. An idle slot that must change at once
can be restarted by hand, but checking that it is idle does not close
admission: previews start on pull-request events and on a daily schedule, and
a deploy can be dispatched at any time, so pick a quiet window that covers
deploys and previews, not just an idle-looking slot.

`ci-01`, `ci-02` and `ci-03` are the dedicated CI hosts, listed in
[`fleet/ci-hosts.nix`](../fleet/ci-hosts.nix): three NixOS machines of one size
like `dev-01` (12 vCPUs, 32 GiB) that serve nothing but myParcelle's CI. Each
listens on SSH alone (no Caddy, no web ports;
`modules/nixos/public-web-edge.nix` and the edge modules are `dev-01`'s) and
carries `base`, `security` and `containers`. Each has its own machine key,
runner registration token, and osquery enrollment credential (registered in
Fleet with `atyrode fleet register-secrets`, which reads the list of CI hosts),
and has its own [operator alerts](#operator-alerts) signing key.
None receives the operator's agent broker, archive, custody, Git
identity or fleet overlay secrets. Each is reached at its public name over SSH.
Every CI host imports [`modules/nixos/myparcelle-ci-host.nix`](../modules/nixos/myparcelle-ci-host.nix),
which declares six ephemeral runners (four engine-backed, two without an
engine; `ci-03` has three engine-backed and five in all) under a local `myparcelle-ci` account with a
rootless Docker engine; only the runner names (`ci-01-<slot>-…`,
`ci-02-<slot>-…`, `ci-03-<slot>-…`) and journal lines differ, and `ci-03` has one heavy slot fewer. The labels name the pool, not a
machine: the heavy slots of every host (1–4; 1–3 on `ci-03`, see
[CI host capacity](#ci-host-capacity)) carry `ci-01`, `ci-01-heavy`,
`ci-01-small`, `ci-shared`, and `ci-01-host`, so every route naming them takes
any host. Slots 1 and 2 also carry
`ci-compare`, as does WSL. Slot 4 (absent on `ci-03`) carries `ci-01-production-image` and has a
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
updates the unit files without restarting a running job (the one exception is the first apply of the
three-heavy-slot change on `ci-03`, which stops a still-active slot 4; see [CI host capacity](#ci-host-capacity)),
and each slot mints its new labels, runner image and limits at its
next one-job restart. Verify the fresh registration and labels in the runner
list of `tyrode-dev/myParcelle`. An idle slot keeps its old registration until
it takes a job; to force turnover, [drain the host](#ci-host-admission-drain),
wait for its running jobs, apply, then end the drain: each slot then starts from
the applied definition. With the drain set a manual start or restart of a slot is
skipped (it exits 0 and the slot stays down), so slots cannot be restarted one
at a time under it.
Each runner gets `GATE_CORES=3` so four concurrent jobs (three on `ci-03`) size their workers for the
12 vCPUs together, not 12 each. Runner containers have no memory limit of their own
(the application under test reads its cgroup limit and refuses heavy work near it);
the account's 29 GiB slice bounds them together.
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
Docker-in-Docker engine on the heavy slots, 1–4 or 1–3 on `ci-03`) on its own Docker network
(`myparcelle-ci-<slot>`), with no writable state that another job can mount.
Traffic between containers on one network would not meet the egress rule
below, so no two slots share one. Jobs use GitHub's ref-scoped cache, not a persistent
browser-build directory on the host. Fresh engines pull through the public
registry mirror, not one shared on this host.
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

### CI host registrar

`myparcelle.ciHost.registrar.enable` (default `false`, set on no host) moves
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
  `ci-reg-<host>` account). The host holds no GitHub runner-registration credential.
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
- A [release-first](#ci-host-release-first-runners) name carries the `-rf-`
  marker. Its labels and eligible slots still come from
  [`myparcelle-ci-slots.nix`](../modules/nixos/myparcelle-ci-slots.nix).
  Keep release-first mode off on a registrar host. Its `list` is deliberately
  caller-only, not the fleet-wide inventory needed to calculate idle coverage
  and surplus. Switching that inventory and the guarded removal protocol to
  organisation runners requires a separate change before combining the two.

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

### CI host release-first runners

A release qualification's jobs ask `[self-hosted, linux, x64, ci-shared]`; every
other route asks a label of the normal slots (`ci-01`, `ci-01-host`,
`ci-01-production-image`, `ci-compare`). A slot that registers with the
**release-first labels** `self-hosted linux x64 ci-shared ci-release-first`
(nothing requests `ci-release-first`; the other labels are the pool's) can take
only those pool jobs, so it is capacity kept for the release rather than for PR work.
The normal slots also carry every label those jobs ask, so with no
release-first runner the same jobs run on the normal pool exactly as before and
cannot deadlock. A slot decides when it mints its next runner, at a job end; no
running job is touched. Design and decisions: tyrode-dev/myParcelle#6224,
option (a).

**Modes**, per host, in [`fleet/ci-release-first.nix`](../fleet/ci-release-first.nix)
(an unlisted host has neither release-first registration nor read access):

| mode | what the slot does at mint |
|---|---|
| `off` | always registers normally; the helper answers without reading anything or creating a file |
| `queued` | registers release-first when queued release-qualification pool jobs outnumber the idle release-first runners |
| `prearm` | also counts the jobs the qualification has not published yet (2×shard width + 1 less those listed, once its `e2e-build` asks the pool); idles slots on purpose, so it needs its own approval |

`assignment` is `parity` by default (the rehearsal's A/B: a qualification is
release-first when the last hex digit of its head SHA is even, and the helper
logs each run's assignment once) or `all`. All hosts start `off`. Only ci-01
can opt into the [release queue reader](secrets.md#release-queue-reader);
`readAccess` provisions its SSH identity independently of the mode.

- **Runner names** carry the mode: `ci-01-2-rf-<epoch>` is release-first,
  `ci-01-2-<epoch>` normal, so the jobs API alone shows which runner took a job.
  `ciSlot` in myParcelle still parses both.
- **Cap**: slots 1-3 may switch, at most the host's heavy slots minus one
  (derived from the module's own slot list), so each host keeps a normal slot. Slot
  4 (the production-image build), the light slots and `ci-compare` never switch. While a
  qualification's `ci-01-host` jobs wait, no pre-arm and at most one release-first
  slot per host.
- **Decision** (`/etc/myparcelle-ci/release-signal`, root, run by each slot's mint
  step after the drain and lease gates): the runs list, the jobs of at most two
  qualifying runs and the runner list, cached 30 s under one lock with ETags (a 304
  is free). A run qualifies only on `release-check/<its own head sha>`, `check.yml`,
  the suite title and its assignment. Coverage includes idle release-first
  runners (even offline) plus local mints newer than the cache. With more
  than two qualifying runs assigned on, the helper rejects the refresh:
  partial demand cannot justify removing an idle runner. A failed refresh,
  signal at least 90 s old, spent budget or failed timer arm means normal
  registration.
- **Surplus**: each release-first runner has a transient timer, armed before the
  mint, that re-checks every 30 s through the same refresh. A runner is removed
  (the drain's removal protocol: busy read, log check, delete, log check again;
  the slot then registers normally) only when its rank by runner id among the idle
  release-first runners is at least the queued demand plus the full pre-arm term
  (`H`, the waiting host-bound jobs, never makes a runner surplus). No signal for five
  minutes counts as surplus; a lagging refresh does not. It skips while the drain
  is on or running, and stops at the first Worker line. A job that reaches a runner
  as GitHub removes it is counted (`removal-race`) and the runner left to finish.
- **Calls**: `dev-01` uses a dedicated read-only GitHub App to list queued
  and in-progress workflow dispatches and read the latest jobs of at most
  two qualifying runs. It limits the caller to 400 requests an hour.
  The host's existing runner credential reads the repository runner list
  and handles the removal protocol's single-runner read and delete. Neither
  path fetches GitHub logs or artifacts. A refresh starts no more than five
  list reads, each bounded to ten seconds. Target at most 360 quota-charged
  calls per hour; abort at 600 for ci-01. Stop at 1,000 remaining on
  either quota. An unchanged list (304) reuses the cached body without a
  quota charge, but still counts against the reader's 400 requests. With
  two qualifying runs on every refresh the reader can reach that limit
  first. New mints then use normal labels.
  The helper shares the budget across all timers and mints. It charges
  each surplus check's busy read, delete and any read after refusal before
  sending it. Each response can stop the next call. Missing or unusable
  headers keep the debit against the last known reset window, not a fresh
  allowance. Without a known reset, the first runner request must establish
  the quota. If it cannot, the signal waits one full hour from that attempt
  before trying again, even for emergency cleanup. The independent
  admission drain does not use this budget.
- **Emergency flag**: `touch /var/lib/myparcelle-ci-release-first/off` as root.
  New mints immediately use normal labels. Timers normally retire idle
  release-first runners within about 30 s; a busy runner keeps its job.
  Emergency and five-minute stale cleanup need no reader quota, but neither
  may exceed the host budget or spend the runner reserve. If blocked,
  cleanup waits for allowance to return and for a confirmed idle runner.
  Remove the flag to resume.
- **Commands**: `/etc/myparcelle-ci/release-signal status` shows the mode, the flag,
  the last signal, the charged calls by source and the event counts (`surplus-removed`,
  `removal-race`, ...). Journal lines: `myparcelle-ci-release-signal` (decisions,
  assignments, one line per change of a fallback reason) and
  `myparcelle-ci-release-first` (the timers).
- **Abort without host access**: set `CI_RELEASE_RUNNERS_FORCE=ci-01` in myParcelle's
  repository variables (CICD or RELEASE may). The next qualification's jobs then ask
  `ci-01`, nothing fits the release-first labels and the pre-arm route check fails;
  it costs the PC route for that release. Rollback: set the flag now, revert later.
  CICD runs the rehearsal and owns the emergency flag.

`CI_PC_PR_WORK` stays unset while phase 1 is deployed on any host, even in mode
`off`: the PR
browser shards it routes to the pool would fit the release-first labels
(myParcelle's route test marks it the known exception). Hotfix and `ci-01`-forced
runs get no head start in phase 1.

**Rehearsal (ci-01 only; hosts share one queue, so A/B is by head-SHA parity
inside one host).** Each step is its own reviewed change and apply:

1. Preconditions: myParcelle's route test merged, `CI_PC_PR_WORK` unset,
   no `check.yml` change. After separate provisioning approval, verify the
   [reader](secrets.md#release-queue-reader) on `dev-01` before a drained
   ci-01 apply with `readAccess` on, repository-level runners and mode `off`.
   Check the job account cannot reach `dev-01` on port 22 and one turnover per
   slot gives identical names and labels. Do not enable the registrar to do this.
2. Set ci-01 `queued` until at least three qualifications on each side of the
   parity have finished. Idle p95 under 60 s.
3. Drills: cancel a qualification while release-first runners idle; interrupt
   the reader and verify normal registration; `drain on` / `off` with an idle
   release-first runner; stop the refresh.
4. Only after separate approval, set ci-01 `prearm` until at least three
   on and three off qualifications have finished.

Measure from the jobs API (`rf` names): the waits of `e2e-build`, the shards,
`engines` and the `ci-01-host` jobs, qualification wall time, PR p50/p90 queue
inside the windows (on against off runs), idle minutes per `rf` mint, the share of
each window with waiting host-bound jobs and the slots actually switched,
runner-lost failures and the helper's calls by quota source.

**Abort** (flag on the host or `CI_RELEASE_RUNNERS_FORCE=ci-01`): any non-release
job on an `rf` runner; any runner-lost release job; own-host job p90 wait above
off + 3 minutes or median wall time above off + 5 over two pairs (a pair is two
consecutive qualifications, one on and one off); PR p90 in the windows above off + 5
minutes; exhausted reader or helper budget; a mint delayed more than 30 s;
a drain or lease regression.

**Pass for ci-02 and ci-03 (safety only)**: every qualification of steps 2 and 4
and the four drills without an abort condition, zero leaks, zero removal races,
budget held. Afterwards, weekly: `rf` runners running non-release jobs = 0. Benefit
is judged after the rollout against the operator's target: release-shard queue
wait p90 under 5 minutes.

`ci-release-signal` exercises the helper's decisions, parity, caps, cache,
budget, fail-open behavior, surplus ranking, drain, log and removal-race
checks with synthetic inputs. `github-release-read` checks the broker's
identity, narrow permissions and read-only routes; `github-release-read-vm`
exercises the SSH boundary. These checks do not prove live GitHub assignment
or removal timing, host reachability or App installation. Wider use still
needs separate review of the caller identities, shared quota (1,200 charged
calls per hour if all three hosts share an owner) and runner inventory,
in addition to the rehearsal criteria.

### CI host capacity

Heavy (engine-backed) slots per host: `ci-01` four, `ci-02` four, `ci-03`
three. The count is `ciHeavySlots` on the host's entry in
[`fleet/hosts.nix`](../fleet/hosts.nix) (default four, one to four), read by
[`modules/nixos/myparcelle-ci-host.nix`](../modules/nixos/myparcelle-ci-host.nix);
a lower count drops the highest-numbered heavy slots, so the slots that
remain keep their number, network (`myparcelle-ci-<slot>`), lease and state
directory (`/var/lib/myparcelle-ci-slot-<slot>`) and runner names. The two
light slots (5, 6) are unchanged. `ci-03` therefore runs slots 1, 2, 3, 5 and
6, and slot 4 is the one it drops: slot 4 is the only slot with the
`ci-01-production-image` label and the 6 GiB engine, so dropping it removes
the largest memory limit (about 18.9 GiB of declared limits remain, against
about 28.2 GiB with four slots). Dropping a lower slot would leave a gap in
the numbering for no benefit, and would keep the 6 GiB slot.

What stays served, fleet-wide (pinned by `ci-host-slot-capacity`):

- `ci-01`, `ci-01-heavy`, `ci-01-small`, `ci-shared`, `ci-01-host`: eleven
  slots instead of twelve, three on `ci-03`.
- `ci-compare`: unchanged, slots 1 and 2 of every host (six slots, plus WSL).
- `ci-01-production-image`: slot 4 of `ci-01` and of `ci-02`, two slots
  instead of three. `ci-03` can no longer build a release image; either of
  the other hosts still can.
- `ci-01-light` and `ci-untrusted-light`: slots 5 and 6, unchanged.
- `GATE_CORES` stays 3, so `ci-03`'s three jobs budget 9 of its 12 vCPUs.

**Prerequisites.** Apply `ci-03` only when both of these hold:

- the myParcelle change that stops assuming four heavy slots per host
  (tyrode-dev/myParcelle#6271) has
  landed at the same time (its health check, runner planner and CI host
  contract and delivery docs count slots per host); applying this change alone
  leaves myParcelle expecting a slot 4 on `ci-03` that no longer exists;
- atyrode/dotfiles#1187 (the drain) is merged (b802fe6b), and `ci-03` already
  runs a generation that includes it: `/etc/myparcelle-ci/drain` exists only
  there. Apply `ci-03` from a revision with the drain but without this change
  first, then drain and apply this change.

**Applying the reduction (slot 4 teardown).** Drain `ci-03` first with the
[admission drain](#ci-host-admission-drain): `/etc/myparcelle-ci/drain on`,
then `wait`; `status` must show slot 4 as `inactive-by-drain` (or `inactive`).
After `wait` returns, every slot is already inactive: the drain stopped slot 4
and, when it stopped, the unit's own `ExecStopPost` ran. It removed the slot's
runner and engine containers and its volumes (`myparcelle-ci-runner-4*`) and
verified they were gone, deleted `/var/lib/myparcelle-ci-slot-4/lease`, and
deleted the slot's just-minted GitHub registration if it never ran a job (one
that ran its job is already gone; the drain also deleted each idle registration
at GitHub).
Then `atyrode apply ci-03`, then `drain off`. The switch stops nothing for
slot 4: NixOS stops a unit the new generation no longer has only if it is
active or activating, and slot 4 is not. `drain off` starts the slots the
drain left inactive; slot 4 no longer exists, so it is not among them.

If the host was not drained, or `wait` timed out, slot 4 may still be active
at the switch. The switch then stops `myparcelle-ci-runner-4` because the new
generation has no such unit, even though `restartIfChanged = false` spares the
units that remain. A job running there is killed after the 90 s stop timeout,
and the same `ExecStopPost` cleanup then runs. Do not apply that way while
slot 4 holds a job you care about.

Either way the apply leaves behind the now empty
`/var/lib/myparcelle-ci-slot-4/` and the Docker network `myparcelle-ci-4` in
the CI account's engine; neither is used again, and an administrator may
remove them (`rmdir /var/lib/myparcelle-ci-slot-4`, and `docker network rm
myparcelle-ci-4` as the CI account). If cleanup verification failed, the
lease is still there and the journal has the critical `quarantined` line:
inspect before removing the directory. Afterwards the runner list of
`tyrode-dev/myParcelle` must show no online `ci-03-4-…` runner and
`systemctl list-units 'myparcelle-ci-runner-*'` on `ci-03` must list 1, 2, 3,
5 and 6. Not yet rehearsed on a host: the drained path and the fallback stop
are inferred from the drain's design (#1187), the switch's behaviour and the
unit's source.

**Rollback.** Set `ciHeavySlots` back to four (delete the line from the
`ci-03` entry of `fleet/hosts.nix`), set `ci-03 = 4` in
`checks/fleet/ci-host-slot-capacity.nix`, and `atyrode apply ci-03`. Nothing
is stopped: slots 1, 2, 3, 5 and 6 have the same unit text, and slot 4 is
created and started like a new slot, with a fresh state directory and lease,
and registers `ci-03-4-…` with `ci-01-production-image`. No drain is needed.

### Memory pressure on dev-01

[`modules/nixos/dev-memory.nix`](../modules/nixos/dev-memory.nix) gives dev-01
compressed swap in RAM (zram, zstd, 8 GiB uncompressed, which is 25% of its
RAM) plus the four `vm.*` values commonly used with it; each carries its reason
in the module. Idle harness heaps compress instead of pinning RAM, so a burst is
absorbed as slower work rather than a stopped process. Activation needs no
reboot; changing the size or algorithm later does. `zramctl` shows the real
compression ratio.

dev-01 runs one host-wide guard: the standard NixOS `services.earlyoom`
system service (a dynamic user holding `CAP_KILL` and `CAP_IPC_LOCK`, so it can
stop any non-root owner's process, including `nixbld` builders and CI
containers; uid-0 processes are skipped with `--ignore-root-user`; no
notifications). It acts only while available memory is under 15% **and** swap
is more than 80% used, and then stops the largest recreatable worker (`node`,
`bun`, `chromium`, the `nix` client, QEMU guests), whoever owns it. Never
chosen: `omp`, `tern`, `ovnfs` (the checkout daemon: stopping it takes every agent's workspace at once), `tmux`, `sshd`, `sshd-session`, `zsh`, systemd and its
helpers, the D-Bus daemons, the container engines (`dockerd`, `containerd`,
`rootlesskit`, `slirp4netns`), `caddy` and `nsncd`. The `bash` shells used by
Tern workspaces are eligible, but their small resident size makes them
unlikely victims under `--sort-by-rss`. See
[`modules/shared/earlyoom-policy.nix`](../modules/shared/earlyoom-policy.nix).
On a host without swap the second condition is always true and the guard ends
work on every transient dip, which is why dev-01 has swap.

wsl and portable profiles keep the per-user `atyrode-earlyoom` service of the
OMP contract with exactly its arguments from before this change
(score-based selection with `--avoid`, no size ordering): unprivileged, it can
only stop its own user's processes, and size ordering would rank other users'
larger processes first and be refused. dev-01 turns that service off so there is
a single guard. Whether wsl, which also runs build users and CI containers,
needs the system service is open until its refused-kill count is read from
`atyrode doctor provisioning` there.

Not covered by either guard: the kernel's own OOM killer, which acts only when an
allocation fails, ranks the harness first (largest `oom_score`), and no
conventional unprivileged mechanism lowers it (only root can lower
`oom_score_adj`; the Tern workspace daemon is a session-owning protected unit,
so changing it is a protected-unit change in the disruption preview).

**`error: interrupted by the user` from `nix build`, a browser that closed, or
a type-check or test run that vanished usually means the guard stopped it, not
that the code or the tool failed.** Confirm with
`journalctl -u earlyoom.service --since '1 hour ago'` (`--user -u
atyrode-earlyoom.service` on wsl); the
`sending SIGTERM to process` lines name the victim; the logged `VmRSS` of a
preferred worker includes the 3 GiB preference bias (a 1 GiB `node` logs as 4 GiB).
`atyrode doctor provisioning` counts the stops that succeeded over the last
24 hours (`process N exited after` lines; the `sending SIGTERM` line is only an
attempt, and kills the kernel refuses for other users' processes are counted
apart as failed attempts), reports `memory-guard: degraded` above 10 stops, and
shows the swap size and use.

Rollback is one change: `zramSwap.enable = false` in `dev-memory.nix`, which
also drops the sysctl values from the configuration. Neither takes effect live:
the device stays until the next reboot or
`systemctl stop systemd-zram-setup@zram0`, and the kernel keeps its values until
reboot or `sysctl -w vm.swappiness=60 vm.page-cluster=3
vm.watermark_boost_factor=15000 vm.watermark_scale_factor=10`. Disabling zram
alone also returns the guard to acting on the memory floor alone; set
`services.earlyoom.enable = false` (and the per-user guard's `earlyoom.enable`
back to its default) to return to the previous arrangement.

`wsl` is a deliberate local-workstation exception: this flake exports its
complete `nixosConfigurations` entry and owns that WSL guest, while native
Windows packages and state retain their separate WinGet/application boundary.
The guest has no remote deployment target. Its SSH admits two keys, both only
from `dev-01`'s overlay address: the forced-command
[CI toggle](system-boundary.md#windows-and-nixos-wsl) and, for agents,
[a login as `alex`](#wsl-agent-access).
See [local convergence](day-to-day.md#converging-a-machine).

## Endpoint inventory

Stock `osqueryd` runs as a systemd service on `dev-01`, `ci-01`, `ci-02`, `ci-03`, and `wsl`,
as `org.nixos.osqueryd` under launchd on `macbook`, and as the `osqueryd`
LocalSystem service installed by WinGet on native Windows. The Mac's Homebrew
cask provides `/opt/osquery/lib/osquery.app/Contents/MacOS/osqueryd` and an
example launch plist. Do not run `osqueryctl start` or load that plist. Grant
the `osquery.app` bundle Full Disk Access in System Settings only if a required
inventory table cannot see macOS-protected data without it.

The agents use TLS for Fleet enrollment, configuration, logging, and live
queries. Each daemon identifies itself by its hardware UUID, which survives
database resets and in-place rebuilds; WSL2 has no usable one and stores a
random identifier, so it does not collide with the Windows host. No
Orbit/fleetd, agent auto-updates, extensions, carving (including the SQL
function), Fleet scripts, MDM, software deployment, or usage analytics are
used. The disabled tables include HTTP clients, file carving and YARA, cloud
metadata and active Wi-Fi scans, file hashing, plist and Augeas parsers,
Docker containers, their environments (which carry CI secrets) and processes
(command lines), process environments, shell history, PowerShell script events
and the Windows event log (script and command content). The `file` table stays enabled because Fleet's software
inventory depends on it; it returns path metadata, never file contents. This
limits the query surface; inventory and query results can still contain
sensitive host data.

The NixOS module's `osqueryi` on PATH uses the Fleet flagfile and tries to
enroll, so it is not for ad-hoc local queries. For those, run the plain shell
from the package: `nix shell nixpkgs#osquery -c osqueryi --disable_database`
on Linux, or `/opt/osquery/lib/osquery.app/Contents/MacOS/osqueryd -S` on the
Mac. Fleet-wide questions go through `fleetctl` on `dev-01`.

`atyrode doctor provisioning` reports the daemon and runtime secret on the
Unix hosts. `atyrode windows plan` reports the native service and Windows
secret prerequisite separately. Neither proves that Fleet accepted enrollment.
Use a least-privilege account with the live-query permission when running
reports. On `dev-01`, set `FLEET_URL` to the HTTPS URL whose hostname is
declared in [`fleet/osquery.nix`](../fleet/osquery.nix), then run:

```sh
fleetctl config set --address "$FLEET_URL"
fleetctl login
fleetctl get hosts
fleetctl report --hosts dev-01 --exit --timeout 60s --query 'SELECT version, platform FROM os_version'
```

Enrollment is separate from operator API credentials; see
[osquery enrollment](secrets.md#osquery-enrollment). Every enrollment secret
the checkout declares is registered on the server with
`atyrode fleet register-secrets --repo PATH`, and `dev-01`'s
[operator alerts](#operator-alerts) report `dev-01` or a CI host that Fleet
does not list.

## Operator alerts

`dev-01` and the CI hosts each run `operator-alerts.timer` (3 minutes after boot,
then 5 minutes after each run). There is no daemon: the oneshot
`operator-alerts.service`
([`modules/nixos/operator-alerts.nix`](../modules/nixos/operator-alerts.nix),
logic in [`operator-alerts.py`](../modules/nixos/operator-alerts.py)) scans
the machine and sends the operator its changes through the admin's notification
ingest (`https://admin.tyrode.dev/api/notify/ingest`, payload schema 2, signed with
the machine's own key) when something changed. The admin draws one Discord card per
failing check: the card is edited in place by a reminder and closed (green) when
the check recovers, and a critical one rings; everything else arrives quietly. A check alerts after **two
consecutive failures** (about ten minutes), is repeated once a day while it
stays failed, and sends `recovered` when it passes. A failed unit that only
drops out of `systemctl --failed` (a reload, re-exec or `reset-failed` during
`atyrode apply` clears the failed state without running the unit) is not a pass:
it recovers once the journal records an actual start of it (a finished start job
with an invocation id whose text is a start's, `Finished …`, `Started …`, `Mounted …`,
`Listening on …` and so on; a start skipped
for an unmet `Condition*=` or a failed `ExecCondition=` does not count, even
when it carries the invocation id of the unit's last run) after the moment the failed list
last showed it failing, or once its unit file or its account is gone. Until then
it stays open and is reminded daily. An alert kept from before this was recorded
needs a start after the first scan that upgraded it, listed or not. The proofs
share a 45 second budget per scan, least recently checked first (a check cut short
by the budget after another ran earlier in the scan goes first next scan; the
first check of a scan, which overran on its own, does not); units left over stay open until a later scan. A user unit whose manager is not running stays as
it was, unless the name service says its account does not exist (a failed lookup
is not that). A failing check whose
failure detail changes (for example a new `reason`) is sent again once the new
detail holds for two consecutive runs, with a `Previously:` line naming the
last one sent; this restarts the daily reminder. One scan sends one request of at most twenty changes,
at most six requests per rolling hour; a change that could not be delivered
(the admin down, a refused signature) stays pending and goes out on a later run.
Each change also keeps its plain text form (below), which is what the scan logs
and what a schema 1 admin shows.

Each change is one alert card (its text form, shown here, is a title and up to three
lines). Failed units and unreachable peers or endpoints are `critical`; the WSL CI
checks and Fleet enrolment are `warning`. A card carries the host, the check, how long
it has been failing, the detail and, for units, the command to run on that host
(`journalctl …`, read-only):

```text
🔴 **dev-01** · `alert-probe.service` failed
System unit
Check: `journalctl -u 'alert-probe.service' -n 50`

🔴 **dev-01** · Fleet unreachable (HTTP 502)
Failing for 12 min

🔴 **dev-01** · PortalHub collector: collector silent
Failing for 12 min

🔴 **dev-01** · PortalHub storage: database at 4.1 of 5 GB
Failing for 12 min

🟢 **dev-01** · `alert-probe.service` recovered
Was failing for 3 min
```

User units say `User unit (<name>)` and read that user's journal with `journalctl _UID=$(id -u <name>) _SYSTEMD_USER_UNIT='<unit>'`; the other
checks have no journal line. Reminders add how long it has been failing. A
message is cut at 1900 characters with "…and N more"; the changes left out stay
pending and go out on a later scan (the next one unless the hourly cap is reached).

It checks:

- failed units of the system manager and of every running user manager
  (`systemctl --failed`, including backup units), except `operator-alerts`
  itself;
- on `dev-01` only, so an outage is one message: Fleet's `/healthz` (host read
  from [`fleet/osquery.nix`](../fleet/osquery.nix)), `https://admin.tyrode.dev/`,
  the PortalHub collector, `https://portalhub.tyrode.dev/healthz/collector`,
  and PortalHub storage, `https://portalhub.tyrode.dev/healthz/storage`, each
  healthy on a 2xx or 3xx answer. The two PortalHub endpoints answer 503 with
  a JSON `reason` (`collector silent`, `off the island`,
  `database at 4.1 of 5 GB`); the alert shows that reason instead of
  `unreachable (HTTP 503)`. Only a body of at most 4 KiB is parsed, and only a
  `reason` of 1 to 60 characters from letters, digits, space and `,.'-` is
  used; otherwise the alert falls back to the status. Nothing else from the
  body reaches a message or the log. A reason that changes while the check
  keeps failing (including a lost reason) is a changed detail, sent as above,
  and recovery reads, for example, `PortalHub storage recovered`;
- the other machines: `dev-01` connects to every CI host's sshd and each CI
  host to `dev-01`'s, on
  `<host>.<domain>:22`, and expects the `SSH-` greeting. No login, no credential
  and no new listener. A machine that is down is reported by the survivor, and
  while `dev-01` is down nobody probes the public endpoints.
- on `dev-01` only, an isolation receipt that blocked a WSL CI pool start
  or restore. The scan makes the existing pinned SSH `status` call as the
  owner of the existing toggle key; it does not request `on`, `off` or
  attestation and is independent of the autoscaler timer. This alert sends
  once per open incident, without the daily reminder. See
  [WSL CI apply and attestation](#wsl-ci-apply-and-attest).
- on `dev-01` only, an hour of confirmed status-only operation while the PC
  pool is on and not held. A single warning stays open until a fresh signed
  heartbeat confirms that the controller is armed again. Missing reports
  never count as recovery. See [controller consent and planned
  pauses](system-boundary.md#windows-and-nixos-wsl).
- on `dev-01` only, CI work the PC can take that has waited five minutes
  with no PC runner online, from the autoscaler's
  `~/.local/state/myparcelle-wsl-autoscale/pending.json`. One message per
  outage says what to do (wake the PC and open the `atyrode-nixos` terminal,
  or run `ci-burst status` at the WSL console). Nothing is sent while it
  lasts or when it ends. When the autoscaler logged more than 14
  `PC wait outage` lines in the last seven days, outages are not sent one
  by one: a single line on Monday gives the count.
- on `dev-01` only, that `dev-01` and every CI host (by `<host>.<domain>`)
  are enrolled in Fleet: `fleetctl get hosts --json` runs as the operator
  account, whose `~/.fleet/config` is Fleet's read-only `agents` login, and
  only host names are compared. A missing host reads
  `ci-02 is not enrolled in Fleet; register its enrollment secret` with
  `atyrode fleet register-secrets --repo PATH` as the remedy. A listing that
  fails (expired login, Fleet down) is its own `Cannot list Fleet hosts`
  alert and neither raises nor clears a host's.

State is `/var/lib/operator-alerts/state.json` (root, mode 0700): per check a
failure count, the current failure (for example `HTTP 503: collector silent`),
whether an alert is open and when it was last sent. Read it with
`sudo cat`, and the last run with `journalctl -u operator-alerts`. A send that
fails leaves the unit failed for that run and logs only the error class and
HTTP status, never the key or the message body. A refused signature says so
(the host's key is not registered on the admin, or its clock is off).

Each machine signs with its own generated clan var, `operator-alerts/private-key`,
placed root-only (mode 0400) and handed to the unit as a systemd credential. The CI hosts
run pull-request code and are otherwise secret-poor; this key can send notifications
as that host and nothing else, and is revoked by removing its entry from the admin.
It replaces the shared Discord bot token, which could also read the operator's messages.
One-time operator steps are in [secrets](secrets.md#operator-alerts).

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
the [operator alert](#operator-alerts) to Discord after two scans see the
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

## Adding a target

For a fixed machine identity:

1. Add one canonical entry to `fleet/hosts.nix`.
2. Declare a supported `system`, matching `platform`, supported `activation`
   owner, non-empty `username`, absolute `homeDirectory`, a non-empty one-line
   `description`, and at least one valid capability. A `nixos-wsl` host also
   requires a stable hostname. A `nixos` host must declare a unique, non-empty
   `nixTrustedUsers` list containing `root`, and its hardware and network facts
   go in `fleet/machines/<host>/`.
3. A CI host also joins [`fleet/ci-hosts.nix`](../fleet/ci-hosts.nix). Generate
   its `fleet-osquery-<host>` var ([osquery enrollment](secrets.md#osquery-enrollment)),
   and once it is published run `atyrode fleet register-secrets --repo PATH`
   in your own terminal; `dev-01`'s operator alerts report the host until
   Fleet lists it.

For a portable Linux bootstrap profile:

1. Add an architecture-specific entry to `fleet/bootstrap-profiles.nix`.
2. Declare Linux, Home Manager activation, a description, and capabilities.
   Do not declare account or machine identity.

Then add or reuse capability modules under `modules/home/profiles/`; do not put
target-specific packages in either registry. Regenerate `fleet/hosts.tsv`
for bootstrap-eligible entries, then run
`nix flake check --all-systems --no-build --show-trace`. The aggregate checks
evaluate fixed targets and instantiate every portable profile for multiple
account identities.

Registry evaluation refuses unsupported systems or activation owners, platform
mismatches, invalid fixed identities, account fields on runtime profiles,
missing WSL hostnames, invalid NixOS trust boundaries, missing base
capabilities, server/desktop or server/development conflicts, non-Linux server
selections, and duplicate or unknown capabilities. Every repository-owned
target requires a non-empty description.

## Installing a NixOS machine

Installing writes the machine's disk, so it needs the operator's permission for
that machine and the merged registry entry. Nothing in the repository wraps it;
the procedure is clan's, with one addition for the SSH host key:

1. Verify the machine's current host key out of band (the provider's console).
2. `clan vars generate <host>` on an operator device, committed and merged.
   `nixos-facter` run on the booted RAM installer produces
   `fleet/machines/<host>/facter.json` (a provider name in its SMBIOS fields is
   redacted by hand: [the source boundary](../AGENTS.md#boundaries)).
3. Generate the host key in RAM only: `install -d -m 700 /dev/shm/hostkey`,
   `ssh-keygen -t ed25519 -N '' -f /dev/shm/hostkey/ssh_host_ed25519_key`.
   Record its public fingerprint where the install is reviewed.
4. `clan machines install <host> --target-host root@<address> --host-key-check
   strict --phases kexec,disko,install`: clan places the machine's age key. The
   target stays in the installer with the new root mounted at `/mnt`.
5. Copy the private half to `/mnt/etc/ssh/ssh_host_ed25519_key` (mode 0600)
   and the public half beside it over the pinned connection, then run the
   `reboot` phase.
6. Shred the `/dev/shm` copy, pin the fingerprint, and from here connect as
   the registry's account: `vps.nix` closes root login.

## Renaming or retiring a host

Host IDs are canonical and have no aliases. A rename is a clean cutover: update
active-configuration state and automation, then replace the registry key. Do
not leave the former name as a forwarding configuration.

On the first apply after a fixed host's ID or hostname changes, name the new
host explicitly: `atyrode apply <new-host>`. A generated `host.json` that still
names the removed ID is ignored during automatic detection. An explicit target
may replace an unregistered former hostname, and the apply prints the hostname
the switch will install; it still refuses when the current hostname belongs to
a different registered machine.

For retirement, first remove callers and machine state that select the host,
then remove its canonical registry entry. Never reuse an old host ID for a
different machine or security boundary. Mutable sessions, credentials, trust
state, and secrets are not registry data and require their own retirement
procedure.
