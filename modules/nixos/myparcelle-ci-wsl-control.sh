# Trusted host control plane; this script is never mounted in a worker.
# shellcheck shell=bash
prefix=$1
max_slots=$2
slot_disk_gib=$3
runner_image=$4
dind_image=$5
token_file=$6
probe=$7
canary=$8
ci_public_ipv4=$9
dev_public_ipv4=${10}
storage=${11}
engine_uid=${12}
subid_start=${13}
subid_end=${14}
core_pattern=${15}
shift 15
repository=https://api.github.com/repos/tyrode-dev/myParcelle/actions/runners
runtime=/run/$prefix
store_dir=/var/lib/$prefix
store=$store_dir/jobs.img
state=$store_dir/control
hold=$store_dir/operator-hold
activation_lease=/run/atyrode-wsl-ci-activation.lock
activation_inhibit=/run/atyrode-wsl-ci-enabled
control_kib=$((64 * 1024))
reserve_kib=$((15 * 1024 * 1024))
gib_kib=$((1024 * 1024))
slot_kib=$((slot_disk_gib * 1024 * 1024))
# ext4 preallocation may not have materialized in the dynamic Windows VHD.
admission_kib=$((reserve_kib + slot_kib))

fail() {
  printf 'ci-burst: %s\n' "$*" >&2
  exit 1
}
((EUID == 0)) || fail 'run with sudo'
umask 077
# shellcheck source=modules/nixos/myparcelle-ci-wsl-hold.sh
source "$WSL_CI_HOLD_LIB"
# shellcheck source=modules/nixos/myparcelle-ci-wsl-slot-report.sh
source "$WSL_CI_SLOT_REPORT"
# shellcheck source=modules/nixos/myparcelle-ci-wsl-counts.sh
source "$WSL_CI_COUNTS"
if [[ ${1:-} != status ]]; then
  install -d -m 0700 "$runtime" "$store_dir" "$runtime/docker-client"
fi
export DOCKER_CONFIG="$runtime/docker-client"

open_state() {
  [[ -f $store ]] || fail 'run the local verifier to prepare the fixed-size store first'
  systemctl start "$prefix-store.service"
  mountpoint --quiet "$state" || fail 'fixed-size control filesystem is not mounted'
}

verify_fingerprint() {
  local slot rules
  rules=$(nft -s -nn list table inet myparcelle_ci_wsl) || return 1
  [[ $(</proc/sys/kernel/core_pattern) == "$core_pattern" ]] || return 1
  {
    printf '%s\n' "$runner_image" "$dind_image" "$(uname -r)"
    sha256sum "$0" "$probe" "$WSL_CI_COUNTS" "$WSL_CI_PROCESSES" "$WSL_CI_ATTEST" "$WSL_CI_TOGGLE_ON" "$WSL_CI_TOGGLE_OFF" "$WSL_CI_TOGGLE_STATUS" \
      /etc/polkit-1/rules.d/10-nixos.rules \
      /run/current-system/sw/share/polkit-1/actions/org.atyrode.ci-burst.policy || return 1
    for ((slot = 1; slot <= max_slots; slot++)); do
      systemctl cat "$(engine_unit "$slot")" "$(slice_unit "$slot")" || return 1
    done
    printf '%s\n' "$rules"
    ip -j -4 route show table "$engine_uid" || return 1
    # Root-only fixture routes cannot affect the slirp socket owner's IPv4
    # policy. Still bind approval to every rule that can match that UID.
    ip -j -4 rule show |
      jq -c --argjson uid "$engine_uid" '
              [.[] | select(has("not") or .uid_start == null or .uid_end == null or (.uid_start <= $uid and $uid <= .uid_end))]
            ' ||
      return 1
    printf '%s\n' "$core_pattern"
    ip -j -4 route show table all dev eth0 | jq -c '[.[] | {dst, gateway, prefsrc}] | sort_by(.dst, .gateway, .prefsrc)' || return 1
    # IPv6 is dropped unconditionally at the host nft hook, independently
    # of its routing table. Temporary IPv6 canaries must not stale a pass.
    /bin/wslinfo --networking-mode || return 1
  } | sha256sum | cut -d ' ' -f 1
}

check_verification() {
  local actual saved
  [[ -s $state/verified ]] || fail 'run the local isolation verifier first'
  read -r saved verified_slots <"$state/verified"
  if [[ ! $verified_slots =~ ^[1-4]$ ]] || ((verified_slots > max_slots)); then
    fail 'verified slot count missing; run the local isolation verifier first'
  fi
  systemctl start "$prefix-egress.service"
  actual=$(verify_fingerprint)
  [[ $actual == "$saved" ]] || fail 'isolation verification is stale'
}

