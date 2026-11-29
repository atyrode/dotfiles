# Trusted host control plane; this script is never mounted in a worker.
repository=https://api.github.com/repos/tyrode-dev/myParcelle/actions/runners
runtime=/run/$prefix
state=/var/lib/$prefix

fail() { printf 'ci-burst: %s\n' "$*" >&2; exit 1; }
(( EUID == 0 )) || fail 'run with sudo'
umask 077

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

run_slot() {
    local slot=$1 body response encoded id
    check_slot "$slot"
    [[ -f $state/on ]] || return 0
    start_engine "$slot"
    start_dind "$slot"
    slot_lock
    [[ -f $state/on ]] || return 0
    [[ ! -e $state/id-$slot ]] || fail "slot $slot still owns a runner registration"
    body=$(jq -cn --arg name "wsl-merge-$slot-$(date +%s)" \
        '{name:$name,runner_group_id:1,labels:["self-hosted","linux","x64","ci-01"],work_folder:"_work"}')
    response=$(request POST /generate-jitconfig --fail --data "$body")
    id=$(jq -er '.runner.id | select(type == "number" and . > 0 and floor == .)' <<<"$response")
    printf '%s\n' "$id" >"$state/id-$slot"
    encoded=$(jq -er '.encoded_jit_config | strings | select(test("^[A-Za-z0-9+/=]+$"))' <<<"$response")
    ACTIONS_RUNNER_INPUT_JITCONFIG=$encoded slot_docker "$slot" run --detach --name runner --network container:dind --user 0 \
        --env GATE_CORES=3 --env ACTIONS_RUNNER_INPUT_JITCONFIG \
        --env DOCKER_HOST=unix:///var/run/engine/docker.sock \
        --volume socket:/var/run/engine --volume work:/home/runner/_work \
        --entrypoint /usr/local/bin/myparcelle-ci-entry "$runner_image" job
    slot_unlock
    slot_docker "$slot" logs --follow runner &
    slot_docker "$slot" wait runner
    # Re-register only if the toggle remains on; cleanup runs before restart.
    [[ ! -f $state/on ]]
}

forget() {
    local slot=$1 id status
    [[ -s $state/id-$slot ]] || return 0
    id=$(<"$state/id-$slot")
    [[ $id =~ ^[1-9][0-9]*$ ]] || fail 'invalid stored registration ID'
    status=$(request DELETE "/$id" -o /dev/null -w '%{http_code}')
    [[ $status == 204 || $status == 404 ]] || fail "could not remove registration $id (HTTP $status)"
    rm "$state/id-$slot"
}

clean_slot() {
    local slot=$1
    check_slot "$slot"
    systemctl stop "$(engine_unit "$slot")"
    slot_lock
    forget "$slot"
}

check_host() {
    local mode
    mode=$(/usr/lib/wsl/lib/wslinfo --networking-mode)
    [[ $mode == nat ]] || fail 'only WSL NAT mode is approved (not mirrored or bridged)'
    ip -4 route get 1.1.1.1 | grep -Eq '\bvia (10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.)[^ ]+ dev eth0\b' ||
        fail 'expected an RFC1918 gateway on the WSL NAT uplink'
}

turn_on() {
    local cpu mem disk count memory_slots disk_slots slot
    control_lock
    check_host
    [[ -s $token_file ]] || fail 'place the separate per-repository minting token first'
    [[ $(cat "$state/verified" 2>/dev/null) == "$verification_id" ]] || fail 'run the local isolation verifier first'
    cpu=$(nproc)
    mem=$(awk '/^MemTotal:/ { print $2 }' /proc/meminfo)
    disk=$(df --output=avail "$state" | tail -n 1)
    count=$(( (cpu - 4) / 4 ))
    memory_slots=$(( (mem - 8 * 1024 * 1024) / (6 * 1024 * 1024) ))
    disk_slots=$(( (disk - 15 * 1024 * 1024) / (25 * 1024 * 1024) ))
    (( count <= memory_slots )) || count=$memory_slots
    (( count <= disk_slots )) || count=$disk_slots
    (( count <= max_slots )) || count=$max_slots
    (( count > 0 )) || fail 'insufficient free disk, WSL memory or CPU headroom'
    touch "$state/on"
    for ((slot=1; slot<=count; slot++)); do systemctl start "$(slot_unit "$slot")"; done
    printf 'WSL burst on: %d slots\n' "$count"
}

