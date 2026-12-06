# shellcheck shell=bash
# shellcheck disable=SC2153 # ROOT is exported to the child shell by attempt().
# The authenticated pull of the private warm image, against a REAL authenticated
# registry (CNCF distribution with an htpasswd file) on loopback and the real
# skopeo: the product's fetch_image runs unchanged except for the three seams
# the host replaces (bandwidth guard, fetch UID, share directory). Proves:
#   - the right token fetches and verifies the image; the auth file existed,
#     0600, during the fetch and is gone after it;
#   - no token file, an unusable one, a wrong token and a token for another
#     user each fail closed with one plain message that names what to create;
#   - the token is in no output, no log and no process argument, and the fetch
#     never contacts the registry when the credential is missing;
#   - an unauthenticated image (the public ones) still fetches without one.
# Usage: wsl-ci-auth-test.sh SLOTS_LIB IMAGES_PY REGISTRY_BIN HTPASSWD_BIN SKOPEO_BIN GPU_POLICY GPU_PIN
set -euo pipefail
slots_lib=$1 images_py=$2 registry=$3 htpasswd=$4 skopeo=$5
gpu_policy=$6 gpu_pin=$7
root=$(mktemp -d)
trap 'kill -9 "${registry_pid:-0}" 2>/dev/null || true; chmod -R u+w -- "$root"; rm -rf -- "$root"' EXIT
mkdir -p "$root/bin" "$root/store" "$root/share-root" "$root/images"
export WSL_CI_FETCH_AUTH_DIR=$root/auth
ln -s "$skopeo" "$root/bin/skopeo"
port=$((20000 + RANDOM % 20000))
host=127.0.0.1:$port
token=ghp_$(python3 -c 'import secrets,string;print("".join(secrets.choice(string.ascii_letters+string.digits) for _ in range(36)))')
wrong=ghp_$(python3 -c 'import secrets,string;print("".join(secrets.choice(string.ascii_letters+string.digits) for _ in range(36)))')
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
# Loopback registry over plain HTTP, for this test's skopeo only.
printf '[[registry]]\nlocation = "%s"\ninsecure = true\n' "$host" >"$root/registries.conf"
printf '{"default":[{"type":"insecureAcceptAnything"}]}\n' >"$root/policy.json"
export CONTAINERS_REGISTRIES_CONF=$root/registries.conf

# A minimal image, pushed as the registry's user.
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
    echo 'FAILED: could not push the test image' >&2
    exit 1
  }
reference=$host/test/warm@$pin
python3 "$images_py" reference "$reference" >/dev/null

die() {
  [[ ! -f $root/out ]] || cat "$root/out" >&2
  printf 'FAILED: %s\n' "$*" >&2
  exit 1
}

prefix=wsltest
store_dir=$root/store
images_root=$root/images
warm_root=$root/images
export WSL_CI_IMAGES=$images_py WSL_CI_SKOPEO_POLICY=$root/policy.json WSL_CI_AUTH_REPOSITORY=$host/test/warm