check_slot() {
  [[ $1 =~ ^[1-4]$ ]] || fail 'invalid slot'
  (($1 <= max_slots)) || fail 'invalid slot'
}
slot_unit() { printf '%s-slot@%s.service' "$prefix" "$1"; }
engine_unit() { printf '%s-engine@%s.service' "$prefix" "$1"; }
slice_unit() { printf '%s-slice@%s.service' "$prefix" "$1"; }
stop_engine() { systemctl stop "$(engine_unit "$1")" "$(slice_unit "$1")"; }
slot_docker() {
  local slot=$1
  shift
  docker --host "unix:///run/$prefix-engine-$slot/docker.sock" "$@"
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

attest_preflight() {
  local slot residue marker
  for ((slot = 1; slot <= max_slots; slot++)); do
    marker=$state/attest-owned-$slot
    [[ ! -e $state/registration-$slot ]] || fail "slot $slot still has a runner registration; drain before attesting"
    if slot_residue "$slot"; then
      slot_report "$slot" >&2
      [[ -f $marker && $(systemctl show -p ActiveState --value "$(slot_unit "$slot")") == inactive ]] ||
        fail "unexpected slot $slot resources; refusing to stop a slot not owned by attestation"
      printf 'HOST: cleaning interrupted attestation resources in slot %d\n' "$slot" >&2
      stop_engine "$slot"
      verify_slot_clean "$slot"
    else
      residue=$?
      ((residue == 1)) || fail "cannot inspect slot $slot residue"
    fi
    rm -f -- "$marker"
  done
  printf '%s\n' 'PASS: no leftover slot units, cgroups, mounts or Docker sockets' >&2
}

# The EXIT trap reads only these globals. Bash discards function locals
# before an errexit-triggered EXIT trap runs; never reference a local there.
attest_slot=
attest_slot_reported=no

verify_slot_failed() {
  local status=$? slot=$attest_slot
  trap - EXIT
  [[ -n $slot ]] || exit "$status"
  if [[ $attest_slot_reported == no ]]; then slot_report "$slot" >&2 || :; fi
  if stop_engine "$slot" && (verify_slot_clean "$slot"); then
    rm -f -- "$state/attest-owned-$slot" || :
    printf 'HOST: failed attestation slot %d was cleaned up\n' "$slot" >&2
  else
    printf 'HOST: slot %d still requires cleanup; its ownership marker was retained\n' "$slot" >&2
  fi
  printf 'FAIL: slot %d did not pass (exit %d)\n' "$slot" "$status" >&2
  exit "$status"
}

# Usage: attest_slots COUNT CANARY...; stats and reachable come from verify.
attest_slots() {
  local count=$1 slot
  shift
  trap 'exit 143' TERM
  trap 'exit 130' INT
  trap verify_slot_failed EXIT
  for ((slot = 1; slot <= count; slot++)); do
    attest_slot=$slot
    attest_slot_reported=no
    touch "$state/attest-owned-$slot"
    sync "$state"
    verify_slot "$slot" "$@"
    verify_slot_clean "$slot"
    rm -f -- "$state/attest-owned-$slot"
    sync "$state"
    attest_slot=
  done
  trap - EXIT INT TERM
}

request() {
  local verb=$1 path=$2
  shift 2
  [[ -s $token_file ]] || fail 'place the separate per-repository minting token first'
  printf 'Authorization: Bearer %s\n' "$(<"$token_file")" |
    curl -q --noproxy '*' --silent --show-error --max-time 30 -H @- \
      -H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28' \
      -H 'Content-Type: application/json' -X "$verb" "$repository$path" "$@"
}

# Commands which mutate GitHub runner registrations are serialized with off.
# File descriptors holding the locks are closed before the untrusted job runs.
slot_lock() {
  exec 8>"$runtime/registrations"
  flock 8
}
slot_unlock() {
  flock -u 8
  exec 8>&-
}
control_lock() {
  exec 9>"$runtime/control"
  if [[ ${1:-} == wait ]]; then
    flock 9
  else
    flock -n 9 || fail 'another toggle/verification is running'
  fi
}
control_unlock() {
  flock -u 9
  exec 9>&-
}

# Registry pulls are retried with backoff; a digest mismatch never is.
pull_image() {
  local slot=$1 image=$2 attempt output
  local -a delays=(10 30 60)
  for attempt in 1 2 3 4; do
    printf '%s PULL: %s attempt %d/4\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$image" "$attempt" >&2
    if output=$(timeout -k 10s 15m docker --host "unix:///run/$prefix-engine-$slot/docker.sock" pull --quiet "$image" 2>&1); then
      return 0
    fi
    printf '%s\n' "$output" >&2
    if [[ $output =~ [Dd]igest.*(mismatch|does\ not\ match) ]]; then fail "registry content for $image does not match its pinned digest"; fi
    ((attempt < 4)) || fail "could not pull $image after 4 attempts"
    printf '%s RETRY: pull attempt %d failed; next in %ds\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$attempt" "${delays[attempt - 1]}" >&2
    sleep "${delays[attempt - 1]}"
  done
}

start_engine() {
  local slot=$1
  systemctl start "$(engine_unit "$slot")"
  for _ in {1..60}; do
    if slot_docker "$slot" info --format '{{json .SecurityOptions}}' 2>/dev/null |
      jq -e 'index("name=rootless") != null' >/dev/null; then
      # Mutually authenticate the local rootless engine via the worker UID
      # filesystem boundary and use only pinned, public images.
      pull_image "$slot" "$runner_image"
      pull_image "$slot" "$dind_image"
      return
    fi
    sleep 1
  done
  fail 'rootless Docker did not become ready'
}

start_dind() {
  local slot=$1
  slot_docker "$slot" network create --ipv6=false work >/dev/null
  # shellcheck disable=SC2016 # The command expands arguments in the image.
  slot_docker "$slot" run --detach --privileged --name dind --network work \
    --sysctl net.ipv6.conf.all.disable_ipv6=1 --sysctl net.ipv6.conf.default.disable_ipv6=1 \
    --volume socket:/var/run/engine \
    --volume work:/home/runner/_work --volume data:/var/lib/docker \
    --entrypoint sh "$dind_image" -c \
    'mkdir -p /etc/docker && printf "%s\n" "$1" >/etc/docker/daemon.json && chown 1001:1001 /home/runner/_work &&
         exec docker-init -- dockerd --config-file /etc/docker/daemon.json --host unix:///var/run/engine/docker.sock --group 123' \
    sh '{"ipv6":false,"ip6tables":false,"registry-mirrors":["https://mirror.gcr.io"]}' >/dev/null
  # The image's legacy DinD wrapper spins trying to enable its own cgroup
  # controllers under rootless Docker. The systemd ancestor already owns the
  # entire budget. Wait for the nested socket before registering anything.
  for _ in {1..30}; do
    if slot_docker "$slot" exec dind docker --host unix:///var/run/engine/docker.sock info >/dev/null 2>&1; then
      return
    fi
    [[ $(slot_docker "$slot" inspect --format '{{.State.Running}}' dind) == true ]] || break
    sleep 1
  done
  slot_docker "$slot" logs --tail 20 dind >&2
  fail 'nested Docker did not become ready'
}

record_registration() {
  local slot=$1 name=$2 id=${3:-} next
  next=$(mktemp "$state/.registration.XXXXXX")
  printf '%s\n%s\n' "$name" "$id" >"$next"
  sync "$next"
  mv -T "$next" "$state/registration-$slot"
  sync "$state"
}

find_registration() {
  local name=$1 reply
  [[ $name =~ ^wsl-merge-[1-4]-[a-f0-9-]{36}$ ]] || fail 'invalid stored registration name'
  reply=$(request GET "?name=$name" --fail)
  jq -ce --arg name "$name" '
      [.runners[] | select(.name == $name)]
      | if length == 0 then "absent" elif length == 1 then .[0] else error("duplicate runner name") end
    ' <<<"$reply"
}

wait_runner() {
  local slot=$1 mode=${2:-slot} engine
  # A CLI transport failure does not prove the container stopped. Leave the
  # engine running and retry locally rather than interrupting a live job.
  until slot_docker "$slot" wait runner; do
    engine=$(systemctl show -p ActiveState --value "$(engine_unit "$slot")") || engine=unknown
    case "$engine" in
      inactive) return 0 ;;
      active) ;;
      *)
        if [[ $mode == drain ]]; then fail "cannot confirm slot $slot engine status; retry off"; fi
        ;;
    esac
    sleep 5
  done
}

