# shellcheck shell=bash
# Slot lifecycle and three-slot attestation. Sourced only by the root
# controller (and by its offline failure-path test); never mounted in a worker.
# shellcheck disable=SC2154 # Globals are assigned by the controller.

slot_unit() { printf '%s-slot@%s.service' "$prefix" "$1"; }
engine_unit() {
  if [[ -f $runtime/gpu-engine-$1 ]]; then
    printf '%s-engine-gpu@%s.service' "$prefix" "$1"
  else
    printf '%s-engine@%s.service' "$prefix" "$1"
  fi
}
slice_unit() { printf '%s-slice@%s.service' "$prefix" "$1"; }
stop_engine() { systemctl stop "$(engine_unit "$1")" "$(slice_unit "$1")"; }

# systemctl stop can succeed even when a unit's stop command failed.
# Verify the recursive engine cgroup before touching its storage.
engine_teardown() {
  local slot=$1 socket=/run/$prefix-engine-$1/docker.sock rc=0
  if [[ $slot == template ]]; then
    socket=$runtime/engine-template/docker.sock
  fi
  python3 "$WSL_CI_ENGINE_STOP" "$(engine_unit "$slot")" || rc=$?
  case $rc in
    0) ;;
    1)
      printf 'slot %s engine still has live resources; retry off\n' "$slot" >&2
      return 1
      ;;
    *)
      printf 'cannot verify teardown of slot %s engine; retry off\n' "$slot" >&2
      return 2
      ;;
  esac
  if [[ -S $socket ]]; then
    printf 'slot %s Docker socket remains; retry off\n' "$slot" >&2
    return 1
  fi
}

storage_clean() {
  local observed
  observed=$("$storage" inspect "$1") || return 2
  case "$observed" in
    clean) return 0 ;;
    residue) return 1 ;;
    *) return 2 ;;
  esac
}

# An already inactive slice has no ExecStopPost to run. The same storage
# helper can reclaim just its devices and waits for lazy detach under lock.
finish_engine_stop() {
  local slot=$1 rc=0
  engine_teardown "$slot" || fail "slot $slot teardown unconfirmed; retry off"
  if [[ -f $runtime/gpu-engine-$slot ]]; then clear_gpu_slot "$slot" || fail "could not clear GPU slot $slot; retry off"; fi
  storage_clean "$slot" || rc=$?
  case $rc in
    0) return 0 ;;
    1) "$storage" stop "$slot" || fail "could not clear slot $slot storage; retry off" ;;
    *) fail "cannot inspect slot $slot storage; retry off" ;;
  esac
  storage_clean "$slot" || fail "slot $slot storage teardown unconfirmed; retry off"
}

slot_docker() {
  local socket=/run/$prefix-engine-$1/docker.sock
  if [[ $1 == template ]]; then socket=$runtime/engine-template/docker.sock; fi
  shift
  if [[ -n ${slot_docker_timeout:-} ]]; then
    timeout "$slot_docker_timeout" docker --host "unix://$socket" "$@"
  else
    docker --host "unix://$socket" "$@"
  fi
}
stamp() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2; }

# --- Pinned image archive -------------------------------------------------
# One root-only copy of the registry's bytes per pinned digest, outside every
# slot and engine chroot. It is fetched once per machine and re-verified
# against the Nix pin before and after every load; a slot never pulls.

# The archive directory. The warm set keeps its service images in its own
# directory (set archive_root before calling): same format, same checks.
image_archive() { printf '%s/%s\n' "${archive_root:-$images_root}" "${1#sha256:}"; }

# The fetch never runs as root: skopeo runs as the dedicated fetch UID, whose
# connections the host bandwidth guard limits, in a directory that UID owns.
# Root copies the result into its own archive and only then verifies it.
# Tests replace these three seams; everything else runs unchanged.
fetch_guard() {
  systemctl start "$prefix-egress.service"
  nft list limit inet myparcelle_ci_wsl bandwidth_down >/dev/null ||
    fail 'the WSL CI bandwidth guard is not installed; refusing to fetch'
}
fetch_share() {
  local share
  share=$(mktemp -d "$WSL_CI_FETCH_ROOT/.fetch.XXXXXX")
  chown "$WSL_CI_FETCH_UID:$WSL_CI_FETCH_UID" "$share"
  printf '%s\n' "$share"
}
as_fetcher() {
  local home=$1
  shift
  # WSL's generated resolver can be at a private address. Give only the fetch
  # the same public resolvers as the slots, without changing guest DNS or
  # routing around the destination filter.
  # shellcheck disable=SC2016 # The child shell expands its own script.
  unshare --mount --propagation private -- bash -ec '
    mount --bind "$WSL_CI_FETCH_RESOLV_CONF" /etc/resolv.conf
    exec setpriv --reuid="$WSL_CI_FETCH_UID" --regid="$WSL_CI_FETCH_UID" --clear-groups --no-new-privs \
      --inh-caps=-all -- prlimit --core=0 -- env HOME="$1" TMPDIR="$1" GODEBUG=netdns=go "${@:2}"
  ' bash "$home" "$@"
}

# The private warm image needs a read-only registry credential. It is the root-only
# Clan var myparcelle-ci-ghcr-read; root turns it into a containers auth file in
# the fetch share (0600, the fetch UID's own directory, removed with the share
# after the fetch). The token is never an argument, an environment value or output.
credential_help='provide the existing WSL classic GitHub token with ONLY read:packages for the pinned private warm and render images (see docs/hosts.md, Warm set credential)'

# The credential is never addressable by path while skopeo runs. Root writes the
# auth file into a root-only (0700) directory of this fetch (a.<pid>.<random>, on
# tmpfs under /run, never /var/lib), opens it on file descriptor 3, hands the
# inode to the fetch UID and UNLINKS it at once; skopeo reads it as /dev/fd/3.
# After that nothing on disk names it, so a killed fetch leaves no credential
# for anyone to read by path: the inode dies with its last descriptor. The
# directory is removed by the fetch's EXIT/TERM/INT traps (set before the
# directory exists) and, for a SIGKILL, by remove_dead_auth_dirs, which runs at
# every fetch, every control start and every `ci-burst off` and removes only
# directories whose owning pid ($BASHPID of the fetch) is gone.
auth_parent=${WSL_CI_FETCH_AUTH_DIR:-/run/${prefix}-fetch-auth}

