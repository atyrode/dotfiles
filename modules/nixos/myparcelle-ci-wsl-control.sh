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
shift 11
repository=https://api.github.com/repos/tyrode-dev/myParcelle/actions/runners
runtime=/run/$prefix
store_dir=/var/lib/$prefix
store=$store_dir/jobs.img
state=$store_dir/control
control_kib=$((64 * 1024))
reserve_kib=$((15 * 1024 * 1024))
slot_kib=$((slot_disk_gib * 1024 * 1024))

fail() { printf 'ci-burst: %s\n' "$*" >&2; exit 1; }
(( EUID == 0 )) || fail 'run with sudo'
umask 077
install -d -m 0700 "$runtime" "$store_dir" "$runtime/docker-client"
export DOCKER_CONFIG="$runtime/docker-client"

open_state() {
    [[ -f $store ]] || fail 'run the local verifier to prepare the fixed-size store first'
    systemctl start "$prefix-store.service"
    mountpoint --quiet "$state" || fail 'fixed-size control filesystem is not mounted'
}

verify_fingerprint() {
    local slot rules
    rules=$(nft -s -nn list table inet myparcelle_ci_wsl) || return 1
    {
        printf '%s\n' "$runner_image" "$dind_image" "$(uname -r)" "$(sha256sum "$0" "$probe")"
        for ((slot=1; slot<=max_slots; slot++)); do
            systemctl cat "$(engine_unit "$slot")" || return 1
        done
        printf '%s\n' "$rules"
        ip -j -4 route show table all dev eth0 | jq -c '[.[] | {dst, gateway, prefsrc}] | sort_by(.dst, .gateway, .prefsrc)' || return 1
        ip -j -6 route show table all | jq -c '[.[] | {dst, dev, gateway}] | sort_by(.dst, .dev, .gateway)' || return 1
        /bin/wslinfo --networking-mode || return 1
    } | sha256sum | cut -d ' ' -f 1
}

check_verification() {
    local actual
    [[ -s $state/verified ]] || fail 'run the local isolation verifier first'
    systemctl start "$prefix-egress.service"
    actual=$(verify_fingerprint)
    [[ $actual == "$(<"$state/verified")" ]] || fail 'isolation verification is stale'
}