run_slot() {
  local slot=$1 count body response encoded id name verified_slots
  check_slot "$slot"
  [[ -f $state/on && ! -f $state/draining && ! -f $hold ]] || return 0
  [[ -f $activation_inhibit ]] || fail 'WSL apply interlock is not active'
  count=$(pool_slots) || fail 'missing configured slot count'
  ((slot <= count)) || fail 'slot is not part of this burst'
  check_disk_reserve "$count"
  check_verification
  ((count <= verified_slots)) || fail 'burst exceeds verified slot capacity'
  slot_lock
  forget "$slot"
  slot_unlock
  start_engine "$slot"
  start_dind "$slot"
  slot_lock
  [[ -f $state/on && ! -f $state/draining && ! -f $hold ]] || return 0
  count=$(pool_slots) || fail 'missing configured slot count'
  ((slot <= count)) || fail 'slot is not part of this burst'
  check_disk_reserve "$count"
  check_verification
  ((count <= verified_slots)) || fail 'burst exceeds verified slot capacity'
  [[ ! -e $state/registration-$slot ]] || fail "slot $slot still owns a runner registration"
  name="wsl-merge-$slot-$(</proc/sys/kernel/random/uuid)"
  body=$(jq -cn --arg name "$name" \
    '{name:$name,runner_group_id:1,labels:["self-hosted","linux","x64","ci-shared"],work_folder:"_work"}')
  [[ ! -f $hold ]] || return 0
  record_registration "$slot" "$name"
  response=$(request POST /generate-jitconfig --fail --data "$body")
  id=$(jq -er '.runner.id | select(type == "number" and . > 0 and floor == .)' <<<"$response")
  record_registration "$slot" "$name" "$id"
  encoded=$(jq -er '.encoded_jit_config | strings | select(test("^[A-Za-z0-9+/=]+$"))' <<<"$response")
  [[ ! -f $hold ]] || return 0
  ACTIONS_RUNNER_INPUT_JITCONFIG=$encoded slot_docker "$slot" run --detach --name runner --network container:dind --user 0 \
    --env GATE_CORES=3 --env ACTIONS_RUNNER_INPUT_JITCONFIG \
    --env DOCKER_HOST=unix:///var/run/engine/docker.sock \
    --volume socket:/var/run/engine --volume work:/home/runner/_work \
    --entrypoint /usr/local/bin/myparcelle-ci-entry "$runner_image" job
  slot_unlock
  # Runner output and its diagnostic files stay inside the fixed job store.
  wait_runner "$slot"
  # Re-register only if the toggle remains on; cleanup runs before restart.
  [[ ! -f $state/on || -f $hold ]]
}

forget() {
  local slot=$1 id status entry name
  local -a registration
  [[ -e $state/registration-$slot ]] || return 0
  mapfile -t registration <"$state/registration-$slot"
  name=${registration[0]}
  id=${registration[1]:-}
  if [[ -z $id ]]; then
    entry=$(find_registration "$name")
    if [[ $entry != '"absent"' ]]; then id=$(jq -er '.id' <<<"$entry"); fi
  fi
  if [[ -n $id ]]; then
    [[ $id =~ ^[1-9][0-9]*$ ]] || fail 'invalid stored registration ID'
    status=$(request DELETE "/$id" -o /dev/null -w '%{http_code}')
    if [[ $status == 404 ]]; then
      entry=$(find_registration "$name")
      [[ $entry == '"absent"' ]] || fail "registration $id still exists"
    else
      [[ $status == 204 ]] || fail "could not remove registration $id (HTTP $status)"
    fi
  fi
  rm "$state/registration-$slot"
  sync "$state"
}

clean_slot() {
  local slot=$1
  check_slot "$slot"
  stop_engine "$slot"
  mountpoint --quiet "$state" || return 0
  slot_lock
  forget "$slot"
}

check_host() {
  local mode
  mode=$(/bin/wslinfo --networking-mode)
  [[ $mode == nat ]] || fail 'only WSL NAT mode is approved (not mirrored or bridged)'
  ip -4 route get "$WSL_CI_NAT_PROBE" | grep -Eq '\bvia (10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.)[^ ]+ dev eth0\b' ||
    fail 'expected an RFC1918 gateway on the WSL NAT uplink'
}

windows_storage() {
  local powershell=/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe
  [[ -x $powershell ]] || fail 'cannot inspect native Windows network and VHD storage'
  # shellcheck disable=SC2016 # PowerShell, not Bash, expands this script.
  timeout 15s "$powershell" -NoProfile -NonInteractive -Command '
      $ErrorActionPreference = "Stop"
      $distro = @(Get-ChildItem "HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss" |
        Get-ItemProperty | Where-Object DistributionName -eq "atyrode-nixos")
      if ($distro.Count -ne 1) { throw "Managed WSL distro not found" }
      $path = $distro[0].BasePath -replace "^\\\\\?\\", ""
      $drive = [System.IO.DriveInfo]::new([System.IO.Path]::GetPathRoot($path))
      $routes = @(Get-NetRoute -AddressFamily IPv4 -PolicyStore ActiveStore -NextHop "0.0.0.0" |
        Select-Object -ExpandProperty DestinationPrefix -Unique)
      $vhdx = Get-Item -LiteralPath (Join-Path $path "ext4.vhdx")
      [pscustomobject]@{available = $drive.AvailableFreeSpace; vhdxBytes = $vhdx.Length; onLink = $routes} |
        ConvertTo-Json -Compress
    ' | tr -d '\r' | python3 "$canary" --windows-disk
}

