# shellcheck shell=bash
[[ $# == 0 ]] || { echo 'FAIL: wsl-ci-cutover takes no arguments.' >&2; exit 64; }
phase='local console preflight'
work=
native_pid=
cleanup() {
  local status=$?
  if [[ -n $work ]]; then
    touch "$work/stop"
    if [[ -n $native_pid ]]; then wait "$native_pid" || :; fi
    rm -rf -- "$work"
  fi
  if ((status != 0)); then
    printf '\nFAIL: WSL CI %s (exit %d); leave burst off.\n' "$phase" "$status" >&2
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

[[ $revision =~ ^[0-9a-f]{40}$ ]] || { echo 'Run this app from a pinned, clean dotfiles revision.' >&2; exit 1; }
[[ ${WSL_DISTRO_NAME:-} == atyrode-nixos && $(id -un) == alex && -t 0 && -t 1 ]]
[[ $(/run/current-system/sw/bin/ci-burst status) == 'WSL burst off: 0 active slots'* ]]
work=$(mktemp -d)
phase='preview'
"$atyrode" apply wsl --ref "$revision" --preview-json >"$work/preview.json"
if ! fingerprint=$(jq -er --arg rev "$revision" '
  select(.resolvedRevision == $rev and .disruption.status == "safe" and .windowsPlan.canApply == true)
  | .disruption.fingerprint | select(test("^[0-9a-f]{64}$"))
' "$work/preview.json"); then
  jq '{resolvedRevision, disruption, nativeCanApply:.windowsPlan.canApply, tunnel:.windowsPlan.tunnel}' "$work/preview.json" >&2
  exit 1
fi
phase='apply'
"$atyrode" apply wsl --ref "$revision" --expected-disruption "$fingerprint"
[[ $(readlink -f /run/current-system) == "$(jq -er .generations.new "$work/preview.json")" ]]
[[ $(/run/current-system/sw/bin/ci-burst status) == 'WSL burst off: 0 active slots'* ]]

phase='native Windows canaries'
windows_stop=$(/bin/wslpath -w "$work")
windows_stop+='\stop'
gateway=$(ip -4 -j route get 1.1.1.1 | jq -er '.[0] | select(.dev == "eth0") | .gateway')
source4=$(ip -4 -j route get 1.1.1.1 | jq -er '.[0].prefsrc')
source6=$(ip -6 -j address show dev eth0 scope link | jq -er '.[0].addr_info | select(length == 1) | .[0].local')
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
/run/wrappers/bin/sudo -- "$fixture" "$gateway" "$windows6"
phase='finish'
touch "$work/stop"
wait "$native_pid"
native_pid=
[[ $(/run/current-system/sw/bin/ci-burst status) == 'WSL burst off: 0 active slots'* ]]
printf '\nOK: exact revision applied; three slots attested; WSL burst remains OFF.\n'