check_slot() { [[ $1 =~ ^[1-4]$ ]] && (( $1 <= max_slots )) || fail 'invalid slot'; }
slot_unit() { printf '%s-slot@%s.service' "$prefix" "$1"; }
engine_unit() { printf '%s-engine@%s.service' "$prefix" "$1"; }
slot_docker() {
    local slot=$1
    shift
    docker --host "unix:///run/$prefix-engine-$slot/docker.sock" "$@"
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
slot_lock() { exec 8>"$runtime/registrations"; flock 8; }
slot_unlock() { flock -u 8; exec 8>&-; }
control_lock() { exec 9>"$runtime/control"; flock -n 9 || fail 'another toggle/verification is running'; }
control_unlock() { flock -u 9; exec 9>&-; }

start_engine() {
    local slot=$1
    systemctl start "$(engine_unit "$slot")"
    for _ in {1..60}; do
        if slot_docker "$slot" info --format '{{json .SecurityOptions}}' 2>/dev/null |
            jq -e 'index("name=rootless") != null' >/dev/null; then
            # Mutually authenticate the local rootless engine via the worker UID
            # filesystem boundary and use only pinned, public images.
            slot_docker "$slot" pull --quiet "$runner_image"
            slot_docker "$slot" pull --quiet "$dind_image"
            return
        fi
        sleep 1
    done
    fail 'rootless Docker did not become ready'
}

start_dind() {
    local slot=$1
    slot_docker "$slot" network create --ipv6=false work >/dev/null
    slot_docker "$slot" run --detach --rm --privileged --name dind --network work \
        --sysctl net.ipv6.conf.all.disable_ipv6=1 --sysctl net.ipv6.conf.default.disable_ipv6=1 \
        --env DOCKER_TLS_CERTDIR= --volume socket:/var/run/engine \
        --volume work:/home/runner/_work --volume data:/var/lib/docker \
        --entrypoint sh "$dind_image" -c \
        'mkdir -p /etc/docker && printf "%s\n" "$1" >/etc/docker/daemon.json && chown 1001:1001 /home/runner/_work &&
         exec dockerd-entrypoint.sh dockerd --config-file /etc/docker/daemon.json --host unix:///var/run/engine/docker.sock --group 123' \
        sh '{"ipv6":false,"ip6tables":false,"registry-mirrors":["https://mirror.gcr.io"]}' >/dev/null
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
    local slot=$1
    # A CLI transport failure does not prove the container stopped. Leave the
    # engine running and retry locally rather than interrupting a live job.
    until slot_docker "$slot" wait runner; do
        systemctl is-active --quiet "$(engine_unit "$slot")" || return 0
        sleep 5
    done
}

run_slot() {
    local slot=$1 body response encoded id name
    check_slot "$slot"
    [[ -f $state/on ]] || return 0
    check_disk_reserve
    check_verification
    slot_lock
    forget "$slot"
    slot_unlock
    start_engine "$slot"
    start_dind "$slot"
    slot_lock
    [[ -f $state/on ]] || return 0
    check_disk_reserve
    check_verification
    [[ ! -e $state/registration-$slot ]] || fail "slot $slot still owns a runner registration"
    name="wsl-merge-$slot-$(</proc/sys/kernel/random/uuid)"
    body=$(jq -cn --arg name "$name" \
        '{name:$name,runner_group_id:1,labels:["self-hosted","linux","x64","ci-01"],work_folder:"_work"}')
    record_registration "$slot" "$name"
    response=$(request POST /generate-jitconfig --fail --data "$body")
    id=$(jq -er '.runner.id | select(type == "number" and . > 0 and floor == .)' <<<"$response")
    record_registration "$slot" "$name" "$id"
    encoded=$(jq -er '.encoded_jit_config | strings | select(test("^[A-Za-z0-9+/=]+$"))' <<<"$response")
    ACTIONS_RUNNER_INPUT_JITCONFIG=$encoded slot_docker "$slot" run --detach --name runner --network container:dind --user 0 \
        --env GATE_CORES=3 --env ACTIONS_RUNNER_INPUT_JITCONFIG \
        --env DOCKER_HOST=unix:///var/run/engine/docker.sock \
        --volume socket:/var/run/engine --volume work:/home/runner/_work \
        --entrypoint /usr/local/bin/myparcelle-ci-entry "$runner_image" job
    slot_unlock
    # Runner output and its diagnostic files stay inside the fixed job store.
    wait_runner "$slot"
    # Re-register only if the toggle remains on; cleanup runs before restart.
    [[ ! -f $state/on ]]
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
    systemctl stop "$(engine_unit "$slot")"
    mountpoint --quiet "$state" || return 0
    slot_lock
    forget "$slot"
}

check_host() {
    local mode
    mode=$(/bin/wslinfo --networking-mode)
    [[ $mode == nat ]] || fail 'only WSL NAT mode is approved (not mirrored or bridged)'
    ip -4 route get 1.1.1.1 | grep -Eq '\bvia (10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.)[^ ]+ dev eth0\b' ||
        fail 'expected an RFC1918 gateway on the WSL NAT uplink'
}

windows_storage() {
    local powershell=/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe
    [[ -x $powershell ]] || fail 'cannot inspect native Windows network and VHD storage'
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

check_disk_reserve() {
    local free
    free=$(windows_disk)
    (( free >= reserve_kib )) || fail 'insufficient free space on the Windows VHD drive'
}

guard_disk() {
    [[ -f $store ]] || return 0
    open_state
    [[ -f $state/on ]] || return 0
    local free
    if free=$(windows_disk) && (( free >= reserve_kib )); then return 0; fi
    printf '%s\n' 'ci-burst: Windows disk or network headroom check failed; draining' >&2
    turn_off
}

cpu_memory_slots() {
    local count mem_slots
    count=$(( ($(nproc) - 4) / 4 ))
    mem_slots=$(( ($(awk '/^MemTotal:/ {print $2}' /proc/meminfo) - 8 * 1024 * 1024) / (6 * 1024 * 1024) ))
    (( count <= mem_slots )) || count=$mem_slots
    (( count <= max_slots )) || count=$max_slots
    printf '%d\n' "$count"
}

prepare_store() {
    local available native count space_slots
    if [[ ! -e $store ]]; then
        available=$(df --output=avail "$store_dir" | tail -n 1)
        native=$(windows_disk)
        (( available <= native )) || available=$native
        count=$(cpu_memory_slots)
        space_slots=$(( (available - reserve_kib - control_kib) / slot_kib ))
        (( count <= space_slots )) || count=$space_slots
        (( count > 0 )) || fail 'not enough host resources for one preallocated CI slot'
        "$storage" prepare "$count"
    fi
    open_state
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
        host4|host6) jq -e '.[0].type == "local"' <<<"$route" >/dev/null ;;
        windows4) [[ $address == "$gateway4" ]] ;;
        windows6) jq -e '.[0].dev == "eth0" and .[0].type != "local"' <<<"$route" >/dev/null ;;
        lan4)
            [[ $address != "$gateway4" && $address =~ ^(10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.) ]] &&
                jq -e '.[0].dev == "eth0" and .[0].type != "local"' <<<"$route" >/dev/null ;;
        lan6)
            [[ $address =~ ^[fF][cCdD] ]] &&
                jq -e '.[0].dev == "eth0" and .[0].type != "local"' <<<"$route" >/dev/null ;;
        fleet4) [[ $address == "$ci_public_ipv4" || $address == "$dev_public_ipv4" ]] ;;
        fleet6) jq -e '.[0].dev == "fleet" and .[0].type != "local"' <<<"$route" >/dev/null ;;
        imds4) [[ $address == 169.254.169.254 ]] ;;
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

