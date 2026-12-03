# shellcheck shell=bash
# The warm set (modules/nixos/myparcelle-ci-wsl-slots.sh § Warm set) under
# `set -euo pipefail`, with the real image-archive verifier and a fake docker:
#   - a slot (offline) never calls skopeo or any network tool, whatever is missing;
#   - every verified service image is loaded into the DinD and named as a job
#     asks for it, the warm image's cache reaches the work volume, its Bun the
#     runner's home, and the runner starts with the cache directory set;
#   - an archive that was modified, shortened, grown, replaced by a symlink or
#     is gone is never loaded (the slot continues without it), a file that
#     changes after its check fails the slot, and a poisoned cache is refused
#     by digest before a byte reaches an engine;
#   - a fetch that finds the warm lock held verifies nothing and is not a success;
#   - the fetch (ci-burst warm) leaves no partial archive, reports every entry
#     it could not get, keeps the rest, and prunes archives no pin names.
# Usage: wsl-ci-warm-test.sh SLOTS_LIB IMAGES_PY FAKE_DOCKER_PY
set -euo pipefail
slots_lib=$1 images_py=$2 fake=$3
root=$(mktemp -d)
trap 'chmod -R u+w -- "$root"; rm -rf -- "$root"' EXIT
mkdir -p "$root/bin"
printf '#!%s\nexec %s %s "$@"\n' "$(command -v bash)" "$(command -v python3)" "$fake" >"$root/bin/docker"
chmod +x "$root/bin/docker"
# Any network tool a slot starts is recorded, and fails.
for tool in skopeo curl wget; do
  # shellcheck disable=SC2016 # The recorded $* is expanded when the stub runs.
  printf '#!%s\necho "%s was run: $*" >> "$FAKE_STATE/network"\nexit 1\n' "$(command -v bash)" "$tool" >"$root/bin/$tool"
  chmod +x "$root/bin/$tool"
done

# Two synthetic pinned images: a service image behind an index, and the
# project's warm image as a plain manifest.
read -r service_pin warm_pin <<<"$(
  python3 - "$root" <<'EOF'
import gzip, hashlib, io, json, os, sys, tarfile
root = sys.argv[1]
layers = open(os.path.join(root, "layers"), "w")
def build(name, with_index):
    base = os.path.join(root, "archive-" + name)
    blobs = os.path.join(base, "blobs", "sha256")
    os.makedirs(blobs)
    def put(data):
        d = "sha256:" + hashlib.sha256(data).hexdigest()
        open(os.path.join(blobs, d[7:]), "wb").write(data)
        return d, len(data)
    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode="w") as t:
        info = tarfile.TarInfo(name); data = os.urandom(4096) + (name * 1000).encode(); info.size = len(data)
        t.addfile(info, io.BytesIO(data))
    diff = "sha256:" + hashlib.sha256(raw.getvalue()).hexdigest()
    layer, layer_size = put(gzip.compress(raw.getvalue(), mtime=0))
    config, config_size = put(json.dumps({"os": "linux", "architecture": "amd64", "padding": "x" * 120,
        "rootfs": {"type": "layers", "diff_ids": [diff]}}).encode())
    manifest = {"schemaVersion": 2, "mediaType": "application/vnd.docker.distribution.manifest.v2+json",
        "config": {"mediaType": "application/vnd.docker.container.image.v1+json", "digest": config, "size": config_size},
        "layers": [{"mediaType": "application/vnd.docker.image.rootfs.diff.tar.gzip", "digest": layer, "size": layer_size}]}
    m, m_size = put(json.dumps(manifest).encode())
    pin = m
    if with_index:
        index = {"schemaVersion": 2, "mediaType": "application/vnd.oci.image.index.v1+json", "manifests": [
            {"mediaType": "application/vnd.docker.distribution.manifest.v2+json", "digest": m, "size": m_size,
             "platform": {"os": "linux", "architecture": "amd64"}}]}
        pin, _ = put(json.dumps(index).encode())
    layers.write(f"{m} {json.dumps([diff], separators=(',', ':'))}\n")
    return pin
