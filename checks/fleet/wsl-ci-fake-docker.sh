# shellcheck shell=bash
# Fake docker/systemctl/mountpoint (and `inject` for host inspections) for
# the WSL CI failure-path test. Usage: wsl-ci-fake-docker.sh TOOL ARGS...
# Every invocation is one numbered step; step $FAKE_FAIL_AT fails, so the
# test can walk every failure branch of the attestation orchestrator. The
# state model: images pulled into the outer engine and seeded into DinD,
# both reset when the engine starts.
set -euo pipefail
tool=$1
shift
dir=$FAKE_STATE
# `image save | image load` runs two steps concurrently: number them atomically.
exec 9>>"$dir/lock"
flock 9
count=$(($(cat "$dir/count" 2>/dev/null || echo 0) + 1))
printf '%s\n' "$count" >"$dir/count"
args="$*"
printf '%s %s %s\n' "$count" "$tool" "${args//$'\n'/ }" >>"$dir/calls"
exec 9>&-
if [[ -n ${FAKE_STOP_FAILS:-} && $tool == systemctl && $1 == stop && -e $dir/failed ]]; then exit 1; fi
if [[ $count == "${FAKE_FAIL_AT:-}" ]]; then
  : >"$dir/failed"
  printf 'fake %s: injected failure at step %s\n' "$tool" "$count" >&2
  exit 1
fi
layers='["sha256:1111111111111111111111111111111111111111111111111111111111111111"]'
nested_id=sha256:2222222222222222222222222222222222222222222222222222222222222222

case $tool in
  inject) exit 0 ;;
  mountpoint) exit 1 ;;
  systemctl)
    if [[ $1 == start && $2 == *-engine@* ]]; then rm -f "$dir/outer" "$dir/nested"; fi
    if [[ $1 == show ]]; then
      if [[ $* == *ActiveState* ]]; then echo inactive; else echo; fi
    fi
    exit 0
    ;;
esac

# docker
if [[ $1 == --host ]]; then shift 2; fi
scope=outer
if [[ $1 == exec ]]; then
  shift
  [[ $1 != -i ]] || shift
  if [[ $1 == dind && $2 == docker ]]; then
    scope=nested
    shift 2
    if [[ $1 == --host ]]; then shift 2; fi
  else
    [[ $* != *' -s '* ]] || cat >/dev/null
    exit 0
  fi
fi
case "$1 ${2:-}" in
  info*) [[ $scope == nested ]] || echo '["name=seccomp,profile=builtin","name=rootless"]' ;;
  'pull '*) : >"$dir/outer" ;;
  'image save') echo archive ;;
  'image load')
    cat >/dev/null
    : >"$dir/nested"
    ;;
  'image inspect')
    [[ -e $dir/$scope ]] || exit 1
    echo "$layers"
    ;;
  'image ls') [[ $scope == outer || ! -e $dir/nested ]] || echo "$nested_id" ;;
  'volume ls') ;;
  run* | network* | logs* | inspect*)
    [[ $* != *' -i '* ]] || cat >/dev/null
    [[ $1 != inspect ]] || echo true
    ;;
  *)
    echo "fake docker: unexpected $*" >&2
    exit 2
    ;;
esac