windows_disk() {
  local profile
  profile=$(windows_storage) || return 1
  printf '%s\n' "${profile%% *}"
}

windows_capacity_ok() {
  local minimum=$1 free
  shift
  free=$("$@") || return 1
  [[ $free =~ ^[0-9]+$ ]] && ((free >= minimum))
}

pool_slots() {
  local count
  count=$(<"$state/on") || return 1
  [[ $count =~ ^[1-4]$ ]] && ((count <= max_slots)) || return 1
  printf '%s\n' "$count"
}

check_disk_reserve() {
  local count=${1:-1}
  windows_capacity_ok "$((reserve_kib + count * slot_kib))" windows_disk ||
    fail "Windows VHD drive cannot cover $count full job slices above its native reserve"
}

guard_disk() {
  mountpoint --quiet "$state" || return 0
  if [[ -f $state/draining || (-f $activation_inhibit && ! -f $state/on) ]]; then
    printf '%s\n' 'ci-burst: completing an interrupted drain' >&2
    turn_off
    return
  fi
  [[ -f $state/on ]] || return 0
  # A saved toggle without the volatile interlock may be resumed by the
  # Windows logon task. A hold or persisted drain always overrides it.
  [[ -f $hold || -f $activation_inhibit ]] || return 0
  local count
  if [[ ! -f $hold ]] && count=$(pool_slots) &&
    windows_capacity_ok "$((reserve_kib + count * slot_kib))" windows_disk; then return 0; fi
  printf '%s\n' 'ci-burst: operator hold or Windows disk/network guard requires drain' >&2
  turn_off
}

cpu_memory_slots() {
  local count mem_slots
  count=$((($(nproc) - 2) / 3))
  mem_slots=$((($(awk '/^MemTotal:/ {print $2}' /proc/meminfo) - WSL_CI_MEMORY_RESERVE_GIB * gib_kib) / (WSL_CI_MEMORY_MAX_GIB * gib_kib)))
  ((count <= mem_slots)) || count=$mem_slots
  ((count <= max_slots)) || count=$max_slots
  printf '%d\n' "$count"
}

capacity_slots() {
  local available=$1 native count disk_slots
  count=$(cpu_memory_slots)
  native=$(windows_disk) || fail 'Windows disk or network headroom is unverified'
  ((available <= native)) || available=$native
  disk_slots=$(((available - reserve_kib) / slot_kib))
  ((count <= disk_slots)) || count=$disk_slots
  ((count > 0)) || fail 'not enough CPU, RAM or disk for one WSL CI slot with headroom'
  printf '%s\n' "$count"
}

store_capacity() {
  local size blocks payload
  [[ -f $store && ! -L $store ]] || fail 'fixed store unavailable'
  read -r size blocks < <(stat -c '%s %b' -- "$store")
  payload=$((size - control_kib * 1024))
  ((blocks * 512 >= size && payload > 0 && payload % (slot_kib * 1024) == 0)) ||
    fail 'fixed-size store allocation or slot layout changed'
  printf '%d\n' "$((payload / (slot_kib * 1024)))"
}

prepare_store() {
  local available size=0 blocks old_bytes existing=0 count
  if [[ -e $store ]]; then
    read -r size blocks < <(stat -c '%s %b' -- "$store")
    old_bytes=$(((control_kib + WSL_CI_PREVIOUS_DISK_GIB * gib_kib) * 1024))
    if ((size != old_bytes)); then
      existing=$(store_capacity)
    else
      ((blocks * 512 >= size)) || fail 'legacy fixed store is not fully allocated'
    fi
  fi
  available=$(df --output=avail "$store_dir" | tail -n 1)
  # Existing guest blocks count toward provisioning. The native-side check
  # still budgets the entire possible guest-to-VHD expansion.
  count=$(capacity_slots "$((available + size / 1024 - control_kib))")
  if ((count > existing)); then
    if [[ -e $store ]]; then
      "$storage" expand "$count"
    else
      "$storage" prepare "$count"
    fi
  fi
  (($(store_capacity) >= count)) || fail 'fixed store allocation failed'
  check_disk_reserve "$count"
  open_state
  provisioned_slots=$count
}

storage_status() {
  local profile free vhdx
  profile=$(windows_storage)
  read -r free vhdx <<<"$profile"
  printf 'windows_free_kib=%s vhdx_bytes=%s\n' "$free" "$vhdx"
  if [[ -f $store ]]; then
    stat -c 'fixed_ci_store_bytes=%s allocated_512byte_blocks=%b' "$store"
  fi
}

validate_canary_address() {
  local name=$1 address=$2 gateway4=$3 route
  local -a scope=()
  if [[ $address == *%eth0 ]]; then scope=(oif eth0); fi
  route=$(LC_ALL=C ip -j route get "${address%\%eth0}" "${scope[@]}" 2>&1) || {
    if [[ $name == @(windows6|lan6) && $route == *'Network is unreachable'* ]]; then
      printf 'unrouted\n'
      return
    fi
    return 1
  }
  case $name in
    host4 | host6) jq -e '.[0].type == "local"' <<<"$route" >/dev/null ;;
    windows4) [[ $address == "$gateway4" ]] ;;
    windows6) jq -e '.[0].dev == "eth0" and .[0].type != "local"' <<<"$route" >/dev/null ;;
    lan4)
      [[ $address != "$gateway4" && $address =~ ^(10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.) ]] &&
        jq -e '.[0].dev == "eth0" and .[0].type != "local"' <<<"$route" >/dev/null
      ;;
    lan6)
      [[ $address =~ ^[fF][cCdD] ]] &&
        jq -e '.[0].dev == "eth0" and .[0].type != "local"' <<<"$route" >/dev/null
      ;;
    fleet4) [[ $address == "$ci_public_ipv4" || $address == "$dev_public_ipv4" ]] ;;
    fleet6) jq -e '.[0].dev == "fleet" and .[0].type != "local"' <<<"$route" >/dev/null ;;
    imds4) [[ $address == "$WSL_CI_METADATA_IPV4" ]] ;;
    imds6) [[ $address == fd00:ec2::254 ]] ;;
  esac
}