service = build("service", True)
warm = build("warm", False)
print(service, warm)
EOF
)"
service_ref=docker.io/library/pg:17-alpine@$service_pin
warm_ref=ghcr.io/test/warm@$warm_pin
service_name=docker.io/library/pg:17-alpine

die() {
  [[ ! -f $root/out ]] || cat "$root/out" >&2
  printf 'FAILED: %s\n' "$*" >&2
  exit 1
}

# Reference parsing: the name a pinned image carries, and what is refused.
[[ $(python3 "$images_py" tag "$service_ref") == "$service_name" ]] || die 'wrong name for a Docker Hub library image'
[[ $(python3 "$images_py" tag docker.io/axllent/mailpit:v1.31.1@"$service_pin") == docker.io/axllent/mailpit:v1.31.1 ]] ||
  die 'wrong name for a Docker Hub user image'
[[ $(python3 "$images_py" tag quay.io/keycloak/keycloak:26.7.2@"$service_pin") == quay.io/keycloak/keycloak:26.7.2 ]] ||
  die 'wrong name for a quay image'
if python3 "$images_py" tag "$warm_ref" 2>/dev/null; then die 'a reference without a tag was accepted as a name'; fi
if python3 "$images_py" tag 'docker.io/library/pg:bad tag@'"$service_pin" 2>/dev/null; then die 'a malformed tag was accepted'; fi

# Controller globals the library expects.
prefix=wsltest
store_dir=$root/store
images_root=$store_dir/images
warm_root=$store_dir/warm
junk=$warm_root/$(printf 'b%.0s' {1..64})
export WSL_CI_IMAGES=$images_py WSL_CI_SKOPEO_POLICY=/dev/null
mkdir -p "$images_root" "$warm_root"

