# shellcheck shell=bash
release_cutover_hold=no
if [[ $# == 1 && $1 == --release-cutover-hold ]]; then
  release_cutover_hold=yes
elif [[ $# != 0 ]]; then
  echo 'FAIL: usage: wsl-ci-cutover [--release-cutover-hold]' >&2
  exit 64
fi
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
  if ((status != 0)); then
    printf '\nFAIL: WSL CI %s (exit %d); leave burst off and do not arm dev-01.\n' "$phase" "$status" >&2
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
: "${revision?}" "${atyrode:?}" "${native_canary:?}" "${fixture:?}" "${nat_probe:?}"

[[ $revision =~ ^[0-9a-f]{40}$ ]] || {
  echo 'Run this app from a pinned, clean dotfiles revision.' >&2
  exit 1
}
[[ ${WSL_DISTRO_NAME:-} == atyrode-nixos && $(id -un) == alex && -t 0 && -t 1 ]]
initial_status=$(/run/current-system/sw/bin/ci-burst status)
[[ $initial_status == 'WSL burst off: 0 active slots'* ]]
if [[ $release_cutover_hold == yes && $initial_status != *'operator hold=yes;'* ]]; then
  echo 'The explicit hold-release option is only for retrying a failed cutover with its hold still set.' >&2
  exit 1
fi
work=$(mktemp -d)
phase='preview'
"$atyrode" apply wsl --ref "$revision" --preview-json >"$work/preview.json"
if ! fingerprint=$(jq -er --arg rev "$revision" '
  select(.resolvedRevision == $rev and .disruption.status == "safe" and .windowsPlan.canApply == true and .windowsPlan.tunnel.status != "inspect")
  | .disruption.fingerprint | select(test("^[0-9a-f]{64}$"))
' "$work/preview.json"); then
  jq '{resolvedRevision, disruption, nativeCanApply:.windowsPlan.canApply, tunnel:.windowsPlan.tunnel}' "$work/preview.json" >&2
  exit 1
fi
phase='apply'
candidate=$(jq -er '.generations.new | select(test("^/nix/store/[a-z0-9]+-nixos-system-wsl-"))' "$work/preview.json")
"$atyrode" apply wsl --ref "$revision" --expected-disruption "$fingerprint"
[[ $(readlink -f /run/current-system) == "$candidate" ]]
[[ $(/run/current-system/sw/bin/ci-burst status) == 'WSL burst off: 0 active slots'* ]]
phase='reserve local operator hold'
keep_hold=no
if [[ $(/run/current-system/sw/bin/ci-burst status) == *'operator hold=yes;'* ]]; then keep_hold=yes; fi
/run/wrappers/bin/sudo -- /run/current-system/sw/bin/ci-burst off --hold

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
  printf "\$stopEncoded='%s'; \$gateway='%s'; \$source4='%s'; \$source6='%s'; \$port=%d;\n" \
    "$(printf %s "$windows_stop" | base64 -w0)" "$gateway" "$source4" "$source6" 45938
  cat "$native_canary"
} | iconv -f UTF-8 -t UTF-16LE | base64 -w0)
timeout -k 5s 15m /mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe \
  -NoProfile -NonInteractive -EncodedCommand "$payload" >"$work/native.log" 2>&1 &
native_pid=$!
for _ in {1..30}; do
  if grep -q '^READY:' "$work/native.log"; then break; fi
  kill -0 "$native_pid" 2>/dev/null || break
  sleep 1
done
windows6=$(sed -n 's/^READY://p' "$work/native.log" | tr -d '\r')
if [[ ! $windows6 =~ ^fe80:[0-9a-fA-F:]+$ ]]; then
  cat "$work/native.log" >&2
  exit 1
fi

phase='installed three-slot attestation'
# sudo runs only an immutable packaged helper; it never reads a shell script
# from stdin or an operator-writable path.
/run/wrappers/bin/sudo -- "$fixture" "$candidate" "$gateway" "$windows6"
phase='finish'
touch "$work/stop"
wait "$native_pid"
native_pid=
[[ $(readlink -f /run/current-system) == "$candidate" ]]
[[ $(/run/current-system/sw/bin/ci-burst status) == 'WSL burst off: 0 active slots'* ]]
if [[ $keep_hold == no || $release_cutover_hold == yes ]]; then
  /run/wrappers/bin/sudo -- "$candidate/sw/bin/ci-burst" release
fi
printf '\nOK: exact revision applied; three slots attested; WSL burst remains OFF.\n'