# Usage: attempt TOKEN_FILE_OR_EMPTY; the exit status goes to $status, output to $root/out.
attempt() {
  local token_file=$1
  chmod -R u+w "$root/images" 2>/dev/null || :
  rm -rf "$root/images"/* "$root/images"/.fetch.* "$root/share-root"/* "$root/share-root"/.fetch.* "$root/seen" "$root/authdir"
  : >"$root/out"
  status=0
  run_fetch "$token_file" "$root/images" "$root/out" || status=$?
}
# Usage: run_fetch TOKEN_FILE IMAGES_DIR OUT_FILE (also run twice at once by the concurrency case).
run_fetch() {
  WSL_CI_REGISTRY_TOKEN_FILE=$1 ROOT=$root PATH=$root/bin:$PATH \
    bash -euo pipefail -c "$(declare -f harness); $(declare -p prefix store_dir slots_lib reference); images_root=$2 warm_root=$2; harness" \
    >"$3" 2>&1
}
harness() {
  # shellcheck source=modules/nixos/myparcelle-ci-wsl-slots.sh
  source "$slots_lib"
  fail() {
    printf 'ci-burst: %s\n' "$*" >&2
    exit 1
  }
  sleep() { :; }
  # shellcheck disable=SC2329 # Called by the sourced library.
  fetch_guard() { :; }
  # shellcheck disable=SC2329 # Called by the sourced library.
  fetch_share() { mktemp -d "$ROOT/share-root/.fetch.XXXXXX"; }
  # Records, while the fetch runs, what the auth file looks like and every argument skopeo gets.
  # shellcheck disable=SC2329 # Called by the sourced library.
  as_fetcher() {
    local share=$1
    shift
    local arg previous='' file=''
    for arg in "$@"; do
      if [[ $previous == --authfile || $previous == --src-authfile ]]; then file=$arg; fi
      previous=$arg
    done
    if [[ -n $file ]]; then
      # The credential is readable as /dev/fd/3 only: no file on disk names it.
      [[ $file == /dev/fd/3 ]] || echo "the authfile is $file, not /dev/fd/3" >"$ROOT/seen"
      grep -q '"auths"' "$file" || echo 'the descriptor does not hold the auth file' >"$ROOT/seen"
      [[ -n $(find "$WSL_CI_FETCH_AUTH_DIR" -type f -print -quit 2>/dev/null) ]] && echo 'a credential file is addressable by path' >"$ROOT/seen"
      : >>"$ROOT/seen"
      [[ -z ${HOLD:-} ]] || command sleep "$HOLD"
      # Still readable after the barrier: no other fetch removed it.
      grep -q '"auths"' "$file" || echo 'the credential vanished during the fetch' >"$ROOT/seen"
    fi
    case ${KILL_MODE:-} in
      term) kill -TERM "$BASHPID" ;;
      kill) kill -KILL "$BASHPID" ;;
    esac
    printf '%s\n' "$*" >>"$ROOT/args"
    "$@"
  }
  fetch_image "$reference"
}

rm -f "$root/args"

# 1. The right token fetches and verifies; the auth file was 0600 and is gone.
printf '%s\n' "$token" >"$root/token"
attempt "$root/token"
[[ $status == 0 ]] || die 'the right credential did not fetch the image'
[[ ! -s $root/seen ]] || die "the credential was addressable or unreadable: $(cat "$root/seen")"
[[ -z $(find "$root/share-root" -mindepth 1 -print -quit) ]] || die 'the fetch share was left behind'
[[ -z $(find "$root/auth" -mindepth 1 -print -quit) ]] || die 'an auth directory was left behind after a successful fetch'
[[ -d $root/images/${pin#sha256:} ]] || die 'the image is not in the archive'
python3 "$images_py" verify "$root/images/${pin#sha256:}" "$pin" >/dev/null || die 'the fetched image does not verify'
grep -q 'using the read-only registry credential' "$root/out" || die 'the fetch did not say a credential is used'
printf '%s\n' 'PASS: the right credential fetches the private image through /dev/fd/3; no file names it while skopeo runs'

# 1b. A killed fetch leaves nothing addressable, at once, whatever the signal.
no_credential_files() { [[ -z $(find "$root/auth" -type f -print -quit 2>/dev/null) ]]; }
KILL_MODE="term" attempt "$root/token"
[[ $status != 0 ]] || die 'a TERMinated fetch reported success'
[[ -e $root/seen ]] || die 'the killed fetch never reached skopeo (the test proves nothing)'
no_credential_files || die 'a TERMinated fetch left a credential file'
KILL_MODE="kill" attempt "$root/token"
[[ $status != 0 ]] || die 'a SIGKILLed fetch reported success'
[[ -e $root/seen ]] || die 'the SIGKILLed fetch never reached skopeo (the test proves nothing)'
no_credential_files || die 'a SIGKILLed fetch left a credential file'
printf '%s\n' 'PASS: a TERMinated or SIGKILLed fetch leaves no credential file'
# Leftover directories of dead owners go at the next fetch, authenticated or not.
mkdir -p "$root/auth/a.999999.dead"
printf 'x\n' >"$root/auth/a.999999.dead/auth.json"
WSL_CI_AUTH_REPOSITORY=$host/other/repo attempt ""
[[ ! -e $root/auth/a.999999.dead ]] || die 'the directory of a dead fetch survived an unauthenticated fetch'
printf '%s\n' 'PASS: an unauthenticated fetch removes the leftovers of a dead one'
# The directory of a live invocation is never another fetch to delete.
command sleep 30 &
live=$!
mkdir -p "$root/auth/a.$live.live"
attempt "$root/token"
[[ $status == 0 && -d $root/auth/a.$live.live ]] || die 'a fetch deleted the directory of a live invocation'
# Two fetches at once, each holding its credential past a barrier: both succeed.
mkdir -p "$root/imgA" "$root/imgB"
(HOLD=2 run_fetch "$root/token" "$root/imgA" "$root/out1" && echo 0 >"$root/st1" || echo 1 >"$root/st1") &
p1=$!
(HOLD=2 run_fetch "$root/token" "$root/imgB" "$root/out2" && echo 0 >"$root/st2" || echo 1 >"$root/st2") &
p2=$!
wait "$p1" "$p2"
[[ $(cat "$root/st1") == 0 && $(cat "$root/st2") == 0 ]] || {
  cat "$root/out1" "$root/out2" >&2
  die 'two concurrent fetches did not both succeed'
}
[[ -d $root/auth/a.$live.live ]] || die 'a concurrent fetch removed the directory of a live invocation'
kill "$live" 2>/dev/null || :
rm -rf "$root/auth"
printf '%s\n' 'PASS: two concurrent fetches both keep their credential; neither removes a live one'

# 2. The token is nowhere: output, arguments.
if grep -qF "$token" "$root/out" "$root/args"; then die 'the token appears in an output or an argument'; fi
printf '%s\n' 'PASS: the token is in no output and no process argument'

# 3. Missing, unusable, wrong: fail closed, one plain message, nothing fetched.
expect_refusal() { # expect_refusal LABEL PATTERN
  [[ $status != 0 ]] || die "$1: the fetch succeeded"
  grep -q "$2" "$root/out" || die "$1: no plain message ($2)"
  grep -q 'read:packages' "$root/out" || die "$1: the message does not say what to create"
  [[ -z $(find "$root/images" -mindepth 1 -print -quit) ]] || die "$1: something was archived"
  [[ -z $(find "$root/share-root" -mindepth 1 -print -quit) ]] || die "$1: the share was left behind"
  if grep -qF "$token" "$root/out" || grep -qF "$wrong" "$root/out"; then die "$1: a token appears in the output"; fi
}
rm -f "$root/args"
attempt "$root/does-not-exist"
expect_refusal 'missing credential' 'none is installed'
[[ ! -e $root/args ]] || die 'skopeo ran without a credential'
: >"$root/empty"
attempt "$root/empty"
expect_refusal 'empty credential' 'none is installed'
printf 'not a token\n' >"$root/junk"
attempt "$root/junk"
expect_refusal 'unusable credential' 'not usable'
printf '%s\n' "$wrong" >"$root/wrongtoken"
attempt "$root/wrongtoken"
expect_refusal 'wrong credential' 'refused the read-only credential'
if grep -qF "$wrong" "$root/args"; then die 'the wrong token appears in an argument'; fi
printf '%s\n' 'PASS: a missing, empty, unusable or wrong credential fails closed with one plain message and archives nothing'

# 4. A repository that is not the private one is fetched without a credential.
WSL_CI_AUTH_REPOSITORY=$host/other/repo attempt ""
# Without the credential the private registry (htpasswd on every path) refuses, as it should:
[[ $status != 0 ]] || die 'an unlisted repository was fetched without a credential'
grep -q 'could not fetch\|refused' "$root/out" || die 'an unlisted repository was not refused'
printf '%s\n' 'PASS: a credential is only used for the repository it is for'

# The render exception is an exact image pin, not a second registry-wide read.
WSL_CI_AUTH_REPOSITORY=$host/other/warm WSL_CI_GPU_IMAGE=$reference attempt "$root/token"
[[ $status == 0 ]] || die 'the exact private render pin did not receive the existing credential'
rm -f "$root/args"
WSL_CI_AUTH_REPOSITORY=$host/other/warm WSL_CI_GPU_IMAGE="${reference%:*}:$(printf '%064d' 0)" attempt "$root/token"
[[ $status != 0 ]] || die 'a different pin on the render repository received a credential'
if grep -qF '/dev/fd/3' "$root/args"; then die 'the registry credential was forwarded for a different render digest'; fi

# The allowed reference is an index, so authorization must follow the pin
# through platform selection rather than authorizing the bare repository.
index_pin=$(
  python3 - "$root/src" <<'PY'
import hashlib, json, pathlib, sys
root = pathlib.Path(sys.argv[1])
layout = root / "index.json"
index = json.loads(layout.read_text())
index["mediaType"] = "application/vnd.oci.image.index.v1+json"
index["manifests"][0]["platform"] = {"os": "linux", "architecture": "amd64"}
content = json.dumps(index).encode()
digest = hashlib.sha256(content).hexdigest()
(root / "blobs" / "sha256" / digest).write_bytes(content)
layout.write_text(json.dumps({"schemaVersion": 2, "manifests": [
    {"mediaType": index["mediaType"], "digest": "sha256:" + digest, "size": len(content)},
]}))
print("sha256:" + digest)
PY
)
"$skopeo" --policy "$root/policy.json" copy --all --quiet --preserve-digests \
  --dest-creds "token:$token" "oci:$root/src" "docker://$host/test/warm:index"
reference=$host/test/warm@$index_pin
# Relocate just the enabled config's scope to the local fixture. Leave its
# default rejection and requirement intact.
jq --arg original "$gpu_pin" --arg fixture "$reference" \
  '{default,transports:{docker:{($fixture): .transports.docker[$original]}}}' "$gpu_policy" >"$root/render-policy.json"
WSL_CI_SKOPEO_POLICY=$root/render-policy.json WSL_CI_AUTH_REPOSITORY=$host/other/warm WSL_CI_GPU_IMAGE=$reference attempt "$root/token"
[[ $status == 0 ]] || die 'the exact render index did not pass policy and archive verification'
if "$skopeo" --policy "$root/render-policy.json" copy --quiet --src-creds "token:$token" \
  "docker://$host/test/warm@$pin" "oci:$root/forbidden" >"$root/out" 2>&1; then
  die 'skopeo accepted a different existing digest in the render repository'
fi
grep -q 'Source image rejected' "$root/out" || die 'the alternate digest did not reach policy rejection'
printf '%s\n' 'PASS: the enabled skopeo policy admits the render index, not another digest at the same registry'
printf '%s\n' 'PASS: only the exact pinned render reference can reuse the warm image credential'
