# shellcheck shell=bash
#
# The gate every activation passes: what the switch from the running
# generation to an exact candidate does to services, and whether that may
# happen unattended.
#
# Sourced by bin/atyrode; every @substitution@ lives in that entry point.
#
# On 2026-09-05 a task-scoped edit activated an aggregate generation whose
# unrelated Home Manager change restarted the agent that owned every live
# terminal. Nothing in the diff, the package list or the commit said so; only
# the two closures did. So the closures are what is read, by one analyzer
# (libexec/atyrode-disruption), and its report is the single thing apply,
# rollback and the fleet act on. The report is computed before
# anything is queued for a stop, and an operator's acknowledgement of a
# disruptive report -- `--expected-disruption` -- names the report's
# fingerprint, which binds host, both generations and every effect: a
# different candidate, a generation switched underneath, or one more affected
# service and the acknowledgement no longer applies. There is no flag that
# says "yes to whatever this turns out to be".

current_system_link() {
  local link=/run/current-system
  [[ "$test_hooks" != 1 || -z "${_ATYRODE_TEST_CURRENT_SYSTEM:-}" ]] || link="$_ATYRODE_TEST_CURRENT_SYSTEM"
  printf '%s\n' "$link"
}

# Every boot empties /run, and a boot job puts the link back. A system profile
# without the link is therefore a machine where that job did not run, not one
# that never had a system. Fails with the way back.
require_system_link() {
  local link profile
  link="$(current_system_link)"
  profile="$(gen_profile nixos)"
  [[ ! -e "$link" && -e "$profile" ]] || return 0
  # shellcheck disable=SC2016 # The reader's shell expands it.
  printf 'atyrode: %s is missing, so the running system cannot be compared with a new one. The boot job that creates it did not run. Put it back:\n  sudo ln -sfn "$(readlink -f %s)" %s\n' \
    "$link" "$profile" "$link" >&2
  [[ "$(uname -s)" != Darwin ]] ||
    printf '%s\n' 'If it is missing again after a reboot, macOS blocks the job org.nixos.activate-system. Turn on every "sh" in System Settings > General > Login Items & Extensions > Allow in the Background.' >&2
  return 1
}

# Where the generation this machine runs lives, per activation owner. The
# system owners publish /run/current-system; standalone Home Manager compares
# against the gcroot its own activation reads. A first activation has nothing
# to compare against and reports an empty path, which the analyzer treats as
# "every unit is new". That is only true when nothing was activated before:
# a machine with no system link but a Home Manager gcroot ran standalone
# Home Manager, whose agents its first embedded activation would replace
# under a report saying nothing runs, and a Home Manager profile whose gcroot
# is gone is not a first activation either. Both are baselines that cannot be
# named, and that is a failure rather than an empty answer.
current_generation() { # activation user
  local gcroot
  gcroot="$(home_manager_gcroot "$2")"
  case "$1" in
    nixos | nixos-wsl | nix-darwin)
      local link
      link="$(current_system_link)"
      if [[ -e "$link" ]]; then
        readlink -f "$link"
        return 0
      fi
      require_system_link || return 1
      [[ ! -e "$gcroot" ]] || {
        printf 'atyrode: %s does not exist but %s does: this machine ran standalone Home Manager, and the generation its agents would be switched from cannot be named\n' \
          "$link" "$gcroot" >&2
        return 1
      }
      ;;
    home-manager)
      local profile
      if [[ -e "$gcroot" ]]; then
        readlink -f "$gcroot"
        return 0
      fi
      profile="$(gen_profile "$1")"
      [[ ! -e "$profile" ]] || {
        printf 'atyrode: %s exists but %s does not, so the generation Home Manager would switch from cannot be named\n' \
          "$profile" "$gcroot" >&2
        return 1
      }
      ;;
  esac
}

