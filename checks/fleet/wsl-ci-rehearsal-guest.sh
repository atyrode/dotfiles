# shellcheck shell=bash
# TEST-ONLY helpers inside the WSL CI rehearsal VM: host-disk relief,
# registry/network fault injection, slots that never contact GitHub, and a
# shell in a real slot engine. Never installed on a real machine.
# Assigned by the Nix wrapper.
: "${store_dir:?}" "${slot_bytes:?}" "${control_bytes:?}" "${images_py:?}" "${engine_stop_py:?}" "${runner_image:?}"
image=$store_dir/jobs.img
fault_table=wsl_rehearsal_fault

block() {
  local uids
  uids=$(
    IFS=,
    printf '%s' "$*"
  )
  nft -f - <<EOF
add table inet $fault_table
flush table inet $fault_table
table inet $fault_table {
  chain output {
    type filter hook output priority filter - 10; policy accept;
    meta skuid { $uids } tcp dport 443 counter drop
  }
}
EOF
  printf 'FAULT: blocked TCP 443 for UIDs %s\n' "$uids"
}

unblock() {
  if nft list table inet "$fault_table" >/dev/null 2>&1; then
    nft list table inet "$fault_table" | grep -o 'packets [0-9]* bytes [0-9]*' || :
    nft delete table inet "$fault_table"
    printf '%s\n' 'FAULT: unblocked TCP 443'
  fi
}

