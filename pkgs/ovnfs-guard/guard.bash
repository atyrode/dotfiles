# shellcheck shell=bash
# See default.nix. Exit 69 (EX_UNAVAILABLE) is "the managed daemon is not there";
# exit 77 (EX_NOPERM) is "this would write into a protected source folder".
real=@ovnfs@
unit_file=@unitFile@
systemctl=@systemctl@
jq=@jq@
realpath=@realpath@
protected=(@protectedSources@)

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

# Source folders that no ovnfs path may write into. `apply` and `land` are the
# only operations that write a checkout's source folder (files, refs or index),
# and `config set|unset|edit` writes the folder's .o2/ovnfs.yml. This also holds
# for a private daemon (--state, --mount): it resolves the same folders.
refuse() {
  echo "ovnfs: refusing: $1" >&2
  echo "ovnfs: ${protected[*]} is never written through ovnfs; publish by pushing a branch, and the operator updates it with 'git pull'." >&2
  exit 77
}

# Real path of $1, or empty when it cannot be resolved.
real_path() {
  "$realpath" -m -- "$1" 2>/dev/null
}

# Sets protected_hit to the protected folder that $1 is, is below or, unless
# $2 is "below", contains (a checkout opened on a parent can write into it).
touches_protected() {
  local path configured root
  path=$(real_path "$1") && [ -n "$path" ] || refuse "cannot resolve the folder '$1'."
  protected_hit=
  for configured in "${protected[@]}"; do
    root=$(real_path "$configured") && [ -n "$root" ] || refuse "cannot resolve the protected folder '$configured'."
    case ${path%/}/ in
      "${root%/}"/*) protected_hit=$root ;;
    esac
    if [ "${2-}" != below ]; then
      case ${root%/}/ in
        "${path%/}"/*) protected_hit=$root ;;
      esac
    fi
    [ -z "$protected_hit" ] || return 0
  done
  return 1
}

# Refuse when checkout $1's source folder is protected, or cannot be known.
check_checkout() {
  local what=$1 checkout=$2 folder
  protected_hit=
  [ -n "$checkout" ] || refuse "'ovnfs $what' without a checkout name could write into a protected folder."
  folder=$("$real" "${state_flags[@]}" --json source -- "$checkout" 2>/dev/null | "$jq" -er '.source') ||
    refuse "cannot tell which folder checkout '$checkout' was opened on, so 'ovnfs $what' could write into a protected folder."
  if touches_protected "$folder"; then
    refuse "'ovnfs $what $checkout' would write into $protected_hit."
  fi
}

# The tokens of "$@": flags that ovnfs knows, and the words (verb, checkout).
# Go's encoding/json (the ctl reply) matches keys case-insensitively and
# folds a few non-ASCII letters, so ctl's checkout is only accepted unambiguous.
parse() {
  state_flags=()
  words=()
  has_global=0
  has_local=0
  has_help=0
  unknown=0
  local arg
  while [ "$#" -gt 0 ]; do
    arg=$1
    shift
    case $arg in
      --)
        words+=("$@")
        break
        ;;
      -h | --help) has_help=1 ;;
      --json | --json=* | --color=* | --branch=* | --dry-run | --atomic | --markers | --rebase | --skip-dirty | --append | --show-origin) ;;
      --local) has_local=1 ;;
      --global) has_global=1 ;;
      --state=* | --mount=*) state_flags+=("$arg") ;;
      --color | --branch)
        [ "$#" -gt 0 ] && shift
        ;;
      --state | --mount)
        [ "$#" -gt 0 ] || {
          unknown=1
          break
        }
        state_flags+=("$arg" "$1")
        shift
        ;;
      -?*) unknown=1 ;;
      *) words+=("$arg") ;;
    esac
  done
}

if [ "${#protected[@]}" -gt 0 ]; then
  parse "$@"
  if [ "$has_help" = 0 ]; then
    # A flag this wrapper does not know could take the next word as its value
    # and hide the verb: refuse the verbs that matter rather than guess.
    if [ "$unknown" = 1 ]; then
      for word in "${words[@]}"; do
        case $word in
          apply | land | ctl | config) refuse "'ovnfs $word' with a flag this wrapper does not know could write into a protected folder." ;;
        esac
      done
    fi
    case ${words[0]-} in
      apply | land)
        [ "${#words[@]}" = 2 ] || refuse "cannot tell which checkout 'ovnfs ${words[0]}' names."
        check_checkout "${words[0]}" "${words[1]}"
        ;;
      ctl)
        case ${words[1]-} in
          [Aa][Pp][Pp][Ll][Yy] | [Ll][Aa][Nn][Dd])
            [ "${#words[@]}" = 3 ] || refuse "cannot tell which checkout 'ovnfs ctl ${words[1]}' names."
            checkout=$(
              "$jq" -er '
                if keys_unsorted | any(explode | any(. > 127)) then empty
                else [to_entries[] | select(.key | ascii_downcase == "checkout")]
                  | if length == 1 and (.[0].value | type) == "string" then .[0].value else empty end
                end' <<<"${words[2]}" 2>/dev/null
            ) || refuse "cannot tell which checkout 'ovnfs ctl ${words[1]}' names."
            check_checkout "ctl ${words[1]}" "$checkout"
            ;;
        esac
        ;;
      config)
        case ${words[1]-} in
          set | unset | edit)
            # Without --global it edits .o2/ovnfs.yml of the current folder.
            if { [ "$has_global" = 0 ] || [ "$has_local" = 1 ]; } && touches_protected "$(pwd -P)" below; then
              refuse "'ovnfs config ${words[1]}' here would edit $protected_hit/.o2/ovnfs.yml."
            fi
            ;;
        esac
        ;;
    esac
  fi
fi

exec "$real" "$@"
