# shellcheck shell=bash
# shellcheck disable=SC2329,SC2034,SC2154 # Stubs and globals are used by the sourced controller functions.
# Preparing a cold warm set while the pool is off (the controller's warm_admitted and
# warm_run, extracted from its script and run unchanged) against a REAL authenticated
# registry (CNCF distribution, htpasswd) on loopback and the real skopeo. Only the
# fetch UID, the bandwidth guard, nft and systemd are stood in for. Proves:
#   - a cold set is fetched with the cutoff lifted for the fetch only, under the
#     operator hold that was already there, which is kept; a hold taken for the run is
#     released; the cutoff is back afterwards, nothing is enabled or registered, and
#     the isolation receipt is untouched;
#   - a set that is already present is verified with no fetch;
#   - an unattested host, a running pool, a wrong credential, a held warm lock, an
#     explicit stop during the fetch and a signal to the preparation each leave no
#     warm result, the cutoff restored and the hold as it was; no fetch outlives them.
# Usage: wsl-ci-warm-admission-test.sh CONTROL_SH HOLD_LIB SLOTS_LIB IMAGES_PY REGISTRY HTPASSWD SKOPEO
set -euo pipefail
control=$1 hold_lib=$2 slots_lib=$3 images_py=$4 registry=$5 htpasswd=$6 skopeo=$7
root=$(mktemp -d)
trap 'kill -9 "${registry_pid:-0}" 2>/dev/null || true; chmod -R u+w -- "$root"; rm -rf -- "$root"' EXIT
mkdir -p "$root/bin" "$root/runtime" "$root/state" "$root/store" "$root/share-root"
bash_bin=$(type -P bash)
ln -s "$skopeo" "$root/bin/skopeo"
export PATH=$root/bin:$PATH
export WSL_CI_ATTEST_LOCK=$root/attest.lock WSL_CI_FETCH_AUTH_DIR=$root/auth

die() {
  [[ ! -f $root/out ]] || cat "$root/out" >&2
  printf 'FAILED: %s\n' "$*" >&2
  exit 1
}

# --- The authenticated registry and its image -------------------------------
port=$((20000 + RANDOM % 20000))
host=127.0.0.1:$port
rand() { python3 -c 'import secrets,string;print("ghp_"+"".join(secrets.choice(string.ascii_letters+string.digits) for _ in range(36)))'; }
token=$(rand)
wrong=$(rand)
"$htpasswd" -Bbn token "$token" >"$root/htpasswd" 2>/dev/null
cat >"$root/registry.yml" <<EOF
version: 0.1
log: { level: error }
storage: { filesystem: { rootdirectory: $root/registry }, delete: { enabled: false } }
http:
  addr: $host
  secret: test
auth:
  htpasswd: { realm: test, path: $root/htpasswd }
EOF
"$registry" serve "$root/registry.yml" >"$root/registry.log" 2>&1 </dev/null &
registry_pid=$!
for _ in {1..50}; do
  curl -s -o /dev/null "http://$host/v2/" && break
  sleep 0.2
