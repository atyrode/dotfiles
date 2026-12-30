# shellcheck shell=bash
#
# Activation, and the declared state apply converges around it.
#
# Sourced by bin/atyrode; every @substitution@ lives in that entry point.

create_runtime_adapter() {
  local profile="$1" data="$2" source="$3" git_auth_mode="$4" directory source_literal
  directory="$(mktemp -d)"
  jq -n --arg profileName "$profile" \
    --arg username "$(jq -r '.username' <<<"$data")" \
    --arg homeDirectory "$(jq -r '.homeDirectory' <<<"$data")" \
    --arg gitAuthMode "$git_auth_mode" \
    '{profileName:$profileName,username:$username,homeDirectory:$homeDirectory,gitAuthMode:$gitAuthMode}' \
    >"$directory/identity.json"
  source_literal="$(jq -Rn --arg source "$source" '$source')"
  cat >"$directory/flake.nix" <<EOF
{
  inputs.dotfiles.url = $source_literal;
  outputs = { self, dotfiles }: let
    identity = builtins.fromJSON (builtins.readFile ./identity.json);
  in {
    homeConfigurations.\${identity.profileName} =
      dotfiles.lib.mkPortableHomeConfiguration identity;
  };
}
EOF
  printf '%s\n' "$directory"
}

# What an apply leaves in its wake when it ends, however it ends: the runtime
# adapter flake and the candidate's GC-root link. Both are named by variables
# of apply_config, which is the only caller and sets them before the trap.
apply_scratch_cleanup() {
  [[ -z "${adapter_dir:-}" ]] || rm -rf -- "$adapter_dir"
  [[ -z "${candidate_link:-}" ]] || rm -f -- "$candidate_link"
}

# Helpers are selected from the inspected or active generation, never $PATH.
profile_helper() { # generation user helper
  local root="$1" user="$2" name="$3" profile program
  for profile in "$root/home-path" "$root/etc/profiles/per-user/$user" "$root/sw"; do
    program="$profile/libexec/atyrode/$name"
    if [[ -x "$program" ]]; then
      printf '%s\n' "$program"
      return 0
    fi
  done
  return 1
}

# The arrays and change report belong to the enclosing apply_config call.
settings_plan() { # candidate user
  local root="$1" user="$2" source program plan
  for source in omp tern; do
    program="$(profile_helper "$root" "$user" "$source-settings")" || continue
    if plan="$("$program" plan --json)"; then
      settings_programs+=("$program")
      settings_plans+=("$plan")
      settings_append_changes "$plan" "$source"
    else
      settings_failed=1
    fi
  done
}

settings_append_changes() { # plan source
  settings_changes="$(jq -c --arg source "$2" --argjson plan "$1" \
    '. + [($plan.changes // [])[] | . + {source:$source}]' <<<"$settings_changes")"
}

settings_print_changes() {
  jq -r '
    def array_value: try fromjson catch null | if type == "array" then . else null end;
    # Cancel one occurrence at a time so duplicates and source order survive.
    def list_diff($live; $declared):
      reduce $live[] as $entry ({removed: [], added: $declared};
        .added as $added
        | (first(range(0; $added | length) | select($added[.] == $entry)) // null) as $i
        | if $i == null then .removed += [$entry] else del(.added[$i]) end);
    .[] | "  \(if .source then "[\(.source)] " else "" end)\(.key): " as $label
    | (.live | array_value) as $live | (.declared | array_value) as $declared
    | if $live == null or $declared == null then
        "\($label)\(.live // "(absent)") -> \(.declared)"
      else
        list_diff($live; $declared)
        | if (.removed | length) == 0 and (.added | length) == 0 then
            if $live == $declared then "\($label)entries changed (no visible difference)"
            else "\($label)entries reordered" end
          else
            "\($label)\(.removed | length) of \($live | length) entries removed; \(.added | length) added",
            (.removed[] | "      - \(tojson)"),
            (.added[] | "      + \(tojson)")
          end
      end
  ' <<<"$1" >&2
}

settings_dialog() {
  settings_print_changes "$1"
  if confirm 'Apply these declared settings?' yes >&2; then
    return 0
  fi
  printf 'Live settings kept; the next apply will offer the changes again.\n' >&2
  return 1
}

settings_confirm() { # change array [declared|keep]
  if [[ "$1" == '[]' ]]; then
    printf 'Declared settings are in place.\n' >&2
    return 0
  fi
  case "${2:-}" in
    keep)
      printf 'Live settings kept; differences left in place:\n' >&2
      settings_print_changes "$1"
      return 1
      ;;
    declared)
      printf 'Applying declared settings:\n' >&2
      settings_print_changes "$1"
      return 0
      ;;
  esac
  if ! interactive; then
    printf 'Applying declared settings (no terminal):\n' >&2
    settings_print_changes "$1"
    return 0
  fi
  # The terminal supplying input is also where the choices must be visible.
  local terminal
  terminal="$(tty)" || return 1
  settings_dialog "$1" 2>"$terminal"
}

settings_apply() {
  local index plan fingerprint
  for index in "${!settings_programs[@]}"; do
    plan="${settings_plans[index]}"
    [[ "$(jq -c '.changes' <<<"$plan")" != '[]' ]] || continue
    fingerprint="$(jq -r '.fingerprint' <<<"$plan")"
    "${settings_programs[index]}" apply --expect "$fingerprint" --json >/dev/null || settings_failed=1
  done
}

settings_preview() { # current JSON report
  jq -c --argjson settingsChanges "$settings_changes" --argjson failed "$settings_failed" \
    '. + {settingsChanges:$settingsChanges,settingsReadable:($failed == 0)}' <<<"$1"
}

