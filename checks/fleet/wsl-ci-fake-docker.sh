# shellcheck shell=bash
# Fake docker/systemctl/mountpoint (and `inject` for host inspections) for
# the WSL CI slot failure-path test. Usage: wsl-ci-fake-docker.sh TOOL ARGS...
# Every invocation is one numbered step; step $FAKE_FAIL_AT fails, so the
# test can walk every failure branch of the orchestrator. A minimal state
# model answers its queries: images loaded into the outer engine and into
# DinD, both reset when the engine starts. $FAKE_STATE/{outer,nested}.map
# list "id layers" per image in load order.
set -euo pipefail
tool=$1
shift
dir=$FAKE_STATE
count=$(($(cat "$dir/count" 2>/dev/null || echo 0) + 1))
printf '%s\n' "$count" >"$dir/count"
printf '%s %s %s\n' "$count" "$tool" "$*" >>"$dir/calls"
if [[ -n ${FAKE_STOP_FAILS:-} && $tool == systemctl && $1 == stop && -e $dir/failed ]]; then exit 1; fi
if [[ $count == "${FAKE_FAIL_AT:-}" ]]; then
  : >"$dir/failed"
  printf 'fake %s: injected failure at step %s\n' "$tool" "$count" >&2
  exit 1
fi

loaded() { cat "$dir/$1.loaded" 2>/dev/null || echo 0; }

case $tool in
  inject) exit 0 ;;
  mountpoint) exit 1 ;;
  systemctl)
    if [[ $1 == start && $2 == *-engine@* ]]; then rm -f "$dir/outer.loaded" "$dir/nested.loaded"; fi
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
    [[ $* != *' -s '* && $* != *' -s' ]] || cat >/dev/null
    exit 0
  fi
fi
case "$1 ${2:-}" in
  info*)
    [[ $scope == nested ]] || echo '["name=seccomp,profile=builtin","name=rootless"]'
    ;;
  'load '*)
    cat >/dev/null
    echo $(($(loaded "$scope") + 1)) >"$dir/$scope.loaded"
    ;;
  'image inspect')
    target=${*: -1}
    n=$(loaded "$scope")
    line=$(head -n "$n" "$dir/$scope.map" | awk -v id="$target" '$1 == id')
    [[ -n $line ]] || exit 1
    if [[ $* == *'{{.Id}}'* ]]; then echo "$line"; else echo "${line#* }"; fi
    ;;
  'image ls') head -n "$(loaded "$scope")" "$dir/$scope.map" | cut -d ' ' -f 1 ;;
  'volume ls' | 'ps -aq') ;;
  run* | network* | logs* | inspect*)
    [[ $* != *' -i '* ]] || cat >/dev/null
    [[ $1 != inspect ]] || echo true
    ;;
  *)
    echo "fake docker: unexpected $*" >&2
    exit 2
    ;;
esac