done
printf '[[registry]]\nlocation = "%s"\ninsecure = true\n' "$host" >"$root/registries.conf"
printf '{"default":[{"type":"insecureAcceptAnything"}]}\n' >"$root/policy.json"
export CONTAINERS_REGISTRIES_CONF=$root/registries.conf
pin=$(
  python3 - "$root" <<'EOF'
import gzip, hashlib, io, json, os, sys, tarfile
root = sys.argv[1]
base = os.path.join(root, "src")
blobs = os.path.join(base, "blobs", "sha256")
os.makedirs(blobs)
def put(data):
    d = hashlib.sha256(data).hexdigest()
    open(os.path.join(blobs, d), "wb").write(data)
    return "sha256:" + d, len(data)
raw = io.BytesIO()
with tarfile.open(fileobj=raw, mode="w") as t:
    info = tarfile.TarInfo("f"); data = os.urandom(2048); info.size = len(data)
    t.addfile(info, io.BytesIO(data))
diff = "sha256:" + hashlib.sha256(raw.getvalue()).hexdigest()
layer, ls = put(gzip.compress(raw.getvalue(), mtime=0))
config, cs = put(json.dumps({"architecture": "amd64", "os": "linux", "rootfs": {"type": "layers", "diff_ids": [diff]}}).encode())
manifest = {"schemaVersion": 2, "mediaType": "application/vnd.oci.image.manifest.v1+json",
    "config": {"mediaType": "application/vnd.oci.image.config.v1+json", "digest": config, "size": cs},
    "layers": [{"mediaType": "application/vnd.oci.image.layer.v1.tar+gzip", "digest": layer, "size": ls}]}
m, ms = put(json.dumps(manifest).encode())
open(os.path.join(base, "oci-layout"), "w").write('{"imageLayoutVersion":"1.0.0"}')
json.dump({"schemaVersion": 2, "manifests": [{"mediaType": manifest["mediaType"], "digest": m, "size": ms}]}, open(os.path.join(base, "index.json"), "w"))
print(m)
EOF
)
"$skopeo" --policy "$root/policy.json" copy --quiet --preserve-digests --dest-creds "token:$token" "oci:$root/src" "docker://$host/test/warm@$pin" 2>"$root/push.err" ||
  "$skopeo" --policy "$root/policy.json" copy --quiet --preserve-digests --dest-creds "token:$token" "oci:$root/src" "docker://$host/test/warm" 2>>"$root/push.err" ||
  {
    cat "$root/push.err" "$root/registry.log" >&2
    die 'could not push the test image'
  }
reference=$host/test/warm@$pin
python3 "$images_py" reference "$reference" >/dev/null
printf '%s\n' "$token" >"$root/token"
printf '%s\n' "$wrong" >"$root/wrongtoken"

# --- The controller's own functions ----------------------------------------
prefix=wsltest
runtime=$root/runtime
state=$root/state
store_dir=$root/store
hold=$store_dir/operator-hold
warm_root=$store_dir/warm
images_root=$store_dir/images
WSL_CI_CUT_RULES=cut.nft
WSL_CI_LIFT_RULES=lift.nft
export WSL_CI_IMAGES=$images_py WSL_CI_SKOPEO_POLICY=$root/policy.json WSL_CI_AUTH_REPOSITORY=$host/test/warm
export WSL_CI_WARM_IMAGE=$reference WSL_CI_SERVICE_IMAGES=
# shellcheck disable=SC1090
source "$hold_lib"
# shellcheck disable=SC1090
source "$slots_lib"
# shellcheck disable=SC1090
source <(sed -n '/^hold_lock() {/,/^}/p;/^hold_unlock() {/,/^}/p;/^release_hold_if_unchanged() {/,/^}/p;/^slot_lock() {/,/^}/p;/^slot_unlock() {/,/^}/p;/^control_lock() {/,/^}/p;/^cut_seq() {/,/^}/p;/^cut_locked() {/,/^}/p;/^cut_pool() {/,/^}/p;/^cut_pool_if_owned() {/,/^}/p;/^lift_cut() {/,/^}/p;/^cut_in_force() {/,/^}/p;/^warm_stop_fetch() {/,/^}/p;/^warm_restore() {/,/^}/p;/^warm_run() {/,/^}/p;/^warm_admitted() {/,/^}/p;/^warm_command() {/,/^}/p;/^warm_mark_interrupted() {/,/^}/p;/^warm_contended=/p;/^warm_owner=/p;/^warm_took_hold=/p;/^warm_reserved=/p;/^warm_pid=/p' "$control")
declare -F warm_run warm_admitted warm_restore warm_stop_fetch lift_cut cut_in_force >/dev/null || die 'a function under test was not found in the controller'

fail() {
  printf 'ci-burst: %s\n' "$*" >&2
  exit 1
}
sync() { :; }
fetch_guard() { :; }
fetch_share() { mktemp -d "$root/share-root/.fetch.XXXXXX"; }
exclude_activation() { :; }
open_state() { :; }
check_disk_reserve() { :; }
burst_status() { printf '%s\n' "${POOL_STATUS:-WSL burst off: 0 active slots; operator hold=yes; configured slots=0}"; }
check_verification() { [[ -s $state/verified ]] || fail 'run the local isolation verifier first'; }
# What the fetch UID's skopeo would see: the firewall state and the held locks at that moment.
as_fetcher() {
  shift
  cat "$root/nft-state" >>"$root/during"
  for fd in 4 5 6 7 8 9; do
    if [[ -e /proc/self/fd/$fd ]]; then echo "lock descriptor $fd open in the fetch" >>"$root/during"; fi
  done
  [[ -z ${STALL:-} ]] || command sleep "$STALL"
  printf '%s\n' "$*" >>"$root/args"
  "$@"
}
printf '#!%s\nexit 0\n' "$bash_bin" >"$root/bin/systemctl"
cat >"$root/bin/nft" <<EOF
#!$bash_bin
if [[ \$1 == -f ]]; then
  case \$2 in cut.nft) echo cut >"$root/nft-state" ;; lift.nft) echo lift >"$root/nft-state" ;; esac
  exit 0