settings_bootstrap() {
  [[ $# == 2 && "$1" == wsl && "$2" == /nix/store/* ]] ||
    die "$EX_USAGE" "settings-bootstrap requires wsl and its activated store path"
  guard_production_mutation settings-bootstrap
  windows_check_host "$1"
  windows_check_guest "$1"
  windows_environment
  local -a settings_programs=() settings_plans=()
  local settings_changes='[]' settings_failed=0 native expected="" windows_status=0 result
  settings_plan "$2" "$(actual_user)"
  if [[ "${#settings_programs[@]}" != 2 && "$settings_failed" == 0 ]]; then
    printf 'warning: the activated WSL closure must provide both guest settings commands\n' >&2
    settings_failed=1
  fi
  native="$(windows_tern_settings plan)"
  settings_append_changes "$native" "Windows Tern"
  if jq -e '.status == "unknown"' <<<"$native" >/dev/null; then settings_failed=1; fi
  if [[ "$settings_changes" != '[]' ]] || jq -e '.status == "readable"' <<<"$native" >/dev/null; then
    settings_confirm "$settings_changes" </dev/null
    settings_apply
    expected="$(jq -r 'select((.changes // []) | length > 0) | .fingerprint' <<<"$native")"
  fi
  result="$(windows_reconcile apply "$1" 1 "$expected")" || windows_status=$?
  [[ -z "$result" ]] || windows_render_plan "$result" summary
  [[ "$windows_status" == 0 ]] || return "$windows_status"
  [[ "$settings_failed" == 0 ]] || return "$EX_UNAVAILABLE"
}

# One-step apply on the WSL CI host: drain the pool, apply, wait for the
# attestation the activation requests, and let the attest-auto unit restore
# the pool. The pool itself is the unit's to restore (it remembers whether the
# pool was on and whether the operator held it); this only drives the steps
# an operator at a terminal would otherwise do by hand. Only the outermost
# apply on a terminal drains: the supervised worker and a re-executed
# published CLI run the unchanged apply, and a run without a terminal never
# drains (the interlock below refuses it while the pool is on).
wsl_ci_endpoints() {
  wsl_ci_lock=/run/atyrode-wsl-ci-activation.lock
  wsl_ci_console_lock=/run/atyrode-wsl-ci-console-apply.lock
  wsl_ci_burst=/run/current-system/sw/bin/ci-burst
  wsl_ci_system=/run/current-system
  wsl_ci_enabled=/run/atyrode-wsl-ci-enabled
  if [[ "$test_hooks" == 1 ]]; then
    wsl_ci_lock="${ATYRODE_WSL_CI_LOCK:-$wsl_ci_lock}"
    wsl_ci_console_lock="${ATYRODE_WSL_CI_CONSOLE_LOCK:-$wsl_ci_console_lock}"
    wsl_ci_burst="${ATYRODE_WSL_CI_BURST:-$wsl_ci_burst}"
    wsl_ci_system="${ATYRODE_WSL_CI_SYSTEM:-$wsl_ci_system}"
    wsl_ci_enabled="${ATYRODE_WSL_CI_ENABLED:-$wsl_ci_enabled}"
  fi
}

# Only the outgoing generation can retire its organization registrations.
wsl_ci_outgoing_needs_drain() {
  [[ -f "$1/etc/atyrode/wsl-ci-render-v1" ]]
}

wsl_ci_apply_interlock() {
  local json="$1"
  if [[ -e "$wsl_ci_enabled" ]]; then
    die "$EX_UNAVAILABLE" 'WSL CI burst is on; run ci-burst off first'$'\n''then apply again, or apply from an interactive terminal, which drains it'
  fi
  if [[ -e "$wsl_ci_lock" ]]; then
    if ! { exec {wsl_ci_lease}<"$wsl_ci_lock" && flock --shared --nonblock "$wsl_ci_lease"; }; then
      die "$EX_UNAVAILABLE" 'WSL CI verification or switch-on is in progress; wait, or run ci-burst off first'
    fi
    if [[ -e "$wsl_ci_enabled" ]]; then
      die "$EX_UNAVAILABLE" 'WSL CI burst is on; run ci-burst off first'$'\n''then apply again, or apply from an interactive terminal, which drains it'
    fi
  fi
  if wsl_ci_outgoing_needs_drain "$wsl_ci_system" && { [[ "$json" == 1 ]] || ! interactive; }; then
    die "$EX_UNAVAILABLE" 'apply from the managed WSL console so the active generation can retire its GPU registrations; nothing was applied'
  fi
}

wsl_ci_abort_unchanged() {
  local before="$1" controller="$2" system_link="$3"
  if [[ "$(readlink -f "$system_link")" == "$before" ]]; then
    "$controller" apply-abort ||
      printf 'WSL CI: the pool was not restored; run: sudo ci-burst release, then ci-burst on\n' >&2
  fi
}

wsl_ci_apply_wanted() { # apply arguments
  [[ -z "${ATYRODE_WSL_CI_APPLY:-}" && "$apply_job_worker" == 0 ]] || return 1
  local argument
  for argument in "$@"; do
    case "$argument" in --plan | --dry-run | --preview-json | --json | -h | --help) return 1 ;; esac
  done
  wsl_ci_endpoints
  [[ -e "$wsl_ci_lock" ]]
}

# The attestation outcome line `ci-burst status` shows the operator.
wsl_ci_attest_line() {
  "$wsl_ci_burst" status 2>&1 >/dev/null </dev/null | awk '!found && /^attest: / { print; found = 1 }' || true
}

wsl_ci_attest_active() {
  local systemctl state
  systemctl="$(apply_systemctl_command)" || return 1
  state="$("$systemctl" is-active myparcelle-ci-wsl-attest-auto.service 2>/dev/null)" || true
  [[ "$state" == active || "$state" == activating || "$state" == reloading ]]
}

# Wait, bounded, for the attestation the activation requested, then end on its
# outcome line. Returns 1 when no attestation ran for this apply, 2 when the
# attestation it waited for reports FAIL.
wsl_ci_attest_wait() { # previous outcome line
  local baseline="$1" limit=2700 line last_printed='' started="$SECONDS" announced=0
  interactive || limit=600
  [[ "$test_hooks" != 1 || -z "${ATYRODE_WSL_CI_ATTEST_WAIT:-}" ]] || limit="$ATYRODE_WSL_CI_ATTEST_WAIT"
  printf '\nWSL CI: waiting for the post-apply attestation (at most %d minutes)\n' "$((limit / 60 > 0 ? limit / 60 : 1))" >&2
  sleep "${ATYRODE_WSL_CI_ATTEST_SETTLE:-2}"
  while wsl_ci_attest_active; do
    if ((SECONDS - started >= limit)); then
      line="$(wsl_ci_attest_line)"
      if [[ -n "$line" && "$line" != "$baseline" && "$line" != "$last_printed" ]]; then
        printf 'WSL CI: %s\n' "$line" >&2
      fi
      printf 'WSL CI: still attesting after %d minutes; foreground monitoring stopped, but background attestation continues. Check: ci-burst status\n' "$((limit / 60))" >&2
      return 0
    fi
    if ((SECONDS - started >= 60 * (announced + 1))); then
      announced=$((announced + 1))
      line="$(wsl_ci_attest_line)"
      if [[ -n "$line" && "$line" != "$baseline" && "$line" != "$last_printed" ]]; then
        printf 'WSL CI: %s\n' "$line" >&2
        last_printed="$line"
      fi
    fi
    sleep 5
  done
  line="$(wsl_ci_attest_line)"
  if [[ -z "$line" || ("$line" == "$baseline" && "$line" != 'attest: WAITING'*) ]]; then
    printf 'WSL CI: no attestation ran for this apply. Check: ci-burst status\n' >&2
    return 1
  fi
  printf '%s\n' "$line" >&2
  [[ "$line" != 'attest: FAIL'* ]] || return 2
}

wsl_ci_apply() { # apply arguments
  local before after status drained=0 baseline legacy=0 pool attest
  local console_lease
  before="$(readlink -f "$wsl_ci_system")"
  if [[ ! -f "$before/etc/atyrode/wsl-ci-apply-drain-v1" ]]; then
    # The published CLI can run before its matching controller is installed.
    # Never infer compatibility from a failed drain or skip the lease below.
    pool="$("$wsl_ci_burst" status </dev/null 2>/dev/null)" ||
      die "$EX_UNAVAILABLE" 'cannot read the installed WSL CI controller status; nothing was applied'
    case "$pool" in
      'WSL burst off: 0 active slots; operator hold=yes; configured slots=0' | \
        'WSL burst off: 0 active slots; operator hold=no; configured slots=0') ;;
      'WSL burst on: '* | 'WSL burst draining: '* | 'WSL burst off: '[1-9]*)
        die "$EX_UNAVAILABLE" 'the installed WSL CI controller cannot drain for apply; run sudo ci-burst off --hold from the local console, then apply again'
        ;;
      *) die "$EX_UNAVAILABLE" 'unrecognized WSL CI controller status; nothing was applied' ;;
    esac
    legacy=1
  else
    baseline="$(wsl_ci_attest_line)"
    if interactive; then
      # Serialize before touching the controller, not after job submission:
      # a losing apply must never adopt and abort the winner's drain.
      exec {console_lease}<"$wsl_ci_console_lock" ||
        die "$EX_UNAVAILABLE" 'the WSL CI console apply lock is unavailable; nothing was applied'
      if ! flock --exclusive --nonblock "$console_lease"; then
        die "$EX_UNAVAILABLE" 'another WSL CI apply is active; nothing was applied'
      fi
      printf 'WSL CI: draining the pool before applying (a pool that is off stays off)\n' >&2
      "$wsl_ci_burst" apply-drain >&2 ||
        die "$EX_UNAVAILABLE" 'the WSL CI pool could not be drained; nothing was applied'$'\n''if it is held and draining, run apply again to continue, or stop it now with: ci-burst off'
      drained=1
    fi
  fi
  set +e
  (
    set -e
    export ATYRODE_WSL_CI_APPLY=1
    apply_config_run "$@"
  )
  status=$?
  set -e
  after="$(readlink -f "$wsl_ci_system")"
  if [[ "$status" != 0 && "$after" == "$before" ]]; then
    # Nothing was activated: put the pool back the way it was.
    if [[ "$drained" == 1 ]]; then
      wsl_ci_abort_unchanged "$before" "$wsl_ci_burst" "$wsl_ci_system"
    fi
    return "$status"
  fi
  if [[ "$legacy" == 1 ]]; then
    # The old launcher retains its shared lease until we return to it.
    printf 'WSL CI: attestation pending; run ci-burst status and check for PASS for %s (or FAIL/WAITING).\n' "$after" >&2
    return "$status"
  fi
  attest=0
  wsl_ci_attest_wait "$baseline" || attest=$?
  if [[ "$attest" == 1 && "$drained" == 1 ]]; then
    "$wsl_ci_burst" apply-abort || printf 'WSL CI: the pool was not restored; run: sudo ci-burst release, then ci-burst on\n' >&2
  fi
  # A failed attestation is a failed apply, whatever the activation said.
  if [[ "$attest" == 2 && "$status" == 0 ]]; then status="$EX_UNAVAILABLE"; fi
  return "$status"
}

# An agent's shell cannot answer the settings question, and the answer without
# one is to overwrite live settings with declared values. So a mutating apply
# from an agent states its choice before anything is built. Previews and plans
# write nothing and need no choice; unattended runs that no agent started
# (timers, CI) keep the no-terminal default.
apply_require_settings_choice() { # apply arguments
  local reason argument
  reason="$(agent_context_reason)" || return 0
  for argument in "$@"; do
    case "$argument" in --plan | --dry-run | --preview-json | --settings | -h | --help) return 0 ;; esac
  done
  die "$EX_USAGE" "apply from an agent ($reason) would overwrite differing live OMP and Tern settings with declared values without asking; nothing was applied"$'\n'"run atyrode apply --preview-json and read settingsChanges, then repeat the same apply with --settings keep (leave live settings unchanged) or --settings declared (overwrite them)"
}