turn_off() {
    local slot id status active workers
    control_lock
    slot_lock
    rm -f "$state/on"
    for ((slot=1; slot<=max_slots; slot++)); do
        [[ -s $state/id-$slot ]] || continue
        id=$(<"$state/id-$slot")
        [[ $id =~ ^[1-9][0-9]*$ ]] || fail 'invalid stored registration ID'
        # First stop matching any configured route. Never signal a live worker.
        status=$(request PUT "/$id/labels" --data '{"labels":["wsl-ci-draining"]}' -o /dev/null -w '%{http_code}')
        [[ $status == 200 || $status == 404 ]] || fail "cannot drain registration $id (HTTP $status); retry off"
    done
    slot_unlock
    for ((slot=1; slot<=max_slots; slot++)); do
        if [[ -s $state/id-$slot ]]; then
            # Freeze before looking at the process list: check and idle removal
            # must not race the creation of the worker process. This is a local
            # check, not the REST API's potentially stale busy field.
            if slot_docker "$slot" pause runner >/dev/null 2>&1; then
                workers=$(slot_docker "$slot" top runner -eo comm) || {
                    slot_docker "$slot" unpause runner >/dev/null
                    fail "cannot inspect slot $slot; it was not stopped"
                }
                if grep -Fxq Runner.Worker <<<"$workers"; then
                    slot_docker "$slot" unpause runner >/dev/null
                    slot_docker "$slot" wait runner
                else
                    slot_docker "$slot" rm --force runner >/dev/null
                fi
            else
                active=$(slot_docker "$slot" inspect --format '{{.State.Running}}' runner) ||
                    fail "cannot determine slot $slot runner state"
                [[ $active == false ]] || fail "cannot freeze slot $slot; it was not stopped"
            fi
        fi
        systemctl stop "$(slot_unit "$slot")"
    done
    printf 'WSL burst off: no listening runners\n'
}

verify() {
    local item name endpoint slot=1
    control_lock
    check_host
    [[ ! -f $state/on ]] || fail 'turn burst off before running the tokenless verifier'
    ! systemctl is-active --quiet "$(slot_unit "$slot")" || fail 'slot 1 is still draining'
    rm -f "$state/verified"
    local -A seen=()
    for item do
        name=${item%%=*}
        endpoint=${item#*=}
        [[ $name =~ ^(host|windows|lan|fleet|imds)[46]$ ]] || fail "unknown canary: $name"
        if [[ $name == *4 ]]; then
            [[ $endpoint =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}:[0-9]+$ ]] || fail "IPv4 canary required: $name"
        else
            [[ $endpoint =~ ^\[[0-9a-fA-F:]+\]:[0-9]+$ ]] || fail "IPv6 canary required: $name"
        fi
        # Need a live HTTP canary reachable from the unrestricted control
        # process, not a closed port mistaken for a denied connection.
        curl -q --noproxy '*' --fail --silent --show-error --max-time 4 "http://$endpoint/" -o /dev/null ||
            fail "positive control $name is not reachable from WSL"
        seen[$name]=1
    done
    for name in host4 host6 windows4 windows6 lan4 lan6 fleet4 fleet6 imds4 imds6; do
        [[ -v seen[$name] ]] || fail "missing canary: $name"
    done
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
    printf '%s\n' "$verification_id" >"$state/verified"
    sync "$state"
    printf 'PASS: both WSL worker probes and teardown\n'
}

case ${1:-} in
    on) turn_on ;;
    off) turn_off ;;
    resume)
        # Called by a Windows logon task without an interactive WSL terminal.
        [[ ! -f $state/on ]] || turn_on
        exec sleep infinity ;;
    verify) shift; verify "$@" ;;
    run-slot) run_slot "$2" ;;
    clean-slot) clean_slot "$2" ;;
    *) fail 'usage: ci-burst on | off | verify name=address:port ...' ;;
esac