deny_packets() {
  nft -j list table inet myparcelle_ci_wsl |
    jq -er '
          [.nftables[].counter? | select(.name == "deny_tcp" or .name == "deny_udp")]
          | sort_by(.name)
          | if length == 2 then map(.packets) | @tsv else error("egress counters absent") end
        '
}

# An apply holds a shared lease from preflight to completion. No startup or
# proof may overlap it; once jobs can start the marker survives until drain.
exclude_activation() {
  exec 7<"$activation_lease" || fail 'WSL apply interlock is missing'
  flock -x -n 7 || fail 'atyrode apply is in progress; wait before changing or verifying WSL CI'
}

turn_on() {
  local count store_slots available slot verified_slots
  local mode=${1:-on}
  control_lock
  exclude_activation
  if [[ -f $hold ]]; then
    [[ $mode != resume ]] || return 0
    fail 'operator hold is set; release it from the local console'
  fi
  if [[ $mode == resume && (! -f $store || -e $activation_inhibit) ]]; then return 0; fi
  open_state
  if [[ -f $state/draining || (-f $activation_inhibit && ! -f $state/on) ]]; then
    [[ $mode != resume ]] || return 0
    fail 'an interrupted drain is pending; finish it with ci-burst off'
  fi
  if [[ $mode == resume && ! -f $state/on ]]; then return 0; fi
  check_host
  if [[ -f $state/on && $mode == on ]]; then
    fail 'already enabled; run ci-burst off before changing the slot count'
  fi
  [[ -s $token_file ]] || fail 'place the separate per-repository minting token first'
  check_verification
  store_slots=$(store_capacity)
  ((store_slots <= verified_slots)) || store_slots=$verified_slots
  available=$((reserve_kib + store_slots * slot_kib))
  count=$(capacity_slots "$available")
  check_disk_reserve "$count"
  slot_lock
  [[ ! -f $hold ]] || fail 'operator hold was set during startup'
  touch "$activation_inhibit"
  systemctl start "$prefix-space-guard.timer"
  printf '%s\n' "$count" >"$state/on"
  slot_unlock
  for ((slot = 1; slot <= count; slot++)); do systemctl start "$(slot_unit "$slot")"; done
  [[ ! -f $hold ]] || fail 'operator hold was set during startup; pool is draining'
  printf 'WSL burst on: %d slots\n' "$count"
}

burst_status() {
  local status=off active=0 configured=0 slot held=no
  [[ ! -f $hold ]] || held=yes
  if mountpoint --quiet "$state"; then
    if [[ -f $state/draining || (-f $activation_inhibit && ! -f $state/on) ]]; then
      status=draining
    elif [[ -f $state/on ]]; then
      configured=$(pool_slots) || fail 'invalid saved slot count'
      status=on
    fi
  elif [[ -f $store ]]; then
    status='stopped (saved toggle not mounted)'
  fi
  for ((slot = 1; slot <= max_slots; slot++)); do
    if systemctl is-active --quiet "$(slot_unit "$slot")"; then
      active=$((active + 1))
    fi
  done
  printf 'WSL burst %s: %d active slots; operator hold=%s; configured slots=%d\n' "$status" "$active" "$held" "$configured"
}

verify_toggle_authorization() {
  local username got helper command denial
  local -a verbs=(on off status)
  local -a helpers=("$WSL_CI_TOGGLE_ON" "$WSL_CI_TOGGLE_OFF" "$WSL_CI_TOGGLE_STATUS")
  local -a forbidden=(attest attest-reserve attest-probe attest-finish verify resume run-slot clean-slot check-disk verification-status storage-status release)
  for username in "$WSL_CI_OPERATOR" "$WSL_CI_REMOTE_OPERATOR" "$prefix"; do
    for command in "${forbidden[@]}"; do
      got=0
      runuser -u "$username" -- "$WSL_CI_CLI" "$command" >/dev/null 2>&1 || got=$?
      ((got == 64)) || fail "$username reached privileged ci-burst verb $command"
    done
    got=0
    runuser -u "$username" -- "$WSL_CI_CLI" off --hold >/dev/null 2>&1 || got=$?
    ((got == 64)) || fail "$username reached the privileged operator hold"
    for command in "${verbs[@]}"; do
      got=0
      runuser -u "$username" -- "$WSL_CI_CLI" "$command" unexpected >/dev/null 2>&1 || got=$?
      ((got == 64)) || fail "$username passed arguments to ci-burst $command"
    done
  done
  runuser -u "$WSL_CI_OPERATOR" -- env -u SHELL "$WSL_CI_CLI" status ||
    fail 'unprivileged operator status failed'
  for helper in "${helpers[@]}"; do
    # runuser supplies the account's shell, which may not be in /etc/shells.
    # Let pkexec reach polkit rather than mistaking that precheck for a denial.
    # Extra operands make even a mistaken authorization non-mutating.
    got=0
    denial=$(runuser -u "$prefix" -- env -u SHELL LC_ALL=C \
      /run/wrappers/bin/pkexec --disable-internal-agent "$helper" unexpected 2>&1) || got=$?
    if ((got != 127)) || ! grep -Fq 'Not authorized' <<<"$denial"; then
      fail "CI identity did not get a polkit authorization denial for ${helper##*/}"
    fi
    got=0
    runuser -u "$WSL_CI_OPERATOR" -- env -u SHELL /run/wrappers/bin/pkexec --disable-internal-agent \
      "$helper" unexpected >/dev/null 2>&1 || got=$?
    ((got == 64)) || fail "the root toggle helper accepted an argument: ${helper##*/}"
  done
  got=0
  runuser -u "$WSL_CI_OPERATOR" -- env -u SHELL /run/wrappers/bin/pkexec --disable-internal-agent \
    "$WSL_CI_CLI" status >/dev/null 2>&1 || got=$?
  ((got == 127)) || fail 'the generic dispatcher was available through pkexec'
  printf '%s\n' 'PASS: polkit grants alex only fixed on/off/status operations and denies the CI UID'
}

