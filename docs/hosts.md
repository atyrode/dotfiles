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

The same descriptions are one sentence each in `fleet/capabilities.nix`
(checked to cover the capability set in `modules/home/profiles/default.nix`
exactly), surface in `atyrode capabilities list` — which marks the resolved
host's active capabilities — and in `atyrode capabilities show`, and are
exposed internally as `capabilityDescriptions` in `lib/targets.nix`. Adding a
capability to a machine is a registry edit: extend the host's `capabilities`
list, merge, and run `atyrode apply` on that machine.

Project compilers and runtimes are owned by committed dev shells, `mise.toml`,
and native manifests; `checks/fleet/system-boundary.nix` holds the package
assertions each capability must satisfy.

Each activated Home Manager configuration exposes its target identity in
`$ATYRODE_HOST`, its comma-separated capability set in
`$ATYRODE_CAPABILITIES`, and a non-secret JSON projection at
`~/.config/atyrode/host.json`. `flake.nix` exports only
`lib.mkPortableHomeConfiguration` for external flake consumers (the portable
profile adapter); the normalized registries and capability list live internally
in `lib/targets.nix` (`publicHosts`, `publicBootstrapProfiles`, `publicTargets`,
and `knownCapabilities`).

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

### Private SSH

`privateSsh` on `dev-01`'s entry in [`fleet/hosts.nix`](../fleet/hosts.nix) is
`false`: SSH answers on every network, and nothing below exists on the machine.
Set to `true`, it does two things and still closes nothing:

- deployments and the OMP auth broker's tunnels reach the host as
  `dev-01.fleet`, so apply every operator machine too;
- [`modules/nixos/ssh-private.nix`](../modules/nixos/ssh-private.nix) installs
  the switch.

```sh
sudo systemctl start ssh-private-try    # close; opens again by itself after ten minutes
sudo systemctl start ssh-private-keep   # confirm: needs a new login over the private network since the trial began
sudo systemctl start ssh-private-open   # open again, at once
journalctl -u 'ssh-private*' -o cat     # what they saw
```

- Closed, port 22 answers the fleet overlay, the machine itself (preview
  deployments connect from here) and the addresses of the hosts in
  [`fleet/ci-hosts.nix`](../fleet/ci-hosts.nix), which are not on the overlay.
  Established connections stay up. Web and WireGuard ports do not change.
- A reboot ends a trial; a confirmed state survives it. Setting `privateSsh`
  back to `false`, or booting a generation from before it, opens SSH.
- When the overlay is down, go through a CI host:
  `ssh -J alex@ci-01.tyrode.dev alex@dev-01.tyrode.dev`.
- The first connection to `dev-01.fleet` from a device must show the fingerprint
  of [the pinned host key](../fleet/machines/dev-01/ssh-host-ed25519.pub);
  deployments and the tunnels refuse a name they do not know yet.
- `nix build .#checks.x86_64-linux.ssh-private` runs the switch in a VM: who is
  answered, the unconfirmed trial, the confirmation and a reboot in each state.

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
tokens. The text of the agents' working notes in `~/ratify` is in as a masked
copy (below). Out: tool logins, caches and sessions (the [session
archive](agent-tools.md) covers sessions), and the hosted-dev Keycloak
database, whose realm `hosted-dev-identity.mjs` provisions from the myParcelle
repository. The CI hosts have no state worth a backup: their host keys are
minted again at install, as for any rebuilt machine.

No repository holds those notes. Right before each backup,
`dev-01-notes-copy.service` writes the text of the folders that the module names
to `/var/lib/dev-01-state-backup/notes`. Pictures, databases and collected data
over 4 MiB stay out. Plot numbers and mail addresses in their usual spellings,
and files embedded in text, are masked, because each can lead to a person and
nothing can be deleted from this backup later; a plot written in words is not.
If a folder is missing or cannot be read, the copy fails and drops nothing; a
file that cannot be read keeps its last copy. The backup runs all the same.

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
not deduplicate; databases add about 13 MB a day, so roughly 5 GB a year. The
notes' text took 12 MB at first, then 1.4 MB for an hour of work. If listing
`v1/locks/` ever slows, the owner can add a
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
directories, the signing key and `/var/lib/dev-01-state-backup` the same way with
`--target / --ownership-by-name` (the workspace and ACME accounts' numeric IDs
are not fixed) before the first apply, with the password from
`clan vars get dev-01 dev-01-state-backup-password/password`. Without the last
one the next backup holds no notes; the snapshots before it still do.
A restored database snapshot is `/var/lib/dev-01-state-backup/sqlite/<name>.db`.
The notes' text is in `/var/lib/dev-01-state-backup/notes`: copy it back to
`~/ratify` and make the scripts executable again. Until then `dev-01-notes-copy`
fails, as it should, and drops nothing.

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
They share one wildcard certificate, renewed through DNS with the
[`cloudflare-dns`](secrets.md) token, so that neither the public certificate
logs nor a connection tell which previews exist. The extra `preview.` label
keeps the wildcard off `auth.myparcelle.tyrode.dev`, whose managed certificate
a covering wildcard site would suppress.

