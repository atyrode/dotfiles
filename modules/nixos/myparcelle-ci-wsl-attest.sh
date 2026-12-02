# shellcheck shell=bash
# The unit can release only a hold whose identity it recorded as its own.
finish_mode=no
auto=no
if [[ $# == 1 && $1 == --release-hold ]]; then
  finish_mode=yes
elif [[ $# == 1 && $1 == --prepare-warm ]]; then
  finish_mode=prepare-warm
elif [[ $# == 1 && $1 == --auto ]]; then
  auto=yes
elif [[ $# != 0 ]]; then
  echo 'FAIL: usage: sudo ci-burst attest [--release-hold | --prepare-warm]' >&2
  exit 64
fi
# Assigned in the immutable NixOS wrapper.
: "${operator:?}" "${auto_unit:?}" "${fixture:?}" "${native_canary:?}" "${nat_probe:?}" "${listener_seconds:?}" "${native_kill_seconds:?}"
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
  if ((status == 78)) && [[ $phase == finish && $finish_mode == prepare-warm ]]; then
    printf '\nFAIL: warm preparation incomplete; isolation passed, pool remains OFF and held. Do not release it for jobs.\n' >&2
  elif ((status != 0)); then
    printf '\nFAIL: WSL CI attestation: %s (exit %d); do not enable burst.\n' "$phase" "$status" >&2
    # A console run records its failure for `ci-burst status` and the next
    # terminal; the post-apply unit records its own result.
    if [[ $auto == no && -n ${burst:-} && ($finish_mode != prepare-warm || $phase != 'local console preflight') ]]; then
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
[[ $candidate =~ ^/nix/store/[a-z0-9]+-nixos-system-wsl-[a-zA-Z0-9._+-]+$ ]]
burst=$candidate/sw/bin/ci-burst
[[ $("$burst" status 2>/dev/null) == 'WSL burst off: 0 active slots'* ]]
initial_hold=$(hold_id /var/lib/myparcelle-ci-wsl/operator-hold)
if [[ $auto == yes && $initial_hold != absent && $initial_hold == "${WSL_CI_ATTEST_OWNED_HOLD:-}" ]]; then
  finish_mode=yes
fi
if [[ $finish_mode == prepare-warm && $initial_hold == absent ]]; then
  echo 'Warm preparation requires an existing operator hold: run sudo ci-burst off --hold first.' >&2
  exit 1
fi
phase='reserve local operator hold'
reserved_hold=$("$burst" attest-reserve "$candidate" "$initial_hold")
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
[[ $(/bin/wslinfo --networking-mode) == nat ]]
windows_stop=$(/bin/wslpath -w "$work")
windows_stop+='\stop'
route=$(ip -4 -j route get "$nat_probe")
gateway=$(jq -er '.[0] | select(.dev == "eth0") | .gateway' <<<"$route")
source4=$(jq -er '.[0].prefsrc' <<<"$route")
source6=$(ip -6 -j address show dev eth0 scope link | jq -er '.[0].addr_info | select(length == 1) | .[0].local')
private_ipv4='^(10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.)'
[[ $gateway =~ $private_ipv4 && $source4 =~ $private_ipv4 ]]
[[ $gateway =~ ^[0-9.]+$ && $source4 =~ ^[0-9.]+$ && $source6 =~ ^[0-9a-fA-F:]+$ ]]
payload=$({
  printf "\$stopEncoded='%s'; \$gateway='%s'; \$source4='%s'; \$source6='%s'; \$port=%d; \$lifetime=%d;\n" \
    "$(printf %s "$windows_stop" | base64 -w0)" "$gateway" "$source4" "$source6" 45938 "$listener_seconds"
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
windows6=$(sed -n 's/^READY://p' "$work/native.log" | tr -d '\r')
printf '%s\n' 'PHASE: Windows listener startup completed'
if [[ ! $windows6 =~ ^fe80:[0-9a-fA-F:]+$ ]]; then
  cat "$work/native.log" >&2
  exit 1
fi

phase='installed three-slot attestation'
"$fixture" "$candidate" "$gateway" "$windows6" 6>&-
phase='finish'
touch "$work/stop"
wait "$native_pid"
native_pid=
rm -rf -- "$work"
work=
[[ $(readlink -f /run/current-system) == "$candidate" ]]
[[ $("$burst" status 2>/dev/null) == 'WSL burst off: 0 active slots'* ]]
"$burst" attest-finish "$candidate" "$reserved_hold" "$finish_mode"
printf '\nOK: three WSL slots attested; burst remains OFF.\n'