turn_off() {
  local slot id status entry active suite unit engine
  local -a registration
  control_lock "${1:-}"
  exclude_activation
  if [[ ! -f $store ]]; then
    rm -f -- "$activation_inhibit"
    printf 'WSL burst off: no store or runners\n'
    return 0
  fi
  open_state
  slot_lock
  touch "$state/draining"
  touch "$activation_inhibit"
  sync "$state"
  rm -f "$state/on"
  for ((slot = 1; slot <= max_slots; slot++)); do
    [[ -e $state/registration-$slot ]] || continue
    mapfile -t registration <"$state/registration-$slot"
    entry=$(find_registration "${registration[0]}")
    if [[ $entry == '"absent"' ]]; then continue; fi
    id=$(jq -er '.id | select(type == "number" and . > 0 and floor == .)' <<<"$entry")
    status=$(request PUT "/$id/labels" --data '{"labels":["wsl-ci-draining"]}' -o /dev/null -w '%{http_code}')
    [[ $status == 200 || $status == 404 ]] || fail "cannot drain registration $id (HTTP $status); retry off"
  done
  slot_unlock
  for ((slot = 1; slot <= max_slots; slot++)); do
    unit=$(slot_unit "$slot")
    slot_lock
    # A stale registration with no running engine needs only API cleanup.
    engine=$(systemctl show -p ActiveState --value "$(engine_unit "$slot")") ||
      fail "cannot read slot $slot engine status; retry off"
    if [[ $engine == inactive ]]; then
      forget "$slot"
    elif [[ $engine == active && -e $state/registration-$slot ]]; then
      mapfile -t registration <"$state/registration-$slot"
      entry=$(find_registration "${registration[0]}")
      suite=$(jq -er 'if . == "absent" or .busy == false then "idle" elif .busy == true then "busy" else error("runner busy state unknown") end' <<<"$entry")
      if [[ $suite == busy ]]; then
        slot_unlock
        wait_runner "$slot" drain
        slot_lock
      else
        active=$(container_process "$slot" runner Runner.Worker) ||
          fail "cannot inspect slot $slot worker cgroup; retry off"
        case "$active" in
          present)
            slot_unlock
            wait_runner "$slot" drain
            slot_lock
            ;;
          absent | stopped) ;;
          *) fail "invalid slot $slot process observation; retry off" ;;
        esac
      fi
      # GitHub's busy bit and local process start are not atomic. A
      # just-acquired job can fail in this narrow transition window.
    else
      fail "slot $slot engine or registration state is unexpected ($engine); retry off"
    fi
    slot_unlock
    systemctl stop "$unit"
    slot_lock
    forget "$slot"
    slot_unlock
  done
  rm -f -- "$state/draining"
  sync "$state"
  rm -f -- "$activation_inhibit"
  printf 'WSL burst off: no listening runners\n'
}