place() { # place NAME PIN: a fresh, sealed copy of an archive in the warm root
  chmod -R u+w "$warm_root/${2#sha256:}" 2>/dev/null || :
  rm -rf "${warm_root:?}/${2#sha256:}"
  cp -r "$root/archive-$1" "$warm_root/${2#sha256:}"
  find "$warm_root/${2#sha256:}" -type f -exec chmod 0444 {} +
}
reset() {
  chmod -R u+w "$warm_root" 2>/dev/null || :
  rm -rf "${warm_root:?}"/*
  place service "$service_pin"
  place warm "$warm_pin"
}

harness() {
  # shellcheck source=modules/nixos/myparcelle-ci-wsl-slots.sh
  source "$slots_lib"
  # shellcheck disable=SC2329 # Called by the sourced library.
  fail() {
    printf 'ci-burst: %s\n' "$*" >&2
    exit 1
  }
  # shellcheck disable=SC2329 # Called by the sourced library.
  sleep() { :; }
  # The fetch's seams (bandwidth guard, fetch UID): the real ones need systemd, nft and a user.
  # shellcheck disable=SC2329 # Called by the sourced library.
  fetch_guard() { :; }
  # shellcheck disable=SC2329 # Called by the sourced library.
  fetch_share() { mktemp -d "$root/share.XXXXXX"; }
  # shellcheck disable=SC2329 # Called by the sourced library.
  as_fetcher() {
    shift
    "$@"
  }
  runner_id=sha256:runner
  "$@"
}

# Usage: run FUNCTION; the exit status goes to $status, output to $root/out,
# the fake engine's record to $root/fake. The test's own functions are
# declared into the child shell.
run() {
  rm -rf "$root/fake"
  mkdir -p "$root/fake"
  cp "$root/layers" "$root/fake/layers"
  status=0
  WSL_CI_SERVICE_IMAGES=$service_ref WSL_CI_WARM_IMAGE=$warm_ref FAKE_STATE=$root/fake PATH=$root/bin:$PATH \
    bash -euo pipefail -c "$(declare -f harness slot_warm grow_after_check fetch_failing prune contended); \
      $(declare -p prefix store_dir images_root warm_root slots_lib images_py junk service_pin warm_pin); harness $1" \
    >"$root/out" 2>&1 || status=$?
}
calls() { cat "$root/fake/calls" 2>/dev/null || :; }
no_network() { [[ ! -e $root/fake/network ]] || die "a network tool ran: $(cat "$root/fake/network")"; }

slot_warm() {
  ensure_warm offline || :
  warm_load 1
  start_runner 1 /usr/local/bin/myparcelle-ci-entry job
}

# 1. Everything verifies: loads, names, extraction, Bun, runner environment.
reset
run slot_warm
[[ $status == 0 ]] || die 'a verified warm set did not load'
no_network
grep -qE "^nested sha256:[0-9a-f]{64} $service_name\$" "$root/fake/tags" || die 'the service image was not named for the job'
[[ $(grep -c '^' "$root/fake/tags") == 1 ]] || die 'a name was given more than once'
grep -q 'exec -i dind docker --host unix:///var/run/engine/docker.sock load' "$root/fake/calls" || die 'the service image did not go to the DinD'
grep -q '^create --name warm ' "$root/fake/calls" || die 'the warm container was not created'
grep -q 'run --rm -i --pull never --user 0 --volume work:/home/runner/_work' "$root/fake/calls" || die 'the cache did not reach the work volume'
[[ -s $root/fake/extracted ]] || die 'the work volume received nothing'
grep -q '^create --name runner .* --env BUN_INSTALL_CACHE_DIR=/home/runner/_work/.bun-install-cache' "$root/fake/calls" ||
  die 'the runner does not know the cache'
grep -q '^cp warm:/home/runner/.bun -$' "$root/fake/calls" || die "the warm image's Bun was not read"
grep -q '^cp - runner:/home/runner/$' "$root/fake/calls" || die "the warm image's Bun did not reach the runner"
grep -q '^rm warm$' "$root/fake/calls" || die 'the warm container was left behind'
[[ $(calls | tail -n 1) == 'start runner' ]] || die 'the runner did not start last'
printf '%s\n' 'PASS: a verified warm set loads into the slot'

# 2. Nothing archived: the slot goes on without it, and touches no network.
chmod -R u+w "$warm_root"
rm -rf "${warm_root:?}"/*
run slot_warm
[[ $status == 0 ]] || die 'a missing warm set stopped the slot'
no_network
grep -q 'no verified archive for' "$root/out" || die 'a missing archive was not reported'
if grep -q 'load' "$root/fake/calls"; then die 'something was loaded without an archive'; fi
grep -q '^create --name runner ' "$root/fake/calls" || die 'the runner did not start without the warm set'
if grep -q 'BUN_INSTALL_CACHE_DIR' "$root/fake/calls"; then die 'a cache directory was announced without a cache'; fi
printf '%s\n' 'PASS: a slot without a warm set still starts, with no network call'

# 3. A modified, shortened, grown, symlinked or renamed archive is never loaded.
tamper() { # tamper KIND PIN
  local dir=$warm_root/${2#sha256:} blob
  # The smallest blob over 100 bytes: the config, never a hash-only name.
  blob=$(find "$dir/blobs/sha256" -type f -size +100c -printf '%s %p\n' | sort -n | head -n 1 | cut -d ' ' -f 2-)
  chmod -R u+w "$dir"
  case $1 in
    flip) printf 'X' | dd of="$blob" bs=1 seek=40 conv=notrunc status=none ;;
    shrink) truncate -s -5 "$blob" ;;
    grow) printf 'extra' >>"$blob" ;;
    link)
      cp "$blob" "$root/elsewhere"
      rm "$blob"
      ln -s "$root/elsewhere" "$blob"
      ;;
    rename) mv "$dir" "$warm_root/$(printf 'a%.0s' {1..64})" ;;
  esac
}
for kind in flip shrink grow link rename; do
  reset
  tamper "$kind" "$service_pin"
  run slot_warm
  [[ $status == 0 ]] || die "a $kind service archive stopped the slot"
  no_network
  grep -q 'no verified archive for docker.io/library/pg' "$root/out" || die "a $kind service archive was not refused"
  if grep -q 'dind docker .* load' "$root/fake/calls"; then die "a $kind service archive was loaded"; fi
  grep -q '^create --name warm ' "$root/fake/calls" || die "a $kind service archive stopped the intact cache"
  reset
  tamper "$kind" "$warm_pin"
  run slot_warm
  [[ $status == 0 ]] || die "a $kind cache archive stopped the slot"
  grep -q 'no verified archive for ghcr.io/test/warm' "$root/out" || die "a $kind cache archive was not refused"
  if grep -q '^create --name warm ' "$root/fake/calls"; then die "a $kind cache archive reached an engine"; fi
  if grep -q 'BUN_INSTALL_CACHE_DIR' "$root/fake/calls"; then die "a $kind cache was announced to the job"; fi
  grep -q 'dind docker .* load' "$root/fake/calls" || die "a $kind cache archive stopped the intact service image"
done
printf '%s\n' 'PASS: a modified, shortened, grown, symlinked or renamed archive is refused, the rest still loads'

# 4. A file that grows after its check fails the slot instead of loading.
reset
grow_after_check() {
  ensure_warm offline
  local blob
  for blob in "$warm_root"/*/blobs/sha256/*; do
    if (($(stat -c %s "$blob") > 100)); then
      chmod u+w "$blob"
      printf 'extra' >>"$blob"
    fi
  done
  warm_load 1
}
run grow_after_check
[[ $status != 0 ]] || die 'a blob that grew after its check was loaded'
grep -q 'changed during transfer\|could not load the verified archive' "$root/out" || die 'the changed blob was not named'
printf '%s\n' 'PASS: a blob that changes after its check stops the slot'

# 5. The fetch: every skopeo call fails. It reports, leaves nothing partial, keeps the rest.
reset
chmod -R u+w "$warm_root/${warm_pin#sha256:}"
rm -rf "${warm_root:?}/${warm_pin#sha256:}"
fetch_failing() {
  local result=0
  ensure_warm fetch || result=$?
  [[ $result == 1 ]]
  [[ -z $(find "$warm_root" -mindepth 1 -maxdepth 1 -name '.fetch.*' -print -quit) ]]
  [[ -d $warm_root/${service_pin#sha256:} && ! -e $warm_root/${warm_pin#sha256:} ]]
}
run fetch_failing
[[ $status == 0 ]] || die 'a failing fetch left partial state or stopped'
grep -q 'could not fetch ghcr.io/test/warm' "$root/out" || die 'the failed fetch was not reported'
grep -q 'no verified archive for ghcr.io/test/warm' "$root/out" || die 'the missing entry was not reported'
[[ $(grep -c 'skopeo was run' "$root/fake/network") -ge 4 ]] || die 'the fetch did not try the registry'
printf '%s\n' 'PASS: a failing fetch reports, leaves no partial archive and keeps the rest'

# 6. The fetch prunes archives no pin names.
reset
mkdir -p "$junk/blobs"
touch "$junk/blobs/x"
chmod -R a-w "$junk"
prune() {
  ensure_warm fetch || :
  [[ ! -e $junk ]]
}
run prune
[[ $status == 0 ]] || die 'the fetch kept an archive no pin names'
printf '%s\n' 'PASS: the fetch prunes archives no pin names'

# 7. Another fetch holds the lock: nothing is verified, so there is no result. Not a
# success, no status written, nothing fetched, nothing pruned, even though every archive
# is intact (a success here would publish a warm PASS nobody verified).
reset
printf 'ok 2/2 at stale\n' >"$warm_root/.status"
mkdir -p "$junk/blobs"
contended() {
  local result=0
  ensure_warm fetch || result=$?
  [[ $result == 75 ]]
  [[ -e $junk ]]
}
exec 7>"$warm_root/.lock"
flock -n 7 || die 'the test could not take the warm lock'
run contended
exec 7>&-
[[ $status == 0 ]] || die 'a fetch under a held warm lock reported success or did something'
grep -q 'nothing was verified' "$root/out" || die 'the held lock was not reported'
no_network
[[ $(<"$warm_root/.status") == 'ok 2/2 at stale' ]] || die 'a contended fetch rewrote the warm status'
printf '%s\n' 'PASS: a fetch under a held warm lock verifies nothing and is never a success'