fi
if [[ \$* == *'list chain'* ]]; then
  if [[ \$(cat "$root/nft-state") == cut ]]; then
    echo '{"nftables":[{"chain":{"name":"cut_out"}},{"rule":{"chain":"cut_out","expr":[{"drop":null}]}}]}'
  else
    echo '{"nftables":[{"chain":{"name":"cut_out"}}]}'
  fi
fi
EOF
printf '#!%s\nexit 0\n' "$bash_bin" >"$root/bin/mountpoint"
chmod +x "$root/bin/systemctl" "$root/bin/nft" "$root/bin/mountpoint"

printf 'fingerprint 3\n' >"$state/verified"
verified_before=$(sha256sum "$state/verified")
state_before=$(ls -A "$state")

reset() {
  chmod -R u+w "$warm_root" "$root/share-root" 2>/dev/null || :
  rm -rf "$warm_root" "$root/share-root"/* "$root/share-root"/.fetch.* "$root/args" "$root/during" "$root/auth" "$runtime/cut-seq" "$runtime/lifted" "$hold"
  echo cut >"$root/nft-state"
  : >"$root/during"
  unset STALL
  export WSL_CI_REGISTRY_TOKEN_FILE=$root/token
}
# The controller's own `warm` command branch (the pool is off unless
# $state/on exists).
prepare() {
  (warm_command warm) >"$root/out" 2>&1
}
# In the background, so errexit stays in force inside it, as in the dispatcher.
attempt() {
  status=0
  prepare &
  wait "$!" || status=$?
}
cut_back() { [[ $(<"$root/nft-state") == cut ]] && [[ ! -e $runtime/lifted ]]; }
no_job_state() {
  [[ $(ls -A "$state") == "$state_before" && $(sha256sum "$state/verified") == "$verified_before" ]] ||
    die 'the preparation changed the isolation receipt or enabled or registered something'
}
no_leftovers() {
  [[ -z $(find "$root/share-root" -mindepth 1 -print -quit) ]] || die 'a fetch share was left behind'
  [[ -z $(find "$warm_root" -mindepth 1 -maxdepth 1 -name '.fetch.*' -print -quit 2>/dev/null) ]] || die 'a partial fetch was left behind'
  [[ -z $(find "$root/auth" -type f -print -quit 2>/dev/null) ]] || die 'a credential file was left behind'
}
no_token() { ! grep -qF -e "$token" -e "$wrong" "$root/out" "$root/args" 2>/dev/null || die 'a token appears in the output or an argument'; }
archived() { python3 "$images_py" verify "$warm_root/${pin#sha256:}" "$pin" >/dev/null 2>&1; }
no_warm_pass() { ! grep -q '^PASS' "$root/out" || die 'a warm PASS was printed for a failed preparation'; }
status_is() { grep -q "^$1" "$warm_root/.status" 2>/dev/null; }

# 1. Cold set under the operator's own hold.
reset
replace_hold "$hold"
held=$(hold_id "$hold")
attempt
[[ $status == 0 ]] || die 'a cold warm set was not prepared under the hold'
archived || die 'the archive is not present and verified'
status_is 'ok 1/1' || die 'the warm status does not say ok'
grep -q '^PASS: the warm set is present and verified$' "$root/out" || die 'no warm result'
grep -qx lift "$root/during" || die 'the fetch ran with the cutoff in force'
[[ $(grep -c . "$root/args") -ge 2 ]] || die 'nothing was fetched'
if grep -q 'lock descriptor' "$root/during"; then die "the fetch inherited a lock: $(grep 'lock descriptor' "$root/during")"; fi
cut_back || die 'the cutoff was not restored after a prepared set'
[[ -e $hold && $(hold_id "$hold") == "$held" ]] || die 'the operator hold was released or replaced'
no_job_state
no_leftovers
no_token
printf '%s\n' 'PASS: a cold set is fetched under the held admission; the cutoff is restored and the hold kept'

# 2. A hold taken for the run is given back; one the operator set meanwhile is not.
reset
attempt
[[ $status == 0 && ! -e $hold ]] || die 'the hold taken for the run was not released'
cut_back || die 'the cutoff was not restored (no hold at start)'
reset
replace_hold "$hold"
held=$(hold_id "$hold")
attempt
[[ $(hold_id "$hold") == "$held" ]] || die 'a pre-existing hold changed'
printf '%s\n' 'PASS: a hold taken for the run is released; a pre-existing hold is untouched'

# 3. Already present: verified, no fetch, no lift needed beyond the admission.
: >"$root/args"
attempt
[[ $status == 0 ]] || die 'a present set did not verify'
[[ ! -s $root/args ]] || die 'a present set was fetched again'
cut_back || die 'the cutoff was not restored after verifying a present set'
printf '%s\n' 'PASS: an archive already present is verified without a fetch'

# 4. Refusals: no warm result, the cutoff back, the hold as it was.
refuse() { # refuse LABEL PATTERN
  [[ $status != 0 ]] || die "$1: the preparation succeeded"
  grep -q "$2" "$root/out" || die "$1: no plain message ($2)"
  no_warm_pass
  cut_back || die "$1: the cutoff was not restored"
  [[ -e $hold && $(hold_id "$hold") == "$held" ]] || die "$1: the hold changed"
  no_job_state
  no_token
}
reset
replace_hold "$hold"
held=$(hold_id "$hold")
mv "$state/verified" "$root/verified.keep"
attempt
mv "$root/verified.keep" "$state/verified"
refuse 'unattested' 'isolation verifier'
[[ ! -s $root/during ]] || die 'unattested: the network was admitted without an isolation receipt'
POOL_STATUS='WSL burst on: 3 active slots; operator hold=no; configured slots=3' attempt
refuse 'pool running' 'finish it with ci-burst off'
[[ ! -s $root/during ]] || die 'pool running: the network was admitted'

reset
replace_hold "$hold"
held=$(hold_id "$hold")
WSL_CI_REGISTRY_TOKEN_FILE=$root/wrongtoken attempt
refuse 'wrong credential' 'refused the read-only credential'
status_is INCOMPLETE || die 'wrong credential: the warm status does not say incomplete'
! archived || die 'wrong credential: something was archived'
no_leftovers

# A held warm lock: nothing is verified, whatever is present.
reset
replace_hold "$hold"
held=$(hold_id "$hold")
attempt
[[ $status == 0 ]] || die 'could not prepare the set for the contention case'
install -d "$warm_root"
exec 7>"$warm_root/.lock"
flock -n 7
attempt
exec 7>&-
[[ $status != 0 ]] || die 'a held warm lock was not a refusal'
grep -q 'nothing was verified' "$root/out" || die 'contention was not reported'
no_warm_pass
cut_back || die 'contention: the cutoff was not restored'
[[ $(hold_id "$hold") == "$held" ]] || die 'contention: the hold changed'
# A second preparation (it holds the attestation lock) is refused with the same words, and does not disturb it.
exec 7>>"$WSL_CI_ATTEST_LOCK"
flock -n 7
attempt
exec 7>&-
[[ $status != 0 ]] || die 'a second preparation succeeded'
grep -q 'nothing was verified' "$root/out" || die 'a second preparation was not refused with the contention message'
no_warm_pass
[[ ! -e $runtime/lifted && $(<"$root/nft-state") == cut ]] || die 'a refused second preparation lifted the cutoff'
printf '%s\n' 'PASS: an unattested host, a running pool, a refused credential and a held warm lock each leave no warm result and the cutoff restored'

# 5. An explicit stop during the fetch preempts it.
leftover_marker=31.4159
# A stalled fetch still alive (the bracket keeps this grep from matching its own command line).
fetch_running() {
  local cmdline
  for cmdline in /proc/[0-9]*/cmdline; do
    if tr '\0' ' ' <"$cmdline" 2>/dev/null | grep -q 'sleep 31[.]4159'; then return 0; fi
  done
  return 1
}
reset
replace_hold "$hold"
held=$(hold_id "$hold")
STALL=$leftover_marker
export STALL
(
  command sleep 1.5
  cut_pool
) &
stopper=$!
started=$SECONDS
attempt
wait "$stopper"
((SECONDS - started < 15)) || die 'a stop did not preempt the fetch'
refuse 'explicit stop' 'a stop was requested'
status_is 'INCOMPLETE interrupted' || die 'the interrupted preparation is not recorded as incomplete'
! archived || die 'an interrupted preparation archived something'
! fetch_running || die 'a fetch outlived the stop'
no_leftovers
printf '%s\n' 'PASS: an explicit stop ends the fetch within seconds and leaves the cutoff in force'

