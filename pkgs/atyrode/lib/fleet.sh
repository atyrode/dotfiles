# shellcheck shell=bash
#
# Deploying a machine of this clan that the operator is not sitting at.
#
# Sourced by bin/atyrode; every @substitution@ lives in that entry point.
#
# `atyrode apply` converges the machine it runs on. This is the other half:
# the same convergence for a machine reached over SSH. The closure is built
# here and copied there, exactly as clan's `machines update` did, and clan
# still places the machine's secrets; what changed after 2026-09-05 is who
# activates. clan's activation ran switch-to-configuration on whatever it had
# just copied, with no reading of what that switch did to the services on the
# other end. Now the copied closure is handed to the target's own `atyrode
# apply --candidate`, which reads it against the generation running there and
# refuses on the same terms as a local apply: the fleet has no weaker path.
# The report crosses back as the same JSON `--preview-json` prints, and the
# activation that follows is bound to its fingerprint.
#
# This replaced a ceremony that drove a second repository through `nix
# develop`, fetched an operator identity out of Bitwarden on every run, and
# read the target's address from that repository's enrollment inventory. All
# three are gone: the machines are this flake's, the operator identity is the
# device's own key, and the address is what the machine itself declares to
# clan.

fleet_ssh_visible() { tool_exec visible ATYRODE_SSH ssh "$@"; }
fleet_nix() { tool_exec quiet ATYRODE_NIX nix "$@"; }
fleet_nix_visible() { tool_exec visible ATYRODE_NIX nix "$@"; }
fleet_git() { tool_exec quiet ATYRODE_GIT git "$@"; }