case ${1:-} in
  release-slot)
    # Return a finished slot's guest blocks to the qcow2 (discard=unmap) and
    # re-reserve them as unwritten extents, so the product's allocation check
    # on the fixed store still passes. Refuse while the slice is attached.
    slot=${2:?}
    [[ $slot =~ ^[1-3]$ ]]
    offset=$((control_bytes + (slot - 1) * slot_bytes))
    exec 9>/run/myparcelle-ci-wsl/storage-lock
    flock 9
    if losetup --list --noheadings --output OFFSET --associated "$image" | grep -qx " *$offset"; then
      echo "slot $slot slice is still attached; not releasing" >&2
      exit 1
    fi
    fallocate --punch-hole --offset "$offset" --length "$slot_bytes" -- "$image"
    fstrim "$store_dir"
    fallocate --offset "$offset" --length "$slot_bytes" -- "$image"
    printf 'RELEASED: slot %s backing blocks\n' "$slot"
    ;;
  block-443)
    # block-443 SECONDS UID...: drop outbound TCP 443 of the UIDs, lifting
    # it after SECONDS (0 keeps it until unblock-443).
    seconds=${2:?}
    shift 2
    block "$@"
    if ((seconds > 0)); then
      systemd-run --quiet --collect --unit="wsl-rehearsal-unblock-$(date +%s%N)" \
        --on-active="${seconds}s" "$0" unblock-443
    fi
    ;;
  unblock-443) unblock ;;
  block-443-between)
    # block-443-between LOG START_REGEX END_REGEX TIMEOUT UID...: wait for a
    # line in the running attestation's log, block, then lift the block on a
    # later line or after TIMEOUT seconds, whichever comes first.
    log=${2:?} start=${3:?} end=${4:?} timeout=${5:?}
    shift 5
    trap unblock EXIT
    until grep -Eq -- "$start" "$log" 2>/dev/null; do sleep 2; done
    from=$(wc -l <"$log")
    block "$@"
    deadline=$((SECONDS + timeout))
    while ((SECONDS < deadline)); do
      if tail -n "+$((from + 1))" "$log" | grep -Eq -- "$end"; then break; fi
      sleep 2
    done
    ;;
  prepare) prepare ;;
  job)
    # job before|after|clean: a slot's job downloads, without and with the
    # warm set, then the next slot's cleanliness (see wsl-ci-rehearsal-jobs.sh).
    [[ ${2:-} =~ ^(before|after|clean)$ ]]
    job "$2"
    ;;
  slot-engine)
    # Load the pinned runner into the admitted slot's real rootless engine.
    slot=${2:?}
    [[ $slot =~ ^[1-3]$ ]]
    engine=myparcelle-ci-wsl-engine@$slot.service
    host=unix:///run/myparcelle-ci-wsl-engine-$slot/docker.sock
    systemctl start "$engine"
    for _ in {1..60}; do
      if docker --host "$host" info >/dev/null 2>&1; then break; fi
      sleep 1
    done
    pin=${runner_image#*@}
    python3 "$images_py" stream "$store_dir/images/${pin#sha256:}" "$pin" | docker --host "$host" load --quiet >/dev/null ||
      {
        echo "slot-engine: loading the runner image into slot $slot failed" >&2
        exit 1
      }
    # The job network, as the attestation's own containers use it.
    docker --host "$host" network create --ipv6=false work >/dev/null
    ;;
  engine-receipt)
    slot=${2:?}
    [[ $slot =~ ^[1-3]$ ]]
    exec python3 "$engine_stop_py" "myparcelle-ci-wsl-engine@$slot.service"
    ;;
  stop-observe)
    # Identity belongs to the exact docker run, not to whichever container ps lists.
    slot=${2:?}
    [[ $slot =~ ^[1-3]$ ]]
    cidfile=/tmp/stop.load.$slot.cid
    [[ -s $cidfile ]] || {
      echo 'container ID unavailable'
      exit 1
    }
    job=$(<"$cidfile")
    [[ $job =~ ^[0-9a-f]{64}$ ]] || {
      echo 'invalid container ID'
      exit 1
    }
    host=unix:///run/myparcelle-ci-wsl-engine-$slot/docker.sock
    if ! command -v docker >/dev/null; then
      echo "$job docker client unavailable"
      exit 1
    fi
    [[ -S ${host#unix://} ]] || {
      echo "$job engine socket unavailable"
      exit 1
    }
    # eth0 and the sockets belong to this container. Read both in one exec;
    # if it has stopped, never turn an unreadable namespace into a zero.
    rc=0
    raw=$(docker --host "$host" exec "$job" sh -ec '
      cat /sys/class/net/eth0/statistics/rx_bytes || exit 71
      cat /proc/net/tcp || exit 72
      if test -r /proc/net/tcp6; then cat /proc/net/tcp6 || exit 72; fi' 2>/dev/null) || rc=$?
    case $rc in
      0) ;;
      71)
        echo "$job rx_bytes unavailable"
        exit 1
        ;;
      72)
        echo "$job TCP table unavailable"
        exit 1
        ;;
      *)
        echo "$job namespace exec unavailable (exit $rc)"
        exit 1
        ;;
    esac
    awk -v id="$job" 'NR == 1 {if ($0 !~ /^[0-9]+$/) exit 1; rx=$0}
      $3 ~ /:01BB$/ && $4 == "01" {https++}
      END {if (rx == "") {print id, "invalid interface counter"; exit 1}; print id, rx, https+0}' <<<"$raw"
    ;;
  slot-run | stop-load)
    # slot-run N COMMAND: run COMMAND with sh in that engine's runner image,
    # on the job network. Every failure says what failed.
    slot=${2:?}
    [[ $slot =~ ^[1-3]$ ]]
    host=unix:///run/myparcelle-ci-wsl-engine-$slot/docker.sock
    if ! images=$(docker --host "$host" image ls -aq --no-trunc 2>&1); then
      echo "slot-run: cannot list images of slot $slot: $images" >&2
      journalctl -u "myparcelle-ci-wsl-engine@$slot.service" --no-pager -n 20 >&2 || :
      exit 1
    fi
    image=${images%%$'\n'*}
    if [[ -z $image ]]; then
      echo "slot-run: the slot $slot engine holds no image" >&2
      docker --host "$host" image ls -a >&2
      exit 1
    fi
    status=0
    args=()
    if [[ $1 == stop-load ]]; then args=(--cidfile "/tmp/stop.load.$slot.cid"); fi
    docker --host "$host" run --rm "${args[@]}" --pull never --network work --entrypoint sh "$image" -c "${3:?}" || status=$?
    if ((status != 0)); then
      echo "slot-run: the command exited $status in slot $slot" >&2
      exit "$status"
    fi
    ;;
  blackhole)
    # blackhole on|off: every packet leaving the uplink is dropped (a line so
    # saturated that no call completes), while loopback and the console work.
    if [[ ${2:?} == on ]]; then
      nft add table inet wsl_rehearsal_blackhole
      nft flush table inet wsl_rehearsal_blackhole
      nft 'add chain inet wsl_rehearsal_blackhole output { type filter hook output priority filter - 20; policy accept; }'
      nft add rule inet wsl_rehearsal_blackhole output oifname '"eth0"' counter drop
    else
      nft delete table inet wsl_rehearsal_blackhole 2>/dev/null || :
    fi
    ;;
  stop-sampler)
    # Run as a transient unit with this package's PATH, not the driver's shell.
    exec >/tmp/stop-sampler.log
    while :; do
      counters=$(nft -j list counters table inet myparcelle_ci_wsl | jq -er '
        [.nftables[].counter? | select(. != null) | {key: .name, value: .}] | from_entries
        | [.pool_up.bytes, .pool_down.bytes, .cut_dropped.packets]
        | select(all(.[]; type == "number")) | [.[0] + .[1], .[2]] | @tsv')
      printf '%s\t%s\t%s\n' "$(date +%s.%N)" "$counters" "$(</sys/class/net/eth0/statistics/tx_bytes)"
      sleep 0.1
    done
    ;;
  hold-lock)
    # hold-lock SECONDS: hold the registration lock (what run_slot holds across
    # GitHub's registration request) in the background for that long.
    systemd-run --quiet --collect --unit=wsl-rehearsal-lock \
      "$(command -v flock)" /run/myparcelle-ci-wsl/registrations "$(command -v sleep)" "${2:?}"
    ;;
  plant-registration)
    # plant-registration N: a leftover runner registration of slot N, which
    # only a call to GitHub could remove.
    slot=${2:?}
    [[ $slot =~ ^[1-3]$ ]]
    printf 'wsl-merge-%s-00000000-0000-0000-0000-000000000001\n12345\n' "$slot" >"/var/lib/myparcelle-ci-wsl/control/registration-$slot"
    ;;
  dummy-slots)
    # dummy-slots on|off: while on, an enabled pool's slot units only sleep,
    # so ci-burst on/off and the pool restore never contact GitHub.
    dropin=/run/systemd/system/myparcelle-ci-wsl-slot@.service.d
    if [[ ${2:?} == on ]]; then
      mkdir -p "$dropin"
      printf '[Service]\nExecStart=\nExecStart=%s infinity\n' "$(command -v sleep)" >"$dropin/rehearsal.conf"
    else
      rm -rf -- "$dropin"
    fi
    systemctl daemon-reload
    ;;
  *)
    echo 'usage: wsl-ci-rehearsal release-slot N | block-443 SECONDS UID... | unblock-443 | block-443-between LOG START END TIMEOUT UID... | slot-engine N | engine-receipt N | slot-run N COMMAND | stop-load N COMMAND | stop-observe N | blackhole on|off | stop-sampler | hold-lock SECONDS | plant-registration N | dummy-slots on|off | prepare | job before|after|clean' >&2
    exit 64
    ;;
esac
