# shellcheck shell=bash
# TEST-ONLY helpers inside the WSL CI rehearsal VM: host-disk relief and
# registry/network fault injection. Never installed on a real machine.
# Assigned by the Nix wrapper.
: "${store_dir:?}" "${slot_bytes:?}" "${control_bytes:?}"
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
  *)
    echo 'usage: wsl-ci-rehearsal release-slot N | block-443 SECONDS UID... | unblock-443 | block-443-between LOG START END TIMEOUT UID... | prepare | job before|after|clean' >&2
    exit 64
    ;;
esac