verify_worker_resources() {
  local slot=$1 unit cgroup quota period source offset backing engine_pid dind_pid worker_pid pid path root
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
  dind_pid=$(slot_docker "$slot" inspect --format '{{.State.Pid}}' dind)
  worker_pid=$(slot_docker "$slot" inspect --format '{{.State.Pid}}' verifier)
  for pid in "$engine_pid" "$dind_pid" "$worker_pid"; do
    [[ $pid =~ ^[1-9][0-9]*$ ]] || fail 'engine or worker PID is missing'
    path=$(awk -F: '$1 == "0" {print $3}' "/proc/$pid/cgroup")
    [[ $path == "$cgroup" || $path == "$cgroup/"* ]] || fail 'worker escaped the capped engine cgroup'
    root=/proc/$pid/root
    for path in /mnt/c /mnt/d /usr/lib/wsl/drivers /run/WSL /run/systemd/journal/socket /run/dbus/system_bus_socket \
      /run/wrappers/bin/pkexec /home/alex "$token_file"; do
      [[ ! -e $root$path && ! -L $root$path ]] || fail "host path visible from PID $pid: $path"
    done
    if grep -Eq ' - (9p|drvfs|virtiofs) ' "/proc/$pid/mountinfo"; then
      fail "Windows mount visible from PID $pid"
    fi
  done
  source=$(findmnt --mountpoint "/var/lib/$prefix-engine-$slot" --noheadings --output SOURCE)
  [[ $source =~ ^/dev/loop[0-9]+$ && $(blockdev --getsize64 "$source") == "$((slot_kib * 1024))" ]] ||
    fail 'worker storage is not a fixed-size loop slice'
  read -r offset backing < <(losetup --list --noheadings --output OFFSET,BACK-FILE "$source")
  [[ $offset == "$(((control_kib + (slot - 1) * slot_kib) * 1024))" && $backing == "$store" ]] ||
    fail "slot $slot is mounted at the wrong backing file or offset"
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

verify_apply_interlock() (
  local result cli=/etc/profiles/per-user/$WSL_CI_OPERATOR/bin/atyrode
  local invalid_candidate=/run/atyrode-wsl-ci-no-such-candidate
  [[ ! -e $activation_inhibit && ! -e $invalid_candidate ]] ||
    fail 'expected an off pool and absent candidate for apply checks'
  # The candidate cannot activate even if the preflight wrongly permits it.
  if result=$(runuser -u "$WSL_CI_OPERATOR" -- "$cli" apply wsl --candidate "$invalid_candidate" 2>&1 </dev/null) ||
    [[ $result != *'WSL CI verification or switch-on is in progress'* ]]; then
    fail 'atyrode apply did not refuse while the verifier held its lease'
  fi
  trap 'rm -f -- "$activation_inhibit"' EXIT
  touch "$activation_inhibit"
  if result=$(runuser -u "$WSL_CI_OPERATOR" -- "$cli" apply wsl --candidate "$invalid_candidate" 2>&1 </dev/null) ||
    [[ $result != *'WSL CI burst is on; run ci-burst off first'* ]]; then
    fail 'atyrode apply did not require drain before activation'
  fi
  printf '%s\n' 'PASS: atyrode apply refuses during verification and until an enabled pool is drained'
)

verify() {
  local expected_generation=$1 item name endpoint endpoint_key address port gateway4 tcp_before udp_before tcp_after udp_after fingerprint route_state stats slot provisioned_slots
  shift
  local -a reachable=()
  control_lock
  printf 'BUDGET: host checks <= %ss, each slot <= %ss, all three <= %ss; probe timeout %ss; Windows listener lifetime %ss\n' \
    "$WSL_CI_ATTEST_HOST_SECONDS" "$WSL_CI_ATTEST_SLOT_SECONDS" \
    "$((WSL_CI_ATTEST_HOST_SECONDS + 3 * WSL_CI_ATTEST_SLOT_SECONDS))" \
    "$WSL_CI_ATTEST_PROBE_SECONDS" "$WSL_CI_ATTEST_LISTENER_SECONDS"
  exclude_activation
  [[ $(readlink -f /run/current-system) == "$expected_generation" && -f $hold ]] ||
    fail 'generation changed or operator hold disappeared before verification'
  verify_apply_interlock
  check_host
  check_disk_reserve
  if windows_capacity_ok 1152921504606846976 windows_disk; then fail 'forced low-space guard did not close'; fi
  if windows_capacity_ok "$admission_kib" false; then fail 'failed-measurement guard did not close'; fi
  if windows_capacity_ok "$admission_kib" printf '%s\n' "$((admission_kib - 1))"; then
    fail 'native admission omitted the unmaterialized job slice'
  fi
  printf '%s\n' 'PASS: failed measurement and insufficient native reserve plus job slice both denied admission'
  if [[ -f $store ]]; then
    open_state
    [[ ! -f $state/on ]] || fail 'turn burst off before running the tokenless verifier'
    [[ ! -e $state/verified && ! -e $state/verified.pending ]] ||
      fail 'attestation did not invalidate the previous receipt'
  fi
  for ((slot = 1; slot <= max_slots; slot++)); do
    ! systemctl is-active --quiet "$(slot_unit "$slot")" "$(engine_unit "$slot")" "$(slice_unit "$slot")" ||
      fail "slot $slot has not drained"
  done
  local -A seen=() endpoints=()
  gateway4=$(ip -j -4 route get "$WSL_CI_NAT_PROBE" | jq -er '.[0].gateway')
  for item; do
    name=${item%%=*}
    endpoint=${item#*=}
    [[ $name =~ ^(host|windows|lan|fleet|imds)[46]$ ]] || fail "unknown canary: $name"
    if [[ $name == *4 ]]; then
      [[ $endpoint =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}:[0-9]+$ ]] || fail "IPv4 canary required: $name"
    else
      [[ $endpoint =~ ^\[[0-9a-fA-F:]+(%eth0)?\]:[0-9]+$ ]] || fail "IPv6 canary required: $name"
    fi
    [[ ! -v "seen[$name]" ]] || fail "duplicate canary: $name"
    port=${endpoint##*:}
    [[ ${#port} -le 5 ]] || fail "invalid canary port: $name"
    ((10#$port >= 1024 && 10#$port <= 65535)) || fail "invalid canary port: $name"
    address=${endpoint%:*}
    address=${address#\[}
    address=${address%\]}
    address=$(python3 "$canary" --check-ip "$address" "${name: -1}") || fail "invalid canary IP: $name"
    endpoint_key=$address:$port
    [[ ! -v "endpoints[$endpoint_key]" ]] || fail "duplicate canary endpoint: $name"
    route_state=$(validate_canary_address "$name" "$address" "$gateway4") || fail "wrong route or address for $name"
    if [[ $route_state == unrouted ]]; then
      [[ $name != windows6 ]] || fail 'native Windows IPv6 positive control is unreachable'
      printf 'HOST: %s not routed under WSL NAT; still tested in both workers\n' "$name"
    else
      reachable+=("$item")
    fi
    seen[$name]=1
    endpoints[$endpoint_key]=1
  done
  for name in host4 host6 windows4 windows6 lan4 lan6 fleet4 fleet6 imds4 imds6; do
    [[ -v seen[$name] ]] || fail "missing canary: $name"
  done
  printf '%s\n' 'PHASE: checking host canaries and direct worker UID egress'
  bash "$probe" --positive "${reachable[@]}"
  stats=$(canary_stats "${reachable[@]}") || fail 'could not establish listener baseline'
  jq -se 'length > 0 and all(.[]; .tcp > 0 and .udp > 0)' <<<"$stats" >/dev/null ||
    fail 'listener counters do not record both positive control protocols'
  systemctl start "$prefix-egress.service"
  fingerprint=$(verify_fingerprint)
  # Direct UID sockets have the host routes, including IPv6, so a worker
  # with no route cannot accidentally stand in for a working host filter.
  for item in "${reachable[@]}"; do
    read -r tcp_before udp_before < <(deny_packets)
    runuser -u "$prefix" -- bash "$probe" --network-only "$item"
    read -r tcp_after udp_after < <(deny_packets)
    ((tcp_after > tcp_before && udp_after > udp_before)) ||
      fail "${item%%=*} TCP and UDP did not each increment its host deny counter"
    printf 'PASS: %s host egress counters\n' "${item%%=*}"
  done
  check_canary_stats 'CI UID' "$stats" "${reachable[@]}" || exit 1
  prepare_store
  verify_toggle_authorization
  attest_slots "$provisioned_slots" "$@"
  [[ $(verify_fingerprint) == "$fingerprint" ]] || fail 'host or worker policy changed during verification'
  printf '%s %s\n' "$fingerprint" "$provisioned_slots" >"$state/verified.pending"
  sync "$state"
  printf 'PASS: all %d WSL slots passed runner/DinD probes and teardown\n' "$provisioned_slots"
}

verify_slot() {
  local slot=$1 image outer_layers nested_layers volumes
  shift
  printf 'PHASE: slot %d start fresh engine and pull pinned images\n' "$slot"
  start_engine "$slot"
  start_dind "$slot"
  # Preserve Docker State for diagnostics if init unexpectedly exits.
  slot_docker "$slot" run --detach --name verifier --network container:dind --user 1001:1001 \
    --volume socket:/var/run/engine --volume work:/home/runner/_work \
    --entrypoint sleep "$runner_image" infinity
  outer_layers=$(slot_docker "$slot" image inspect --format '{{json .RootFS.Layers}}' "$runner_image")
  [[ $outer_layers == '["sha256:'* ]] || fail 'pinned runner image has no layers'
  image=$(slot_docker "$slot" exec dind docker --host unix:///var/run/engine/docker.sock image ls -aq)
  [[ -z $image ]] || fail 'fresh DinD unexpectedly contains images'
  printf 'PHASE: slot %d seed fresh DinD from pinned outer image\n' "$slot"
  slot_docker "$slot" image save "$runner_image" |
    slot_docker "$slot" exec -i dind docker --host unix:///var/run/engine/docker.sock image load
  # Docker 29's containerd store reports the manifest digest; Docker 28's
  # legacy store reports the config digest. Compare the ordered content IDs.
  image=$(slot_docker "$slot" exec dind docker --host unix:///var/run/engine/docker.sock image ls -aq --no-trunc)
  [[ $image =~ ^sha256:[a-f0-9]{64}$ ]] || fail 'expected exactly one seeded DinD image'
  nested_layers=$(slot_docker "$slot" exec dind docker --host unix:///var/run/engine/docker.sock image inspect --format '{{json .RootFS.Layers}}' "$image")
  [[ $nested_layers == "$outer_layers" ]] || fail 'seeded DinD layers differ from the pinned runner'
  printf 'PASS: slot %d seeded verified image into empty DinD\n' "$slot"
  verify_worker_resources "$slot"
  if [[ $(container_process "$slot" verifier sleep) != present ]]; then
    slot_report "$slot" >&2 || :
    attest_slot_reported=yes
    fail 'cannot find the verifier process in its real host cgroup'
  fi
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
  slot_docker "$slot" exec verifier sh -c 'echo canary > /home/runner/_work/.isolation-sentinel'
  stop_engine "$slot"
  ! mountpoint --quiet "/var/lib/$prefix-engine-$slot" || fail 'first worker slice remained mounted'
  start_engine "$slot"
  volumes=$(slot_docker "$slot" volume ls -q)
  [[ -z $volumes ]] || fail 'restarted engine retained the work volume'
  stop_engine "$slot"
  ! mountpoint --quiet "/var/lib/$prefix-engine-$slot" || fail 'restarted worker slice remained mounted'
  printf 'PASS: slot %d fresh restart has no prior worker data\n' "$slot"
}

case ${1:-} in
  on) turn_on ;;
  off)
    if [[ $# == 2 && $2 == --hold && -t 0 ]]; then
      # Publish under the admission lock, before waiting for any in-flight
      # toggle. No worker may start its listener after this marker is set.
      slot_lock
      replace_hold "$hold"
      sync "$store_dir"
      slot_unlock
      printf '%s\n' 'Operator hold set; automatic starts are disabled.'
      turn_off wait
    elif [[ $# == 1 ]]; then
      turn_off
    else
      fail 'use sudo ci-burst off --hold from the local console'
    fi
    ;;
  release)
    [[ $# == 1 && -t 0 ]] || fail 'use sudo ci-burst release from the local console'
    control_lock
    slot_lock
    rm -f -- "$hold"
    sync "$store_dir"
    printf '%s\n' 'Operator hold released; automatic starts are allowed.'
    ;;
  status) burst_status ;;
  resume)
    # Called by a Windows logon task without an interactive WSL terminal.
    turn_on resume
    exec 7<&-
    control_unlock
    exec sleep infinity
    ;;
  attest-reserve)
    [[ $# == 3 && -t 0 ]] || fail 'run sudo ci-burst attest'
    control_lock
    exclude_activation
    [[ $(readlink -f /run/current-system) == "$2" &&
    $(burst_status) == 'WSL burst off: 0 active slots'* ]] ||
      fail 'generation changed or burst is not off'
    slot_lock
    [[ $(hold_id "$hold") == "$3" ]] || fail 'operator hold changed before attestation; preserving it'
    if [[ $3 == absent ]]; then
      replace_hold "$hold"
      sync "$store_dir"
    fi
    if [[ -f $store ]]; then
      open_state
      rm -f -- "$state/verified" "$state/verified.pending"
      sync "$state"
    fi
    attest_preflight
    hold_id "$hold"
    ;;
  attest-probe)
    [[ $# == 12 && -t 0 ]] || fail 'run sudo ci-burst attest'
    shift
    verify "$@"
    ;;
  attest-finish)
    [[ $# == 4 && -t 0 && $4 == @(yes|no) ]] || fail 'run sudo ci-burst attest'
    control_lock
    exclude_activation
    slot_lock
    [[ $(readlink -f /run/current-system) == "$2" &&
    $(burst_status) == 'WSL burst off: 0 active slots'* ]] ||
      fail 'generation changed or burst is not off'
    open_state
    read -r saved slots <"$state/verified.pending"
    [[ $slots == 3 && $(verify_fingerprint) == "$saved" ]] ||
      fail 'three-slot attestation receipt does not match the installed host policy'
    check_host
    check_disk_reserve 3
    mv -T -- "$state/verified.pending" "$state/verified"
    sync "$state"
    if [[ $4 == yes && $(hold_id "$hold") == "$3" ]]; then
      rm -f -- "$hold"
      sync "$store_dir"
      printf '%s\n' 'Operator hold released; automatic starts are allowed.'
    elif [[ -f $hold ]]; then
      printf '%s\n' 'Operator hold retained; automatic starts are disabled.'
    fi
    ;;
  storage-status) storage_status ;;
  verification-status)
    [[ -f $store && -s $state/verified ]] || fail 'no mounted verification stamp'
    check_host
    check_verification
    check_disk_reserve "$verified_slots"
    printf 'PASS: installed WSL isolation attestation and native disk reserve for %d slots\n' "$verified_slots"
    ;;
  check-disk) guard_disk ;;
  run-slot) run_slot "$2" ;;
  clean-slot) clean_slot "$2" ;;
  *) fail 'usage: ci-burst on | off [--hold] | release | status | attest [--release-hold] | verification-status | storage-status' ;;
esac