# 6. A signal to the preparation itself restores the cutoff and ends the fetch.
reset
replace_hold "$hold"
held=$(hold_id "$hold")
STALL=$leftover_marker
export STALL
install -d "$warm_root"
printf 'ok 1/1 at stale\n' >"$warm_root/.status"
(warm_command warm) >"$root/out" 2>&1 &
preparation=$!
for _ in {1..100}; do
  [[ $(<"$root/nft-state") == lift ]] && break
  command sleep 0.1
done
[[ $(<"$root/nft-state") == lift ]] || die 'the preparation never lifted the cutoff'
command sleep 0.5
kill -TERM "$preparation"
status=0
wait "$preparation" || status=$?
[[ $status != 0 ]] || die 'a terminated preparation succeeded'
no_warm_pass
cut_back || die 'a terminated preparation left the cutoff lifted'
[[ $(hold_id "$hold") == "$held" ]] || die 'a terminated preparation changed the hold'
! fetch_running || die 'a fetch outlived its terminated preparation'
! archived || die 'a terminated preparation archived something'
status_is 'INCOMPLETE interrupted' || die "a signal left a stale warm status: $(cat "$warm_root/.status")"
no_leftovers
printf '%s\n' 'PASS: a signalled preparation restores the cutoff, records it incomplete and leaves no fetch running'

