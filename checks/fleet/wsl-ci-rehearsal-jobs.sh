# shellcheck shell=bash
# TEST-ONLY. Runs a job's downloads in a REAL slot of the rehearsal VM, through
# the product's own functions (modules/nixos/myparcelle-ci-wsl-slots.sh: engine,
# DinD, warm set, runner container), without attestation or a GitHub runner
# registration, so the harness can count what crosses the uplink with and
# without the warm set. Assigned by the Nix wrapper:
: "${images_py:?}" "${slots_lib:?}" "${runner_image:?}" "${dind_image:?}" "${service_images:?}" "${fixture_dir:?}"
: "${steps_file:?}" "${make_image:?}" "${leak_probe:?}" "${leak_scan:?}" "${bun_zip_sha256:?}" "${log_dir:?}"
slot=1
warm_pin_file=/run/wsl-rehearsal-warm-pin

job_environment() {
  prefix=myparcelle-ci-wsl
  store_dir=/var/lib/$prefix
  runtime=/run/$prefix
  storage=$(systemctl show -p ExecStart --value "$prefix-store.service" | grep -o 'path=[^ ;]*' | head -n 1 | cut -d = -f 2)
  if [[ ! -x $storage ]]; then
    echo 'rehearsal: cannot locate the installed slice storage helper' >&2
    exit 1
  fi
  : "${slot_bytes:?}"
  slot_kib=$((slot_bytes / 1024))
  reserve_kib=$((15 * 1024 * 1024))
  export WSL_CI_SLOTS=$slots_lib
  export WSL_CI_ENGINE_STOP=${engine_stop_py:?}
  images_root=$store_dir/images
  warm_root=$store_dir/warm
  export WSL_CI_IMAGES=$images_py
  WSL_CI_SKOPEO_POLICY=$(grep -o '^export WSL_CI_SKOPEO_POLICY=.*' "$(readlink -f "$(command -v ci-burst)")" | cut -d = -f 2)
  export WSL_CI_SKOPEO_POLICY
  # The fetch seam #952 added: the same values the installed ci-burst exports.
  local cli
  cli=$(readlink -f "$(command -v ci-burst)")
  WSL_CI_FETCH_UID=$(grep -o '^export WSL_CI_FETCH_UID=.*' "$cli" | cut -d = -f 2)
  WSL_CI_FETCH_USER=$(grep -o '^export WSL_CI_FETCH_USER=.*' "$cli" | cut -d = -f 2)
  WSL_CI_FETCH_ROOT=$(grep -o '^export WSL_CI_FETCH_ROOT=.*' "$cli" | cut -d = -f 2)
  WSL_CI_FETCH_RESOLV_CONF=$(grep -o '^export WSL_CI_FETCH_RESOLV_CONF=.*' "$cli" | cut -d = -f 2)
  export WSL_CI_FETCH_UID WSL_CI_FETCH_USER WSL_CI_FETCH_ROOT WSL_CI_FETCH_RESOLV_CONF
  export WSL_CI_SERVICE_IMAGES=$service_images
  WSL_CI_WARM_IMAGE=$(cat "$warm_pin_file" 2>/dev/null || :)
  export WSL_CI_WARM_IMAGE
  fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
  }
  # shellcheck disable=SC2329 # The product's open_template calls this guard.
  check_disk_reserve() {
    local free
    free=$(ci-burst storage-status | sed -n 's/^windows_free_kib=\([0-9]\+\) .*/\1/p')
    if [[ ! $free =~ ^[0-9]+$ ]] || ((free < reserve_kib + $1 * slot_kib)); then
      fail 'Windows reserve cannot cover the rehearsal template and slot'
    fi
  }
  # shellcheck disable=SC1090
  source "$slots_lib"
}