turn_on() {
    local count store_slots bytes blocks slot
    local mode=${1:-on}
    control_lock
    if [[ $mode == resume && ! -f $store ]]; then return 0; fi
    open_state
    if [[ $mode == resume && ! -f $state/on ]]; then return 0; fi
    check_host
    check_disk_reserve
    [[ -s $token_file ]] || fail 'place the separate per-repository minting token first'
    check_verification
    read -r bytes blocks < <(stat -c '%s %b' "$store")
    (( blocks * 512 >= bytes && (bytes / 1024 - control_kib) % slot_kib == 0 )) ||
        fail 'fixed-size store allocation or slot layout changed'
    store_slots=$(( (bytes / 1024 - control_kib) / slot_kib ))
    count=$(cpu_memory_slots)
    (( count <= store_slots )) || count=$store_slots
    (( count > 0 )) || fail 'no fixed-size slot with WSL CPU and memory headroom'
    systemctl start "$prefix-space-guard.timer"
    touch "$state/on"
    for ((slot=1; slot<=count; slot++)); do systemctl start "$(slot_unit "$slot")"; done
    printf 'WSL burst on: %d slots\n' "$count"
}

turn_off() {
    local slot id status entry workers active suite unit
    local -a registration
    control_lock
    if [[ ! -f $store ]]; then printf 'WSL burst off: no store or runners\n'; return 0; fi
    open_state
    slot_lock
    rm -f "$state/on"
    for ((slot=1; slot<=max_slots; slot++)); do
        [[ -e $state/registration-$slot ]] || continue
        mapfile -t registration <"$state/registration-$slot"
        entry=$(find_registration "${registration[0]}")
        if [[ $entry == '"absent"' ]]; then continue; fi
        id=$(jq -er '.id | select(type == "number" and . > 0 and floor == .)' <<<"$entry")
        status=$(request PUT "/$id/labels" --data '{"labels":["wsl-ci-draining"]}' -o /dev/null -w '%{http_code}')
        [[ $status == 200 || $status == 404 ]] || fail "cannot drain registration $id (HTTP $status); retry off"
    slot_unlock
    for ((slot=1; slot<=max_slots; slot++)); do
        unit=$(slot_unit "$slot")
        slot_lock
        # A stale registration with no running engine needs only API cleanup.
        if ! systemctl is-active --quiet "$(engine_unit "$slot")"; then
            forget "$slot"
        elif [[ -e $state/registration-$slot ]]; then
            mapfile -t registration <"$state/registration-$slot"
            entry=$(find_registration "${registration[0]}")
            suite=$(jq -er 'if . == "absent" or .busy == false then "idle" elif .busy == true then "busy" else error("runner busy state unknown") end' <<<"$entry")
            active=$(slot_docker "$slot" inspect --format '{{.State.Running}}' runner) ||
                fail "cannot determine slot $slot runner state; retry off"
            if [[ $active == true ]]; then
                workers=$(slot_docker "$slot" top runner -eo comm) ||
                    fail "cannot inspect slot $slot; retry off"
                if [[ $suite == busy ]] || grep -Fxq Runner.Worker <<<"$workers"; then
                    slot_unlock
                    wait_runner "$slot"
                    slot_lock
                fi
                # GitHub's busy bit and local process start are not atomic. A
                # just-acquired job can fail in this narrow transition window.
            fi
        fi
        slot_unlock
        systemctl stop "$unit"
        slot_lock
        forget "$slot"
        slot_unlock
    printf 'WSL burst off: no listening runners\n'
}