One optional sign-in stands in front of these three sites:
[`modules/nixos/myparcelle-dev-gate.nix`](../modules/nixos/myparcelle-dev-gate.nix).
People sign in with Google once a week and are admitted by name; nobody else
reaches dev, its sign-in site or a preview. An apply installs it switched off.

```sh
bash /etc/dev-gate/setup              # operator's terminal: Google client, first people; later add, remove, status
sudo systemctl start dev-gate-on      # checks, switches, tries itself; back to off if an essential line fails
journalctl -u dev-gate-on -o cat      # what it saw
sudo systemctl start dev-gate-off     # off at once, no rebuild
```

- `/var/lib/dev-gate/on` is the switch. Caddy looks for it on each request, so
  the state survives a Caddy restart, a reboot and an apply. If the gate stops
  while on, visitors get an error, never the site.
- A started sign-in stays valid for a day. One that is lost (older, used twice,
  without its cookie) starts again by itself, once, towards the page first asked
  for; whoever is signed in by then goes straight there.
- A stranger reads « Accès refusé », or an empty answer, on every address, and
  nothing about what is behind. Keep it so: no name, no contact, no server header.
- Requests from the host's own addresses pass: agents, dev calling its own
  Keycloak, the preview receiver's public check. They can reach the loopback
  upstreams anyway. `ssh -N -D 1080 dev-01` with a browser on that proxy is
  therefore the way in when Google or the gate is down.
- The preview namespace is a stranger, apart from the four Keycloak addresses a
  preview's server calls.
- A capture from CI carries a pass, a random file name in
  `/run/dev-gate-passes` that myParcelle's `review:remote` creates and that is
  withdrawn within two hours.
- oauth2-proxy writes the address of each person who signs in to this host's
  journal (`dev-gate.service`), which only administrators read.
- The settings are private files in `/var/lib/dev-gate`, outside this repository
  and the state backup: after a rebuild, run the setup command again.
- `nix build .#checks.x86_64-linux.myparcelle-dev-gate` runs the deployed sites
  and switches in a VM, with a stand-in for Google.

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
Caddy site may grant trust based on source address, with one reviewed
exception: the development gate above lets the host's own addresses pass,
never this namespace's. Preview-to-preview IP
and abstract socket isolation is not a goal. The mount view hides host
pathname sockets and other generations' backend sockets, and the relay
cannot transfer file descriptors between peers.
The VM check is `nix build .#checks.x86_64-linux.myparcelle-preview`; the
deployed receiver's credential-free proof remains required before admitting
normal previews.
System calls outside the units' filter fail with `EPERM`; they are never
permitted.

Previews stay enabled only while the wrapper and the five preview units keep
the store paths the receiver was activated for. An apply that moves any of them,
a nixpkgs update included, makes every preview deploy refuse until the host owner
repeats the proof and the activation. Compare a published revision with the
activated policy before applying it to `dev-01` (read-only, about 20 seconds):

```sh
ref=main
paths=$(nix eval --refresh --raw "github:atyrode/dotfiles/$ref#nixosConfigurations.dev-01.config" --apply 'c: with builtins; concatStringsSep "\n" (
  map (p: "${p}/bin/myparcelle-preview-unit") (filter (p: (p.name or "") == "myparcelle-preview-unit") c.environment.systemPackages)
  ++ map (u: "${c.systemd.units.${u}.unit}/${u}") [ "myparcelle-preview-fence.service" "myparcelle-preview-build@.service" "myparcelle-preview-runtime@.service" "myparcelle-preview@.socket" "myparcelle-preview-proxy@.service" ])')
candidate=$(printf '%s\n' "$paths" | sha256sum | cut -d' ' -f1)
activated=$(sudo cat /home/myparcelle-dev/myparcelle-previews/signin-v2/activated | cut -d' ' -f2)
if [[ -z $paths || -z $activated ]]; then echo "UNKNOWN: could not read both policies; do not apply"
elif [[ $candidate == "$activated" ]]; then echo "SAME: previews stay enabled"
else echo "DIFFERENT: applying $ref disables previews (candidate $candidate, activated $activated)"; fi
```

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

## Dedicated CI hosts

`ci-01`, `ci-02`, and `ci-03` ([`fleet/ci-hosts.nix`](../fleet/ci-hosts.nix))
are documented in [ci-hosts.md](ci-hosts.md), including the CI host registrar,
admission drain, and slot capacity.

### Memory pressure on dev-01

[`modules/nixos/dev-memory.nix`](../modules/nixos/dev-memory.nix) gives dev-01
compressed swap in RAM (zram, zstd, 25% of its 62 GiB RAM — about 15.7 GiB
uncompressed) plus the four `vm.*` values commonly used with it; each carries its reason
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
[a login as `alex`](wsl-ci.md#wsl-agent-access).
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
  [WSL CI apply and attestation](wsl-ci.md#wsl-ci-apply-and-attest).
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

Moved to [wsl-ci.md](wsl-ci.md) (including
[WSL agent access](wsl-ci.md#wsl-agent-access)). This heading stays so
existing cross-references to `hosts.md#wsl-ci-apply-and-attest` resolve.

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