remove_dead_auth_dirs() {
  local dir pid
  [[ -d $auth_parent ]] || return 0
  for dir in "$auth_parent"/a.*; do
    [[ -d $dir ]] || continue
    pid=${dir##*/a.}
    pid=${pid%%.*}
    if [[ ! $pid =~ ^[0-9]+$ ]] || ! kill -0 "$pid" 2>/dev/null; then rm -rf -- "$dir"; fi
  done
}

# Opens the credential on fd 3 (for the rest of this shell); sets auth_dir (the
# caller's dynamic variable) BEFORE the directory exists, so its traps cover it.
open_credential() {
  local registry=${1%%/*} file
  if [[ -z ${WSL_CI_REGISTRY_TOKEN_FILE:-} || ! -s $WSL_CI_REGISTRY_TOKEN_FILE ]]; then
    printf 'ci-burst: this pinned image needs a read-only registry credential and none is installed: %s\n' "$credential_help" >&2
    return 1
  fi
  install -d -m 0700 "$auth_parent"
  auth_dir=$auth_parent/a.$BASHPID.$RANDOM$RANDOM
  mkdir -m 0700 -- "$auth_dir" || return 1
  file=$auth_dir/auth.json
  python3 "$WSL_CI_IMAGES" authfile "$registry" "$WSL_CI_REGISTRY_TOKEN_FILE" "$file" || {
    printf 'ci-burst: the installed registry credential is not usable: %s\n' "$credential_help" >&2
    return 1
  }
  exec 3<"$file" || return 1
  if [[ -n ${WSL_CI_FETCH_UID:-} ]]; then chown "$WSL_CI_FETCH_UID:$WSL_CI_FETCH_UID" "$file" || return 1; fi
  rm -f -- "$file"
  rmdir -- "$auth_dir" && auth_dir=
  stamp "WARM: using the read-only registry credential for $1 (its value is never printed or passed as an argument)"
}

# Exit 1: transient (retry); exit 2: the registry served the wrong bytes;
# exit 3: the registry refused the credential (or wants one).
fetch_attempt() {
  local repository=$1 pin=$2 work=$3 share=$4 authfile=${5:-} platform
  local refused='unauthorized|denied|invalid status code 40[13]|authentication required|requesting bearer token: received unexpected HTTP status: 40[13] '
  local -a inspect_auth=(--no-creds) copy_auth=(--src-no-creds)
  if [[ -n $authfile ]]; then
    inspect_auth=(--authfile "$authfile")
    copy_auth=(--src-authfile "$authfile")
  fi
  # Root opens the output in its own directory; skopeo only writes to it.
  as_fetcher "$share" timeout --foreground -k 10s 2m skopeo --policy "$WSL_CI_SKOPEO_POLICY" inspect --raw "${inspect_auth[@]}" \
    --retry-times 0 "docker://$repository@$pin" >"$work/top" 2>"$work/err" || {
    grep -qiE "$refused" "$work/err" && return 3
    return 1
  }
  platform=$(python3 "$WSL_CI_IMAGES" platform "$work/top" "$pin") || return 2
  # Preserve the pin as the policy identity when a render index selects its
  # amd64 instance. The archive verifier still checks that instance's digest.
  if [[ $repository@$pin == "${WSL_CI_GPU_IMAGE:-}" ]]; then platform=$pin; fi
  # One layer at a time keeps the one-time fetch to a single connection;
  # the host bandwidth guard bounds its rate.
  as_fetcher "$share" timeout --foreground -k 30s 20m skopeo --policy "$WSL_CI_SKOPEO_POLICY" copy --quiet "${copy_auth[@]}" \
    --retry-times 0 --image-parallel-copies 1 --preserve-digests "docker://$repository@$platform" "oci:$share/oci" 2>"$work/err" || {
    grep -qiE "$refused" "$work/err" && return 3
    return 1
  }
}

# Every exit path of a fetch removes its credential directory and what it was
# downloading (a stop or a signal ends it mid-transfer).
fetch_image() (
  local auth_dir='' work='' share=''
  trap '[[ -z $auth_dir ]] || rm -rf -- "$auth_dir"; [[ -z $work ]] || rm -rf -- "$work"; [[ -z $share ]] || rm -rf -- "$share"' EXIT
  trap 'exit 143' TERM
  trap 'exit 130' INT
  fetch_image_body "$@"
)

fetch_image_body() {
  local reference=$1 repository pin attempt status=0 authfile=
  local -a delays=(10 30 60)
  read -r repository pin <<<"$(python3 "$WSL_CI_IMAGES" reference "$reference")"
  [[ -n $pin ]] || fail "invalid pinned image reference: $reference"
  fetch_guard
  remove_dead_auth_dirs
  work=$(mktemp -d "${archive_root:-$images_root}/.fetch.XXXXXX")
  share=$(fetch_share)
  if [[ (-n ${WSL_CI_AUTH_REPOSITORY:-} && $repository == "$WSL_CI_AUTH_REPOSITORY") ||
    (-n ${WSL_CI_GPU_IMAGE:-} && $reference == "$WSL_CI_GPU_IMAGE") ]]; then
    open_credential "$repository" || {
      rm -rf -- "$work" "$share"
      exit 1
    }
    authfile=/dev/fd/3
  fi
  for attempt in 1 2 3 4; do
    stamp "FETCH: $repository@$pin attempt $attempt/4"
    if fetch_attempt "$repository" "$pin" "$work" "$share" "$authfile"; then
      status=0
      break
    else
      status=$?
    fi
    if ((status == 3)); then
      rm -rf -- "$work" "$share"
      fail "the registry refused the read-only credential for $repository: $credential_help"
    fi
    if ((status == 2)); then
      rm -rf -- "$work" "$share"
      fail "registry content for $reference does not match its pinned digest"
    fi
    if ((attempt == 4)); then
      rm -rf -- "$work" "$share"
      fail "could not fetch $reference after 4 attempts"
    fi
    stamp "RETRY: fetch attempt $attempt failed (exit $status); next in ${delays[attempt - 1]}s"
    sleep "${delays[attempt - 1]}"
  done
  # New root-owned inodes in a root-only directory: nothing the fetch UID
  # still holds open can change what is verified below. Symlinks are copied
  # as symlinks, which the verifier rejects.
  cp -R -- "$share/oci" "$work/oci"
  rm -rf -- "$share"
  cp -- "$work/top" "$work/oci/blobs/sha256/${pin#sha256:}"
  python3 "$WSL_CI_IMAGES" verify "$work/oci" "$pin" >/dev/null || {
    rm -rf -- "$work"
    fail "fetched $reference does not verify against its pinned digest"
  }
  find "$work/oci" -mindepth 1 \( -type f -exec chmod 0444 {} + \) -o \( -type d -exec chmod 0555 {} + \) ||
    fail "could not seal the archive for $reference"
  mv -T -- "$work/oci" "$(image_archive "$pin")" || fail "could not place the archive for $reference"
  chmod 0555 "$(image_archive "$pin")" || fail "could not seal the archive for $reference"
  rm -rf -- "$work"
  sync "${archive_root:-$images_root}"
  stamp "FETCHED: $repository@$pin into the root-only image archive"
}

# A slot that cannot use the archive exits with this status; the slot unit
# does not restart on it (RestartPreventExitStatus), so it cannot loop.
images_unusable_status=78

# Usage: ensure_images fetch|offline. Sets runner_image_identity and
# dind_image_identity to "manifest config diff_ids" of the verified archives.
# Only attestation fetches: it replaces a missing or failing archive. A CI
# slot (offline) never contacts a registry and stops instead.
ensure_images() {
  local mode=$1 lock entry name keep archive identity
  install -d -m 0700 "$images_root"
  exec {lock}>"$images_root/.lock"
  flock "$lock"
  keep=" ${runner_image#*@sha256:} ${dind_image#*@sha256:} "
  if [[ -n ${WSL_CI_GPU_IMAGE:-} ]]; then keep+="${WSL_CI_GPU_IMAGE#*@sha256:} "; fi
  for entry in "$images_root"/* "$images_root"/.fetch.*; do
    [[ -e $entry ]] || continue
    name=${entry##*/}
    [[ $keep == *" $name "* ]] || rm -rf -- "$entry"
  done
  if [[ $mode == fetch ]]; then
    for entry in "$WSL_CI_FETCH_ROOT"/.fetch.*; do
      [[ ! -e $entry ]] || rm -rf -- "$entry"
    done
  fi
  for entry in "$runner_image" "$dind_image"; do
    archive=$(image_archive "${entry#*@}")
    identity=
    [[ ! -d $archive ]] || identity=$(python3 "$WSL_CI_IMAGES" verify "$archive" "${entry#*@}") || identity=
    if [[ -z $identity ]]; then
      if [[ $mode != fetch ]]; then
        printf 'ci-burst: image archive for %s is missing or does not verify; run sudo ci-burst attest again\n' "$entry" >&2
        exit "$images_unusable_status"
      fi
      if [[ -e $archive ]]; then
        rm -rf -- "$archive"
        stamp "HOST: removed the archive for $entry: it no longer verifies; fetching it again"
      fi
      fetch_image "$entry"
      identity=$(python3 "$WSL_CI_IMAGES" verify "$archive" "${entry#*@}") ||
        fail "fetched archive for $entry does not verify"
    fi
    if [[ $entry == "$runner_image" ]]; then runner_image_identity=$identity; else dind_image_identity=$identity; fi
  done
  # A broken optional image must not invalidate the CPU pool's attestation.
  if [[ $mode == fetch && -n ${WSL_CI_GPU_IMAGE:-} ]]; then
    entry=$WSL_CI_GPU_IMAGE
    archive=$(image_archive "${entry#*@}")
    if ! python3 "$WSL_CI_IMAGES" verify "$archive" "${entry#*@}" >/dev/null 2>&1; then
      rm -rf -- "$archive"
      (fetch_image "$entry") || stamp "GPU attestation: image fetch failed; GPU slot will not register"
    fi
  fi
  flock -u "$lock"
  exec {lock}>&-
}

# Load one verified archive into a fresh engine and print the immutable ID
# that engine assigned. A containerd store names the manifest, a legacy store
# the config; both must carry exactly the pinned config's layers.
load_image() {
  local pin=$1 identity=$2
  shift 2
  python3 "$WSL_CI_IMAGES" stream "$(image_archive "$pin")" "$pin" | "$@" load --quiet >/dev/null ||
    fail "could not load the verified archive for $pin"
  inspect_image "$identity" "$@"
}

inspect_image() {
  local identity=$1 manifest config diff_ids id state layers
  shift
  read -r manifest config diff_ids <<<"$identity"
  # stdin from /dev/null: "$@" may be `docker exec -i`, which would otherwise
  # read the operator's terminal from the probe's background process group
  # (under `timeout`) and be stopped by SIGTTIN.
  for id in "$manifest" "$config"; do
    if state=$("$@" image inspect --format '{{.Id}} {{json .RootFS.Layers}}' "$id" 2>/dev/null </dev/null); then
      read -r _ layers <<<"$state"
      [[ ${state%% *} == "$id" && $layers == "$diff_ids" ]] || fail "loaded image $id does not match its pinned layers"
      printf '%s\n' "$id"
      return
    fi
  done
  fail "engine did not register the verified image $manifest"
}

# --- Engines --------------------------------------------------------------

# Only the template builder imports images. A job checks the immutable IDs
# and layers in its fresh snapshot against the builder's root-only receipt.
start_engine() {
  local slot=$1 present warm_id
  local -a outer_ids
  systemctl start "$(engine_unit "$slot")"
  for _ in {1..60}; do
    if slot_docker "$slot" info --format '{{json .SecurityOptions}}' 2>/dev/null |
      jq -e 'index("name=rootless") != null' >/dev/null; then
      if [[ $slot == template ]]; then
        runner_id=$(load_image "${runner_image#*@}" "$runner_image_identity" slot_docker "$slot")
        dind_id=$(load_image "${dind_image#*@}" "$dind_image_identity" slot_docker "$slot")
      else
        runner_id=$(inspect_image "$runner_image_identity" slot_docker "$slot")
        dind_id=$(inspect_image "$dind_image_identity" slot_docker "$slot")
      fi
      outer_ids=("$runner_id" "$dind_id")
      if [[ -f $runtime/gpu-engine-$slot ]]; then
        local pin=${WSL_CI_GPU_IMAGE#*@} identity
        identity=$(python3 "$WSL_CI_IMAGES" verify "$(image_archive "$pin")" "$pin") ||
          exit "$images_unusable_status"
        gpu_id=$(load_image "$pin" "$identity" slot_docker "$slot")
        outer_ids+=("$gpu_id")
      fi
      warm_bun_cache=no
      if [[ $slot != template && -n ${WSL_CI_WARM_IMAGE:-} && -n ${warm_identity[$WSL_CI_WARM_IMAGE]:-} ]]; then
        warm_id=$(inspect_image "${warm_identity[$WSL_CI_WARM_IMAGE]}" slot_docker "$slot")
        [[ $(slot_docker "$slot" inspect --format '{{.Image}}' warm) == "$warm_id" ]] ||
          fail 'warm container does not use the verified image'
        outer_ids+=("$warm_id")
        warm_bun_cache=yes
      fi
      present=$(slot_docker "$slot" image ls -aq --no-trunc | sort -u)
      [[ $present == "$(printf '%s\n' "${outer_ids[@]}" | sort -u)" ]] ||
        fail "slot $slot engine holds unexpected images"
      return 0
    fi
    sleep 1
  done
  fail 'rootless Docker did not become ready'
}

template_inputs() {
  local entry dir
  printf '%s\n' "$runner_image" "$dind_image" "$storage" "$WSL_CI_SLOTS" "$WSL_CI_IMAGES" "$(command -v docker)" \
    "${WSL_CI_SERVICE_IMAGES:-}" "${WSL_CI_WARM_IMAGE:-}"
  # A fetch installs (or repairs) an archive with rename. Check only its
  # directory identity; hashing gigabytes belongs to the build, not a job.
  while IFS= read -r entry; do
    [[ -n $entry ]] || continue
    dir=$warm_root/${entry#*@sha256:}
    if [[ -d $dir ]]; then TZ=UTC stat -c '%n %i %z' -- "$dir"; fi
  done <<<"${WSL_CI_SERVICE_IMAGES:-}"$'\n'"${WSL_CI_WARM_IMAGE:-}"
}

# The receipt lives in /run so a new boot always builds a new filesystem.
# Hold the lock through opening the snapshot; after that its origin loop
# pins the inode, including while a later template replaces the pathname.
template_is_current() {
  local saved
  template_key=$(template_inputs | sha256sum | cut -d ' ' -f 1) || fail 'cannot identify the configured template inputs'
  [[ -f $store_dir/template.img && -f $runtime/template ]] &&
    read -r saved <"$runtime/template" && [[ $saved == "$template_key" ]]
}

open_template() {
  local entry row
  local -a receipt=()
  exec {template_lock}>"$runtime/template.lock"
  flock -s "$template_lock"
  if ! template_is_current; then
    flock -x "$template_lock"
    # Another slot may have published while the shared lock was upgraded.
    if ! template_is_current; then build_template "$1"; fi
  fi
  mapfile -t receipt <"$runtime/template"
  runner_image_identity=${receipt[1]}
  dind_image_identity=${receipt[2]}
  declare -gA warm_identity=()
  for row in "${receipt[@]:3}"; do
    entry=${row%% *}
    warm_identity[$entry]=${row#* }
  done
}

close_template() {
  flock -u "$template_lock"
  exec {template_lock}>&-
}

# An interrupted builder owns only this staging instance, never a job or
# the published inode. Free its blocks before checking room to retry.
stop_staging() {
  stop_engine template || fail 'could not stop template builder'
  finish_engine_stop template
}

discard_staging() {
  stop_staging
  rm -f -- "$store_dir/template.next"
}

build_template() (
  local entry
  discard_staging
  check_disk_reserve "$(($1 + 1))"
  (($(df -k --output=avail "$store_dir" | tail -n 1) >= reserve_kib + slot_kib)) ||
    fail 'insufficient guest disk for a new template above the reserve'
  ensure_images offline
  trap discard_staging EXIT
  start_engine template
  if [[ -n ${WSL_CI_SERVICE_IMAGES:-}${WSL_CI_WARM_IMAGE:-} ]]; then
    ensure_warm offline || :
    if ((${#warm_identity[@]})); then
      start_dind template
      warm_load template
      # Seal only the verified images/cache and their data volumes. A job
      # creates its own DinD process, socket and network in the snapshot.
      slot_docker template stop dind >/dev/null
      slot_docker template rm -v dind >/dev/null
      slot_docker template volume rm socket >/dev/null
      slot_docker template network rm work >/dev/null
    fi
  fi
  stop_staging
  rm -f -- "$runtime/template"
  "$storage" publish template
  trap - EXIT
  printf '%s\n' "$template_key" "$runner_image_identity" "$dind_image_identity" >"$runtime/template.next"
  for entry in "${!warm_identity[@]}"; do
    printf '%s %s\n' "$entry" "${warm_identity[$entry]}" >>"$runtime/template.next"
  done
  mv -T -- "$runtime/template.next" "$runtime/template"
  stamp 'TEMPLATE: sealed verified images'
)

# A freshly started DinD must contain exactly the service images seeded
# into its template. Verify their IDs, layers and job-facing tag aliases.
check_nested_images() {
  local slot=$1 entry name id present
  local -a docker=(slot_docker "$slot" exec dind docker --host unix:///var/run/engine/docker.sock) ids=()
  for entry in "${!warm_identity[@]}"; do
    [[ $entry != "${WSL_CI_WARM_IMAGE:-}" ]] || continue
    id=$(inspect_image "${warm_identity[$entry]}" "${docker[@]}")
    name=$(python3 "$WSL_CI_IMAGES" tag "$entry")
    [[ $("${docker[@]}" image inspect --format '{{.Id}}' "$name") == "$id" ]] || fail "wrong DinD image for $name"
    ids+=("$id")
  done
  present=$("${docker[@]}" image ls -aq --no-trunc | sort -u)
  [[ $present == "$(printf '%s\n' "${ids[@]}" | sort -u)" ]] || fail 'fresh DinD holds unexpected images'
}

start_dind() {
  local slot=$1
  slot_docker "$slot" network create --ipv6=false work >/dev/null
  # shellcheck disable=SC2016 # The command expands arguments in the image.
  slot_docker "$slot" run --pull never --detach --privileged --name dind --network work \
    --sysctl net.ipv6.conf.all.disable_ipv6=1 --sysctl net.ipv6.conf.default.disable_ipv6=1 \
    --volume socket:/var/run/engine \
    --volume work:/home/runner/_work --volume data:/var/lib/docker \
    --entrypoint sh "$dind_id" -c \
    'mkdir -p /etc/docker && printf "%s\n" "$1" >/etc/docker/daemon.json && chown 1001:1001 /home/runner/_work &&
         exec docker-init -- dockerd --config-file /etc/docker/daemon.json --host unix:///var/run/engine/docker.sock --group 123' \
    sh '{"ipv6":false,"ip6tables":false,"registry-mirrors":["https://mirror.gcr.io"]}' >/dev/null
  # The image's legacy DinD wrapper spins trying to enable its own cgroup
  # controllers under rootless Docker. The systemd ancestor already owns the
  # entire budget. Wait for the nested socket before registering anything.
  for _ in {1..30}; do
    if slot_docker "$slot" exec dind docker --host unix:///var/run/engine/docker.sock info >/dev/null 2>&1; then
      if [[ $slot != template ]]; then check_nested_images "$slot"; fi
      return
    fi
    [[ $(slot_docker "$slot" inspect --format '{{.State.Running}}' dind) == true ]] || break
    sleep 1
  done
  slot_docker "$slot" logs --tail 20 dind >&2
  fail 'nested Docker did not become ready'
}

# --- Warm set -------------------------------------------------------------
# What a fresh slot would otherwise download for every job. All of it is
# pinned images, so it rides the same verified archive as the runner image:
# fetched by the host with skopeo, root-only, verified against its Nix pin
# when the template is prepared, and seen by jobs only through a snapshot:
#   - service images (PostgreSQL, the mail catcher, BuildKit): loaded into the
#     template's DinD and tagged with the name a job asks for, so the job's own
#     `docker pull` finds the same image ID and transfers only manifests;
#   - the warm image the project publishes from main (WSL_CI_WARM_IMAGE): the
#     Bun package cache of its lockfile and the Bun binary its .bun-version
#     names. The cache lands in the job's own work volume, the binary in the
#     runner's home where setup-bun looks for an existing installation.
# Bun does not re-check its extracted cache against the lockfile (a poisoned
# entry is used as is), so the integrity of the cache is the pinned digest of
# the image that carries it; a poisoned DOWNLOAD is refused by Bun itself.
# A warm failure never stops a slot: the job downloads what is missing, under
# the same egress policy. A file that fails while streaming (it changed after
# its check) does fail the slot.

declare -gA warm_identity=()
warm_pins=()
warm_bun_cache=no

# Usage: ensure_warm fetch|offline. Sets warm_identity (reference -> "manifest
# config diff_ids") for every pinned warm image whose archive verifies. Only
# `fetch` (the ci-burst warm unit) contacts a registry, once, serialized by a
# lock; the offline template builder skips what is missing. Returns 1 when
# a pinned image is unavailable, and 75 without verifying anything when another
# fetch holds the lock.
ensure_warm() {
  local mode=$1 lock entry name keep identity archive status=0 missing=
  local archive_root=$warm_root
  warm_identity=()
  mapfile -t warm_pins < <(printf '%s\n%s\n' "${WSL_CI_SERVICE_IMAGES:-}" "${WSL_CI_WARM_IMAGE:-}" | grep . || :)
  if [[ $mode == fetch ]]; then
    install -d -m 0700 "$warm_root"
    exec {lock}>"$warm_root/.lock"
    if ! flock -n "$lock"; then
      # Nothing was verified, so this is not a result: never a success.
      stamp 'WARM: another preparation holds the warm lock; nothing was verified'
      exec {lock}>&-
      return 75
    fi
    keep=" "
    for entry in "${warm_pins[@]}"; do keep+="${entry#*@sha256:} "; done
    for entry in "$warm_root"/* "$warm_root"/.fetch.*; do
      [[ -e $entry ]] || continue
      name=${entry##*/}
      if [[ $keep != *" $name "* ]]; then
        chmod -R u+w -- "$entry" 2>/dev/null || :
        rm -rf -- "$entry"
      fi
    done
  fi
  for entry in "${warm_pins[@]}"; do
    archive=$(image_archive "${entry#*@}")
    identity=
    [[ ! -d $archive ]] || identity=$(python3 "$WSL_CI_IMAGES" verify "$archive" "${entry#*@}" 2>/dev/null) || identity=
    if [[ -z $identity && $mode == fetch ]]; then
      if [[ -e $archive ]]; then
        chmod -R u+w -- "$archive" 2>/dev/null || :
        rm -rf -- "$archive"
        stamp "WARM: removed the archive for $entry: it no longer verifies; fetching it again"
      fi
      # A subshell: fetch_image reports with `fail`, which exits.
      if (fetch_image "$entry"); then
        identity=$(python3 "$WSL_CI_IMAGES" verify "$archive" "${entry#*@}" 2>/dev/null) || identity=
      fi
    fi
    if [[ -n $identity ]]; then
      warm_identity[$entry]=$identity
    else
      stamp "WARM: no verified archive for $entry; a job will download it"
      missing+=" ${entry%%@*}"
      status=1
    fi
  done
  if [[ $mode == fetch ]]; then
    # What `ci-burst status` shows: the owner sees a failed fetch before jobs pay for it.
    if ((status == 0)); then
      printf 'ok %d/%d at %s\n' "${#warm_identity[@]}" "${#warm_pins[@]}" "$(date -u +%Y-%m-%dT%H:%MZ)" >"$warm_root/.status"
    else
      printf 'INCOMPLETE %d/%d at %s, jobs download:%s\n' "${#warm_identity[@]}" "${#warm_pins[@]}" "$(date -u +%Y-%m-%dT%H:%MZ)" "$missing" >"$warm_root/.status"
    fi
    flock -u "$lock"
    exec {lock}>&-
  fi
  return "$status"
}

# Usage: warm_load SLOT: after start_dind, with runner_id set.
warm_load() {
  local slot=$1 archive_root=$warm_root entry name id
  warm_bun_cache=no
  for entry in "${!warm_identity[@]}"; do
    if [[ $entry == "${WSL_CI_WARM_IMAGE:-}" ]]; then
      # Into the slot's outer engine, as the runner image was; its cache
      # becomes the work volume's, and its container waits for start_runner.
      id=$(load_image "${entry#*@}" "${warm_identity[$entry]}" slot_docker "$slot")
      slot_docker "$slot" create --name warm --pull never "$id" /warm >/dev/null ||
        fail "could not create the warm container in slot $slot"
      # shellcheck disable=SC2016 # The script is bash -c's, expanded in the container.
      slot_docker "$slot" cp warm:/cache/. - |
        slot_docker "$slot" run --rm -i --pull never --user 0 --volume work:/home/runner/_work --entrypoint bash "$runner_id" \
          -c 'set -e; d=/home/runner/_work/.bun-install-cache; mkdir -p "$d"; chown 1001:1001 "$d"; tar -x -C "$d"' ||
        fail "could not load the verified Bun package cache into slot $slot"
      warm_bun_cache=yes
      stamp "WARM: slot $slot has the Bun package cache"
    else
      name=$(python3 "$WSL_CI_IMAGES" tag "$entry") || fail "invalid warm image reference: $entry"
      id=$(load_image "${entry#*@}" "${warm_identity[$entry]}" \
        slot_docker "$slot" exec -i dind docker --host unix:///var/run/engine/docker.sock)
      slot_docker "$slot" exec dind docker --host unix:///var/run/engine/docker.sock tag "$id" "$name" ||
        fail "could not name the verified image $id $name"
      stamp "WARM: slot $slot has $name"
    fi
  done
}

# Stage only vetted files as readable Linux regular files. Rootless Docker
# must not depend on Windows metadata or on nested binds carrying over from
# the host into systemd's chroot. Preserve loader paths without live symlinks.
prepare_gpu_libraries() (
  local slot=$1 stage_host=$2 source target path name size available fd extra actual
  local root=$runtime/gpu-libs temp=$runtime/gpu-libs.pending-$slot driver=no bytes=0 estimate=0
  local limit=$((768 * 1024 * 1024)) reserve=$((64 * 1024 * 1024))
  local -a sources=()
  local -A sizes=() aliases=()
  # A killed stager leaves a discoverable slot-owned tree; reclaim it before checking headroom.
  rm -rf -- "$temp" || return 1
  while IFS= read -r name; do
    sources+=("$stage_host/lib/$name")
  done <"$WSL_CI_GPU_LIBRARIES"
  for path in "$stage_host"/{lib,drivers/nv*.inf_amd64_*}/{libnvwgf2umx,libnvidia-gpucomp}.so; do
    if [[ -f $path ]]; then
      sources+=("$path")
      if [[ ${path##*/} == libnvwgf2umx.so ]]; then driver=yes; fi
    fi
  done
  [[ $driver == yes && ! -e $root ]] || return 1
  # Resolve and size unique files before allocating memory on /run.
  for source in "${sources[@]}"; do
    if ! target=$(realpath -e -- "$source" 2>/dev/null) ||
      [[ ! -s $target || ! -f $target || $target != "$stage_host"/@(lib|drivers)/* ]]; then
      stamp "GPU attestation: cannot resolve vetted library ${source##*/} inside the WSL driver tree"
      return 1
    fi
    aliases[$source]=$target
    if [[ ! -v 'sizes[$target]' ]]; then
      size=$(stat -Lc '%s' -- "$target") || return 1
      if ((size > limit - estimate)); then
        stamp "GPU attestation: WSL graphics staging exceeds the $limit-byte limit"
        return 1
      fi
      sizes[$target]=$size
      estimate=$((estimate + size))
    fi
  done
  read -r available < <(df -B1 --output=avail -- "$runtime" | tail -n 1) || return 1
  if [[ ! $available =~ ^[0-9]+$ ]] || ((available < estimate + reserve)); then
    stamp 'GPU attestation: insufficient /run headroom for WSL graphics staging'
    return 1
  fi

  trap '[[ -z $temp ]] || rm -rf -- "$temp"' EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
  mkdir -m 0700 -- "$temp" || return 1
  for target in "${!sizes[@]}"; do
    path=$temp/${target#"$stage_host"/}
    size=${sizes[$target]}
    install -d -m 0755 "${path%/*}" || return 1
    # A Windows admin or driver update can replace a vetted file before open; the staged result still must pass the probe.
    exec {fd}<"$target" || return 1
    [[ $(readlink -e -- "/proc/self/fd/$fd") == "$target" ]] || return 1
    if ! dd iflag=count_bytes,fullblock bs=1M count="$size" status=none <&"$fd" >"$path" ||
      ! extra=$(head -c 1 <&"$fd" | wc -c) ||
      ! actual=$(stat -c '%s' -- "$path"); then
      return 1
    fi
    exec {fd}<&-
    if ((actual != size || extra != 0)); then
      stamp "GPU attestation: WSL graphics library size changed while staging ${target##*/}"
      return 1
    fi
    chmod 0444 -- "$path" || return 1
    bytes=$((bytes + actual))
  done
  for source in "${!aliases[@]}"; do
    target=${aliases[$source]}
    [[ $source != "$target" ]] || continue
    path=$temp/${source#"$stage_host"/}
    install -d -m 0755 "${path%/*}" &&
      ln -- "$temp/${target#"$stage_host"/}" "$path" || return 1
  done
  chmod 0755 -- "$temp" &&
    mv -T --no-clobber -- "$temp" "$root" &&
    [[ ! -e $temp ]] || return 1
  temp=''
  stamp "GPU attestation: staged $bytes bytes of WSL driver libraries"
)

clear_gpu_slot() {
  local slot=$1 root=$runtime/gpu-libs
  if mountpoint --quiet "$root"; then umount --recursive "$root" || return 1; fi
  rm -rf -- "$root" "$runtime/gpu-libs.pending-$slot" || return 1
  rm -f -- "$runtime/gpu-engine-$slot" "$runtime/gpu-proof-$slot"
}

gpu_driver_files() {
  find "$runtime/gpu-libs" -type f -printf '/usr/lib/wsl/%P\n'
}

# PID 1 starts as the job UID and waits without credentials. Only the host
# can supply JIT, over stdin, after the probe in this same container passes.
start_gpu_runner() {
  local slot=$1 container file
  shift
  local -a mounts=()
  for file; do mounts+=(--mount "type=bind,src=$file,dst=$file,readonly"); done
  # shellcheck disable=SC2016 # Expanded inside the runner container.
  container=$(slot_docker "$slot" create --name runner --user 1001:1001 \
    --cap-drop ALL --security-opt no-new-privileges --security-opt "seccomp=$WSL_CI_GPU_SECCOMP" \
    --mount type=bind,src=/dev/dxg,dst=/dev/dxg,readonly \
    --mount "type=bind,src=$WSL_CI_GPU_PROBE,dst=/run/pc-gpu-attest,readonly" \
    --mount "type=bind,src=$WSL_CI_GPU_DIAGNOSTICS,dst=/run/pc-gpu-diagnostics,readonly" \
    --mount "type=bind,src=$WSL_CI_GPU_LIBRARIES,dst=/run/pc-gpu-required-libs,readonly" \
    "${mounts[@]}" --env MYPARCELLE_RENDER_GPU=1 --env GATE_CORES=3 \
    --entrypoint /bin/bash --pull never "$gpu_id" -ec '
      umask 077
      mkfifo /tmp/pc-gpu-jit
      IFS= read -r ACTIONS_RUNNER_INPUT_JITCONFIG </tmp/pc-gpu-jit
      rm /tmp/pc-gpu-jit
      export ACTIONS_RUNNER_INPUT_JITCONFIG
      exec /home/runner/run.sh
    ' 2>/dev/null) || {
    stamp 'GPU attestation: container creation failed before JIT; GPU slot left offline'
    return 1
  }
  [[ $container =~ ^[a-f0-9]{64}$ ]] || {
    stamp 'GPU attestation: Docker returned an invalid container ID before JIT; GPU slot left offline'
    return 1
  }
  if ! slot_docker "$slot" start "$container" >/dev/null 2>&1; then
    stamp 'GPU attestation: container start failed before JIT; GPU slot left offline'
    return 1
  fi
  printf '%s\n' "$container"
}

probe_gpu_runner() {
  local slot=$1 container=$2 report status=0 code reason name payload header chromium_status LC_ALL=C
  shift 2
  # Trust no raw Docker stderr. Bound stdout while allowing the Chromium
  # failure protocol (status, at most 39 x 213 bytes, and the reason).
  # Bash drops NUL and trailing newlines in substitutions. Preserve invalid
  # bytes as invalid, remove only the record newline, and don't normalize a
  # renderer report into something the admission check would accept.
  report=$(
    capture_status=0
    slot_docker "$slot" exec "$container" /bin/bash /run/pc-gpu-attest "$@" 2>/dev/null |
      head -c 8704 | LC_ALL=C tr '\000' '\001' || capture_status=$?
    printf '.'
    exit "$capture_status"
  ) || status=$?
  report=${report%.}
  report=${report%$'\n'}
  if ((status == 0)) && [[ ${#report} -le 512 && $report =~ ^[[:print:]]+$ ]]; then
    printf '%s\n' "$report"
    return 0
  fi
  if ((status == 78)); then
    code=${report##*$'\n'}
    case $code in
      GPU_PROBE_REASON=dxg-access) reason='job user could not access /dev/dxg' ;;
      GPU_PROBE_REASON=library:*)
        name=${code#GPU_PROBE_REASON=library:}
        if [[ $name =~ ^lib[a-z0-9]+\.so$ ]] && grep -Fxq -- "$name" "$WSL_CI_GPU_LIBRARIES"; then
          reason="required WSL library $name is missing, empty, or unreadable"
        else
          reason='invalid GPU probe failure report'
        fi
        ;;
      GPU_PROBE_REASON=library-list) reason='required WSL library manifest is missing or unreadable' ;;
      GPU_PROBE_REASON=unexpected-host-surface | GPU_PROBE_REASON=unexpected-mounts) reason='unexpected host filesystem or device exposure' ;;
      GPU_PROBE_REASON=unexpected-environment) reason='unexpected credentials or Windows interop environment' ;;
      GPU_PROBE_REASON=missing-chromium) reason='expected one pinned Playwright Chromium' ;;
      GPU_PROBE_REASON=chromium-timeout) reason='sandboxed Chromium timed out' ;;
      GPU_PROBE_REASON=chromium-sandbox) reason='Chromium sandbox or namespace setup failed' ;;
      GPU_PROBE_REASON=graphics-driver) reason='Vulkan or D3D12 driver load failed' ;;
      GPU_PROBE_REASON=chromium-exit) reason='Chromium exited without diagnostics identifying the cause' ;;
      GPU_PROBE_REASON=missing-webgl) reason='Chromium did not report WebGL2 diagnostics' ;;
      GPU_PROBE_REASON=software-renderer) reason='Chromium selected software rendering' ;;
      GPU_PROBE_REASON=wrong-renderer) reason='Chromium did not select the RTX 3090 D3D12 renderer' ;;
      *) reason='invalid GPU probe failure report' ;;
    esac
  elif ((status == 124)); then
    reason='Docker exec timed out while running the GPU probe'
  elif ((status == 0)); then
    reason='invalid GPU probe renderer report'
  else
    reason='Docker exec or GPU probe failed before reporting a renderer'
  fi
  stamp "GPU attestation: $reason; GPU slot left offline"
  if ((status == 78)) && [[ $report == *$'\n'* ]]; then
    case $code in
      GPU_PROBE_REASON=chromium-timeout | GPU_PROBE_REASON=chromium-sandbox | GPU_PROBE_REASON=chromium-exit | GPU_PROBE_REASON=graphics-driver | GPU_PROBE_REASON=dxg-access)
        payload=${report%$'\n'*}
        header=${payload%%$'\n'*}
        if [[ $header =~ ^GPU_CHROMIUM_STATUS=([1-9][0-9]{0,2})$ ]] && ((BASH_REMATCH[1] <= 255)); then
          chromium_status=${BASH_REMATCH[1]}
          printf 'GPU attestation: chromium: exit status %d' "$chromium_status" >&2
          if ((chromium_status == 124)); then
            printf ' (timeout)' >&2
          elif ((chromium_status > 128 && chromium_status <= 192)); then
            printf ' (signal-style status: %d)' "$((chromium_status - 128))" >&2
          fi
          printf '\n' >&2
          if [[ $payload == *$'\n'* ]]; then
            # The journal boundary never relies on container-side redaction.
            # shellcheck source=modules/nixos/myparcelle-ci-wsl-chromium-diagnostics.sh
            source "$WSL_CI_GPU_DIAGNOSTICS"
            redact_chromium_stderr <<<"${payload#*$'\n'}" |
              sed 's/^/GPU attestation: chromium: /' >&2
          fi
        fi
        ;;
    esac
  fi
  return 1
}

admit_gpu_runner() {
  # shellcheck disable=SC2016 # Expanded inside the runner container.
  slot_docker "$1" exec -i "$2" /bin/bash -ec 'cat >/tmp/pc-gpu-jit'
}

# Usage: start_runner SLOT ENTRYPOINT [ARG...]: create the runner container,
# put the warm image's Bun where setup-bun looks, and start it.
# ACTIONS_RUNNER_INPUT_JITCONFIG, when set, is passed through by name.
start_runner() {
  local slot=$1 entrypoint=$2
  shift 2
  local -a environment=(--env GATE_CORES=3 --env DOCKER_HOST=unix:///var/run/engine/docker.sock)
  [[ -z ${ACTIONS_RUNNER_INPUT_JITCONFIG:-} ]] || environment+=(--env ACTIONS_RUNNER_INPUT_JITCONFIG)
  [[ $warm_bun_cache != yes ]] || environment+=(--env BUN_INSTALL_CACHE_DIR=/home/runner/_work/.bun-install-cache)
  slot_docker "$slot" create --name runner --network container:dind --user 0 "${environment[@]}" \
    --volume socket:/var/run/engine --volume work:/home/runner/_work \
    --entrypoint "$entrypoint" --pull never "$runner_id" "$@" >/dev/null
  if [[ $warm_bun_cache == yes ]]; then
    slot_docker "$slot" cp warm:/home/runner/.bun - | slot_docker "$slot" cp - runner:/home/runner/ ||
      stamp "WARM: could not place Bun in slot $slot; setup-bun downloads it"
    slot_docker "$slot" rm warm >/dev/null || stamp "WARM: could not remove the warm container in slot $slot"
  fi
  slot_docker "$slot" start runner >/dev/null
}

container_process() {
  local slot=$1 container=$2 name=$3 before after running pid engine result
  before=$(slot_docker "$slot" inspect --format '{{.State.Running}} {{.State.Pid}} {{.Id}}' "$container") || return 1
  read -r running pid _ <<<"$before"
  if [[ $running == false && $pid == 0 ]]; then
    printf '%s\n' stopped
    return
  fi
  [[ $running == true && $pid =~ ^[1-9][0-9]*$ ]] || return 1
  engine=$(systemctl show -p ControlGroup --value "$(engine_unit "$slot")") || return 1
  result=$(python3 "$WSL_CI_PROCESSES" "$pid" "$engine" "$name") || return 1
  after=$(slot_docker "$slot" inspect --format '{{.State.Running}} {{.State.Pid}} {{.Id}}' "$container") || return 1
  [[ $before == "$after" ]] || return 1
  printf '%s\n' "$result"
}

verify_slot_clean() {
  local slot=$1 residue
  if slot_residue "$slot"; then
    slot_report "$slot" >&2
    fail "slot $slot is not clean"
  else
    residue=$?
    ((residue == 1)) || fail "cannot establish that slot $slot is clean"
  fi
}

verify_worker_resources() {
  local slot=$1 unit cgroup quota period source origin cow start size target mode rest engine_pid dind_pid worker_pid pid path root
  unit=$(engine_unit "$slot")
  cgroup=$(systemctl show -p ControlGroup --value "$unit")
  [[ -n $cgroup && -d /sys/fs/cgroup$cgroup ]] || fail 'engine cgroup missing'
  [[ $(<"/sys/fs/cgroup$cgroup/memory.high") == "$((WSL_CI_MEMORY_HIGH_GIB * gib_kib * 1024))" &&
  $(<"/sys/fs/cgroup$cgroup/memory.max") == "$((WSL_CI_MEMORY_MAX_GIB * gib_kib * 1024))" &&
  $(<"/sys/fs/cgroup$cgroup/memory.swap.max") == 0 ]] ||
    fail 'engine memory.high, memory.max or no-swap limit mismatch'
  read -r quota period <"/sys/fs/cgroup$cgroup/cpu.max"
  [[ $quota =~ ^[0-9]+$ && $period =~ ^[0-9]+$ ]] || fail 'engine CPU quota is not numeric'
  ((period > 0 && quota == 3 * period)) || fail 'engine effective CPU quota is not 300%'
  [[ $(<"/sys/fs/cgroup$cgroup/pids.max") == 4096 ]] ||
    fail 'engine effective task limit is not 4096'
  engine_pid=$(systemctl show -p MainPID --value "$unit")
  [[ $engine_pid =~ ^[1-9][0-9]*$ ]] || fail 'engine PID is missing'
  [[ $(awk '$1 == "Max" && $2 == "core" && $3 == "file" && $4 == "size" {print $5, $6}' "/proc/$engine_pid/limits") == '0 0' ]] ||
    fail 'engine effective core limits mismatch'
  source=$(findmnt --mountpoint "/var/lib/$prefix-engine-$slot" --raw --noheadings --output MAJ:MIN)
  [[ $(<"/sys/dev/block/$source/dm/name") == "$prefix-snapshot-$slot" ]] || fail 'wrong snapshot mounted'
  read -r start size target origin cow mode rest < <(dmsetup table "$prefix-snapshot-$slot")
  [[ $start == 0 && $size == "$((slot_kib * 2))" && $target == snapshot && $mode == N && -n $rest ]] ||
    fail 'expected a transient snapshot covering the whole slot'
  [[ $(<"/sys/dev/block/$origin/ro") == 1 && $(<"/sys/dev/block/$origin/loop/backing_file") == "$store_dir/template.img" &&
  $(<"/sys/dev/block/$origin/loop/offset") == 0 && $(<"/sys/dev/block/$cow/loop/backing_file") == "$store" &&
  $(<"/sys/dev/block/$cow/loop/offset") == "$(((control_kib + (slot - 1) * slot_kib) * 1024))" &&
  $(<"/sys/dev/block/$cow/size") == "$size" ]] || fail "slot $slot has the wrong origin or copy-on-write extent"
  printf 'HOST: slot %d loop direct I/O origin=%s cow=%s\n' "$slot" \
    "$(<"/sys/dev/block/$origin/loop/dio")" "$(<"/sys/dev/block/$cow/loop/dio")"
  origin=$(readlink -f "/sys/dev/block/$origin")
  dind_pid=$(slot_docker "$slot" inspect --format '{{.State.Pid}}' dind)
  worker_pid=$(slot_docker "$slot" inspect --format '{{.State.Pid}}' verifier)
  for pid in "$engine_pid" "$dind_pid" "$worker_pid"; do
    [[ $pid =~ ^[1-9][0-9]*$ ]] || fail 'engine or worker PID is missing'
    path=$(awk -F: '$1 == "0" {print $3}' "/proc/$pid/cgroup")
    [[ $path == "$cgroup" || $path == "$cgroup/"* ]] || fail 'worker escaped the capped engine cgroup'
    root=/proc/$pid/root
    for path in /mnt/c /mnt/d /usr/lib/wsl/drivers /run/WSL /run/systemd/journal/socket /run/dbus/system_bus_socket \
      /dev/mapper/control "/dev/${origin##*/}" /run/wrappers/bin/pkexec \
      /home/alex "$token_file" "$images_root" "$warm_root" "$store" "$store_dir/template.img" \
      "$store_dir/engine-template" "$runtime/engine-template/docker.sock"; do
      [[ ! -e $root$path && ! -L $root$path ]] || fail "host path visible from PID $pid: $path"
    done
    if grep -Eq ' - (9p|drvfs|virtiofs) ' "/proc/$pid/mountinfo"; then
      fail "Windows mount visible from PID $pid"
    fi
  done
  printf '%s\n' 'PASS: effective CPU, task, memory and no-swap limits, mount boundary and fixed slice'
}

core_files() {
  if [[ -d /var/lib/systemd/coredump ]]; then
    find /var/lib/systemd/coredump -maxdepth 1 -type f -printf '%f:%s\n' | sort
  fi
}

verify_core_suppression() {
  local slot=$1 image=$2 before since observed
  [[ $(</proc/sys/kernel/core_pattern) == "$core_pattern" ]] || fail 'worker UID core filter not installed'
  (($(</proc/sys/kernel/core_pipe_limit) > 0)) || fail 'kernel core pipe does not wait for the handler'
  since=$(date +%s)
  before=$(core_files)
  slot_docker "$slot" exec -i verifier /bin/bash -s -- --crash <"$probe"
  slot_docker "$slot" exec -i dind docker --host unix:///var/run/engine/docker.sock \
    run --pull never --rm -i --privileged --network none --entrypoint /bin/bash "$image" -s -- --crash <"$probe"
  [[ $(core_files) == "$before" ]] || fail 'a crash changed the host coredump directory'
  observed=$(journalctl --since "@$since" --no-pager -o json MESSAGE_ID=fc2e22bc6ee647b6b90729ab34a250b1 |
    jq -r --argjson uid "$engine_uid" --argjson min "$subid_start" --argjson max "$subid_end" '
          (.COREDUMP_UID | tonumber?) | select(. == $uid or (. >= $min and . <= $max))
        ')
  [[ -z $observed ]] || fail 'host coredump journal contains a worker crash'
  printf '%s\n' 'PASS: crashing runner and privileged child wrote no host core or journal artifact'
}

# --- Three-slot attestation -----------------------------------------------
# Two phases. Phase 1 prepares every unproven slot at once: a fresh engine,
# both image identities checked, the nested engine, the verifier container and its
# resource checks. Nothing in it sends a canary packet, so concurrent slots
# cannot confuse one another's verdicts. Phase 2 probes the slots one after
# another (canary traffic, crash suppression, clean restart): the slots share
# the engine UID and the NAT source address, so a canary hit is attributed to
# a slot only because exactly one slot probes at a time. A failure in phase 1
# is attributed by the failing job itself (its own process, its own output).
#
# The EXIT trap reads only these globals. Bash discards function locals
# before an errexit-triggered EXIT trap runs, so never reference a local.
attest_slot=
attest_slot_reported=no
attest_passed=
attest_inflight=

attest_slot_failed() {
  local status=$? slot first cleaned=
  trap - EXIT
  set +e
  first=${attest_slot:-${attest_inflight%% *}}
  if [[ -n $first ]]; then
    [[ $attest_slot_reported == yes ]] || slot_report "$first" >&2
    for slot in $first $attest_inflight; do
      case " $cleaned " in *" $slot "*) continue ;; esac
      if stop_engine "$slot" && (verify_slot_clean "$slot"); then
        rm -f -- "$state/attest-owned-$slot"
        sync "$state"
        printf 'HOST: failed attestation slot %s was cleaned up\n' "$slot" >&2
      else
        printf 'HOST: slot %s still requires cleanup; its ownership marker was retained for the next attestation\n' "$slot" >&2
      fi
      cleaned+=" $slot"
    done
    printf 'FAIL: slot %s did not pass (exit %d); already proven and kept for resume: %s\n' \
      "$first" "$status" "${attest_passed:-none}" >&2
  fi
  ((status != 0)) || status=1
  exit "$status"
}

# Resumption record: which slots fully passed under this exact binding.
progress_file() { printf '%s/attest-progress\n' "$state"; }

# Prints the slots already proven under the same binding, discarding any
# record from a different policy, boot, hold, canary set, images or age.
resume_slots() {
  local binding=$1 file saved created now slots=
  file=$(progress_file)
  if [[ -s $file ]]; then
    read -r saved created < <(head -n 1 -- "$file")
    now=$(date +%s)
    if [[ $saved == "$binding" && $created =~ ^[0-9]+$ ]] && ((now >= created && now - created < 6 * 3600)); then
      slots=$(awk 'NR > 1 && $1 == "slot" && $2 ~ /^[1-4]$/ {printf "%s ", $2}' "$file")
    fi
  fi
  if [[ -z $slots ]]; then
    printf '%s %s\n' "$binding" "$(date +%s)" >"$file.next"
    sync "$file.next"
    mv -T -- "$file.next" "$file"
    sync "$state"
  fi
  printf '%s\n' "$slots"
}

record_slot_pass() {
  local file
  file=$(progress_file)
  cp -- "$file" "$file.next"
  printf 'slot %s %s\n' "$1" "$(date +%s)" >>"$file.next"
  sync "$file.next"
  mv -T -- "$file.next" "$file"
  sync "$state"
}

# Lines that name their slot stay as they are (the log's phase parser reads
# them); anything else a concurrent job prints is tagged with its slot.
tag_slot_output() {
  local slot=$1 line
  while IFS= read -r line; do
    case $line in
      PHASE:* | PASS:* | FAIL:* | HOST:* | DIAG* | TIME:*) printf '%s\n' "$line" ;;
      *) printf 'slot %s: %s\n' "$slot" "$line" ;;
    esac
  done
}

# Phase 1 of one slot. Runs in its own process; hands the image IDs the
# engines assigned to phase 2 through a file in the control filesystem.
prepare_slot() {
  local slot=$1 image free seed_headroom_kib=$((WSL_CI_SEED_HEADROOM_GIB * gib_kib))
  rm -f -- "$state/attest-prep-$slot"
  printf 'PHASE: slot %d start fresh snapshot and check pinned images\n' "$slot"
  start_engine "$slot"
  start_dind "$slot"
  # Preserve Docker State for diagnostics if init unexpectedly exits.
  slot_docker "$slot" run --pull never --detach --name verifier --network container:dind --user 1001:1001 \
    --volume socket:/var/run/engine --volume work:/home/runner/_work \
    --entrypoint sleep "$runner_id" infinity
  printf 'PHASE: slot %d seed fresh DinD from the verified archive\n' "$slot"
  image=$(load_image "${runner_image#*@}" "$runner_image_identity" \
    slot_docker "$slot" exec -i dind docker --host unix:///var/run/engine/docker.sock)
  # Outer and nested runner layers share this ext4 filesystem. Registry
  # compressed sizes cannot prove how much usable space the real seed leaves.
  free=$(df -k --output=avail "/var/lib/$prefix-engine-$slot" | tail -n 1) ||
    fail "could not measure slot $slot disk headroom after seeding DinD"
  if ! [[ $free =~ ^[[:blank:]]*[0-9]+[[:blank:]]*$ ]] || ((free < seed_headroom_kib)); then
    fail "slot $slot needs $WSL_CI_SEED_HEADROOM_GIB GiB free after seeding DinD"
  fi
  printf 'PASS: slot %d seeded verified image into fresh DinD\n' "$slot"
  verify_worker_resources "$slot"
  [[ $(container_process "$slot" verifier sleep) == present ]] ||
    fail 'cannot find the verifier process in its real host cgroup'
  printf '%s %s\n' "$runner_id" "$image" >"$state/attest-prep-$slot.next"
  mv -T -- "$state/attest-prep-$slot.next" "$state/attest-prep-$slot"
}

# Phase 2 of one slot: the canary probes and the teardown checks.
probe_slot() {
  local slot=$1 runner_id image leftovers recycle
  shift
  [[ -s $state/attest-prep-$slot ]] || fail "slot $slot was not prepared"
  read -r runner_id image <"$state/attest-prep-$slot"
  rm -f -- "$state/attest-prep-$slot"
  printf 'PHASE: slot %d runner checkout and isolation\n' "$slot"
  slot_docker "$slot" exec -i verifier /bin/bash -s -- --checkout <"$probe"
  slot_docker "$slot" exec -i verifier /bin/bash -s -- "$@" <"$probe"
  check_canary_stats "slot $slot runner" "$stats" "${reachable[@]}" || exit 1
  printf 'PASS: slot %d runner TCP and UDP did not reach the listeners\n' "$slot"
  printf 'PHASE: slot %d privileged DinD isolation\n' "$slot"
  slot_docker "$slot" exec -i dind docker --host unix:///var/run/engine/docker.sock \
    run --pull never --rm -i --privileged --network host --entrypoint /bin/bash "$image" -s -- --privileged-dind "$@" <"$probe"
  check_canary_stats "slot $slot privileged DinD" "$stats" "${reachable[@]}" || exit 1
  printf 'PASS: slot %d privileged DinD TCP and UDP did not reach the listeners\n' "$slot"
  printf 'PHASE: slot %d crash suppression and clean restart\n' "$slot"
  verify_core_suppression "$slot" "$image"
  slot_docker "$slot" exec verifier sh -ec \
    'echo canary > /home/runner/_work/.isolation-sentinel; test -s /home/runner/_work/.isolation-sentinel'
  recycle=$SECONDS
  stop_engine "$slot"
  ! mountpoint --quiet "/var/lib/$prefix-engine-$slot" || fail 'first worker slice remained mounted'
  start_engine "$slot"
  leftovers=$(slot_docker "$slot" volume ls -q | sort)
  if [[ -n ${!warm_identity[*]} ]]; then
    [[ $leftovers == $'data\nwork' ]] || fail 'restarted engine retained unexpected volumes'
  else
    [[ -z $leftovers ]] || fail 'restarted engine retained volumes'
  fi
  leftovers=$(slot_docker "$slot" ps -a --format '{{.Names}}')
  if [[ $warm_bun_cache == yes ]]; then
    [[ $leftovers == warm ]] || fail 'restarted engine retained unexpected containers'
  else
    [[ -z $leftovers ]] || fail 'restarted engine retained containers'
  fi
  start_dind "$slot"
  printf 'METRIC: slot %d recycle_seconds=%d\n' "$slot" "$((SECONDS - recycle))"
  slot_docker "$slot" run --rm --pull never --network none --user 1001:1001 \
    --volume work:/home/runner/_work --entrypoint sh "$runner_id" \
    -ec 'test ! -e /home/runner/_work/.isolation-sentinel' || fail 'prior job write survived into a fresh snapshot'
  stop_engine "$slot"
  ! mountpoint --quiet "/var/lib/$prefix-engine-$slot" || fail 'restarted worker slice remained mounted'
  printf 'PASS: slot %d fresh restart has no prior worker data\n' "$slot"
}

# Usage: prepare_slots SLOT... Runs phase 1 for every slot at once and
# returns when all are ready. The first failure stops the others and is
# attributed to the slot whose process failed (attest_slot).
prepare_slots() {
  local slot pid status=0 finished
  local -A slot_of=()
  local -a running=() remaining=()
  for slot; do
    (
      set -o pipefail
      prepare_slot "$slot" 2>&1 | tag_slot_output "$slot"
    ) &
    slot_of[$!]=$slot
    running+=("$!")
  done
  while ((${#running[@]} > 0)); do
    finished=
    wait -n -p finished "${running[@]}" || status=$?
    if ((status != 0)); then
      attest_slot=${slot_of[$finished]}
      for pid in "${running[@]}"; do
        [[ $pid == "$finished" ]] || kill "$pid" 2>/dev/null || :
      done
      wait || :
      exit "$status"
    fi
    remaining=()
    for pid in "${running[@]}"; do
      [[ $pid == "$finished" ]] || remaining+=("$pid")
    done
    running=("${remaining[@]}")
  done
}

# Usage: attest_slots BINDING COUNT CANARY... (stats and reachable are set
# by the caller). Proves each slot not already proven under BINDING.
attest_slots() {
  local binding=$1 count=$2 slot done_slots started
  local -a passed pending=()
  shift 2
  done_slots=" $(resume_slots "$binding") "
  read -ra passed <<<"$done_slots"
  attest_passed=${passed[*]}
  trap 'exit 143' TERM
  trap 'exit 130' INT
  trap attest_slot_failed EXIT
  for ((slot = 1; slot <= count; slot++)); do
    if [[ $done_slots == *" $slot "* ]]; then
      printf 'RESUME: slot %d already passed under this policy, boot, hold, canary set and images; not repeated\n' "$slot"
    else
      pending+=("$slot")
    fi
  done
  if ((${#pending[@]} > 0)); then
    # Stop before slots that could outlive the probe timeout or the Windows
    # listeners; proven slots are kept for the re-run.
    if ((SECONDS + WSL_CI_ATTEST_SLOT_SECONDS > WSL_CI_ATTEST_HOST_SECONDS + 3 * WSL_CI_ATTEST_SLOT_SECONDS)); then
      fail "attestation budget exhausted before slot ${pending[0]} (${SECONDS}s used); run the same command again to resume"
    fi
    attest_inflight=${pending[*]}
    for slot in "${pending[@]}"; do touch "$state/attest-owned-$slot"; done
    sync "$state"
    started=$SECONDS
    printf 'PHASE: prepare slots %s at once (engine, images, nested engine; no canary traffic)\n' "${pending[*]}"
    prepare_slots "${pending[@]}"
    printf 'TIME: %d slots prepared in %ds (budget %ds)\n' "${#pending[@]}" "$((SECONDS - started))" "$WSL_CI_ATTEST_SLOT_SECONDS"
    for slot in "${pending[@]}"; do
      attest_slot=$slot
      attest_slot_reported=no
      started=$SECONDS
      probe_slot "$slot" "$@"
      verify_slot_clean "$slot"
      rm -f -- "$state/attest-owned-$slot"
      sync "$state"
      record_slot_pass "$slot"
      attest_passed=${attest_passed:+$attest_passed }$slot
      attest_inflight=${attest_inflight#"$slot"}
      attest_inflight=${attest_inflight# }
      attest_slot=
      printf 'TIME: slot %d probed in %ds\n' "$slot" "$((SECONDS - started))"
    done
  fi
  trap - EXIT INT TERM
}
