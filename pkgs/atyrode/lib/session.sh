# shellcheck shell=bash

cmd_session() {
  local repo=. expected_origin='' name='' arg
  while (($#)); do
    case "$1" in
      -h | --help)
        printf '%s\n' 'Usage: atyrode session NAME --origin URL [--repo PATH] [-- OMP_ARGS...]'
        return 0
        ;;
      --repo | --origin)
        [[ -n "${2:-}" ]] || die "$EX_USAGE" "session: $1 requires a value"
        if [[ "$1" == --repo ]]; then repo="$2"; else expected_origin="$2"; fi
        shift 2
        ;;
      --)
        shift
        break
        ;;
      -*) die "$EX_USAGE" "session: unknown option $1 (put OMP arguments after --)" ;;
      *)
        [[ -z "$name" ]] || die "$EX_USAGE" 'session: specify one checkout name (put OMP arguments after --)'
        name="$1"
        shift
        ;;
    esac
  done
  [[ -n "$name" && -n "$expected_origin" ]] || die "$EX_USAGE" 'session: NAME and --origin URL are required (see atyrode session --help)'
  for arg in "$@"; do
    case "$arg" in
      --) break ;;
      --cwd | --cwd=*) die "$EX_USAGE" 'session: OMP --cwd would override the fresh checkout' ;;
    esac
  done

  command -v ovnfs >/dev/null || die "$EX_UNAVAILABLE" 'session: ovnfs is not installed or not on PATH'
  local omp_bin rc=0 stopped=''
  omp_bin="$(command -v omp)" || die "$EX_UNAVAILABLE" 'session: omp is not installed or not on PATH'
  local root origin remote_head head_ref branch checkout
  root="$(git -C "$repo" rev-parse --show-toplevel 2>/dev/null)" || die "$EX_NOINPUT" "session: not a Git worktree: $repo"
  cd -- "$root"
  origin="$(git remote get-url origin 2>/dev/null)" || die "$EX_NOINPUT" 'session: the repository has no origin fetch URL'
  [[ "$origin" == "$expected_origin" ]] || die "$EX_DATAERR" 'session: the origin fetch URL does not match --origin'

  local fetch_step='Fetch the upstream default branch' checkout_step='Create an isolated checkout'
  plan_steps "$fetch_step" "$checkout_step"
  step_begin "$fetch_step"
  if ! remote_head="$(run_visible git ls-remote --symref --exit-code origin HEAD)"; then
    step_fail 'could not query the default branch on origin'
    step_abandon_plan
    return "$EX_UNAVAILABLE"
  fi
  IFS=$'\t' read -r head_ref _ <<<"$remote_head"
  if [[ "$head_ref" != 'ref: refs/heads/'* ]]; then
    step_fail 'origin HEAD does not identify a default branch'
    step_abandon_plan
    return "$EX_DATAERR"
  fi
  branch="${head_ref#ref: refs/heads/}"
  # Override a narrow or custom fetch mapping; only update the tracking ref,
  # never local branches or submodules in the source repository.
  if ! run_visible git fetch --no-tags --no-recurse-submodules --refmap= origin \
    "refs/heads/$branch:refs/remotes/origin/$branch"; then
    step_fail "could not fetch origin/$branch"
    step_abandon_plan
    return "$EX_UNAVAILABLE"
  fi
  step_ok "origin/$branch"

  step_begin "$checkout_step"
  if ! checkout="$(run_visible ovnfs new --rev "origin/$branch" --name "$name")"; then
    step_fail "ovnfs could not create checkout $name"
    return "$EX_UNAVAILABLE"
  fi
  step_ok "$checkout"
  cd -- "$checkout"
  # OMP arguments can include prompts or API keys; announce only the handoff.
  say "Starting OMP in $checkout"
  # A trap keeps this shell alive past a stop signal until OMP returns (bash
  # runs it only then), so it can say where the checkout is.
  trap 'stopped=1' HUP INT TERM
  # Restore the caller's pre-wrapper PATH so OMP does not inherit gitMinimal
  # ahead of the user's git.
  if [[ -n "${ATYRODE_ORIG_PATH:-}" ]]; then
    env PATH="$ATYRODE_ORIG_PATH" "$omp_bin" "$@" || rc=$?
  else
    "$omp_bin" "$@" || rc=$?
  fi
  trap - HUP INT TERM
  # Leave the checkout before inspecting or removing it so this shell does not
  # show up as a busy process holding cwd inside the mount.
  cd -- "$root" 2>/dev/null || cd -- /
  # Only OMP ending by itself removes anything. Status 0 says so: a process a
  # signal killed cannot report it, and OMP's own handlers for a stop signal
  # report 128 plus its number. A terminal closed or a sleeping tab may leave
  # work to come back to.
  if ((rc == 0)) && [[ -z "$stopped" ]]; then
    ovnfs_cleanup_checkout_on_exit "$checkout" || true
  else
    # The terminal may be gone.
    say "Kept checkout $name: OMP did not end normally. Go back with: cd $(printf '%q' "$checkout") && omp --continue" || true
  fi
  return "$rc"
}