# The one checkout an authoring operation reads from or writes into: a local
# apply builds it, a fleet deployment builds from it, and clan commits minted
# vars into it. It is always named by the operator, because none of these may
# guess. A stale, absent or differently checked-out ~/nix-dotfiles used to be
# tried first and changed what "the repository" meant from one device to the
# next; now the published flake is the only implicit source, and it is
# immutable, so anything that writes has to be told where.
fleet_repository() { # repo
  local repo="$1"
  [[ -n "$repo" ]] ||
    die "$EX_USAGE" "this needs a writable checkout of this repository and does not assume one; name it with --repo PATH"
  [[ "$repo" == /* ]] || die "$EX_USAGE" "repository path must be absolute: $repo"
  [[ -f "$repo/flake.nix" ]] || die "$EX_NOINPUT" "not a flake checkout: $repo"
  fleet_git -C "$repo" rev-parse --is-inside-work-tree >/dev/null 2>&1 ||
    die "$EX_DATAERR" "repository is not a Git checkout: $repo"
  printf '%s\n' "$repo"
}

# What that checkout is at, so a plan or a ceremony names the revision it
# acted on and whether the tree matched it. Same shape as apply's plan.
fleet_repository_state() { # repo
  local revision resolved dirty=false
  revision="$(fleet_git -C "$1" rev-parse --short=12 HEAD)"
  resolved="$(fleet_git -C "$1" rev-parse HEAD)"
  fleet_git -C "$1" diff --quiet --ignore-submodules HEAD -- || dirty=true
  jq -nc --arg revision "$revision" --arg resolvedRevision "$resolved" --argjson dirty "$dirty" \
    '{revision:$revision,resolvedRevision:$resolvedRevision,dirty:$dirty}'
}

# One line for the operator: the checkout, its revision, and whether the
# tree carries changes the revision does not name.
fleet_repository_describe() { # repo state
  jq -r --arg repo "$1" \
    '"\($repo) at \(.revision)" + (if .dirty then " (working tree has uncommitted changes)" else "" end)' <<<"$2"
}

# Which machines this command can reach. A portable Home Manager profile has no
# system closure to activate and no clan record; the local machine has
# `atyrode apply`, which does the same work without a network in the way. A
# nix-darwin machine cannot be built from a Linux operator device, and clan's
# own darwin path activates on the target without the guard, so it converges
# where it sits.
fleet_target_host() { # requested
  local requested="$1" host data activation
  host="$(resolve_host "$requested")"
  data="$(host_json "$host")"
  activation="$(jq -r '.activation' <<<"$data")"
  case "$activation" in
    nixos) ;;
    nixos-wsl) die "$EX_USAGE" "$host does not accept SSH logins; run atyrode apply $host from a local WSL terminal" ;;
    nix-darwin) die "$EX_USAGE" "$host is a nix-darwin machine; its closure builds only on macOS and clan's darwin deployment activates without reading service impact, so it converges with atyrode apply on the machine itself" ;;
    *) die "$EX_USAGE" "$host activates with $activation, which the fleet does not deploy; it converges with atyrode apply on the machine itself" ;;
  esac
  printf '%s' "$host"
}

# The CLI on the target that owns the guarded activation: the one inside the
# closure being deployed, because it knows the registry and the policy that
# closure was reviewed with. It is reached through the per-user profile the
# NixOS generation carries; only if that closure has no CLI does the target's
# installed one answer instead.
fleet_remote_cli() { # target closure user
  local candidate="$2/etc/profiles/per-user/$3/bin/atyrode"
  if fleet_ssh -o BatchMode=yes -o StrictHostKeyChecking=yes "$1" test -x "$(printf '%q' "$candidate")"; then
    printf '%s' "$candidate"
  else
    printf 'atyrode'
  fi
}

fleet_ssh() { tool_exec quiet ATYRODE_SSH ssh "$@"; }

cmd_fleet() {
  local action="${1:-}"
  case "$action" in
    plan | apply) shift ;;
    register-secrets)
      shift
      fleet_register_secrets "$@"
      return
      ;;
    ci-release-token)
      shift
      fleet_ci_release_token "$@"
      return
      ;;
    *) die "$EX_USAGE" "fleet expects plan, apply, register-secrets or ci-release-token" ;;
  esac

  local requested="" repo="" json=0 assume_yes=0
  local -a scopes=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --repo)
        shift
        repo="${1:-}"
        [[ -n "$repo" ]] || die "$EX_USAGE" "--repo expects a path"
        ;;
      --scope)
        shift
        [[ -n "${1:-}" ]] || die "$EX_USAGE" "--scope requires scope:service"
        validate_scope "$1"
        scopes+=("$1")
        ;;
      --json) json=1 ;;
      -y | --yes) assume_yes=1 ;;
      --*) die "$EX_USAGE" "unknown fleet $action option: $1" ;;
      *)
        [[ -z "$requested" ]] || die "$EX_USAGE" "fleet $action accepts at most one host"
        requested="$1"
        ;;
    esac
    shift || true
  done
  [[ "$action" == apply || ("$assume_yes" == 0 && "${#scopes[@]}" == 0) ]] ||
    die "$EX_USAGE" "--yes and --scope are valid only for fleet apply"
  [[ -n "$requested" ]] ||
    die "$EX_USAGE" "fleet $action names the machine to deploy; this machine converges with atyrode apply"

  local host clan target user source_state
  host="$(fleet_target_host "$requested")"
  [[ "$host" != "$(resolve_host "")" ]] ||
    die "$EX_USAGE" "$host is this machine; converge it with atyrode apply"
  user="$(jq -r '.username' <<<"$(host_json "$host")")"
  repo="$(fleet_repository "$repo")"
  source_state="$(fleet_repository_state "$repo")"
  clan="$(clan_program)"
  # Named before anything is evaluated: what goes to the machine is whatever
  # this checkout holds, and an operator with two checkouts open should read
  # which one, at which revision, before a plan or a build reads it.
  say "source: $(fleet_repository_describe "$repo" "$source_state")"

  # Where clan will reach the machine is the machine's own declaration, so a
  # deployment cannot be aimed somewhere the reviewed configuration does not
  # name.
  target="$(fleet_nix eval --raw \
    "$repo#nixosConfigurations.$host.config.clan.core.networking.targetHost" 2>/dev/null)" || target=""
  [[ -n "$target" ]] ||
    die "$EX_DATAERR" "$host declares no clan.core.networking.targetHost, so there is nowhere to deploy it"

  if [[ "$action" == plan ]]; then
    plan_steps "Check $host's vars are generated and readable" \
      "Reach $host over SSH" \
      "Evaluate what would be built"
  else
    plan_steps "Check $host's vars are generated and readable" \
      "Reach $host over SSH" \
      "Build $host's closure here" \
      "Copy the closure to $host" \
      "Preview what activating it does to $host's services" \
      "Place $host's secrets through clan" \
      "Activate the inspected closure on $host" \
      "Verify $host reports its registered identity"
  fi

  step_begin "Check $host's vars are generated and readable"
  step_why "an activation that cannot decrypt this machine's secrets half-converges it"
  if ! run_visible "$clan" vars check "$host" --flake "$repo"; then
    step_fail "clan reports $host's vars incomplete"
    die "$EX_SOFTWARE" "generate them on an operator device with: clan vars generate $host"
  fi
  step_ok

  step_begin "Reach $host over SSH"
  step_why "the deployment fails halfway if the machine is unreachable or its host key changed"
  if ! fleet_ssh_visible -o BatchMode=yes -o StrictHostKeyChecking=yes \
    -o ConnectTimeout=10 "$target" true; then
    step_fail "$target did not answer a strict-host-key SSH check"
    die "$EX_UNAVAILABLE" "make $target reachable, then run this again"
  fi
  step_ok "$target answered"

  if [[ "$action" == plan ]]; then
    local drv_path
    step_begin "Evaluate what would be built"
    step_why "a plan names the derivation an apply would realise"
    drv_path="$(fleet_nix_visible eval --raw \
      "$repo#nixosConfigurations.$host.config.system.build.toplevel.drvPath")" || {
      step_fail "$host does not evaluate"
      die "$EX_SOFTWARE" "fix the configuration before deploying it"
    }
    step_ok
    if [[ "$json" == 1 ]]; then
      jq -nc --arg host "$host" --arg repository "$repo" --arg targetHost "$target" \
        --arg drvPath "$drv_path" --argjson source "$source_state" \
        '{ok:true,action:"plan",host:$host,repository:$repository,source:"local",
          revision:$source.revision,resolvedRevision:$source.resolvedRevision,dirty:$source.dirty,
          targetHost:$targetHost,drvPath:$drvPath,hostKeyCheck:"strict",buildHost:"localhost",
          mutationBoundary:"read-only until fleet apply"}'
    else
      printf '\nNo changes were made. Run fleet apply to deploy this.\n' >&2
    fi
    return 0
  fi

  guard_production_mutation "fleet apply"

  local closure
  step_begin "Build $host's closure here"
  step_why "the target needs no toolchain, and what is analysed there is exactly what was built here"
  closure="$(fleet_nix_visible build --no-link --print-out-paths \
    "$repo#nixosConfigurations.$host.config.system.build.toplevel")" || closure=""
  [[ "$closure" == /nix/store/* ]] || {
    step_fail "$host did not build"
    die "$EX_SOFTWARE" "fix the configuration before deploying it"
  }
  step_ok "$closure"

  # Copying registers the closure's paths on the target without activating
  # anything; a copied closure nobody switches to is garbage the next clean
  # collects. Signatures are not checked because the operator account is a
  # trusted user of the target's daemon (fleet/hosts.nix), which is what lets
  # a closure built here be accepted there at all.
  step_begin "Copy the closure to $host"
  step_why "the target activates a closure it already holds, never one it has to fetch mid-switch"
  if ! NIX_SSHOPTS='-o BatchMode=yes -o StrictHostKeyChecking=yes' \
    fleet_nix_visible copy --to "ssh-ng://$target" --no-check-sigs "$closure"; then
    step_fail "the closure did not reach $host"
    die "$EX_UNAVAILABLE" "clear what nix reported above, then: atyrode fleet apply $host"
  fi
  step_ok

  local remote_cli preview report fingerprint
  local -a scope_args=()
  local scope
  for scope in "${scopes[@]+"${scopes[@]}"}"; do
    scope_args+=(--scope "$scope")
  done
  step_begin "Preview what activating it does to $host's services"
  step_why "the report is computed on $host against the generation running there, before anything is queued for a stop"
  remote_cli="$(fleet_remote_cli "$target" "$closure" "$user")"
  preview="$(fleet_ssh_visible -o BatchMode=yes -o StrictHostKeyChecking=yes "$target" -- \
    "$(render_argv "$remote_cli" apply "$host" --candidate "$closure" --preview-json "${scope_args[@]+"${scope_args[@]}"}")")" || {
    step_fail "$host produced no preview"
    die "$EX_UNAVAILABLE" "the target refused or failed to preview the closure; read its output above"
  }
  report="$(jq -ce '.disruption // empty' <<<"$preview")" || {
    step_fail "$host's preview carries no disruption report"
    die "$EX_UNAVAILABLE" "the atyrode on $host predates the disruption guard, so its activation cannot be shown safe; deploy a closure whose CLI carries the guard first, or converge $host on the machine itself"
  }
  disruption_render "$report"
  fingerprint="$(jq -r '.fingerprint' <<<"$report")"
  case "$(jq -r '.status' <<<"$report")" in
    safe) step_ok ;;
    *)
      step_fail "$host refuses this activation by default"
      die "$EX_UNAVAILABLE" "activating $closure on $host would disrupt what the report names; that is a deliberate operator maintenance on the machine itself, not a fleet apply"
      ;;
  esac
  if [[ "$assume_yes" == 0 ]]; then
    confirm "activate this closure on $target now?" || return 0
  fi

  step_begin "Place $host's secrets through clan"
  step_why "sops-nix decrypts $host's vars at activation with the key clan places"
  if ! run_visible "$clan" vars upload "$host" --flake "$repo"; then
    step_fail "clan could not place $host's secrets"
    die "$EX_SOFTWARE" "clear what clan reported above, then: atyrode fleet apply $host"
  fi
  step_ok

  # The fingerprint the operator just read is what the target is told to
  # expect: if its running generation moved, or the closure's effects are not
  # what was previewed, the target refuses rather than trusting this side.
  step_begin "Activate the inspected closure on $host"
  step_why "the target reads the closure again under its activation lock and switches only the report it was shown"
  if ! fleet_ssh_visible -o BatchMode=yes -o StrictHostKeyChecking=yes "$target" -- \
    "$(render_argv "$remote_cli" apply "$host" --candidate "$closure" --expected-disruption "$fingerprint" "${scope_args[@]+"${scope_args[@]}"}")"; then
    step_fail "the activation did not complete"
    die "$EX_SOFTWARE" "clear what $host reported above, then: atyrode fleet apply $host"
  fi
  step_ok

  step_begin "Verify $host reports its registered identity"
  step_why "the machine is asked who it is; this does not compare the running generation with the closure"
  if ! fleet_ssh_visible -o BatchMode=yes -o StrictHostKeyChecking=yes "$target" \
    atyrode doctor host --json |
    jq -e --arg host "$host" '.ok == true and .host == $host' >/dev/null; then
    step_fail "$host did not verify its own identity after activation"
    die "$EX_SOFTWARE" "the closure activated but $host does not report itself as $host"
  fi
  step_ok

  if [[ "$json" == 1 ]]; then
    jq -nc --arg host "$host" --arg repository "$repo" --arg targetHost "$target" --arg closure "$closure" \
      --argjson source "$source_state" --argjson disruption "$report" \
      '{ok:true,action:"apply",host:$host,repository:$repository,source:"local",
        revision:$source.revision,resolvedRevision:$source.resolvedRevision,dirty:$source.dirty,
        targetHost:$targetHost,closure:$closure,disruption:$disruption,verified:true}'
  fi
}

# --- osquery enrollment secrets on the Fleet server --------------------------
# Every endpoint enrolls with Fleet using a clan-generated secret: the shared
# fleet-osquery one and each CI host's own fleet-osquery-<host>, one per entry
# of fleet/ci-hosts.nix. Fleet accepts a host only once its secret is among the
# server's enroll secrets, and Fleet's API replaces that list whole, so this
# reads the list, adds what the checkout declares and writes the union back:
# nothing already registered (an old value kept during a rotation) is dropped.
# The token and the secrets travel only through mode-600 files in a mode-700
# directory in memory, and a response body is never shown, since one can echo
# a secret back.

# Agents author and test this; they never run it. It decrypts every enrollment
# secret and writes the server's list with an administrator token.
fleet_require_operator_terminal() { # verb
  local reason
  [[ -t 0 && -t 1 ]] ||
    die "$EX_USAGE" "$1 runs only in the operator's own terminal (stdin and stdout must be a terminal)"
  ! reason="$(agent_context_reason)" ||
    die "$EX_USAGE" "$1 refuses to run from an agent ($reason); the operator runs it"
}

fleet_register_secrets() {
  local repo="" token_file="$HOME/.local/state/fleet-handoff/gitops-token"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --repo)
        shift
        repo="${1:-}"
        [[ -n "$repo" ]] || die "$EX_USAGE" "--repo expects a path"
        ;;
      --token-file)
        shift
        token_file="${1:-}"
        [[ -n "$token_file" ]] || die "$EX_USAGE" "--token-file expects a path"
        ;;
      *) die "$EX_USAGE" "unknown fleet register-secrets option: $1" ;;
    esac
    shift
  done
  repo="$(fleet_repository "$repo")"
  guard_production_mutation "fleet register-secrets"
  fleet_require_operator_terminal "fleet register-secrets"
  [[ -f "$token_file" && -r "$token_file" ]] ||
    die "$EX_NOINPUT" "Fleet's API-only administrator token is not at $token_file; name it with --token-file PATH"
  [[ -z "$(find -L "$token_file" -maxdepth 0 -perm /077)" ]] ||
    die "$EX_DATAERR" "$token_file is readable by other accounts; chmod 600 it first"

  local clan fetch source_state ci_hosts reader_dir reader
  clan="$(clan_program)"
  fetch="$(optional_host_command ATYRODE_FETCH curl)" ||
    die "$EX_UNAVAILABLE" "curl is required to register enrollment secrets"
  source_state="$(fleet_repository_state "$repo")"
  say "source: $(fleet_repository_describe "$repo" "$source_state")"

  # What the checkout declares: the CI hosts from their inventory, and the
  # shared secret through any machine clan encrypted it to.
  ci_hosts="$(fleet_nix eval --json --file "$repo/fleet/ci-hosts.nix")" &&
    jq -e 'type == "array" and all(.[]; type == "string")' <<<"$ci_hosts" >/dev/null ||
    die "$EX_DATAERR" "$repo/fleet/ci-hosts.nix does not evaluate to a list of host names"
  reader_dir="$repo/vars/shared/fleet-osquery/enroll-secret/machines"
  reader="$(find "$reader_dir" -mindepth 1 -maxdepth 1 -printf '%f\n' 2>/dev/null | sort | head -n 1)"
  [[ -n "$reader" ]] ||
    die "$EX_NOINPUT" "the shared fleet-osquery secret is not generated in $repo (no $reader_dir)"
  local -a names=(fleet-osquery) machines=("$reader") outcome=()
  local host
  while IFS= read -r host; do
    names+=("fleet-osquery-$host")
    machines+=("$host")
  done < <(jq -r '.[]' <<<"$ci_hosts")

  local api="$fleet_url/api/v1/fleet/spec/enroll_secret" scratch token code query i readable=0 failed=0
  plan_steps "Read the declared enrollment secrets" \
    "Read Fleet's enroll secrets" \
    "Validate the merged list with Fleet" \
    "Write the merged list to Fleet" \
    "Read the list back"
  scratch="$(secure_temp_dir atyrode-fleet-secrets)"
  fleet_register_cleanup() { rm -rf -- "${scratch:-}"; }
  trap fleet_register_cleanup EXIT HUP INT TERM
  # secure_temp_dir's umask stays in its subshell; every file below holds a
  # secret, the token, or Fleet's list of them, so each is created mode 600.
  umask 077

  step_begin "Read the declared enrollment secrets"
  step_why "Fleet must hold every secret an endpoint of this checkout enrolls with"
  for i in "${!names[@]}"; do
    if "$clan" vars get "${machines[i]}" "${names[i]}/enroll-secret" --flake "$repo" >"$scratch/secret.$i" &&
      tr -d '\n' <"$scratch/secret.$i" | grep -Eqx '[0-9a-f]{64}'; then
      outcome[i]=read
      readable=$((readable + 1))
    else
      rm -f -- "$scratch/secret.$i"
      outcome[i]="fail (clan vars get ${machines[i]} ${names[i]}/enroll-secret gave no 64-hex secret)"
      failed=1
    fi
  done
  [[ "$readable" -gt 0 ]] || {
    step_fail "no secret could be read"
    die "$EX_NOINPUT" "generate the vars first (docs/secrets.md#osquery-enrollment); Fleet was not changed"
  }
  step_ok "$readable of ${#names[@]}"

  token="$(<"$token_file")"
  [[ -n "$token" && "$token" != *[[:space:]\"\\]* ]] ||
    die "$EX_DATAERR" "$token_file does not hold a single-line API token"
  printf 'header = "Authorization: Bearer %s"\n' "$token" >"$scratch/curl.cfg"
  token=""

  step_begin "Read Fleet's enroll secrets"
  step_why "Fleet replaces the whole list on a write, so the current one must be known first"
  if ! "$fetch" -fsS --max-time 60 --config "$scratch/curl.cfg" -o "$scratch/current.json" "$api" ||
    ! jq -e '.spec.secrets | type == "array" and length > 0' "$scratch/current.json" >/dev/null 2>&1; then
    step_fail "the list is unreadable or empty"
    die "$EX_UNAVAILABLE" "check the token and $fleet_url/healthz; Fleet was not changed"
  fi
  step_ok "$(jq '.spec.secrets | length' "$scratch/current.json") registered"

  local -a files=()
  for i in "${!names[@]}"; do
    [[ "${outcome[i]}" == read ]] || continue
    files+=("$scratch/secret.$i")
    if jq -e --rawfile s "$scratch/secret.$i" 'any(.spec.secrets[]; .secret == ($s | rtrimstr("\n")))' \
      "$scratch/current.json" >/dev/null; then
      outcome[i]="ok (already registered)"
    fi
  done
  jq -Rn '[inputs | select(length > 0)]' "${files[@]}" >"$scratch/new.json"
  jq -c --slurpfile new "$scratch/new.json" \
    '{spec: {secrets: ((.spec.secrets | map({secret})) + ($new[0] | map({secret: .})) | unique_by(.secret))}}' \
    "$scratch/current.json" >"$scratch/merged.json"

  if [[ "$(jq '.spec.secrets | length' "$scratch/merged.json")" == "$(jq '.spec.secrets | length' "$scratch/current.json")" ]]; then
    step_begin "Validate the merged list with Fleet"
    step_skip "every readable secret is already registered"
    step_begin "Write the merged list to Fleet"
    step_skip "nothing to add"
  else
    for query in '?dry_run=true' ''; do
      if [[ -n "$query" ]]; then
        step_begin "Validate the merged list with Fleet"
        step_why "Fleet checks the list, including that no secret belongs to a team, before anything is saved"
      else
        step_begin "Write the merged list to Fleet"
        step_why "the endpoints that hold the new secrets are accepted at their next enrollment attempt"
      fi
      code="$("$fetch" -sS --max-time 60 --config "$scratch/curl.cfg" -o /dev/null -w '%{http_code}' \
        -X POST -H 'content-type: application/json' --data-binary "@$scratch/merged.json" "$api$query")" ||
        code="no answer"
      [[ "$code" == 200 ]] || {
        step_fail "Fleet answered HTTP $code"
        die "$EX_UNAVAILABLE" "Fleet refused the merged list; nothing more was sent"
      }
      step_ok
    done
  fi

  step_begin "Read the list back"
  step_why "a secret counts as registered only once Fleet lists it"
  "$fetch" -fsS --max-time 60 --config "$scratch/curl.cfg" -o "$scratch/after.json" "$api" &&
    jq -e '.spec.secrets | type == "array"' "$scratch/after.json" >/dev/null 2>&1 || {
    step_fail "the list is unreadable"
    die "$EX_UNAVAILABLE" "the write was sent but could not be confirmed; run this again to check"
  }
  for i in "${!names[@]}"; do
    [[ "${outcome[i]}" != fail* ]] || continue
    if jq -e --rawfile s "$scratch/secret.$i" 'any(.spec.secrets[]; .secret == ($s | rtrimstr("\n")))' \
      "$scratch/after.json" >/dev/null; then
      [[ "${outcome[i]}" != read ]] || outcome[i]=ok
    else
      outcome[i]="fail (not listed by Fleet after the write)"
      failed=1
    fi
  done
  step_ok "$(jq '.spec.secrets | length' "$scratch/after.json") registered"

  for i in "${!names[@]}"; do
    printf '%s: %s\n' "${names[i]}" "${outcome[i]}"
  done
  fleet_register_cleanup
  trap - EXIT HUP INT TERM
  [[ "$failed" == 0 ]] ||
    die "$EX_SOFTWARE" "a declared secret is not registered; clear the cause named above and run this again"
  say "Endpoints holding these secrets enroll at their next attempt; check with fleetctl get hosts."
}

# --- the release-first signal token ------------------------------------------
# A CI host that fleet/ci-release-first.nix names with signalToken reads
# release qualification runs through its own fine-grained token (Actions: read on
# the one repository, nothing else; docs/hosts.md, "CI host release-first
# runners"). Only the operator can mint it at GitHub; this reads it with echo off
# and hands it to `clan vars set` on stdin, so it is in no argument, environment
# variable, file or output of this command. Agents author and test this; they
# never run it.
ci_release_token_generator=myparcelle-ci-release-signal-token
ci_release_token_file=token
# A fine-grained personal access token: the prefix and 82 characters.
ci_release_token_shape='^github_pat_[A-Za-z0-9_]{82}$'

# Clan stages plaintext in /dev/shm before encryption, but can fall back to
# the system temp directory if it cannot create its file there. Prove actual
# staging with a non-secret write, not just the directory's permission bits.
fleet_clan_staging_ready() {
  local dir=$1 fs probe status=0
  [[ -d "$dir" && -w "$dir" && -x "$dir" ]] || return 1
  fs=$(LC_ALL=C stat -f -c %T -- "$dir") || return 1
  [[ "$fs" == tmpfs ]] || return 1
  probe=$(mktemp -- "$dir/.atyrode-clan.XXXXXXXX") || return 1
  printf '%128s' '' >"$probe" || status=1
  rm -f -- "$probe" || return 1
  return "$status"
}

fleet_ci_release_token() {
  local repo="" host="" hosts entered
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --repo)
        shift
        repo="${1:-}"
        [[ -n "$repo" ]] || die "$EX_USAGE" "--repo expects a path"
        ;;
      --host)
        shift
        host="${1:-}"
        [[ -n "$host" ]] || die "$EX_USAGE" "--host expects a CI host name"
        ;;
      *) die "$EX_USAGE" "unknown fleet ci-release-token option: $1" ;;
    esac
    shift
  done
  repo="$(fleet_repository "$repo")"
  guard_production_mutation "fleet ci-release-token"
  fleet_require_operator_terminal "fleet ci-release-token"

  # The checkout must be the one that declares this var: a different checkout
  # would commit the encrypted token where no host reads it.
  [[ -f "$repo/fleet/ci-release-first.nix" && -f "$repo/modules/nixos/myparcelle-ci-release-signal.nix" ]] ||
    die "$EX_DATAERR" "$repo does not declare the release-first signal token (no fleet/ci-release-first.nix); name the checkout that does with --repo PATH"
  hosts="$(fleet_nix eval --json --file "$repo/fleet/ci-release-first.nix" \
    --apply 'inventory: builtins.filter (name: inventory.${name}.signalToken or false) (builtins.attrNames inventory)')" &&
    jq -e 'type == "array" and length > 0 and all(.[]; type == "string")' <<<"$hosts" >/dev/null ||
    die "$EX_DATAERR" "$repo/fleet/ci-release-first.nix names no host with signalToken"
  if [[ -z "$host" ]]; then
    [[ "$(jq 'length' <<<"$hosts")" == 1 ]] ||
      die "$EX_USAGE" "several hosts declare the token ($(jq -r 'join(", ")' <<<"$hosts")); choose one with --host"
    host="$(jq -r '.[0]' <<<"$hosts")"
  else
    jq -e --arg host "$host" 'index($host) != null' <<<"$hosts" >/dev/null ||
      die "$EX_USAGE" "$host does not declare the token in $repo/fleet/ci-release-first.nix"
  fi
  # A missing clan refuses here, in this shell, before anything is asked.
  clan_program >/dev/null
  local -a clan_write
  mapfile -t clan_write < <(clan_write_command "$repo")
  [[ ${#clan_write[@]} -gt 0 ]] || die "$EX_UNAVAILABLE" "clan is not available to write $ci_release_token_generator"
  local staging_error="clan needs a writable tmpfs at /dev/shm; run this command on dev-01 with working shared memory"
  fleet_clan_staging_ready /dev/shm || die "$EX_UNAVAILABLE" "$staging_error"
  say "source: $(fleet_repository_describe "$repo" "$(fleet_repository_state "$repo")")"
  say "destination: $host $ci_release_token_generator/$ci_release_token_file"

  # No token is read until every refusal above has passed.
  # A local can inherit the caller's export flag. Keep the paste private
  # even if the invoking shell exported `entered`, allexport or xtrace.
  set +ax
  export -n entered
  printf 'Paste the fine-grained token for %s (Actions: read, tyrode-dev/myParcelle only); input is hidden: ' "$host"
  IFS= read -r -s entered || {
    printf '\n'
    die "$EX_NOINPUT" "no token was entered; nothing was stored"
  }
  printf '\n'
  [[ "$entered" =~ $ci_release_token_shape ]] || {
    entered=""
    die "$EX_DATAERR" "that is not a fine-grained GitHub token (github_pat_ and 82 letters, digits or underscores); nothing was stored"
  }
  # The operator may have spent time at the prompt. Recheck before handoff.
  if ! fleet_clan_staging_ready /dev/shm; then
    entered=""
    die "$EX_UNAVAILABLE" "$staging_error"
  fi
  # Builtin printf into a pipe: the token is in no argument or environment.
  printf '%s' "$entered" | "${clan_write[@]}" vars set "$host" "$ci_release_token_generator/$ci_release_token_file" --flake "$repo" ||
    {
      entered=""
      die "$EX_SOFTWARE" "clan did not store the token; nothing was changed in $repo"
    }
  entered=""
  say "stored $ci_release_token_generator/$ci_release_token_file for $host; review the commit clan made in $repo and push it. The token reaches $host at its next apply."
}