apply_config() {
  apply_require_settings_choice "$@"
  if wsl_ci_apply_wanted "$@"; then
    wsl_ci_apply "$@"
  else
    apply_config_run "$@"
  fi
}

apply_config_run() {
  local requested="" repo="" ref="" git_auth_mode="${ATYRODE_GIT_AUTH_MODE:-}" plan=0 dry=0 json=0 preview_json=0 restart=0
  local expected_disruption="" acknowledge_ssh_removal="" candidate_path="" settings_mode=""
  local -a scopes=()
  # Activation can succeed while a state apply owns is left unconverged. That
  # is not a clean apply, so it is carried to the exit code rather than being
  # printed and forgotten.
  local apply_status=0
  local -a settings_programs=() settings_plans=()
  local settings_changes='[]' settings_failed=0 windows_settings_expected=""
  local -a original_args=("$@")
  if [[ $# -gt 0 && "$1" != --* ]]; then
    requested="$1"
    shift
  fi
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --repo)
        [[ $# -ge 2 ]] || die "$EX_USAGE" "--repo requires a path"
        repo="$2"
        shift 2
        ;;
      --ref)
        [[ $# -ge 2 ]] || die "$EX_USAGE" "--ref requires a branch, tag, or full commit"
        ref="$2"
        shift 2
        ;;
      --git-auth-mode)
        [[ $# -ge 2 ]] || die "$EX_USAGE" "--git-auth-mode requires ssh or https-gh"
        git_auth_mode="$2"
        shift 2
        ;;
      --plan)
        plan=1
        shift
        ;;
      --dry-run)
        dry=1
        shift
        ;;
      --preview-json)
        preview_json=1
        dry=1
        shift
        ;;
      --json)
        json=1
        shift
        ;;
      --restart-shell)
        restart=1
        shift
        ;;
      --settings)
        case "${2:-}" in
          declared | keep) settings_mode="$2" ;;
          *) die "$EX_USAGE" "--settings requires declared or keep" ;;
        esac
        shift 2
        ;;
      --expected-disruption)
        [[ $# -ge 2 ]] || die "$EX_USAGE" "--expected-disruption requires the fingerprint of a previewed disruption report"
        expected_disruption="$2"
        shift 2
        ;;
      --acknowledge-ssh-removal)
        [[ $# -ge 2 ]] || die "$EX_USAGE" "--acknowledge-ssh-removal requires the fingerprint of a previewed SSH access removal"
        acknowledge_ssh_removal="$2"
        [[ "$acknowledge_ssh_removal" =~ ^[0-9a-f]{64}$ ]] ||
          die "$EX_USAGE" "--acknowledge-ssh-removal expects the 64-hex sshRemovalFingerprint printed by apply --preview-json"
        shift 2
        ;;
      --scope)
        [[ $# -ge 2 ]] || die "$EX_USAGE" "--scope requires scope:service"
        validate_scope "$2"
        scopes+=("$2")
        shift 2
        ;;
      --candidate)
        [[ $# -ge 2 ]] || die "$EX_USAGE" "--candidate requires the store path of a built closure"
        candidate_path="$2"
        shift 2
        ;;
      -h | --help)
        usage
        return
        ;;
      *) die "$EX_USAGE" "unknown apply option: $1" ;;
    esac
  done
  [[ -z "$repo" || -z "$ref" ]] || die "$EX_USAGE" "--ref selects a published revision and cannot be combined with --repo"
  [[ "$preview_json" == 0 || "$plan" == 0 ]] || die "$EX_USAGE" "--preview-json cannot be combined with --plan"
  [[ "$preview_json" == 0 || "$json" == 0 ]] || die "$EX_USAGE" "--preview-json already selects structured JSON output"
  [[ -z "$candidate_path" || (-z "$repo" && -z "$ref") ]] ||
    die "$EX_USAGE" "--candidate activates a closure already built and copied here; it cannot be combined with --repo or --ref"
  [[ -z "$expected_disruption" || "$expected_disruption" =~ ^[0-9a-f]{64}$ ]] ||
    die "$EX_USAGE" "--expected-disruption expects the 64-hex fingerprint printed by apply --preview-json"
  [[ -z "$acknowledge_ssh_removal" || ("$dry" == 0 && "$plan" == 0 && -z "$expected_disruption" && ${#scopes[@]} == 0) ]] ||
    die "$EX_USAGE" "--acknowledge-ssh-removal is for unscoped activation only and replaces --expected-disruption"
  # WSL: take a shared lease before resolving/re-executing a published ref.
  # A ref can contain an older CLI without this preflight. A supervised
  # worker takes its own shared lease, so detaching the caller is safe too.
  # Whether anything below may ask a person a question, decided once from the
  # invocation as typed: structured output, previews, plans, and runs bound to
  # a fingerprint or a scope are automation, whatever terminal they hold. What
  # a drain later writes into expected_disruption must not change the answer.
  local maintenance_eligible=0
  if [[ "$json" == 0 && "$dry" == 0 && "$plan" == 0 && -z "$expected_disruption" &&
    -z "$acknowledge_ssh_removal" && ${#scopes[@]} == 0 ]]; then
    maintenance_eligible=1
  fi

  # Asked again under the lock. Here it spares the download of a revision that
  # could not be activated anyway.
  [[ "$plan" == 1 ]] || require_system_link ||
    die "$EX_UNAVAILABLE" "nothing was downloaded or changed"

  local wsl_ci_lease
  if [[ "$dry" == 0 && "$plan" == 0 ]]; then
    wsl_ci_endpoints
    wsl_ci_apply_interlock "$json"
  fi
  local git_command=git
  if [[ "$test_hooks" == 1 && -n "${ATYRODE_GIT:-}" ]]; then
    git_command="$ATYRODE_GIT"
  fi
  if [[ -z "$repo" && -z "$candidate_path" ]]; then
    ref="${ref:-main}"
    if [[ ! "$ref" =~ ^[0-9a-f]{40}$ ]]; then
      local rev
      show_command "$git_command" ls-remote "$flake_remote_url" "refs/heads/$ref" "refs/tags/$ref" "refs/tags/$ref^{}"
      rev="$(
        "$git_command" ls-remote "$flake_remote_url" "refs/heads/$ref" "refs/tags/$ref" "refs/tags/$ref^{}" |
          awk -v head="refs/heads/$ref" -v tag="refs/tags/$ref" -v peeled="refs/tags/$ref^{}" '
            $2 == peeled { peeled_sha = $1 }
            $2 == tag { tag_sha = $1 }
            $2 == head { head_sha = $1 }
            END {
              if (head_sha != "") print head_sha
              else if (peeled_sha != "") print peeled_sha
              else if (tag_sha != "") print tag_sha
            }
          '
      )" || true
      [[ "$rev" =~ ^[0-9a-f]{40}$ ]] ||
        die "$EX_UNAVAILABLE" "cannot resolve $ref on $flake_remote_url; check the ref name and network"
      ref="$rev"
    fi
    # A published CLI is only the launcher for another revision. Its registry,
    # bootstrap and post-switch probes cannot govern a different generation.
    # Development builds deliberately exercise their local code instead.
    if [[ "$embedded_revision" =~ ^[0-9a-f]{40}$ && "$embedded_revision" != "$ref" ]]; then
      local target_cli
      show_command nix build --no-link --print-out-paths "$flake_ref/$ref#atyrode"
      target_cli="$(tool_exec quiet ATYRODE_NIX nix build --no-link --print-out-paths "$flake_ref/$ref#atyrode")" ||
        die "$EX_UNAVAILABLE" "could not build the apply CLI for $ref; nothing was activated"
      [[ -x "$target_cli/bin/atyrode" ]] ||
        die "$EX_UNAVAILABLE" "the target revision provides no atyrode executable"
      if [[ -n "${wsl_ci_lease:-}" && ! -f "$target_cli/libexec/atyrode/wsl-ci-activation-lease-v1" ]]; then
        die "$EX_UNAVAILABLE" 'target revision predates the WSL CI apply interlock; select a newer revision'
      fi
      show_command "$target_cli/bin/atyrode" apply "${original_args[@]}" --ref "$ref"
      "$target_cli/bin/atyrode" apply "${original_args[@]}" --ref "$ref"
      return $?
    fi
    original_args+=(--ref "$ref")
  fi
  local host data activation
  host="$(resolve_host "$requested")"
  data="$(host_json "$host")"
  activation="$(jq -r '.activation' <<<"$data")"
  # Resolve in the submitting login, before systemd substitutes its own
  # environment. Every worker and post-switch CLI inherits the same answer.
  export ATYRODE_HOST="$host"
  if [[ "$apply_job_worker" == 0 && "$plan" == 0 && "$dry" == 0 ]] &&
    apply_supervision_available; then
    local report_json=false
    [[ "$json" != 1 ]] || report_json=true
    submit_apply_job "$report_json" "${original_args[@]}"
    return $?
  fi

  local expected_system expected_user expected_home expected_hostname actual_hostname conflicting_host platform identity_mode source repository flake_source revision resolved_revision dirty backend installable
  local windows_preflight='null' windows_cli="" mutation_boundary="activation only after preflight"
  local windows_ready=1 tern_enrollment_pending=0
  local provisioning_leftovers=""
  expected_system="$(jq -r '.system' <<<"$data")"
  expected_user="$(jq -r '.username' <<<"$data")"
  expected_home="$(jq -r '.homeDirectory' <<<"$data")"
  expected_hostname="$(jq -r '.hostname // empty' <<<"$data")"
  platform="$(jq -r '.platform' <<<"$data")"
  identity_mode="$(jq -r '.identityMode // "fixed"' <<<"$data")"
  if [[ "$identity_mode" == runtime ]]; then
    if [[ -z "$git_auth_mode" ]]; then
      local persisted_git_auth_mode="${XDG_STATE_HOME:-$HOME/.local/state}/atyrode/git-auth-mode"
      [[ ! -L "$persisted_git_auth_mode" ]] ||
        die "$EX_DATAERR" "persisted Git auth mode must not be a symlink"
      if [[ -f "$persisted_git_auth_mode" ]]; then
        git_auth_mode="$(cat "$persisted_git_auth_mode")"
      else
        git_auth_mode=ssh
      fi
    fi
    case "$git_auth_mode" in
      ssh | https-gh) ;;
      *) die "$EX_USAGE" "Git auth mode must be ssh or https-gh" ;;
    esac
  else
    git_auth_mode=ssh
  fi
  [[ "$(actual_system)" == "$expected_system" ]] || die "$EX_DATAERR" "host $host requires $expected_system, found $(actual_system)"
  [[ "$(actual_user)" == "$expected_user" ]] || die "$EX_DATAERR" "host $host requires user $expected_user, found $(actual_user)"
  actual_hostname="$(actual_hostname)"
  if [[ -n "$expected_hostname" && "$actual_hostname" != "$expected_hostname" ]]; then
    conflicting_host="$(jq -r --arg hostname "$actual_hostname" '
      [to_entries[]
        | select((.value.identityMode // "fixed") == "fixed")
        | select(.value.hostname == $hostname)]
      | if length == 1 then .[0].key else empty end
    ' "$registry")"
    if [[ -n "$requested" && -z "$conflicting_host" ]]; then
      printf 'atyrode: hostname %s is not registered; the switch renames this machine to %s\n' \
        "$actual_hostname" "$expected_hostname" >&2
    elif [[ -n "$conflicting_host" ]]; then
      die "$EX_DATAERR" "host $host requires hostname $expected_hostname, found $actual_hostname, which belongs to $conflicting_host; apply $conflicting_host or correct the hostname before applying $host"
    else
      die "$EX_DATAERR" "host $host requires hostname $expected_hostname, found $actual_hostname; the switch renames this machine; pass the host explicitly: atyrode apply $host"
    fi
  fi
  command -v nh >/dev/null || die "$EX_UNAVAILABLE" "nh is unavailable"
  command -v "$git_command" >/dev/null || die "$EX_UNAVAILABLE" "git is unavailable"

  if [[ -n "$candidate_path" ]]; then
    # A closure built elsewhere and copied here (fleet apply). Its revision is
    # whatever that build was; the closure itself is what is analyzed and
    # activated, so no source is consulted and no key is placed: the fleet
    # placed it before it handed over.
    [[ "$candidate_path" == /nix/store/* && -d "$candidate_path" && ! -L "$candidate_path" ]] ||
      die "$EX_NOINPUT" "--candidate must name a store path present on this machine: $candidate_path"
    source="closure"
    revision="closure"
    resolved_revision="closure"
    dirty=false
    repository="$candidate_path"
    flake_source=""
    installable="$candidate_path"
  elif [[ -n "$repo" ]]; then
    source="local"
    repo="$(fleet_repository "$repo")"
    local source_state
    source_state="$(fleet_repository_state "$repo")"
    revision="$(jq -r '.revision' <<<"$source_state")"
    resolved_revision="$(jq -r '.resolvedRevision' <<<"$source_state")"
    dirty="$(jq -r '.dirty' <<<"$source_state")"
    repository="$repo"
    flake_source="$repo"
    installable="$repo#$host"
  else
    source="remote"
    revision="${ref:0:12}"
    resolved_revision="$ref"
    dirty=false
    repository="$flake_ref"
    flake_source="$flake_ref/$ref"
    installable="$flake_ref/$ref#$host"
  fi
  case "$activation" in
    home-manager) backend="nh-home" ;;
    nix-darwin) backend="nh-darwin" ;;
    nixos-wsl)
      backend="nh-os"
      mutation_boundary="NixOS activation followed by non-transactional native Windows reconciliation"
      # --plan does not build. If a closure is already supplied, its Plan
      # can be read now; otherwise this is only the launcher's observation.
      if [[ "$plan" == 1 ]]; then
        if [[ -n "$candidate_path" ]]; then
          windows_cli="$(windows_candidate_cli "$candidate_path" "$expected_user")" || return $?
          windows_preflight="$(windows_candidate_plan "$windows_cli" "$host")" || return $?
        else
          windows_preflight="$(windows_plan "$host")" || return $?
        fi
        jq -e '.ready' <<<"$windows_preflight" >/dev/null || windows_ready=0
      fi
      ;;
    # A VPS converges itself the way WSL does when the operator sits on it:
    # `fleet apply` refuses its own machine by design, so without this a VPS
    # that is also an operator device could be converged from nowhere (#544).
    nixos) backend="nh-os" ;;
    *) die "$EX_SOFTWARE" "host $host has unsupported activation owner $activation" ;;
  esac

  local output
  output="$(jq -nc --arg host "$host" --arg repository "$repository" --arg system "$expected_system" \
    --arg user "$expected_user" --arg homeDirectory "$expected_home" \
    --arg identityMode "$identity_mode" --arg gitAuthMode "$git_auth_mode" \
    --arg activation "$activation" --arg backend "$backend" \
    --arg revision "$revision" --arg resolvedRevision "$resolved_revision" --arg source "$source" \
    --arg installable "$installable" --arg mutationBoundary "$mutation_boundary" \
    --argjson dirty "$dirty" --argjson capabilities "$(jq -c '.capabilities' <<<"$data")" \
    --argjson windowsPlan "$windows_preflight" \
    '{host:$host,installable:$installable,source:$source,system:$system,user:$user,
      homeDirectory:$homeDirectory,identityMode:$identityMode,gitAuthMode:$gitAuthMode,
      capabilities:$capabilities,activation:$activation,backend:$backend,revision:$revision,
      resolvedRevision:$resolvedRevision,dirty:$dirty,repository:$repository,
      windowsPlan:$windowsPlan,mutationBoundary:$mutationBoundary}')"
  # Preserve stdout for the JSON report even when nh prints its diff there.
  local activation_output=1
  [[ "$json" != 1 ]] || activation_output=2
  if [[ "$preview_json" == 0 ]]; then
    if [[ "$json" == 1 ]]; then
      # WSL builds first, then reports the candidate's preflight or native
      # result, rather than printing an incomplete object from the launcher.
      if [[ "$plan" == 1 || ("$activation" != nixos-wsl && "$dry" == 0) ]]; then
        printf '%s\n' "$output"
      fi
    else
      jq -r '"host: \(.host)\ninstallable: \(.installable)\nsource: \(.source)\nsystem: \(.system)\nuser: \(.user)\nhome: \(.homeDirectory)\nidentity: \(.identityMode)\ncapabilities: \(.capabilities | join(", "))\nactivation: \(.activation)\nbackend: \(.backend)\nrevision: \(.revision)\ndirty: \(.dirty)\nmutation boundary: \(.mutationBoundary)"' <<<"$output"
      if [[ "$activation" == nixos-wsl && "$plan" == 1 ]]; then
        windows_render_plan "$windows_preflight"
      fi
    fi
  fi
  if [[ "$windows_ready" == 0 ]]; then
    return "$EX_UNAVAILABLE"
  fi
  # The plan is a list of what will change, not a dump of what was resolved.
  # `--plan` stops right after printing it, so the same list an operator reads
  # before committing is the one the run then walks step by step. A preview is
  # a machine interface and plans nothing, so it stays out of this.
  if [[ "$preview_json" == 0 ]]; then
    local -a planned=()
    [[ -n "$candidate_path" ]] || planned+=("Build the candidate closure of $host through $backend.")
    [[ "$activation" != nixos-wsl ]] || planned+=("Preflight native Windows using the selected closure.")
    planned+=("Analyse what activating the candidate does to services.")
    if [[ "$dry" == 0 ]]; then
      [[ "$identity_mode" == runtime ]] ||
        planned+=("Check declared generator sources before activation.")
      case "$activation" in
        nix-darwin | nixos-wsl | nixos) [[ -n "$candidate_path" ]] || planned+=("Place the machine key.") ;;
      esac
      planned+=("Activate the inspected closure through $backend.")
      planned+=("Record $host as the activated host.")
      planned+=("Apply the declared OMP and Tern settings.")
      [[ "$activation" != nixos-wsl ]] ||
        planned+=("Reconcile native Windows packages, osquery, firewall rules and the reserved Tern tunnel.")
      planned+=("Converge the account login shell.")
      planned+=("Arm the hourly archive timer.")
      planned+=("Review the provisioning surfaces this machine declares.")
      planned+=("Render this machine's agent context.")
    fi
    plan_steps "${planned[@]}"
  fi
  [[ "$plan" == 0 ]] || {
    printf '\n%s\n' "$(paint 2 'No changes were made. Drop --plan to run this.')" >&2
    return 0
  }

  local activation_flake_source="$flake_source" adapter_dir="" adapter_source="$flake_source" candidate_link=""
  if [[ "$identity_mode" == runtime && -z "$candidate_path" ]]; then
    [[ "$source" != local ]] || adapter_source="path:$flake_source"
    adapter_dir="$(create_runtime_adapter "$host" "$data" "$adapter_source" "$git_auth_mode")"
    activation_flake_source="path:$adapter_dir"
  fi
  # The adapter and the candidate link are this invocation's alone and are
  # removed however it ends: a refused activation must not leave a GC root
  # pinning the closure it refused, nor an adapter flake in /tmp.
  trap 'apply_exit_cleanup' EXIT

  local nh_command=nh
  if [[ "$test_hooks" == 1 && -n "${ATYRODE_NH:-}" ]]; then
    nh_command="$ATYRODE_NH"
  fi
  # SSH commonly forwards macOS's LC_CTYPE=UTF-8 spelling, which Linux does
  # not recognize. nom then falls back to ASCII and cannot decode UTF-8
  # derivation metadata. Keep the backend on a platform-native UTF-8 locale.
  local nh_locale=C.UTF-8
  [[ "$expected_system" != *-darwin ]] || nh_locale=en_US.UTF-8

  # From here to the switch this machine's generation must not move: the
  # report is about the generation running now, and a rollback landing in
  # between would make it a report about nothing. Previews hold no lock; they
  # mutate nothing and a stale preview is refused by its fingerprint anyway.
  [[ "$dry" == 1 ]] || activation_lock
  local current candidate report preview_output=""
  current="$(current_generation "$activation" "$expected_user")" ||
    die "$EX_UNAVAILABLE" "the generation $host runs now cannot be named, so no candidate can be shown safe against it"

  # The candidate is built to a GC-rooted link before anything is decided
  # about it, so the closure analyzed is the closure activated: nh is then
  # handed that exact store path, never the flake reference again. A dry run
  # or preview builds through nh's own --dry switch, which stops after the
  # diff it prints; the activation path builds without a diff, because the
  # switch on the store path prints it against the running generation. A
  # closure that arrived already built is not built again; a dry run of it
  # still asks nh for the diff so the preview reads the same either way.
  local verb=build
  local -a build_args=() diff_args=(--diff never)
  if [[ "$dry" == 1 ]]; then
    verb=switch
    diff_args=(--diff always --dry)
  fi
  if [[ -n "$candidate_path" ]]; then
    candidate="$candidate_path"
    # nh darwin rejects a store-path installable, so a copied darwin closure
    # gets no nh diff: its dry run is the disruption report alone.
    if [[ "$dry" == 1 ]]; then
      case "$activation" in
        home-manager) build_args=("$nh_command" home switch "$candidate" --backup-extension backup "${diff_args[@]}") ;;
        nixos-wsl | nixos) build_args=("$nh_command" os switch "$candidate" "${diff_args[@]}") ;;
      esac
    fi
  else
    candidate_link="$(candidate_link_path "$host")"
    # nh home passes a #fragment through to nix verbatim instead of treating
    # it as the configuration name, so the flake reference goes bare and
    # --configuration carries the host. System owners resolve the fragment.
    case "$activation" in
      home-manager)
        build_args=("$nh_command" home "$verb" "$activation_flake_source" --configuration "$host" --backup-extension backup -o "$candidate_link" "${diff_args[@]}")
        ;;
      nix-darwin) build_args=("$nh_command" darwin "$verb" "$installable" -o "$candidate_link" "${diff_args[@]}") ;;
      nixos-wsl | nixos) build_args=("$nh_command" os "$verb" "$installable" -o "$candidate_link" "${diff_args[@]}") ;;
    esac
  fi
  if [[ "$preview_json" == 1 ]]; then
    [[ -x "$atyrode_preview_parser" ]] || die "$EX_UNAVAILABLE" "atyrode preview parser is unavailable"
    local preview_file
    preview_file="$(mktemp)"
    if [[ "${#build_args[@]}" -gt 0 ]]; then
      show_command env "LC_ALL=$nh_locale" "${build_args[@]}"
      if ! LC_ALL="$nh_locale" "${build_args[@]}" >"$preview_file" 2>&1; then
        cat "$preview_file" >&2
        rm -f "$preview_file"
        die "$EX_SOFTWARE" "$backend preview failed"
      fi
    else
      # A darwin closure that arrived built: nh has no dry switch for a store
      # path, so the preview names the two generations and carries no package
      # diff; the disruption report below is the part that decides anything.
      printf '<<< %s\n>>> %s\n' "${current:-none}" "$candidate" >"$preview_file"
    fi
    if ! preview_output="$("$atyrode_preview_parser" --host "$host" --system "$expected_system" --revision "$resolved_revision" <"$preview_file")"; then
      rm -f "$preview_file"
      die "$EX_SOFTWARE" "$backend preview output was not understood"
    fi
    rm -f "$preview_file"
  elif [[ "${#build_args[@]}" -gt 0 ]]; then
    step_begin "Build the candidate closure of $host through $backend"
    [[ "$dry" == 0 ]] || step_why 'a dry run builds the closure and reports the diff without switching'
    # Rendered as an `env` invocation so the locale it needs travels with the
    # copy an operator pastes back, and printed before it runs so the thousand
    # lines of nh and Nix output that follow are unmistakably theirs.
    show_command env "LC_ALL=$nh_locale" "${build_args[@]}"
    LC_ALL="$nh_locale" "${build_args[@]}" >&"$activation_output" || {
      step_fail "$backend did not build $host; nothing was activated and this machine is unchanged"
      die "$EX_SOFTWARE" "$backend failed to build $host"
    }
    step_ok
  fi
  if [[ -n "$candidate_link" ]]; then
    candidate="$(readlink -f "$candidate_link" 2>/dev/null || true)"
    [[ -n "$candidate" && -d "$candidate" ]] ||
      die "$EX_SOFTWARE" "$backend left no candidate closure at $candidate_link, so there is nothing to analyse or activate"
  fi

  if [[ "$activation" == nixos-wsl ]]; then
    [[ "$preview_json" == 1 ]] || step_begin 'Preflight native Windows using the selected closure'
    if ! windows_cli="$(windows_candidate_cli "$candidate" "$expected_user")" ||
      ! windows_preflight="$(windows_candidate_plan "$windows_cli" "$host")"; then
      [[ "$preview_json" == 1 ]] || step_fail 'native Windows readiness could not be checked'
      die "$EX_UNAVAILABLE" "candidate Windows preflight failed; nothing was activated"
    fi
    output="$(jq -c --argjson windowsPlan "$windows_preflight" '.windowsPlan = $windowsPlan' <<<"$output")"
    if [[ "$json" == 0 && "$preview_json" == 0 ]]; then
      windows_render_plan "$windows_preflight" summary
    fi
    local readiness_field=canApply
    [[ "$dry" == 0 ]] || readiness_field=ready
    if ! jq -e --arg field "$readiness_field" '.[$field] == true' <<<"$windows_preflight" >/dev/null; then
      local step_reason='native Windows readiness was not established'
      local refusal='candidate Windows preflight refused; nothing was activated'
      # Refused solely because a non-elevated terminal cannot vet the tunnel
      # profile before the missing WireGuard client would be installed.
      if jq -e '.ready and .tunnel.status == "inspect"' <<<"$windows_preflight" >/dev/null; then
        step_reason="$(windows_unelevated_refusal)"
        refusal="candidate Windows preflight refused; nothing was activated: $step_reason"
      fi
      if [[ "$preview_json" == 1 ]]; then
        jq -c '. + {windowsTransactional:false}' <<<"$output"
      else
        [[ "$json" == 0 ]] || printf '%s\n' "$output"
        step_fail "$step_reason"
      fi
      die "$EX_UNAVAILABLE" "$refusal"
    fi
    if [[ "$preview_json" == 0 ]]; then
      # A terminal without the Windows administrator token still applies:
      # only the protected tunnel is unchecked, and the native phase says so.
      if jq -e '.tunnel.status == "inspect"' <<<"$windows_preflight" >/dev/null; then
        step_ok 'tunnel not checked: this terminal is not elevated'
      else
        step_ok
      fi
    fi
  fi

  [[ "$preview_json" == 1 ]] || step_begin 'Analyse what activating the candidate does to services'
  if ! require_free_home_files "$activation" "$candidate" "$expected_user" "$expected_home" && [[ "$dry" == 0 ]]; then
    step_fail 'files are in the way of the managed ones; nothing was activated and this machine is unchanged'
    die "$EX_UNAVAILABLE" "nothing was activated"
  fi
  report="$(disruption_analyze "$host" "$activation" "$current" "$candidate" "$expected_user" "${scopes[@]+"${scopes[@]}"}")" ||
    die "$EX_UNAVAILABLE" "the disruption analyzer did not produce a report, and an activation without one cannot be shown safe"
  if [[ "$dry" == 1 ]]; then
    settings_plan "$candidate" "$expected_user"
    if [[ "$activation" == nixos-wsl ]]; then
      settings_append_changes "$(jq -c '.settings // {}' <<<"$windows_preflight")" "Windows Tern"
      if jq -e '.settings.status == "unknown"' <<<"$windows_preflight" >/dev/null; then settings_failed=1; fi
    fi
  fi
  if [[ "$preview_json" == 1 ]]; then
    preview_output="$(jq -c --argjson disruption "$report" '. + {disruption:$disruption}' <<<"$preview_output")"
    preview_output="$(settings_preview "$preview_output")"
    if [[ "$activation" == nixos-wsl ]]; then
      jq -c --argjson windowsPlan "$windows_preflight" \
        '. + {windowsPlan:$windowsPlan,windowsTransactional:false}' <<<"$preview_output"
    else
      printf '%s\n' "$preview_output"
    fi
    apply_scratch_cleanup
    trap - EXIT
    return 0
  fi
  disruption_render "$report"
  # An operator at the terminal is offered the maintenance a refusal would
  # otherwise leave to them; either may replace the report or acknowledge it.
  maintenance_drain_protected
  maintenance_confirm_ssh_removal
  case "$(jq -r '.status' <<<"$report")" in
    safe) step_ok ;;
    blocked)
      if [[ -n "$acknowledge_ssh_removal" && "$acknowledge_ssh_removal" == "$(jq -r '.sshRemovalFingerprint // empty' <<<"$report")" ]]; then
        step_ok 'exact SSH access removal acknowledged'
      else
        step_fail 'this activation is refused by default'
      fi
      ;;
    *) step_fail 'this activation is refused by default' ;;
  esac
  if [[ "$dry" == 1 ]]; then
    if [[ "$json" == 1 ]]; then
      settings_preview "$output"
    elif [[ "$settings_changes" != '[]' ]]; then
      printf 'Pending declared settings:\n' >&2
      settings_print_changes "$settings_changes"
    fi
    apply_scratch_cleanup
    trap - EXIT
    apply_epilogue "$dry" "$restart" "$activation" "$expected_home" "$host" "$apply_status"
    return 0
  fi
  disruption_enforce "$report" "$expected_disruption" "$candidate" "$acknowledge_ssh_removal" \
    "$(maintenance_protected_hint "$report")" "$(maintenance_ssh_hint "$report")"

  if [[ "$identity_mode" != runtime ]]; then
    local inputs_manifest="$candidate/etc/atyrode/declared-inputs.json" inputs_result clan
    # Older closures predate this projection. Report that limitation rather
    # than misclassifying their declarations as empty.
    step_begin 'Check declared generator sources before activation'
    if [[ ! -r "$inputs_manifest" ]]; then
      step_fail 'candidate input metadata is unavailable; use a current configuration to check declared inputs'
      die "$EX_UNAVAILABLE" 'cannot establish candidate input readiness; apply the current configuration'
    fi
    clan="$(clan_program 2>/dev/null)" || clan=clan
    inputs_result="$("$lib_dir/../../atyrode-inputs" "$inputs_manifest" --clan "$clan" --sources-only)" || {
      step_fail "$(jq -r '[.findings[] | .subject + ": " + .code] | join("; ")' <<<"$inputs_result")"
      die "$EX_UNAVAILABLE" "on an operator device run clan vars check $host and generate the named missing or invalid declarations with clan vars generate $host, then atyrode apply"
    }
    step_ok
  fi

  case "$activation" in
    nix-darwin | nixos-wsl | nixos) [[ -n "$candidate_path" ]] || place_machine_key "$host" "$flake_source" ;;
  esac

  step_begin "Activate the inspected closure through $backend"
  step_detail "$candidate"
  # nix-darwin and NixOS activate as root, and the backend elevates for that
  # itself rather than atyrode -- so the password prompt that interrupts the
  # switch belongs to sudo, called by the command below, for the one part of
  # this machine a user cannot write. Unannounced it reads as the dotfiles
  # asking for root out of nowhere, with nothing on screen to say which of
  # the lines above wanted it.
  case "$activation" in
    nix-darwin | nixos-wsl | nixos)
      step_detail 'activation writes system state, so it elevates: a sudo prompt below is its own'
      ;;
  esac
  # The closure is already built, so a failure here is the switch itself.
  # The profile link is the evidence for how far it got, read rather than
  # inferred from an exit code that cannot tell a refused sudo from a failed
  # activation script.
  local profile_link profile_before profile_after
  profile_link="$(gen_profile "$activation")"
  profile_before="$(readlink "$profile_link" 2>/dev/null || true)"
  activate_closure "$activation" "$candidate" "$nh_locale" "$nh_command" >&"$activation_output" || {
    profile_after="$(readlink "$profile_link" 2>/dev/null || true)"
    if [[ "$profile_before" == "$profile_after" ]]; then
      # NixOS runs the new system before it moves the profile, so a failure in
      # between leaves the two apart.
      if [[ "$activation" == nixos* && "$(readlink -f "$(current_system_link)")" == "$(readlink -f "$candidate")" &&
      "$(readlink -f "$profile_link")" != "$(readlink -f "$candidate")" ]]; then
        step_fail "$backend did not complete: this machine runs the new system, but its next boot starts the previous one"
        die "$EX_SOFTWARE" "$backend failed while activating $host; fix what failed above, then apply again"
      fi
      step_fail "$backend did not complete, and nothing was activated: this machine is unchanged"
      die "$EX_SOFTWARE" "$backend failed before it switched $host"
    fi
    step_fail "$backend did not complete after switching $profile_link to $profile_after"
    die "$EX_SOFTWARE" "$backend failed while activating $host"
  }
  apply_job_activated
  step_ok
  maintenance_restore wanted || apply_status="$EX_UNAVAILABLE"
  apply_scratch_cleanup
  trap - EXIT
  local state_dir state_file temp
  state_dir="${XDG_STATE_HOME:-$HOME/.local/state}/atyrode"
  state_file="$state_dir/dotfiles-config"
  step_begin "Record $host as the activated host"
  # These files are read back by the next apply, by doctor, and by the
  # bootstrap's verification step. A silent write is the reason "why did this
  # apply pick https-gh" has no answer three weeks later.
  step_why 'later runs read this receipt to know which host this machine is'
  mkdir -p "$state_dir"
  temp="$(mktemp "$state_dir/.dotfiles-config.XXXXXX")"
  printf '%s\n' "$host" >"$temp"
  mv -f "$temp" "$state_file"
  step_detail "wrote $state_file"
  if [[ "$identity_mode" == runtime ]]; then
    local git_auth_mode_file="$state_dir/git-auth-mode"
    [[ ! -L "$git_auth_mode_file" ]] ||
      die "$EX_DATAERR" "persisted Git auth mode must not be a symlink"
    temp="$(mktemp "$state_dir/.git-auth-mode.XXXXXX")"
    printf '%s\n' "$git_auth_mode" >"$temp"
    chmod 600 "$temp"
    mv -f "$temp" "$git_auth_mode_file"
    step_detail "wrote $git_auth_mode_file ($git_auth_mode)"
  fi
  step_ok
  step_begin 'Apply the declared OMP and Tern settings'
  settings_plan "$candidate" "$expected_user"
  local native_settings=null
  if [[ "$activation" == nixos-wsl ]]; then
    if native_settings="$("$windows_cli" windows settings-plan "$host" --json)"; then
      settings_append_changes "$native_settings" "Windows Tern"
      if jq -e '.status == "unknown"' <<<"$native_settings" >/dev/null; then settings_failed=1; fi
    else
      native_settings=null
      settings_failed=1
    fi
  fi
  local settings_declined=0
  if [[ "${#settings_programs[@]}" != 0 || "$native_settings" != null ]]; then
    if [[ "$settings_changes" != '[]' || "$settings_failed" == 0 ]]; then
      if settings_confirm "$settings_changes" "$settings_mode"; then
        settings_apply
        windows_settings_expected="$(jq -r 'select((.changes // []) | length > 0) | .fingerprint' <<<"$native_settings")"
      else
        settings_declined=1
      fi
    fi
  fi
  if [[ "$settings_failed" != 0 ]]; then
    step_fail 'one or more settings files could not be reconciled; see the warning above'
    apply_status="$EX_UNAVAILABLE"
  elif [[ "$settings_declined" == 1 ]]; then
    if [[ "$settings_mode" == keep ]]; then
      step_ok 'live settings kept'
    else
      step_skip 'settings changes declined'
    fi
  elif [[ "${#settings_programs[@]}" == 0 && "$native_settings" == null ]]; then
    step_skip 'no settings commands in the selected closure'
  else
    step_ok
  fi
  if [[ "$activation" == nixos-wsl ]]; then
    local windows_result windows_status=0
    step_begin 'Reconcile native Windows packages, osquery, firewall rules and the reserved Tern tunnel'
    step_why 'native Windows state is not covered by a Nix generation or rollback'
    windows_result="$("$windows_cli" windows apply "$host" --json --expect "$windows_settings_expected")" || windows_status=$?
    if ! jq -e '.tunnel | type == "object"' <<<"$windows_result" >/dev/null 2>&1; then
      windows_result=null
    fi
    if [[ "$json" == 1 ]]; then
      jq -c --argjson windowsResult "$windows_result" '. + {windowsResult:$windowsResult}' <<<"$output"
    elif [[ "$windows_result" != null ]]; then
      windows_render_plan "$windows_result" summary
    fi
    if ! jq -e '.nativeConverged' <<<"$windows_result" >/dev/null; then
      step_fail 'the non-transactional Windows phase did not complete'
      die "$EX_SOFTWARE" "NixOS activation succeeded, but the non-transactional Windows phase failed; rerun 'atyrode windows apply'"
    elif [[ "$windows_status" != 0 ]]; then
      step_fail 'native reconciliation finished, but Tern settings did not'
      apply_status="$EX_SOFTWARE"
    else
      jq -e '.enrollmentPending' <<<"$windows_result" >/dev/null && tern_enrollment_pending=1
      # Unchecked, not unverified-and-refused: nothing declared was refused,
      # so this is a skip like any other and the apply stays complete.
      if jq -e '.tunnel.status == "inspect"' <<<"$windows_result" >/dev/null; then
        step_skip "$(windows_tunnel_skip_note)"
      elif jq -e '.osquery.status == "inspect" or .osquery.status == "missing-secret"' <<<"$windows_result" >/dev/null; then
        step_skip 'native osquery was not verified; see the Windows plan above'
      elif jq -e '.firewall.status == "inspect"' <<<"$windows_result" >/dev/null; then
        step_skip 'the attestation firewall rules were not verified; see the Windows plan above'
      elif jq -e '.restartRequired' <<<"$windows_result" >/dev/null; then
        step_skip 'WSL networking settings change at the next VM start: run "wsl --shutdown" in Windows, then reopen WSL'
      elif jq -e '.wslConfig.status == "inspect"' <<<"$windows_result" >/dev/null; then
        step_skip 'the Hyper-V firewall setting of the WSL VM was not verified; see the Windows plan above'
      else
        step_ok
      fi
    fi
  fi
  # Declared state first, decisions second. Convergence is not a question:
  # the login shell is part of what this host says it is, so apply fixes it
  # rather than reporting it. Only then are the opt-in surfaces raised, so a
  # machine that is still wrong never gets asked what else it would like.
  step_begin 'Converge the account login shell'
  converge_login_shell "$host" || apply_status="$EX_UNAVAILABLE"
  # The activation above may have just placed the archive environment, and
  # the timer gated on it only re-reads its condition when started.
  step_begin 'Arm the hourly archive timer'
  archive_converge_timer "$host" || apply_status="$EX_UNAVAILABLE"
  step_begin 'Review the provisioning surfaces this machine declares'
  # The checkout this apply built from is the only writable source it knows;
  # a published revision or a copied closure is nothing a ceremony can commit
  # into, and the review says so rather than picking one.
  review_provisioning "$host" "${repo:-}" || apply_status="$EX_UNAVAILABLE"
  # Keep the final render owned by the inspected generation, including when
  # activation did not render its personal policy snapshot.
  step_begin "Render this machine's agent context"
  step_why 'install the personal policy and provenance used by the default linked agent instructions'
  # The candidate's atomic writer owns the result as well as the policy.
  # Re-probing in this process would judge new bytes against the launcher's
  # old policy on development or dirty-checkout applies.
  provisioning_checks="$(jq 'map(select(.id != "agent-context"))' <<<"$provisioning_checks")"
  if apply_render_context "$candidate" "$expected_user"; then
    step_ok
    provisioning_check_add agent-context ok "" \
      "the agent context was rendered by the selected context writer" ""
  else
    step_fail 'the agent context was not rendered; run atyrode context render'
    apply_status="$EX_UNAVAILABLE"
    provisioning_check_add agent-context degraded context-render-failed \
      "the agent context render did not complete" "atyrode context render"
  fi
  provisioning_leftovers="$(jq -r '
    map(select(.status == "incomplete" or .status == "degraded") | .id) | join(", ")
  ' <<<"$provisioning_checks")"
  if [[ "$tern_enrollment_pending" == 1 ]]; then
    provisioning_leftovers="${provisioning_leftovers:+$provisioning_leftovers, }Tern peer enrollment"
  fi
  apply_epilogue "$dry" "$restart" "$activation" "$expected_home" "$host" "$apply_status"
  maintenance_reboot_offer "$activation"
  return "$apply_status"
}

# The last thing an operator reads should answer "did that work, and what is
# left". At most three lines: what remains theirs to run, how to pick up the
# shell this apply just declared, and where the detail went when the scrollback
# is gone. All of it on stderr: stdout is the data, this is the story.
apply_epilogue() { # dry restart activation home host status
  local dry="$1" restart="$2" activation="$3" home="$4" host="$5" status="$6" shell_path

  log_event "apply finished for $host"
  if [[ "$dry" == 1 ]]; then
    printf '\n%s %s\n' "$(paint '1;33' 'Dry run complete for')" "$(paint 36 "$host")" >&2
    summary_line '' 'nothing was switched; drop --dry-run to activate'
  elif [[ "$status" != 0 ]]; then
    printf '\n%s %s\n' "$(paint '1;31' 'Apply incomplete for')" "$(paint 36 "$host")" >&2
    summary_line '' 'activation succeeded, but a follow-up step failed; see the diagnosis above'
  elif [[ -n "${provisioning_leftovers:-}" ]]; then
    printf '\n%s %s\n' "$(paint '1;33' 'Activated with outstanding configuration for')" "$(paint 36 "$host")" >&2
    summary_line remaining "$provisioning_leftovers"
  else
    printf '\n%s %s\n' "$(paint '1;32' 'Apply complete for')" "$(paint 36 "$host")" >&2
    # apply owns removing packages from the environment, not reclaiming their
    # residue; surface the follow-up so dropped apps don't linger on disk.
    [[ ! -t 1 ]] ||
      summary_line reclaim 'old generations + dropped-app residue with: atyrode clean'
  fi
  if [[ "$restart" == 1 ]]; then
    shell_path=/run/current-system/sw/bin/zsh
    [[ "$activation" != home-manager ]] || shell_path="$home/.nix-profile/bin/zsh"
    summary_line restart "$(printf 'exec %q -l' "$shell_path")"
  fi
  [[ -z "$RUN_LOG" ]] || summary_line log "$(paint 36 "$RUN_LOG")"
}

# Padded before it is painted, because the escape bytes would otherwise be
# counted into the field width and the column would not line up.
summary_line() { # label text
  printf '  %s %s\n' "$(paint 2 "$(printf '%-7s' "$1")")" "$2" >&2
}

# The login shell is declared state: fleet/system-boundary.json names the
# path this host's Zsh must be, and `doctor system` already reports when the
# account database disagrees. Reporting was the whole problem -- its
# remediation used to be "rerun install.sh apply", which is a tool that runs on
# every machine forever deferring to one that runs once. Apply converges it
# instead, on every run, so the state heals wherever it drifts.
#
# Only the owner apply can answer for is converged here. nix-darwin sets the
# primary account's UserShell during activation and NixOS sets it from the
# system closure; if either still disagrees afterwards, the fix belongs in that
# configuration and saying so is the honest response. The home-manager case has
# no such owner, which is exactly why the bootstrap grew one.
converge_login_shell() { # host
  local host="$1" diagnostics owner status target user shells_file=/etc/shells

  diagnostics="$(doctor_system "$host" --json 2>/dev/null)" || true
  [[ -n "$diagnostics" ]] || {
    step_skip 'this platform reports no login-shell state'
    return 0
  }
  owner="$(jq -r '.checks[]|select(.id=="login-shell")|.owner' <<<"$diagnostics")"
  status="$(jq -r '.checks[]|select(.id=="login-shell")|.status' <<<"$diagnostics")"
  target="$(jq -r '.checks[]|select(.id=="login-shell")|.expected.path' <<<"$diagnostics")"
  step_why "fleet/system-boundary.json declares $target"
  [[ "$status" == incomplete ]] || {
    step_ok 'already the account login shell'
    return 0
  }

  if [[ "$owner" != atyrode ]]; then
    printf 'atyrode: the account login shell is not %s, and %s owns it here\n' \
      "$target" "$owner" >&2
    printf 'atyrode: fix it in that configuration; apply cannot answer for it\n' >&2
    step_skip "$owner owns the account database on this host"
    return 0
  fi

  user="$(id -un)"
  if [[ ! -x "$target" ]]; then
    step_fail "the managed Zsh is not executable at $target"
    return 1
  fi
  if [[ ! -f "$shells_file" || -L "$shells_file" ]]; then
    step_fail "$shells_file must be a regular file to register a login shell"
    return 1
  fi
  step_detail "selecting $target as the login shell for $user"
  if ! grep -Fqx -- "$target" "$shells_file"; then
    # shellcheck disable=SC2016 # Positional parameters expand in the privileged shell.
    run_privileged sh -c 'grep -Fqx -- "$1" "$2" || printf "%s\n" "$1" >> "$2"' \
      sh "$target" "$shells_file" || {
      step_fail "could not register the managed Zsh in $shells_file"
      return 1
    }
  fi
  command -v chsh >/dev/null 2>&1 || {
    step_fail 'chsh is unavailable, so the account database cannot be updated'
    return 1
  }
  run_privileged chsh -s "$target" "$user" || {
    step_fail 'chsh could not update the account database'
    return 1
  }
  # Ask the same probe again rather than trusting the write: chsh can report
  # success on a platform that stores the change somewhere the account database
  # does not read back.
  diagnostics="$(doctor_system "$host" --json 2>/dev/null)" || true
  if [[ "$(jq -r '.checks[]|select(.id=="login-shell")|.status' <<<"$diagnostics")" != ok ]]; then
    step_fail "the account login shell still is not $target"
    return 1
  fi
  step_ok "changed to $target"
}

# The machine's age key is clan's: minted on an operator device by
# `clan vars generate`, kept in the repository encrypted to the admins group,
# and placed here so the activation that follows can decrypt this machine's
# vars. It is placed before the switch for that reason. Only a device holding
# an operator key can decrypt it; any other device is told which one can. The
# key reaches root through a mode-600 file in a mode-700 directory rather
# than a pipe, because GNU install refuses to copy from `/dev/stdin` on
# macOS -- it stats the source twice and reports the pipe as replaced while
# being copied -- and because ownership then stays an argument of the
# elevated program rather than a shell fragment.
#
# Where the key is looked for is the source given, or else the sops tree this
# CLI was built with: the published revision it belongs to, immutable and the
# same on every device. No other checkout on the device is consulted, so a
# stale or unrelated ~/nix-dotfiles cannot make a published key vanish or an
# unpushed one appear in a diagnostic.
machine_key_repository_file() { # host [repo]
  local directory="$sops_directory/secrets"
  [[ -z "${2:-}" ]] || directory="$2/sops/secrets"
  printf '%s/%s-age.key/secret\n' "$directory" "$1"
}

# The tree apply is about to build from, as a directory: the checkout when
# one was named, otherwise the flake's fetched source -- the same bytes nh
# reads, so a key committed today is found on every spoke, and no other
# checkout on the device, stale or not, is consulted. A `github:` reference
# is not a path, so testing it for a file finds nothing, which is how every
# remote apply skipped placement until 2026-09-05.
flake_source_tree() { # flake_source
  if [[ -d "$1" ]]; then
    printf '%s\n' "$1"
    return 0
  fi
  local tree
  tree="$(tool_exec visible ATYRODE_NIX nix flake prefetch --json "$1" | jq -r '.storePath // empty')" || tree=""
  [[ -n "$tree" && -d "$tree" ]] ||
    die "$EX_UNAVAILABLE" "cannot fetch the source tree of $1 to read the machine key from"
  printf '%s\n' "$tree"
}

machine_key_file() {
  printf '%s/var/lib/sops-nix/key.txt\n' "$(machine_key_system_root)"
}

# The key belongs to root under a directory the user cannot list, which a
# build sandbox is not root of either; a check relocates the path under a
# scratch root through this seam and nothing else changes.
machine_key_system_root() {
  if [[ "$test_hooks" == 1 && -n "${_ATYRODE_TEST_IDENTITY_ROOT:-}" ]]; then
    printf '%s' "$_ATYRODE_TEST_IDENTITY_ROOT"
  fi
}

# A readable directory entry is enough to establish presence; the key itself
# stays root-only. When directory traversal needs sudo, distinguish a refused
# inspection from an absent key rather than offering to mint it again.
machine_key_placed() {
  local key directory status=0
  key="$(machine_key_file)"
  [[ ! -e "$key" ]] || return 0
  [[ "$(id -u)" -ne 0 ]] || return 1
  directory="${key%/*}"
  while [[ ! -e "$directory" && "$directory" != / ]]; do
    directory="${directory%/*}"
    [[ -n "$directory" ]] || directory=/
  done
  [[ ! -x "$directory" ]] || return 1
  sudo -n sh -c 'if test -e "$1"; then exit 0; else exit 3; fi' sh "$key" 2>/dev/null || status=$?
  case "$status" in
    0) return 0 ;;
    3) return 1 ;;
    *) return 2 ;;
  esac
}

place_machine_key() { # host flake_source
  local host="$1" repo key clan install_program
  key="$(machine_key_file)"
  step_begin 'Place the machine key'
  # Machine state first: a placed key is conclusive, and answering from it
  # spares every routine apply a fetch of the source tree it would not read.
  if machine_key_placed; then
    step_skip 'already placed'
    return 0
  fi
  repo="$(flake_source_tree "$2")"
  if [[ ! -e "$(machine_key_repository_file "$host" "$repo")" ]]; then
    step_skip "no machine key in the repository yet (clan vars generate $host on an operator device)"
    return 0
  fi
  local user recipient
  user="$(operator_user_for "$host")"
  if ! recipient="$(operator_recipient)" || ! operator_registered "$user" "$recipient"; then
    step_fail "this device cannot decrypt $host's machine key"
    die "$EX_UNAVAILABLE" "activation requires a registered local operator identity; run: atyrode operator show"
  fi
  step_why "sops-nix decrypts this machine's vars at activation with this key"
  clan="$(clan_program)"
  install_program="$(command -v install)"
  local scratch staged
  scratch="$(secure_temp_dir atyrode-machine-key)"
  staged="$scratch/key.txt"
  local -a elevate=()
  [[ "$(id -u)" -eq 0 ]] || elevate=(sudo --)
  show_rendered "$(render_argv "$clan" secrets get "$host-age.key" --flake "$repo") > $(render_argv "$staged")"
  if ! (umask 077 && "$clan" secrets get "$host-age.key" --flake "$repo" >"$staged"); then
    rm -rf -- "$scratch"
    step_fail "the machine key was not placed at $key"
    die "$EX_SOFTWARE" "clan could not decrypt $host's machine key on this device"
  fi
  if ! run_visible "${elevate[@]+"${elevate[@]}"}" "$install_program" -D -m 0600 -o root "$staged" "$key"; then
    rm -rf -- "$scratch"
    step_fail "the machine key was not placed at $key"
    die "$EX_SOFTWARE" "the decrypted machine key could not be installed at $key"
  fi
  rm -rf -- "$scratch"
  step_ok "placed at $key (root, mode 0600)"
}

# Shown before it runs: these are the commands that edit /etc/shells and the
# account database, and they are the ones prompting for a password. An operator
# asked for their password deserves to read the argv it buys.
run_privileged() {
  if [[ "$(id -u)" -eq 0 ]]; then
    run_visible "$@"
  elif command -v sudo >/dev/null 2>&1; then
    run_visible sudo -- "$@"
  else
    printf 'atyrode: sudo is required for this step and is unavailable\n' >&2
    return 1
  fi
}