# Home Manager's own record of what it last activated for an account. The
# account is named rather than assumed from $HOME, because a NixOS rollback
# runs under sudo with root's HOME and must still find the operator's.
home_manager_gcroot() { # user
  local home="$HOME"
  if [[ -n "$1" && "$1" != "$(actual_user)" && "$1" =~ ^[A-Za-z_][A-Za-z0-9_-]*$ ]]; then
    home="$(eval "printf '%s' ~$1")"
  fi
  if [[ "$home" == "$HOME" ]]; then
    printf '%s/home-manager/gcroots/current-home\n' "${XDG_STATE_HOME:-$HOME/.local/state}"
  else
    printf '%s/.local/state/home-manager/gcroots/current-home\n' "$home"
  fi
}

# The Home Manager generation inside a candidate, or nothing when it has none.
candidate_home() { # activation candidate user
  local carrier found
  case "$1" in
    home-manager)
      printf '%s\n' "$2"
      return
      ;;
    nix-darwin)
      carrier="$(grep -ohE "/nix/store/[a-z0-9]{32}-activation-$3" "$2/activate" 2>/dev/null)" || return 0
      ;;
    *) carrier="$2/etc/systemd/system/home-manager-$3.service" ;;
  esac
  found="$(grep -ohE '/nix/store/[a-z0-9]{32}-home-manager-generation' "${carrier%%$'\n'*}" 2>/dev/null)" || return 0
  printf '%s\n' "${found%%$'\n'*}"
}

# Home Manager does not replace a file it does not own when the name for its
# backup is taken as well. It finds out in the middle of an activation, after
# the system half has switched. Its check only reads, so the candidate's own
# copy of it runs here first. Fails with the files that are in the way.
require_free_home_files() { # activation candidate user home
  local home check files found blocked
  home="$(candidate_home "$1" "$2" "$3")"
  [[ -n "$home" && -d "$home/home-files" ]] || return 0
  check="$(grep -ohE '/nix/store/[a-z0-9]{32}-check-link-targets\.sh' "$home/activate" 2>/dev/null)" || return 0
  files="$(readlink -f "$home/home-files")"
  found="$(find "$files" \( -type f -o -type l \) -exec \
    env HOME="$4" HOME_MANAGER_BACKUP_EXT=backup "$BASH" "${check%%$'\n'*}" "$files" {} + 2>&1)" && return 0
  blocked="$(sed -nE \
    -e "s/.*Existing file '(.*)' would be clobbered by backing up '(.*)'.*/  \2 (\1 exists)/p" \
    -e "s/.*Existing file '(.*)' would be clobbered.*/  \1/p" <<<"$found")"
  # Anything else it says is not about a file here; the activation decides.
  [[ -n "$blocked" ]] || return 0
  printf 'atyrode: these files are in the way of the managed ones, and Home Manager cannot back them up:\n%s\nAn app may have rewritten them. Rename each file, then apply again.\n' "$blocked" >&2
  return 1
}

# The GC-rooted link a candidate is built to: one per invocation, so a preview
# or dry run for the same host -- which holds no lock -- can never rewrite
# the link a locked apply is about to read and activate. The link is removed
# once its closure has been analysed and, for an activation, switched to; the
# profile roots what was activated, and the indirect root Nix registered for
# the link is dropped with it.
candidate_link_path() { # host
  local directory="${XDG_STATE_HOME:-$HOME/.local/state}/atyrode"
  mkdir -p "$directory"
  mktemp -u "$directory/candidate-$1.XXXXXXXX"
}