# The warm image the project will publish, built from the fixture lockfile
# with the pinned Bun release, laid out like a fetched image.
make_warm_image() {
  local tmp group pin
  group=$(id -gn nobody)
  tmp=$(mktemp -d /var/tmp/warm-image.XXXXXX)
  chmod 0755 "$tmp"
  install -d -o nobody -g "$group" -m 0700 "$tmp/home" "$tmp/proj" "$tmp/cache"
  cp "$fixture_dir/base/package.json" "$fixture_dir/base/bun.lock" "$tmp/proj/"
  chown -R "nobody:$group" "$tmp/proj"
  runuser -u nobody -- env -i PATH="$PATH" HOME="$tmp/home" BUN_INSTALL_CACHE_DIR="$tmp/cache" NO_COLOR=1 \
    bun install --cwd "$tmp/proj" --frozen-lockfile --ignore-scripts --no-progress
  curl -fsSL --retry 8 --retry-delay 5 --retry-all-errors -o "$tmp/bun.zip" https://github.com/oven-sh/bun/releases/download/bun-v1.4.4/bun-linux-x64.zip
  printf '%s  %s\n' "$bun_zip_sha256" "$tmp/bun.zip" | sha256sum -c -
  unzip -j -o -q "$tmp/bun.zip" bun-linux-x64/bun -d "$tmp"
  install -d -m 0700 "$warm_root"
  pin=$(python3 "$make_image" "$warm_root" "$tmp/cache" "$tmp/bun")
  printf 'ghcr.io/tyrode-dev/myparcelle-ci-warm:rehearsal@%s\n' "$pin" >"$warm_pin_file"
  rm -rf "$tmp"
  printf 'WARM-IMAGE: %s\n' "$(cat "$warm_pin_file")"
}

# One slot: a fresh engine and DinD, the warm set when PHASE is not `before`,
# and (unless `clean`) the job steps as the runner account. `after` ends with
# what a hostile job would leave behind, to be searched for by `clean`.
# shellcheck disable=SC2154 # runner_id is set by start_engine.
job() {
  local phase=$1 body steps code log origin
  log=$log_dir/job-$phase.log
  job_environment
  if [[ $phase == before ]]; then
    WSL_CI_WARM_IMAGE=
    WSL_CI_SERVICE_IMAGES=
  fi
  stamp "JOB-PHASE: $phase start"
  open_template 1
  origin=$(stat -c '%d:%i' "$store_dir/template.img")
  case "$phase" in
    before) printf '%s\n' "$origin" >"$runtime/rehearsal-cold-origin" ;;
    after)
      [[ $origin != "$(<"$runtime/rehearsal-cold-origin")" ]] || fail 'the changed warm set did not rebuild the template'
      printf '%s\n' "$origin" >"$runtime/rehearsal-warm-origin"
      ;;
    clean) [[ $origin == "$(<"$runtime/rehearsal-warm-origin")" ]] || fail 'the clean job did not reuse the warm template' ;;
  esac
  start_engine "$slot"
  close_template
  start_dind "$slot"
  stamp "JOB-PHASE: $phase engine ready"
  if [[ $phase == clean ]]; then
    clean_check
    stop_engine "$slot"
    return
  fi
  steps=$(base64 -w0 "$steps_file")
  body="set -euo pipefail
printf %s '$steps' | base64 -d >/tmp/steps.sh
install -d -o 1001 -g 1001 /home/runner/_work/proj
printf %s '$(base64 -w0 "$fixture_dir/job/package.json")' | base64 -d >/home/runner/_work/proj/package.json
printf %s '$(base64 -w0 "$fixture_dir/job/bun.lock")' | base64 -d >/home/runner/_work/proj/bun.lock
chown -R 1001:1001 /home/runner/_work/proj
exec setpriv --reuid=1001 --regid=1001 --init-groups env HOME=/home/runner USER=runner PROJECT=/home/runner/_work/proj POISON=$([[ $phase == after ]] && echo 1 || echo 0) bash /tmp/steps.sh"
  start_runner "$slot" /bin/bash -c "$body"
  code=$(slot_docker "$slot" wait runner)
  slot_docker "$slot" logs runner >"$log" 2>&1 || :
  cat "$log"
  stamp "JOB-PHASE: $phase job exited $code"
  [[ $code == 0 ]] || fail "the $phase job failed (exit $code)"
  if [[ $phase == after ]]; then
    grep -E '^POISONED .*react@.*/index.js as uid 1001$' "$log" || fail 'the job did not overwrite an existing cache file as the runner user'
    # A hostile job's image in its engine must not reach the next job either.
    slot_docker "$slot" exec dind docker --host unix:///var/run/engine/docker.sock tag postgres:17-alpine poisoned/image:latest
  fi
  stop_engine "$slot"
  ! mountpoint --quiet "/var/lib/$prefix-engine-$slot" || fail 'the slice stayed mounted'
}

