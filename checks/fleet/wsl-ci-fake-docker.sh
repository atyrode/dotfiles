# shellcheck shell=bash
# Fake docker/systemctl/storage/mountpoint (and `inject` for host inspections) for
# the WSL CI slot failure-path test. Usage: wsl-ci-fake-docker.sh TOOL ARGS...
# Every invocation is one numbered step; step $FAKE_FAIL_AT fails, so the
# test can walk every failure branch of the orchestrator. A minimal state
# model answers its queries: publishing the stopped builder seals its image
# count in $FAKE_ORIGIN. Each slot forks that image set and gets a private
# nested engine and work volume. The maps list "id layers" in load order.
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
elif [[ $tool == systemctl && $* =~ -engine@(template|[0-9]+)\. ]]; then
  slot=${BASH_REMATCH[1]}
fi
loaded() { cat "$dir/$slot.$1.loaded" 2>/dev/null || echo 0; }

case $tool in
  inject)
    if [[ $1 == reserve ]]; then [[ ! -e ${FAKE_ORIGIN%.img}.next ]]; fi
    exit 0
    ;;
  storage)
    if [[ $1 == inspect ]]; then
      if [[ -e $dir/$2.active || ($2 == template && -n ${FAKE_STUCK_STAGE:-} && -e $dir/template.outer.loaded) ]]; then
        echo residue
      else
        echo clean
      fi
      exit 0
    fi
    if [[ $1 == stop ]]; then
      # Model a successful detach ioctl with an outstanding kernel reference.
      [[ $2 == template && -n ${FAKE_STUCK_STAGE:-} ]]
      exit 0
    fi
    [[ $* == 'publish template' && ! -e $dir/template.active ]]
    cp -- "$dir/template.outer.loaded" "${FAKE_ORIGIN%.img}.next"
    mv -T -- "${FAKE_ORIGIN%.img}.next" "$FAKE_ORIGIN"
    exit 0
    ;;
  mountpoint)
    [[ -e $dir/${2##*-}.active ]]
    exit
    ;;
  systemctl)
    if [[ $1 == stop ]]; then rm -f -- "$dir/$slot.active"; fi
    if [[ $1 == start && $2 == *-engine@* && ! -e $dir/$slot.active ]]; then
      if [[ $slot == template ]]; then
        echo 0 >"$dir/$slot.outer.loaded"
        touch "${FAKE_ORIGIN%.img}.next"
      else
        cp -- "$FAKE_ORIGIN" "$dir/$slot.outer.loaded"
      fi
      rm -f -- "$dir/$slot.dind" "$dir/$slot.verifier"
      [[ -n ${FAKE_LEAK_NESTED:-} ]] || rm -f -- "$dir/$slot.nested.loaded"
      [[ -n ${FAKE_LEAK_WORK:-} ]] || rm -f -- "$dir/$slot.sentinel"
      touch "$dir/$slot.active"
    fi
    if [[ $1 == show ]]; then
      if [[ $* == *ActiveState* ]]; then echo inactive; else echo; fi
    fi
    exit 0
    ;;
esac

# docker
if [[ $1 == --host ]]; then shift 2; fi
[[ -e $dir/$slot.active ]]
scope=outer
if [[ $1 == exec ]]; then
  shift
  [[ $1 != -i ]] || shift
  if [[ $1 == dind && $2 == docker ]]; then
    [[ -e $dir/$slot.dind ]]
    scope=nested
    shift 2
    if [[ $1 == --host ]]; then shift 2; fi
  else
    if [[ $1 == verifier && $* == *'/home/runner/_work/.isolation-sentinel'* && $* == *'echo canary >'* ]]; then
      touch "$dir/$slot.sentinel"
    fi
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
  'volume ls')
    if [[ -e $dir/$slot.dind ]]; then printf '%s\n' socket work data; fi
    ;;
  'ps -a')
    [[ $* == 'ps -a --format {{.Names}}' ]]
    for name in dind verifier; do
      if [[ -e $dir/$slot.$name ]]; then echo "$name"; fi
    done
    ;;
  run* | network* | logs* | inspect*)
    if [[ $1 == run && $scope == outer ]]; then
      if [[ $* == *' --name dind '* ]]; then touch "$dir/$slot.dind"; fi
      if [[ $* == *' --name verifier '* ]]; then touch "$dir/$slot.verifier"; fi
      if [[ $* == *'test ! -e /home/runner/_work/.isolation-sentinel'* ]]; then
        [[ ! -e $dir/$slot.sentinel ]]
      fi
    fi
    [[ $* != *' -i '* ]] || cat >/dev/null
    [[ $1 != inspect ]] || echo true
    ;;
  *)
    echo "fake docker: unexpected $*" >&2
    exit 2
    ;;
esac