# One machine, one activation at a time. apply and rollback take this before
# they read the current generation and hold it past the switch, so the
# generation a report was computed against is the one still running when the
# switch starts, and a concurrent rollback cannot overtake it. The lock lives
# in a private 0700 directory (never world-writable /tmp) and is an flock on a
# descriptor this shell keeps open: taken by the analyzer, it lives with the
# open file description, which the child leaves behind when it exits. Child
# commands spawned while holding the lock close that descriptor via
# without_activation_lock_fd so restarted daemons and child tools never inherit
# or hold the lock past the parent's exit.
# A test-hooks build takes it from the build's own TMPDIR instead, so checks
# running at once on a host without a sandbox (Darwin) never share one lock.
activation_lock_dir() {
  if [[ "$test_hooks" == 1 ]]; then
    printf '%s/atyrode-activation\n' "${TMPDIR:-/tmp}"
  elif [[ "$(id -u)" -eq 0 ]]; then
    printf '/run/atyrode\n'
  else
    printf '%s/atyrode\n' "${XDG_RUNTIME_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}}"
  fi
}
activation_lock_fd=""
without_activation_lock_fd() {
  if [[ -n "${activation_lock_fd:-}" ]]; then
    (
      exec {activation_lock_fd}<&-
      unset ATYRODE_ACTIVATION_LOCK_FD
      "$@"
    )
  else
    "$@"
  fi
}
activation_lock() {
  [[ -z "$activation_lock_fd" ]] || return 0
  local lock_dir lock_file dir_owner file_owner self_uid
  lock_dir="$(activation_lock_dir)"
  lock_file="$lock_dir/activation.lock"
  self_uid="$(id -u)"
  [[ ! -L "$lock_dir" ]] ||
    die "$EX_UNAVAILABLE" "activation lock directory must not be a symlink: $lock_dir"
  (umask 077 && mkdir -p "$lock_dir") ||
    die "$EX_UNAVAILABLE" "cannot create the activation lock directory $lock_dir"
  [[ -d "$lock_dir" && ! -L "$lock_dir" ]] ||
    die "$EX_UNAVAILABLE" "activation lock directory is invalid: $lock_dir"
  dir_owner="$(stat -c '%u' -- "$lock_dir" 2>/dev/null || true)"
  [[ "$dir_owner" == "$self_uid" ]] ||
    die "$EX_UNAVAILABLE" "activation lock directory $lock_dir is not owned by uid $self_uid"
  chmod 700 "$lock_dir" ||
    die "$EX_UNAVAILABLE" "cannot set mode 0700 on activation lock directory $lock_dir"
  [[ ! -L "$lock_file" ]] ||
    die "$EX_UNAVAILABLE" "activation lock file must not be a symlink: $lock_file"
  (umask 077 && : >>"$lock_file") ||
    die "$EX_UNAVAILABLE" "cannot create the activation lock $lock_file"
  [[ -f "$lock_file" && ! -L "$lock_file" ]] ||
    die "$EX_UNAVAILABLE" "activation lock path is not a regular file: $lock_file"
  file_owner="$(stat -c '%u' -- "$lock_file" 2>/dev/null || true)"
  [[ "$file_owner" == "$self_uid" ]] ||
    die "$EX_UNAVAILABLE" "activation lock file $lock_file is not owned by uid $self_uid"
  exec {activation_lock_fd}<"$lock_file" ||
    die "$EX_UNAVAILABLE" "cannot open the activation lock $lock_file"
  if ! "$atyrode_disruption" --hold-lock-fd "$activation_lock_fd" --lock-file "$lock_file"; then
    exec {activation_lock_fd}<&-
    activation_lock_fd=""
    die "$EX_UNAVAILABLE" "another activation holds $lock_file (an apply or rollback is in progress); let it finish, or inspect it with: atyrode apply-status"
  fi
}

# The manager commands the analyzer may ask, through the seams every other
# status query uses, and -- in a test-hooks build only -- the identity the
# analyzer holds while asking: the account whose managers count as its own,
# the effective uid a check simulates (root asks every live user manager
# through --machine, anyone else only their own), and where live user
# managers are enumerated from (/run/user in production). A production build
# passes none of these and the analyzer reads them from the OS.
disruption_manager_args() { # out-array-name
  local -n out="$1"
  out=()
  local systemctl launchctl
  if systemctl="$(optional_host_command ATYRODE_SYSTEMCTL systemctl)"; then
    out+=(--systemctl "$systemctl")
  fi
  if launchctl="$(optional_host_command ATYRODE_LAUNCHCTL launchctl)"; then
    out+=(--launchctl "$launchctl")
  fi
  [[ "$test_hooks" != 1 ]] || {
    out+=(--manager-user "$(actual_user)" --manager-uid "$(effective_uid)")
    [[ -z "${_ATYRODE_TEST_RUN_USER_DIR:-}" ]] || out+=(--run-user-dir "$_ATYRODE_TEST_RUN_USER_DIR")
  }
}