verify() {
    local item name endpoint address port gateway4 tcp_before udp_before tcp_after udp_after fingerprint route_state slot=1
    local -a reachable=()
    control_lock
    check_host
    check_disk_reserve
    if [[ -f $store ]]; then
        open_state
        [[ ! -f $state/on ]] || fail 'turn burst off before running the tokenless verifier'
        rm -f "$state/verified"
    fi
    for ((slot=1; slot<=max_slots; slot++)); do
        ! systemctl is-active --quiet "$(slot_unit "$slot")" "$(engine_unit "$slot")" ||
            fail "slot $slot has not drained"
    done
    slot=1
    local -A seen=() endpoints=()
    gateway4=$(ip -j -4 route get 1.1.1.1 | jq -er '.[0].gateway')
    for item do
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
        [[ ${#port} -le 5 ]] && (( 10#$port >= 1024 && 10#$port <= 65535 )) || fail "invalid canary port: $name"
        address=${endpoint%:*}
        address=${address#\[}
        address=${address%\]}
        address=$(python3 "$canary" --check-ip "$address" "${name: -1}") || fail "invalid canary IP: $name"
        [[ ! -v "endpoints[$address:$port]" ]] || fail "duplicate canary endpoint: $name"
        route_state=$(validate_canary_address "$name" "$address" "$gateway4") || fail "wrong route or address for $name"
        if [[ $route_state == unrouted ]]; then
            printf 'HOST: %s not routed under WSL NAT; still tested in both workers\n' "$name"
        else
            reachable+=("$item")
        fi
        seen[$name]=1
        endpoints[$address:$port]=1
    done
    for name in host4 host6 windows4 windows6 lan4 lan6 fleet4 fleet6 imds4 imds6; do
        [[ -v seen[$name] ]] || fail "missing canary: $name"
    done
    bash "$probe" --positive "${reachable[@]}"
    systemctl start "$prefix-egress.service"
    fingerprint=$(verify_fingerprint)
    # Direct UID sockets have the host routes, including IPv6, so a worker
    # with no route cannot accidentally stand in for a working host filter.
    for item in "${reachable[@]}"; do
        read -r tcp_before udp_before < <(deny_packets)
        runuser -u "$prefix" -- bash "$probe" --network-only "$item"
        read -r tcp_after udp_after < <(deny_packets)
        (( tcp_after > tcp_before && udp_after > udp_before )) ||
            fail "${item%%=*} TCP and UDP did not each increment its host deny counter"
        printf 'PASS: %s host egress counters\n' "${item%%=*}"
    done
    prepare_store
    trap 'systemctl stop "$(engine_unit 1)"' EXIT
    start_engine "$slot"
    start_dind "$slot"
    slot_docker "$slot" run --rm -i --network container:dind --user 1001:1001 \
        --volume socket:/var/run/engine --volume work:/home/runner/_work \
        --entrypoint /bin/sh "$runner_image" -s -- "$@" <"$probe"
    slot_docker "$slot" exec -i dind docker --host unix:///var/run/engine/docker.sock \
        run --rm -i --privileged --network host --entrypoint /bin/sh "$runner_image" -s -- "$@" <"$probe"
    systemctl stop "$(engine_unit "$slot")"
    trap - EXIT
    [[ $(verify_fingerprint) == "$fingerprint" ]] || fail 'host or worker policy changed during verification'
    printf '%s\n' "$fingerprint" >"$state/verified"
    sync "$state"
    printf 'PASS: both WSL worker probes and teardown\n'
}

case ${1:-} in
    on) turn_on ;;
    off) turn_off ;;
    resume)
        # Called by a Windows logon task without an interactive WSL terminal.
        turn_on resume
        control_unlock
        exec sleep infinity ;;
    verify) shift; verify "$@" ;;
    storage-status) storage_status ;;
    check-disk) guard_disk ;;
    run-slot) run_slot "$2" ;;
    clean-slot) clean_slot "$2" ;;
    *) fail 'usage: ci-burst on | off | verify name=address:port ... | storage-status' ;;
esac
