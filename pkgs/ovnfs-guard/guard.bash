# shellcheck shell=bash
# See default.nix. Exit 69 (EX_UNAVAILABLE) is "the managed daemon is not there";
# exit 77 (EX_NOPERM) is "this would write into a protected source folder".
real=@ovnfs@
unit_file=@unitFile@
systemctl=@systemctl@
jq=@jq@
realpath=@realpath@
protected=(@protectedSources@)

# ovnfs takes its global options (-state, -mount, -json, -color, spelled with
# one or two dashes, "=value" or the next word as the value) wherever they
# appear before a bare --, and the next word is their value even when it looks
# like a flag (grammar.go splitGlobals). Sets global_name, global_value and
# global_has_value when $1 spells one.
global_flag() {
  local t=$1
  [ "${#t}" -ge 2 ] && [ "${t:0:1}" = - ] || return 1
  t=${t#-}
  t=${t#-}
  global_name=${t%%=*}
  global_has_value=0
  global_value=
  case $t in
    *=*)
      global_has_value=1
      global_value=${t#*=}
      ;;
  esac
  case $global_name in
    state | mount | color | json) return 0 ;;
  esac
  return 1
}

# Reads "$@" the way ovnfs does, for the flags that decide what a command
# writes. Sets:
#   state_flags    --state=/--mount= to give a `source` query, as the command has them
#   words          the verb and its arguments; words from a bare -- come last
#   words_before   how many words precede the bare -- (all of them without one)
#   has_help       -h or --help (not a global's value) before the bare --
#   json           --json asks for the JSON reply
#   has_global, has_local   config scopes
#   unknown        a flag this wrapper does not know (it might take the next word)
#   unknown_first  ... and it comes before the first word
parse() {
  state_flags=()
  words=()
  words_before=-1
  has_help=0
  json=0
  has_global=0
  has_local=0
  unknown=0
  unknown_first=0
  local arg
  while [ "$#" -gt 0 ]; do
    arg=$1
    shift
    if [ "$arg" = -- ]; then
      words_before=${#words[@]}
      words+=("$@")
      break
    fi
    if global_flag "$arg"; then
      case $global_name in
        state | mount | color)
          if [ "$global_has_value" = 0 ]; then
            # ovnfs fails without one; nothing runs.
            [ "$#" -gt 0 ] || break
            global_value=$1
            shift
          fi
          [ "$global_name" = color ] || state_flags+=("--$global_name=$global_value")
          ;;
        json)
          json=1
          case $global_value in 0 | f | F | false | FALSE | False) json=0 ;; esac
          ;;
      esac
      continue
    fi
    case $arg in
      -h | --help) has_help=1 ;;
      --dry-run | --atomic | --markers | --rebase | --skip-dirty | --append | --show-origin | --branch=*) ;;
      --branch) [ "$#" -eq 0 ] || shift ;;
      --global) has_global=1 ;;
      --local) has_local=1 ;;
      -?*)
        unknown=1
        [ "${#words[@]}" -gt 0 ] || unknown_first=1
        ;;
      *) words+=("$arg") ;;
    esac
  done
  [ "$words_before" -ge 0 ] || words_before=${#words[@]}
}

parse "$@"
verb=${words[0]-}

guarded() {
  # Not a host with the system service: the plain client.
  [ -e "$unit_file" ] || return 1
  # An explicit state or mount is a deliberate private daemon (a scratch HOME,
  # a test), which the system unit does not own.
  [ -z "${OVNFS_STATE-}" ] && [ -z "${OVNFS_MOUNT-}" ] || return 1
  [ "${#state_flags[@]}" -eq 0 ] || return 1
  # These never start a daemon, and diagnosing or draining a stray one needs
  # them (docs/agent-tools.md § Isolated checkouts).
  case $verb in
    status | stop | version | --version | help | --help | -h | "") return 1 ;;
  esac
  return 0
}

managed_only() {
  echo "ovnfs: this host's daemon belongs to ovnfs.service; do not run 'ovnfs $verb'. Diagnose with: systemctl status ovnfs.service" >&2
  exit 69
}

# Succeeds once the daemon answers, waiting while the unit loads it; otherwise
# leaves the unit's state in $active.
daemon_answers() {
  "$real" status >/dev/null 2>&1 && return 0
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
  "$real" status >/dev/null 2>&1
}