# The report, as JSON on stdout. A report is produced whenever the analyzer
# ran; its status carries the verdict. Only the analyzer failing to run at all
# is an error here, and that is refused like any other unknown.
#
# The manager is always asked whether a protected unit the engine would touch
# is loaded at all, through the same seams every other status query uses. A
# preview asks unlocked and an activation asks again under the lock; the
# answer is part of the effects, so it is part of the fingerprint, and a unit
# that came back between the two makes the acknowledgement stale.
disruption_analyze() { # host activation current candidate user scope...
  local host="$1" activation="$2" current="$3" candidate="$4" user="$5"
  shift 5
  local -a args=(--host "$host" --activation "$activation" --current "$current" --candidate "$candidate" --runtime)
  [[ -z "$user" ]] || args+=(--user "$user")
  local -a manager_args
  disruption_manager_args manager_args
  args+=("${manager_args[@]+"${manager_args[@]}"}")
  local scope
  for scope in "$@"; do
    args+=(--scope "$scope")
  done
  [[ -x "$atyrode_disruption" ]] ||
    die "$EX_UNAVAILABLE" "the disruption analyzer is unavailable, so no activation can be shown safe"
  without_activation_lock_fd "$atyrode_disruption" "${args[@]}"
}

# `--scope scope:service` is checked here rather than trusted to reach the
# analyzer well-formed, because a malformed scope silently matching nothing
# would widen what an operator meant to narrow.
validate_scope() { # scope
  [[ "$1" =~ ^(system|user|launchd):[^[:space:]]+$ ]] ||
    die "$EX_USAGE" "--scope expects system|user|launchd:service (for example system:caddy.service), got: $1"
}

# What an operator reads: one line per effect, then why the verdict is what
# it is. Painted by severity so a blocked report cannot be skimmed as fine.
disruption_render() { # report
  local report="$1" status line
  status="$(jq -er '.status | select(type == "string")' <<<"$report" 2>/dev/null)" ||
    status="unknown"
  case "$status" in
    safe) say "$(paint '1;32' 'disruption: safe') $(paint 2 "fingerprint $(jq -r '.fingerprint' <<<"$report")")" ;;
    blocked) say "$(paint '1;31' 'disruption: blocked')" ;;
    *) say "$(paint '1;33' "disruption: $status")" ;;
  esac
  say "$(paint 2 "current   $(jq -r '.currentGeneration | if . == "" then "(none: first activation)" else . end' <<<"$report")")"
  say "$(paint 2 "candidate $(jq -r '.candidateGeneration' <<<"$report")")"
  if [[ "$(jq -r '.effects | length' <<<"$report")" == 0 ]]; then
    say "  $(paint 2 'no service is started, stopped, restarted or reloaded')"
  fi
  while IFS= read -r line; do
    say "  $line"
  done < <(jq -r '
    .effects[] |
    "\(.scope)\(if .user then "@" + .user else "" end):\(.service)  \(.action)\(if .protected then "  [protected]" else "" end)  -- \(.reason)"
  ' <<<"$report")
  while IFS= read -r line; do
    say "  $(paint '1;31' 'refused:') $line"
  done < <(jq -r '.reasons[]' <<<"$report")
}

