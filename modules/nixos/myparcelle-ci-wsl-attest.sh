# shellcheck shell=bash
# The unit can release only a hold whose identity it recorded as its own.
release_hold=no
auto=no
if [[ $# == 1 && $1 == --release-hold ]]; then
  release_hold=yes
elif [[ $# == 1 && $1 == --auto ]]; then
  auto=yes
elif [[ $# != 0 ]]; then
  echo 'FAIL: usage: sudo ci-burst attest [--release-hold]' >&2
  exit 64
fi
# Assigned in the immutable NixOS wrapper.
: "${operator:?}" "${auto_unit:?}" "${fixture:?}" "${native_canary:?}" "${nat_probe:?}" "${networking_mode:?}" "${listener_seconds:?}" "${native_kill_seconds:?}"
umask 077
phase='local console preflight'
work=
native_pid=
cleanup() {
  local status=$?
  if [[ -n $work ]]; then
    touch "$work/stop" || :
    if [[ -n $native_pid ]]; then wait "$native_pid" || :; fi
    rm -rf -- "$work" || :
  fi
  # Every exit path: the pool is off, so its packet cutoff is restored.
  # Only while this attestation still owns the lift: a start since (`on`) is not cut.
  if [[ -n ${burst:-} && -n ${reserved_hold:-} ]]; then "$burst" attest-cut "$reserved_hold" >/dev/null 2>&1 || :; fi
  if ((status != 0)); then
    printf '\nFAIL: WSL CI attestation: %s (exit %d); do not enable burst.\n' "$phase" "$status" >&2
    # A console run records its failure for `ci-burst status` and the next
    # terminal; the post-apply unit records its own result.
    if [[ $auto == no && -n ${burst:-} ]]; then
      "$burst" attest-failed "$phase" "$status" >/dev/null 2>&1 || :
    fi
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
exec 2>&1
if [[ $auto == yes ]]; then
  # Only the unit's own processes carry its current invocation ID.
  [[ $EUID == 0 && -n ${INVOCATION_ID:-} &&
    $(systemctl show -p InvocationID --value "$auto_unit") == "$INVOCATION_ID" &&
    $(</proc/sys/kernel/osrelease) == *microsoft* ]] || {
    echo 'attest --auto runs only as the attest-auto unit.' >&2
    exit 1
  }
else
  [[ $EUID == 0 && ${SUDO_USER:-} == "$operator" && -t 0 &&
    $(</proc/sys/kernel/osrelease) == *microsoft* ]] || {
    echo 'Use sudo ci-burst attest from the managed WSL console.' >&2
    exit 1
  }
fi
exec 6>/run/wsl-ci-attest.lock
flock -n 6
candidate=$(readlink -f /run/current-system)
if [[ $auto == yes && -n ${WSL_CI_ATTEST_GENERATION:-} ]]; then
  [[ $candidate == "$WSL_CI_ATTEST_GENERATION" ]] || {
    echo 'an apply superseded this attestation'
    exit 1
  }
fi
[[ $candidate =~ ^/nix/store/[a-z0-9]+-nixos-system-wsl-[a-zA-Z0-9._+-]+$ ]]
burst=$candidate/sw/bin/ci-burst
[[ $("$burst" status 2>/dev/null) == 'WSL burst off: 0 active slots'* ]]
if [[ $auto == no ]]; then
  # A console PASS can satisfy a waiting apply. Bind the exact request
  # before reserving its hold, never a later switch to the same generation.
  export WSL_CI_ATTEST_REQUEST=
  if [[ -s /var/lib/myparcelle-ci-wsl/attest-pending ]]; then
    WSL_CI_ATTEST_REQUEST=$(</var/lib/myparcelle-ci-wsl/attest-pending)
  fi
fi
initial_hold=$(hold_id /var/lib/myparcelle-ci-wsl/operator-hold)
if [[ $auto == yes && ${WSL_CI_ATTEST_RESTORE:-off} == off && $initial_hold != absent &&
  $initial_hold == "${WSL_CI_ATTEST_OWNED_HOLD:-}" ]]; then
  release_hold=yes
fi
# attest-reserve also clears the previous runner registrations: its exit 75 says
# dev-01's PC registrar could not be reached for that (its message says which slot).
phase='reserve local operator hold and clear previous runner registrations'
reserved_hold=$("$burst" attest-reserve "$candidate" "$initial_hold") || {
  status=$?
  ((status != 75)) || phase='clear previous runner registrations: dev-01 PC registrar unreachable'
  exit "$status"
}
# Fetch before any listener starts, so a slow registry never eats into the
# Windows canaries' lifetime. Cached by digest: usually no network at all.
phase='fetch pinned images into the root-only archive'
"$burst" attest-images
printf '%s\n' 'PHASE: starting scoped Windows canaries'
work=$(mktemp -d /tmp/wsl-ci-attest.XXXXXXXX)
# Windows resolves \\wsl.localhost as the distro's default user. Allow it
# to check for the stop marker, without allowing writes or listing this dir.
chmod 0711 "$work"

phase='native Windows canaries'
# The guest is attested in the networking mode this host declares and in no
# other; the mode follows from .wslconfig and a WSL restart, never from here.
mode=$(/bin/wslinfo --networking-mode)
[[ $mode == "$networking_mode" ]]
windows_stop=$(/bin/wslpath -w "$work")
windows_stop+='\stop'
case $mode in
  nat)
    route=$(ip -4 -j route get "$nat_probe")
    gateway=$(jq -er '.[0] | select(.dev == "eth0") | .gateway' <<<"$route")
    source4=$(jq -er '.[0].prefsrc' <<<"$route")
    source6=$(ip -6 -j address show dev eth0 scope link | jq -er '.[0].addr_info | select(length == 1) | .[0].local')
    private_ipv4='^(10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.)'
    [[ $gateway =~ $private_ipv4 && $source4 =~ $private_ipv4 ]]
    [[ $gateway =~ ^[0-9.]+$ && $source4 =~ ^[0-9.]+$ && $source6 =~ ^[0-9a-fA-F:]+$ ]]
    ;;
  mirrored)
    # The guest shares the host's interfaces and loopback: Windows is what
    # answers on 127.0.0.1 and ::1 when no guest socket does, and it has no
    # address of its own on a virtual switch. The listeners bind loopback only.
    gateway=127.0.0.1 source4='' source6=''
    ;;
  *) exit 1 ;;
esac
payload=$({
  printf "\$stopEncoded='%s'; \$mode='%s'; \$gateway='%s'; \$source4='%s'; \$source6='%s'; \$port=%d; \$lifetime=%d;\n" \
    "$(printf %s "$windows_stop" | base64 -w0)" "$mode" "$gateway" "$source4" "$source6" 45938 "$listener_seconds"
  cat "$native_canary"
} | iconv -f UTF-8 -t UTF-16LE | base64 -w0)
timeout -k 5s "${native_kill_seconds}s" /mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe \
  -NoProfile -NonInteractive -EncodedCommand "$payload" >"$work/native.log" 2>&1 6>&- &
native_pid=$!
for _ in {1..30}; do
  if grep -q '^READY:' "$work/native.log"; then break; fi
  kill -0 "$native_pid" 2>/dev/null || break
  sleep 1
done
ready=$(sed -n 's/^READY://p' "$work/native.log" | tr -d '\r')
printf '%s\n' 'PHASE: Windows listener startup completed'
# NAT: the listener reports the vEthernet link-local address it serves as windows6. Mirrored: it
# serves IPv4 loopback only (Microsoft excludes IPv6 localhost there), so windows6 is ::1 with no
# listener behind it: a canary the guest cannot reach, still tried by every worker and UID.
case $mode in
  nat)
    windows6=$ready
    windows6_pattern='^fe80:[0-9a-fA-F:]+$'
    ;;
  mirrored)
    windows6=::1
    windows6_pattern='^::1$'
    [[ $ready == 127.0.0.1 ]] || windows6=
    ;;
esac
if [[ ! $windows6 =~ $windows6_pattern ]]; then
  cat "$work/native.log" >&2
  exit 1
fi

phase='installed slot attestation'
"$fixture" "$candidate" "$gateway" "$windows6" 6>&-
phase='finish attestation'
touch "$work/stop"
wait "$native_pid"
native_pid=
rm -rf -- "$work"
work=
[[ $(readlink -f /run/current-system) == "$candidate" ]]
[[ $("$burst" status 2>/dev/null) == 'WSL burst off: 0 active slots'* ]]
"$burst" attest-finish "$candidate" "$reserved_hold" "$release_hold"