# 7. The pool on: `warm` runs the same fetch without any admission; the cutoff is the pool's.
: >"$state/on"
echo lift >"$root/nft-state"
printf 'on\n' >"$runtime/lifted"
rm -f "$hold"
reset_pool_on() {
  reset
  echo lift >"$root/nft-state"
  printf 'on\n' >"$runtime/lifted"
}
reset_pool_on
attempt
[[ $status == 0 ]] || die 'a cold warm set was not prepared with the pool on'
archived || die 'pool on: the archive is not present and verified'
grep -q '^PASS: the warm set is present and verified$' "$root/out" || die 'pool on: no warm result'
[[ $(<"$root/nft-state") == lift && -e $runtime/lifted && ! -e $hold ]] || die 'pool on: the preparation changed the pool'
no_leftovers
# Ctrl-C/TERM ends the fetch, records the interruption.
reset_pool_on
install -d "$warm_root"
printf 'ok 1/1 at stale\n' >"$warm_root/.status"
STALL=$leftover_marker
export STALL
(warm_command warm) >"$root/out" 2>&1 &
preparation=$!
command sleep 1.5
kill -TERM "$preparation"
status=0
wait "$preparation" || status=$?
[[ $status != 0 ]] || die 'a terminated pool-on warm succeeded'
! fetch_running || die 'a pool-on fetch outlived its terminated command'
status_is 'INCOMPLETE interrupted' || die 'a pool-on signal left a stale warm status'
! archived || die 'a terminated pool-on warm archived something'
no_leftovers
[[ $(<"$root/nft-state") == lift ]] || die 'the pool-on warm changed the pool cutoff'
# An explicit stop ends it too.
reset_pool_on
STALL=$leftover_marker
export STALL
(
  command sleep 1.5
  cut_pool
) &
stopper=$!
attempt
wait "$stopper"
[[ $status != 0 ]] || die 'a pool-on warm survived a stop'
! fetch_running || die 'a pool-on fetch outlived the stop'
status_is 'INCOMPLETE interrupted' || die 'a pool-on stop left a stale warm status'
rm -f "$state/on"
printf '%s\n' 'PASS: with the pool on, warm fetches as before and ends on Ctrl-C/TERM or a stop, recording it'
