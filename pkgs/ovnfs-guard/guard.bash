# shellcheck shell=bash
# See default.nix. Exit 69 (EX_UNAVAILABLE) is "the managed daemon is not there".
real=@ovnfs@
unit_file=@unitFile@
systemctl=@systemctl@

guarded() {
  # Not a host with the system service: the plain client.
  [ -e "$unit_file" ] || return 1
  # An explicit state or mount is a deliberate private daemon (a scratch HOME,
  # a test), which the system unit does not own.
  [ -z "${OVNFS_STATE-}" ] && [ -z "${OVNFS_MOUNT-}" ] || return 1
  local arg
  for arg in "$@"; do
    case $arg in
      --state | --state=* | --mount | --mount=*) return 1 ;;
      --) break ;;
    esac
  done
  # These never start a daemon, and diagnosing or draining a stray one needs
  # them (docs/agent-tools.md § Isolated checkouts).
  case $verb in
    status | stop | version | --version | help | --help | -h | "") return 1 ;;
  esac
  return 0
}

# The verb is the first word after the global flags.
verb_args=("$@")
while [ "${#verb_args[@]}" -gt 0 ]; do
  case ${verb_args[0]} in
    --json | --color=*) verb_args=("${verb_args[@]:1}") ;;
    --color) verb_args=("${verb_args[@]:2}") ;;
    *) break ;;
  esac
done
verb=${verb_args[0]-}

if guarded "$@"; then
  case $verb in
    serve | start | restart)
      echo "ovnfs: this host's daemon belongs to ovnfs.service; do not run 'ovnfs $verb'. Diagnose with: systemctl status ovnfs.service" >&2
      exit 69
      ;;
  esac
  # The probes below only narrow the window: this makes the client itself
  # refuse to spawn a private daemon if the managed one exits after them.
  export OVNFS_NO_AUTOSTART=1
  if ! "$real" status >/dev/null 2>&1; then
    active=$("$systemctl" show -p ActiveState --value ovnfs.service 2>/dev/null || true)
    # The unit is up while the daemon loads its state, which takes about
    # half a minute for a couple of hundred checkouts and is not a failure.
    if [ "$active" = active ] || [ "$active" = activating ]; then
      echo "ovnfs: waiting for ovnfs.service to finish loading its state" >&2
      for _ in $(seq 180); do
        sleep 1
        "$real" status >/dev/null 2>&1 && break
      done
    fi
    if ! "$real" status >/dev/null 2>&1; then
      echo "ovnfs: ovnfs.service is ${active:-unknown} and the daemon does not answer; not starting a private daemon." >&2
      echo "ovnfs: nothing here can fix it from an agent shell. Tell the operator; check: systemctl status ovnfs.service" >&2
      exit 69
    fi
  fi
fi
exec "$real" "$@"
