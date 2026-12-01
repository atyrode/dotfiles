# shellcheck shell=bash
# TEST-ONLY. Runs a job's downloads in a REAL slot of the rehearsal VM, through
# the product's own functions (modules/nixos/myparcelle-ci-wsl-slots.sh: engine,
# DinD, warm set, runner container), without attestation or a GitHub runner
# registration, so the harness can count what crosses the uplink with and
# without the warm set. Assigned by the Nix wrapper:
: "${images_py:?}" "${slots_lib:?}" "${runner_image:?}" "${dind_image:?}" "${service_images:?}" "${fixture_dir:?}"
: "${steps_file:?}" "${make_image:?}" "${bun_zip_sha256:?}" "${log_dir:?}"
slot=1
warm_pin_file=/run/wsl-rehearsal-warm-pin

job_environment() {
  prefix=myparcelle-ci-wsl
  store_dir=/var/lib/$prefix
  images_root=$store_dir/images
  warm_root=$store_dir/warm
  export WSL_CI_IMAGES=$images_py
  WSL_CI_SKOPEO_POLICY=$(grep -o '^export WSL_CI_SKOPEO_POLICY=.*' "$(readlink -f "$(command -v ci-burst)")" | cut -d = -f 2)
  export WSL_CI_SKOPEO_POLICY
  export WSL_CI_SERVICE_IMAGES=$service_images
  WSL_CI_WARM_IMAGE=$(cat "$warm_pin_file" 2>/dev/null || :)
  export WSL_CI_WARM_IMAGE
  fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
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
  local phase=$1 body steps code log
  log=$log_dir/job-$phase.log
  job_environment
  ensure_images offline
  [[ $phase == before ]] || ensure_warm offline || :
  stamp "JOB-PHASE: $phase start"
  start_engine "$slot" images
  start_dind "$slot"
  [[ $phase == before ]] || warm_load "$slot"
  [[ $phase == before ]] || cache_hash >"$log_dir/cache-$phase.sha"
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
exec setpriv --reuid=1001 --regid=1001 --init-groups env HOME=/home/runner USER=runner PROJECT=/home/runner/_work/proj bash /tmp/steps.sh"
  start_runner "$slot" /bin/bash -c "$body"
  code=$(slot_docker "$slot" wait runner)
  slot_docker "$slot" logs runner >"$log" 2>&1 || :
  cat "$log"
  stamp "JOB-PHASE: $phase job exited $code"
  [[ $code == 0 ]] || fail "the $phase job failed (exit $code)"
  if [[ $phase == after ]]; then
    # What a hostile job would leave: a file in the cache, an image in its
    # engine. Neither may be there for the next job.
    slot_docker "$slot" run --rm --pull never --user 0 --volume work:/home/runner/_work --entrypoint bash "$runner_id" \
      -c 'find /home/runner/_work/.bun-install-cache -type f -exec sh -c "echo poisoned >> \"\$0\"" {} \; ; echo poison >/home/runner/_work/.bun-install-cache/POISON-MARKER'
    slot_docker "$slot" exec dind docker --host unix:///var/run/engine/docker.sock tag postgres:17-alpine poisoned/image:latest
  fi
  stop_engine "$slot"
  ! mountpoint --quiet "/var/lib/$prefix-engine-$slot" || fail 'the slice stayed mounted'
}

# One hash of every byte of the slot's private cache copy.
cache_hash() {
  slot_docker "$slot" run --rm --pull never --user 0 --volume work:/home/runner/_work --entrypoint bash "$runner_id" \
    -c 'cd /home/runner/_work/.bun-install-cache && find . -type f ! -name POISON-MARKER -print0 | sort -z | xargs -0 sha256sum | sha256sum'
}

# The next slot, started fresh with the warm set: nothing a job could write.
# shellcheck disable=SC2154 # runner_id is set by start_engine.
clean_check() {
  local present marker
  marker=$(slot_docker "$slot" run --rm --pull never --user 0 --volume work:/home/runner/_work --entrypoint bash "$runner_id" \
    -c 'ls /home/runner/_work/.bun-install-cache/POISON-MARKER 2>&1 || true')
  [[ $marker == *'No such file'* ]] || fail "the previous job's file reached the next job: $marker"
  present=$(slot_docker "$slot" exec dind docker --host unix:///var/run/engine/docker.sock image ls --format '{{.Repository}}:{{.Tag}}' | sort | tr '\n' ' ')
  [[ $present != *poisoned* ]] || fail "the previous job's image reached the next job: $present"
  # The job rewrote EVERY file of its cache copy; the next job's copy is byte-identical to the first job's.
  [[ $(cache_hash) == "$(cat "$log_dir/cache-after.sha")" ]] ||
    fail "the next job's cache differs from the pinned one"
  printf 'CLEAN: nothing the previous job wrote is in this slot (images: %s)\n' "$present"
  # The host's archives are what the pins say.
  local entry hex
  local -a entries
  read -ra entries <<<"${WSL_CI_SERVICE_IMAGES//$'\n'/ } $WSL_CI_WARM_IMAGE"
  for entry in "${entries[@]}"; do
    hex=${entry##*@sha256:}
    python3 "$images_py" verify "$warm_root/$hex" "sha256:$hex" >/dev/null || fail "the archive for $entry no longer verifies"
  done
  printf 'CLEAN: every archive on the host still verifies against its pin\n'
}

prepare() {
  local storage
  job_environment
  storage=$(systemctl show -p ExecStart --value myparcelle-ci-wsl-store.service | grep -o 'path=[^ ;]*' | head -n 1 | cut -d = -f 2)
  "$storage" prepare 1
  systemctl start myparcelle-ci-wsl-store.service
  ensure_images fetch
  # The product's own command, as the warm unit runs it.
  ci-burst warm
  make_warm_image
  du -sh "$images_root" "$warm_root" || :
}