# One hash of every file of the slot's private cache copy.
# shellcheck disable=SC2154 # runner_id is set by start_engine.
cache_hash() {
  slot_docker "$slot" run --rm --pull never --user 0 --volume work:/home/runner/_work --entrypoint bash "$runner_id" \
    -c 'cd /home/runner/_work/.bun-install-cache && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum'
}

# The same hash, of /cache in the warm image's archive on the host (the pristine bytes), and the genuine react file.
warm_image_tree() {
  local hex=${WSL_CI_WARM_IMAGE##*@sha256:} tmp layer
  tmp=$(mktemp -d)
  layer=$(jq -r '.layers[0].digest' "$warm_root/$hex/blobs/sha256/$hex")
  tar -xzf "$warm_root/$hex/blobs/sha256/${layer#sha256:}" -C "$tmp" cache
  (cd "$tmp/cache" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum)
  (cd "$tmp/cache" && sha256sum react@*@@@1/index.js | cut -d ' ' -f 1) >"$log_dir/genuine-react.sha"
  rm -rf "$tmp"
}

host_tree() { (cd "$warm_root" && find . -type f ! -name .lock ! -name .status -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum); }

# The next slot, started fresh with the warm set: nothing a job could write.
# shellcheck disable=SC2154 # runner_id is set by start_engine.
clean_check() {
  local present pristine copy genuine installed
  present=$(slot_docker "$slot" exec dind docker --host unix:///var/run/engine/docker.sock image ls --format '{{.Repository}}:{{.Tag}}' | sort | tr '\n' ' ')
  [[ $present != *poisoned* ]] || fail "the previous job's image reached the next job: $present"
  # The job overwrote an existing file of ITS cache copy as the runner user.
  # This slot's copy equals the warm image's /cache byte for byte ...
  pristine=$(warm_image_tree)
  copy=$(cache_hash)
  printf 'CLEAN: warm image /cache tree %s\nCLEAN: next slot cache tree   %s\n' "$pristine" "$copy"
  [[ -n $pristine && $copy == "$pristine" ]] || {
    printf 'CLEAN: first lines of the slot tree: %s\n' "$(slot_docker "$slot" run --rm --pull never --user 0 --volume work:/home/runner/_work --entrypoint bash "$runner_id" -c 'cd /home/runner/_work/.bun-install-cache && find . -type f | LC_ALL=C sort | head -n 3; find . -type f | wc -l')"
    fail "the next job's cache differs from the warm image's /cache"
  }
  # ... a frozen install from it installs the genuine bytes ...
  genuine=$(cat "$log_dir/genuine-react.sha")
  start_runner "$slot" /bin/bash -c "set -euo pipefail
install -d -o 1001 -g 1001 /home/runner/_work/proj
printf %s '$(base64 -w0 "$fixture_dir/job/package.json")' | base64 -d >/home/runner/_work/proj/package.json
printf %s '$(base64 -w0 "$fixture_dir/job/bun.lock")' | base64 -d >/home/runner/_work/proj/bun.lock
chown -R 1001:1001 /home/runner/_work/proj
exec setpriv --reuid=1001 --regid=1001 --init-groups env HOME=/home/runner PATH=/home/runner/.bun/bin:\$PATH bash -c 'cd /home/runner/_work/proj && bun install --frozen-lockfile --ignore-scripts >/dev/null && sha256sum node_modules/react/index.js | cut -d\" \" -f1'"
  slot_docker "$slot" wait runner >/dev/null
  installed=$(slot_docker "$slot" logs runner 2>&1 | tail -n 1)
  printf 'CLEAN: genuine react/index.js %s\nCLEAN: installed              %s\n' "$genuine" "$installed"
  [[ -n $genuine && $installed == "$genuine" ]] || fail 'a frozen install from the next slot installed other bytes than the warm image holds'
  printf 'CLEAN: nothing the previous job wrote is in this slot (images: %s)\n' "$present"
  # ... and the host archive is byte for byte what it was before any job ran.
  [[ $(host_tree) == "$(cat "$log_dir/host-tree.sha")" ]] || fail 'the host warm archive changed'
  printf 'CLEAN: the host warm archive tree is unchanged (%s)\n' "$(host_tree)"
  local entry hex
  local -a entries
  read -ra entries <<<"${WSL_CI_SERVICE_IMAGES//$'\n'/ } $WSL_CI_WARM_IMAGE"
  for entry in "${entries[@]}"; do
    hex=${entry##*@sha256:}
    python3 "$images_py" verify "$warm_root/$hex" "sha256:$hex" >/dev/null || fail "the archive for $entry no longer verifies"
  done
  printf 'CLEAN: every archive on the host still verifies against its pin\n'
}

# The test guest overlays a pre-boot read-only store with its writable tmpfs.
# Only the upper layer can acquire a secret created by this running guest.
store_upperdir() {
  local options lower upper
  # Stage 2 can bind the same overlay read-only over itself. The kernel
  # reports its layers by their original names in the initrd's /sysroot.
  [[ $(findmnt -rnR -M /nix/store -o TARGET | sort -u) == /nix/store ]] || return 1
  options=$(findmnt -rn -M /nix/store -o FSTYPE,FS-OPTIONS | sort -u) || return 1
  [[ $options == 'overlay '* && $options != *$'\n'* ]] || return 1
  lower=$(tr ',' '\n' <<<"${options#overlay }" | sed -n 's/^lowerdir=//p')
  upper=$(tr ',' '\n' <<<"${options#overlay }" | sed -n 's/^upperdir=//p')
  lower=${lower#/sysroot}
  upper=${upper#/sysroot}
  [[ $lower == /nix/.ro-store && $upper == /nix/.rw-store/* && $(realpath -e -- "$upper") == "$upper" ]] || return 1
  findmnt -rn -M "$lower" -t virtiofs -O ro >/dev/null || return 1
  [[ $(findmnt -rn -T "$upper" -t tmpfs -O rw -o TARGET) == /nix/.rw-store ]] || return 1
  printf '%s\n' "$upper"
}

# Only the scanner's dedicated completion status can attest a clean scan.
require_clean_credential_files() {
  local status=0
  python3 "$leak_scan" "$@" || status=$?
  case $status in
    0) fail 'the registry token was found outside its secret file' ;;
    3) ;;
    *) fail 'could not complete the writable-file credential scan' ;;
  esac
}

check_credential_locations() {
  local tokenfile=$1 upper control
  local -a pipe_status
  upper=$(store_upperdir) || fail 'cannot establish the writable and immutable layers of the guest Nix store'
  # A harmless write to a dedicated store fixture must be found in the upper
  # layer; restore the pre-boot bytes before checking for the bogus credential.
  control=$(mktemp)
  printf 'guest copy-up control %s\n' "$RANDOM$RANDOM" >"$control"
  # Like the Nix daemon, write through the overlay only in a private mount
  # namespace; never change the guest's normal read-only store view.
  unshare --mount --propagation private -- bash -es -- "$control" "$leak_probe" "$upper" "$leak_scan" <<'PROBE' || fail 'the writable store scan missed its copy-up control or did not finish'
mount --bind /nix/store /nix/store
mount -o remount,bind,rw /nix/store
cat "$1" >"$2"
status=0; python3 "$4" "$1" "$3" || status=$?
cat "/nix/.ro-store/${2#/nix/store/}" >"$2"
exit "$status"
PROBE
  rm -f -- "$control"

  require_clean_credential_files "$tokenfile" "$upper" /var/lib /run /etc /root /home /tmp /var/tmp
  if journalctl -b --no-pager | grep -Ff "$tokenfile" >/dev/null; then
    fail 'the registry token is in the journal'
  else
    pipe_status=("${PIPESTATUS[@]}")
    [[ ${pipe_status[0]} == 0 && ${pipe_status[1]} == 1 ]] || fail 'could not complete the journal credential scan'
  fi
}

# The credential path on the real pin and the real registry: a bogus token is
# refused by ghcr.io (fail closed, plain message); a fetch killed while it holds
# its auth file leaves it only until the next fetch; and the token is nowhere
# but its root-only secret file (not /var/lib, /run, the journal, the store).
credential_checks() {
  local cli tokenfile token parent out status=0 pid
  cli=$(readlink -f "$(command -v ci-burst)")
  tokenfile=$(grep -o '^export WSL_CI_REGISTRY_TOKEN_FILE=.*' "$cli" | cut -d = -f 2 | tr -d "'")
  parent=/run/myparcelle-ci-wsl-fetch-auth
  token=ghp_$(head -c 400 /dev/urandom | tr -dc 'A-Za-z0-9' | head -c 36)
  install -d -m 0700 "$(dirname "$tokenfile")"
  printf '%s\n' "$token" >"$tokenfile"
  chmod 0400 "$tokenfile"
  out=$(ci-burst warm 2>&1) || status=$?
  printf '%s\n' "$out"
  if ((status == 0)) || ! grep -q 'refused the read-only credential' <<<"$out"; then
    fail 'a bogus registry credential was not refused with its message'
  fi
  grep -q 'using the read-only registry credential' <<<"$out" || fail 'the fetch did not say a credential is used'
  [[ $(grep -c 'FETCH: .*myparcelle-ci-warm@' <<<"$out") == 1 ]] || fail 'a refused private pull must stop after its first attempt'
  # Kill the fetch while skopeo (the fetch UID) holds the credential: block the fetch UID's
  # TLS so it waits, start, wait for skopeo, check that NO file names the credential and
  # that it is open only as a deleted descriptor, then SIGKILL.
  wsl-ci-rehearsal block-443 0 942
  ci-burst warm >/dev/null 2>&1 &
  pid=$!
  for _ in {1..300}; do
    [[ -n $(pgrep -u 942 skopeo | head -n 1) ]] && break
    sleep 0.1
  done
  [[ -n $(pgrep -u 942 skopeo | head -n 1) ]] || fail 'the fetch never started skopeo'
  [[ -z $(find "$parent" -type f -print -quit 2>/dev/null) ]] || fail 'a credential file is addressable by path while skopeo runs'
  # The inode, if any, is reachable only as an open descriptor of a deleted file.
  local fd target
  for fd in /proc/"$(pgrep -u 942 skopeo | head -n 1)"/fd/*; do
    target=$(readlink "$fd" 2>/dev/null || :)
    [[ $target == *auth.json* && $target != *'(deleted)' ]] && fail "a live path names the credential: $target"
  done
  kill -9 "$pid"
  pkill -9 -u 942 || :
  wait "$pid" 2>/dev/null || :
  wsl-ci-rehearsal unblock-443
  [[ -z $(find "$parent" -type f -print -quit 2>/dev/null) ]] || fail 'a SIGKILLed fetch left a credential file'
  # Leftover directories of dead owners are removed at every control start, `ci-burst off` included.
  install -d -m 0700 "$parent/a.999999.dead"
  printf 'x\n' >"$parent/a.999999.dead/auth.json"
  ci-burst off
  [[ ! -e $parent/a.999999.dead ]] || fail 'a dead fetch directory survived ci-burst off'
  # off reinstalled the real packet cut. The test listener remains offline;
  # admit the pool again before the next credential check or measured job.
  ci-burst on
  out=$(ci-burst warm 2>&1) || :
  [[ -z $(find "$parent" -mindepth 1 -print -quit 2>/dev/null) ]] || fail 'something survived the next fetch'
  check_credential_locations "$tokenfile"
  printf '%s\n' 'CREDENTIAL: refused by the registry with its message; a killed fetch leaves no credential file (it is only a deleted descriptor); the token is only in its secret file'
  rm -f "$tokenfile"
}

prepare() {
  job_environment
  # The public attestation provisioned and fetched these before admission.
  ensure_images offline
  # The product's own command, as the warm unit runs it. The pinned warm image
  # is private and the VM holds no credential: that entry must fail closed with
  # the plain message (the auth path itself is tested against a real
  # authenticated registry), while the service images are fetched. The harness
  # image below replaces the private one for the measurement.
  local out status=0
  out=$(ci-burst warm 2>&1) || status=$?
  printf '%s\n' "$out"
  if ((status == 0)) || ! grep -q 'none is installed' <<<"$out"; then
    fail 'ci-burst warm without a registry credential did not fail closed with its message'
  fi
  if grep -q 'FETCHED: .*myparcelle-ci-warm' <<<"$out"; then
    fail 'the private warm image was fetched without a credential'
  fi
  credential_checks
  make_warm_image
  job_environment
  host_tree >"$log_dir/host-tree.sha"
  du -sh "$images_root" "$warm_root" || :
}
