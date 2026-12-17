# shellcheck shell=bash
# The plain-words status report and the daily traffic ledger
# (modules/nixos/myparcelle-ci-wsl-report.sh) with a fake nft: counters that
# grow, restart from zero, and each pool state the report must explain.
# Usage: wsl-ci-report-test.sh REPORT_LIB
set -euo pipefail
report_lib=$1
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
mkdir -p "$root/bin"
cat >"$root/bin/nft" <<'FAKE'
#!/bin/sh
read -r down down_dropped up up_dropped <"$FAKE_COUNTERS"
printf '{"nftables":[{"metainfo":{}},{"counter":{"name":"pool_down","bytes":%s}},{"counter":{"name":"pool_down_dropped","bytes":%s}},{"counter":{"name":"pool_up","bytes":%s}},{"counter":{"name":"pool_up_dropped","bytes":%s}},{"counter":{"name":"unrelated","bytes":7}}]}\n' \
  "$down" "$down_dropped" "$up" "$up_dropped"
FAKE
chmod +x "$root/bin/nft"

die() {
  printf 'FAILED: %s\n' "$*" >&2
  exit 1
}
# Usage: sample "down down_dropped up up_dropped"
export FAKE_COUNTERS=$root/counters
sample() {
  printf '%s\n' "$1" >"$FAKE_COUNTERS"
  PATH="$root/bin:$PATH" bash -euo pipefail -c 'store_dir=$1; source "$2"; traffic_sample' _ "$root/store" "$report_lib"
}
today() { cat "$root/store/traffic/$(date +%F)"; }

sample '1000 100 200 0'
[[ $(today) == '1000 100 200 0' ]] || die 'first sample'
sample '3000 300 500 50'
[[ $(today) == '3000 300 500 50' ]] || die 'second sample'
sample '3000 300 500 50'
[[ $(today) == '3000 300 500 50' ]] || die 'an unchanged counter must add nothing'
# The table was replaced (an apply or a boot): a lower reading restarts.
sample '400 0 100 0'
[[ $(today) == '3400 300 600 50' ]] || die 'counter restart'
echo 'PASS: the ledger adds what the counters gained and survives their restart'

report() {
  # Usage: report BURST_STATUS_LINE [ATTEST_RESULT_LINE]; the report on stderr.
  # Only stderr is the report: stdout is discarded on purpose.
  # shellcheck disable=SC2069
  PATH="$root/bin:$PATH" WSL_CI_DOWN_MBIT=40 WSL_CI_UP_MBIT=10 bash -euo pipefail -c \
    'store_dir=$1; source "$2"; plain_report "$3" "$4"' _ "$root/store" "$report_lib" "$1" "${2:-}" 2>&1 >/dev/null
}
expect() {
  local text=$1 pattern=$2
  [[ $text == *"$pattern"* ]] || {
    printf '%s\n' "$text" >&2
    die "report lacks: $pattern"
  }
}
now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
old=$(date -u -d '3 hours ago' +%Y-%m-%dT%H:%M:%SZ)

out=$(report 'WSL burst on: 3 active slots; operator hold=no; configured slots=3' "attest: PASS at $old for /nix/store/x; pool restored on (3 slots)")
expect "$out" 'Pool: ON: 3 of 3 slot services active locally.'
expect "$out" 'Last attestation: PASSED 3 h'
expect "$out" 'Traffic today'
expect "$out" '3 kB downloaded, 600 B uploaded (delivered, after the ceilings'
expect "$out" 'Ceilings: 40 Mbit/s down, 10 Mbit/s up'
out=$(report 'WSL burst on: 2 active slots; operator hold=no; configured slots=3' \
  "attest: PASS at $old for /nix/store/x; restoring the pool failed: ci-burst: isolation verification is stale")
expect "$out" 'Last attestation: PASSED 3 h'
expect "$out" 'Last automatic restore: failed (ci-burst: isolation verification is stale). A past PASS does not guarantee'

out=$(report 'WSL burst off: 0 active slots; operator hold=yes; configured slots=0' "attest: FAIL at $now: slot 1 failed; log: /x.log")
expect "$out" 'Pool: OFF and HELD'
expect "$out" 'the last attestation FAILED'
expect "$out" 'sudo ci-burst attest --release-hold'
expect "$out" 'Last attestation: FAILED '
# The stamp of a FAIL line is followed by `: PHASE`; its age is its own, never the epoch's.
out=$(report 'WSL burst off: 0 active slots; operator hold=yes; configured slots=0' \
  "attest: FAIL at $old: clear previous runner registrations: dev-01 PC registrar unreachable (exit 75) (local console)")
expect "$out" 'Last attestation: FAILED 3 h'
expect "$out" "could not reach dev-01's PC registrar"
[[ $out != *days* ]] || die 'a FAIL stamp was read as the epoch'
out=$(report 'WSL burst off: 0 active slots; operator hold=yes; configured slots=0' \
  "attest: WAITING: dev-01 PC registrar unreachable at $now; retry 1 of 6 in 1 min while this apply is pending; log: /x.log")
expect "$out" 'retries by itself, a bounded number of times, while that apply is pending'

out=$(report 'WSL burst off: 0 active slots; operator hold=yes; configured slots=0' "attest: RUNNING since $now for /nix/store/x; log: /x.log")
expect "$out" 'an attestation is running now'

out=$(report 'WSL burst off: 0 active slots; operator hold=yes; configured slots=0')
expect "$out" 'ci-burst on at the PC console'
expect "$out" 'Last attestation: none recorded'

out=$(report 'WSL burst off: 0 active slots; operator hold=no; configured slots=0' 'attest: WAITING: no Windows session/WSL interop; will retry at next Windows logon')
expect "$out" 'Pool: OFF: no job runs on this PC.'
expect "$out" 'WAITING'

out=$(report 'WSL burst draining: 2 active slots; operator hold=yes; configured slots=0')
expect "$out" 'DRAINING'
expect "$out" 'someone ran ci-burst off'
out=$(report 'WSL burst draining: 2 active slots; operator hold=yes; configured slots=0' "attest: RUNNING since $now for /nix/store/x; log: /x.log")
expect "$out" 'the attestation after your last apply is draining the pool first'
out=$(report 'WSL burst stopped (saved toggle not mounted): 0 active slots; operator hold=no; configured slots=0')
expect "$out" 'NOT RUNNING (stopped (saved toggle not mounted))'
echo 'PASS: the status report explains each pool state, the last attestation, the day traffic and the ceilings'