# The verdict, applied. Returns only when the switch may proceed; every other
# outcome names what stood in the way and stops the run before any mutation.
# `expected` tightens: an acknowledgement for a different report is a stale
# one, and a stale acknowledgement is worse than none because it says the
# operator looked at something other than what is about to happen.
disruption_enforce() { # report expected candidate [acknowledged SSH removal] [protected hint] [ssh hint]
  local report="$1" expected="$2" candidate="$3" ssh_ack="${4:-}" protected_hint="${5:-}" ssh_hint="${6:-}" status fingerprint ssh_removal
  status="$(jq -er '.status | select(type == "string")' <<<"$report" 2>/dev/null)" ||
    die "$EX_UNAVAILABLE" "activation refused: the disruption report for $candidate is missing or malformed"
  fingerprint="$(jq -r 'if (.fingerprint | type) == "string" then .fingerprint else "" end' <<<"$report" 2>/dev/null)" ||
    die "$EX_UNAVAILABLE" "activation refused: the disruption report for $candidate is missing or malformed"
  if [[ -n "$ssh_ack" ]]; then
    ssh_removal="$(jq -r 'if (.sshRemovalFingerprint | type) == "string" then .sshRemovalFingerprint else "" end' <<<"$report" 2>/dev/null)" ||
      die "$EX_UNAVAILABLE" "activation refused: the disruption report for $candidate is malformed"
    [[ "$status" == blocked && "$ssh_removal" =~ ^[0-9a-f]{64}$ && "$ssh_ack" == "$ssh_removal" ]] ||
      die "$EX_DATAERR" "activation refused: --acknowledge-ssh-removal must match the exact SSH-only blocked report; preview this transition again"
    log_event "accepted exact SSH access removal: $ssh_ack"
    log_event "disruption report: $(jq -c . <<<"$report")"
    return 0
  fi
  log_event "disruption report: $(jq -c . <<<"$report")"
  case "$status" in
    safe) ;;
    blocked)
      if jq -e '(.sshRemovalFingerprint | type) == "string" and (.sshRemovalFingerprint | length) > 0' <<<"$report" >/dev/null; then
        die "$EX_UNAVAILABLE" "activation refused: this removes declared SSH access; if intentional, preview exactly this transition and use --acknowledge-ssh-removal with its sshRemovalFingerprint at the local console$ssh_hint"
      fi
      die "$EX_UNAVAILABLE" "activation refused: it would disrupt a protected service (see the report above); the inspected closure is $candidate and switching it is a deliberate operator maintenance -- drain its sessions first -- not an unattended apply$protected_hint"
      ;;
    *)
      die "$EX_UNAVAILABLE" "activation refused: the service impact of $candidate could not be established (see the report above); an unknown impact cannot be shown safe, so make the generation readable or fix what the report names, then preview again"
      ;;
  esac
  [[ "$fingerprint" =~ ^[0-9a-f]{64}$ ]] ||
    die "$EX_UNAVAILABLE" "activation refused: the safe disruption report for $candidate carries no valid fingerprint"
  if [[ -n "$expected" && "$expected" != "$fingerprint" ]]; then
    die "$EX_DATAERR" "activation refused: --expected-disruption names report $expected but the report for this candidate is $fingerprint; the candidate, the running generation or its effects changed since that preview, so preview again and acknowledge the report you read"
  fi
}

# The candidate, and nothing else, becomes the system. nh switches an exact
# store path for NixOS and Home Manager; nh darwin does not accept one, so the
# two commands nh would run are run directly: nix-darwin's own profile set and
# its own activate, on the inspected closure. Nothing here re-evaluates a
# flake, so the generation activated is the generation analyzed.
activate_closure() { # activation candidate nh_locale nh_command
  local activation="$1" candidate="$2" nh_locale="$3" nh_command="$4"
  local -a nh_args
  case "$activation" in
    home-manager) nh_args=("$nh_command" home switch "$candidate" --backup-extension backup --diff always) ;;
    nixos-wsl | nixos) nh_args=("$nh_command" os switch "$candidate" --diff always) ;;
    nix-darwin)
      local nix_program
      nix_program="$(command -v nix)"
      [[ "$test_hooks" != 1 || -z "${ATYRODE_NIX:-}" ]] || nix_program="$ATYRODE_NIX"
      local -a elevate=()
      [[ "$(id -u)" -eq 0 ]] || elevate=(sudo --)
      without_activation_lock_fd run_visible "${elevate[@]+"${elevate[@]}"}" "$nix_program" build --no-link --profile /nix/var/nix/profiles/system "$candidate" || return 1
      without_activation_lock_fd run_visible "${elevate[@]+"${elevate[@]}"}" "$candidate/sw/bin/darwin-rebuild" activate
      return
      ;;
  esac
  show_command env "LC_ALL=$nh_locale" "${nh_args[@]}"
  without_activation_lock_fd env "LC_ALL=$nh_locale" "${nh_args[@]}"
}