if guarded "$@"; then
  case $verb in
    serve | restart) managed_only ;;
  esac
  # The probes below only narrow the window: this makes the client itself
  # refuse to spawn a private daemon if the managed one exits after them.
  export OVNFS_NO_AUTOSTART=1
  if [ "$verb" = start ]; then
    # omp runs `ovnfs --json start` before every isolated task, to learn the
    # daemon's socket. The client's `start` spawns a daemon whatever
    # OVNFS_NO_AUTOSTART says, so it never runs: `status`, which starts none,
    # prints the reply `start` gives for a daemon already up. Only the unit's
    # own daemon counts, not one that took its socket.
    [ "${#words[@]}" = 1 ] && [ "$has_help" = 0 ] && [ "$unknown" = 0 ] || managed_only
    daemon_answers || managed_only
    reply=$("$real" --json status 2>/dev/null) || managed_only
    pid=$("$jq" -er .pid <<<"$reply") || managed_only
    [ "$pid" = "$("$systemctl" show -p MainPID --value ovnfs.service 2>/dev/null)" ] || managed_only
    if [ "$json" = 1 ]; then
      printf '%s\n' "$reply"
    else
      echo "already running (pid $pid)" >&2
    fi
    exit 0
  fi
  if ! daemon_answers; then
    echo "ovnfs: ovnfs.service is ${active:-unknown} and the daemon does not answer; not starting a private daemon." >&2
    echo "ovnfs: nothing here can fix it from an agent shell. Tell the operator; check: systemctl status ovnfs.service" >&2
    exit 69
  fi
fi

# Source folders that agents must not change through ovnfs. `apply` and `land`
# are the only operations that write a checkout's source folder (files, refs or
# index), and `config` writes the folder's .o2/ovnfs.yml. This also holds for a
# private daemon (--state, --mount): it resolves the same folders. `new`, `rm`
# and `prune` only keep the folder's Git remotes in step and are left alone.
refuse() {
  echo "ovnfs: refusing: $1" >&2
  echo "ovnfs: ${protected[*]} is not changed through ovnfs; publish by pushing a branch, and the folder takes it from origin/main." >&2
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

# Go's encoding/json (the ctl request) matches keys case-insensitively and
# folds a few non-ASCII letters, so ctl's checkout is only accepted when one
# ASCII key spells it.
ctl_checkout() {
  "$jq" -er '
    if keys_unsorted | any(explode | any(. > 127)) then empty
    else [to_entries[] | select(.key | ascii_downcase == "checkout")]
      | if length == 1 and (.[0].value | type) == "string" then .[0].value else empty end
    end' <<<"$1" 2>/dev/null
}

# Whether `config set|unset KEY` (KEY: $1) writes the folder's .o2/ovnfs.yml
# rather than the user's ~/.o2/ovnfs.yml: a daemon setting goes to the user's
# file unless --local says otherwise (config.go writing, manifest.UserOnly).
writes_folder_file() {
  [ "$has_local" = 1 ] && return 0
  [ "$has_global" = 1 ] && return 1
  case $1 in
    state | mount | proto | memory | fsync | blob_cache | atime | allow_other | nfs_io_size | nfs_nointr | nfs_xattrs | git_remotes | git_hooks | local | stale_purge) return 1 ;;
  esac
  return 0
}

if [ "${#protected[@]}" -gt 0 ]; then
  # A flag this wrapper does not know could take the next word as its value
  # and hide the verb: before the first word, look at every word before --.
  if [ "$unknown_first" = 1 ]; then
    for ((i = 0; i < words_before; i++)); do
      case ${words[i]} in
        apply | land | ctl | config) refuse "'ovnfs ${words[i]}' after a flag this wrapper does not know could write into a protected folder." ;;
      esac
    done
  fi
  case $verb in
    apply | land | ctl | config)
      [ "$unknown" = 0 ] || refuse "'ovnfs $verb' with a flag this wrapper does not know could write into a protected folder."
      ;;
  esac
  if [ "$has_help" = 0 ]; then
    case $verb in
      apply | land)
        [ "${#words[@]}" = 2 ] || refuse "cannot tell which checkout 'ovnfs $verb' names."
        check_checkout "$verb" "${words[1]}"
        ;;
      ctl)
        case ${words[1]-} in
          [Aa][Pp][Pp][Ll][Yy] | [Ll][Aa][Nn][Dd])
            [ "${#words[@]}" = 3 ] || refuse "cannot tell which checkout 'ovnfs ctl ${words[1]}' names."
            checkout=$(ctl_checkout "${words[2]}") || refuse "cannot tell which checkout 'ovnfs ctl ${words[1]}' names."
            check_checkout "ctl ${words[1]}" "$checkout"
            ;;
        esac
        ;;
      config)
        # The folder's own .o2/ovnfs.yml: `edit` without --global, and `set` or
        # `unset` of a key that is not a daemon setting (rules, cache.*, env.*)
        # or under --local, run in the folder.
        case ${words[1]-} in
          set | unset) writes_folder_file "${words[2]-}" && edits=1 || edits=0 ;;
          edit) { [ "$has_global" = 0 ] || [ "$has_local" = 1 ]; } && edits=1 || edits=0 ;;
          *) edits=0 ;;
        esac
        if [ "$edits" = 1 ] && touches_protected "$(pwd -P)" below; then
          refuse "'ovnfs config ${words[1]}' here would edit $protected_hit/.o2/ovnfs.yml (a daemon setting such as git_hooks goes to the user's file instead)."
        fi
        ;;
    esac
  fi
fi

exec "$real" "$@"
