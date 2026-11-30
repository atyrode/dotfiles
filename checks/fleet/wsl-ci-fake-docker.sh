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
# Slots are prepared concurrently: number the steps under a lock.
exec 8>"$dir/count.lock"
flock 8
count=$(($(cat "$dir/count" 2>/dev/null || echo 0) + 1))
printf '%s\n' "$count" >"$dir/count"
printf '%s %s %s\n' "$count" "$tool" "$*" >>"$dir/calls"
exec 8>&-
if [[ -n ${FAKE_STOP_FAILS:-} && $tool == systemctl && $1 == stop && -e $dir/failed ]]; then exit 1; fi
# Concurrent slots make step numbers ambiguous across them: a test can also
# fail the first call that matches a pattern (a slot's own engine socket).
if [[ $count == "${FAKE_FAIL_AT:-}" || (-n ${FAKE_FAIL_MATCH:-} && ! -e $dir/failed && "$tool $*" =~ $FAKE_FAIL_MATCH) ]]; then
  : >"$dir/failed"
  printf 'fake %s: injected failure at step %s\n' "$tool" "$count" >&2
  exit 1
fi

# Engine state is per slot: concurrently prepared slots must not share it.
slot=0
if [[ $tool == docker && $1 == --host ]]; then
  slot=${2#*engine-}
  slot=${slot%%/*}
elif [[ $tool == systemctl && $* =~ -engine@([0-9]+)\. ]]; then
  slot=${BASH_REMATCH[1]}
fi
loaded() { cat "$dir/$slot.$1.loaded" 2>/dev/null || echo 0; }

case $tool in
  inject) exit 0 ;;
  mountpoint) exit 1 ;;
  systemctl)
    if [[ $1 == start && $2 == *-engine@* ]]; then rm -f "$dir/$slot.outer.loaded" "$dir/$slot.nested.loaded"; fi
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
    echo $(($(loaded "$scope") + 1)) >"$dir/$slot.$scope.loaded"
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
