#!@bash@
# shellcheck shell=bash
# git for omp's agents. The operator's own checkout, $HOME/myParcelle, is not
# an agent's to change: a command that mutates it is refused with one line, and
# agents work in worktrees (`git worktree add ~/myParcelle-wt/<name>`). Everywhere,
# a command that skips the hooks with --no-verify (or commit -n) is refused too.
# Everything else, including every read-only command, runs the real git unchanged.
# Like the gh shim this is a guard against accidents on the agent's PATH, not a
# sandbox. Whatever reaches this file is an agent's call, so it commits under the
# agents' identity.
set -u
# shellcheck source=/dev/null
. @identity@

real=
while IFS= read -r candidate; do
  if [[ -x $candidate && ! $candidate -ef $0 && $candidate != */libexec/omp-configured/agent-path/git ]]; then
    real=$candidate
    break
  fi
done < <(type -aP git)
if [[ -z $real ]]; then
  printf '%s\n' 'git: no git on PATH besides the agent launcher.' >&2
  exit 127
fi
# Only an agent's call is guarded. omp's bash tool and an eval cell's sh() set OMP_BASH_SESSION or OMPCODE; what a
# cell's own code starts has neither, only its kernel's variables (PI_TOUCH_ID in both kernels, and the Python
# kernel's own). omp's own process sets none of these.
agent=${OMP_BASH_SESSION:-}${OMPCODE:-}${PI_TOUCH_ID:-}${PI_SESSION_FILE:-}${PI_ARTIFACTS_DIR:-}${PI_TOOL_BRIDGE_URL:-}
# A JavaScript cell can also start a process with nothing but the interactive omp's claim on its terminal, which
# omp's own git calls carry too. Those (task isolation, patches, pushes) stay unguarded: omp's version control sets
# the two other variables, and what it starts without them touches only its isolation checkouts.
if [[ -z $agent && -n ${PI_TERMINAL_OWNER_PID:-} && ! (${GIT_OPTIONAL_LOCKS:-} == 0 && ${SSH_ASKPASS:-} == false) ]]; then
  agent=1
fi
if [[ -z $agent ]]; then
  exec "$real" "$@"
fi

refuse() {
  printf '%s\n' "git guard: $1" >&2
  exit 1
}

# Preserve global options in the repository probe so Git resolves exactly the checkout named by the command.
prefix=()
sub=
rest=()
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  arg=${args[i]}
  if [[ -n $sub ]]; then
    rest+=("$arg")
    continue
  fi
  case $arg in
    -C | -c | --namespace | --super-prefix | --config-env | --git-dir | --work-tree)
      prefix+=("$arg")
      if ((i + 1 < ${#args[@]})); then
        prefix+=("${args[i + 1]}")
        ((i++))
      fi
      ;;
    --bare | --git-dir=* | --work-tree=* | --namespace=* | --config-env=* | -C?* | -c?*) prefix+=("$arg") ;;
    -*) ;;
    *) sub=$arg ;;
  esac
done
[[ -z $sub ]] && exec "$real" "$@"

# Inspect ordinary Git aliases too (the fleet installs `ci = commit`). Run the original
# invocation after inspection so Git still owns option parsing and alias execution.
case $sub in
  commit | reset | checkout | switch | stash | add | rm | mv | restore | clean | rebase | merge | pull | push | apply | cherry-pick | revert | am | worktree | status | log | diff | show | rev-parse | branch | bisect | sparse-checkout | submodule) ;;
  *)
    alias_text=$("$real" "${prefix[@]}" config --get "alias.$sub" 2>/dev/null) || alias_text=
    if [[ -n $alias_text && $alias_text != '!'* ]]; then
      read -r -a expanded <<<"$alias_text"
      if [[ -n ${expanded[0]:-} && ${expanded[0]} != -* ]]; then
        sub=${expanded[0]}
        rest=("${expanded[@]:1}" "${rest[@]}")
      fi
    fi
    ;;
esac

# Skipping the hooks: the long flag wherever git has it, and on commit its short form too
# (bundled as in -an or -nm; `push -n` is a dry run and `merge -n` hides the diffstat).
case $sub in
  commit | push | merge | pull | rebase | am)
    skips=false
    for ((k = 0; k < ${#rest[@]}; k++)); do
      arg=${rest[k]}
      [[ $arg == -- ]] && break
      # A commit option that takes its value as the next word: that word is a value, whatever it looks like.
      if [[ $sub == commit ]] && [[ $arg =~ ^-[mFCct]$ || $arg =~ ^--(message|file|author|date|reuse-message|reedit-message|template|cleanup|trailer|fixup|squash|pathspec-from-file)$ ]]; then
        ((k++))
        continue
      fi
      # git accepts any unambiguous prefix of a long option.
      [[ $arg == --no-v* && --no-verify == "$arg"* ]] && skips=true
      if [[ $sub == commit && $arg =~ ^-[A-Za-z]+$ ]]; then
        letters=${arg#-}
        for ((j = 0; j < ${#letters}; j++)); do
          letter=${letters:j:1}
          # A letter that takes a value ends the bundle: what follows is the value, not more flags.
          [[ $letter == [mFCctuS] ]] && break
          [[ $letter == n ]] && skips=true
        done
      fi
    done
    if [[ $skips == true ]]; then
      refuse "git $sub without its hooks is not allowed; fix what the hook refuses."
    fi
    ;;
esac

# Mutating commands in the operator's checkout.
mutating=false
case $sub in
  commit | reset | checkout | switch | add | rm | mv | restore | clean | rebase | merge | pull | push | apply | cherry-pick | revert | am) mutating=true ;;
  stash) [[ ${rest[0]:-} != list && ${rest[0]:-} != show ]] && mutating=true ;;
  bisect) case ${rest[0]:-} in log | visualize | view | terms | -h | --help) ;; *) mutating=true ;; esac ;;
  sparse-checkout) case ${rest[0]:-} in list | check-rules | -h | --help) ;; *) mutating=true ;; esac ;;
  submodule)
    for arg in "${rest[@]}"; do
      case "$arg" in
        -q | --quiet) continue ;;
        status | summary | -h | --help) break ;;
        *)
          mutating=true
          break
          ;;
      esac
    done
    ;;
  branch)
    for arg in "${rest[@]}"; do
      [[ $arg == -- ]] && break
      if [[ $arg == --mo* && --move == "$arg"* ]]; then
        mutating=true
      elif [[ $arg =~ ^-[a-zA-Z] ]]; then
        letters=${arg#-}
        for ((j = 0; j < ${#letters}; j++)); do
          letter=${letters:j:1}
          [[ $letter == [ut] ]] && break
          if [[ $letter == [mM] ]]; then
            mutating=true
            break
          fi
        done
      fi
      [[ $mutating == true ]] && break
    done
    ;;
  worktree) [[ ${rest[0]:-} == remove || ${rest[0]:-} == prune || ${rest[0]:-} == move ]] && mutating=true ;;
esac
if [[ $mutating == true ]]; then
  mapfile -t roots < <("$real" "${prefix[@]}" rev-parse --absolute-git-dir --show-toplevel 2>/dev/null)
  gitdir=${roots[0]:-}
  top=${roots[1]:-}
  protected=$(@readlink@ -f "$HOME/myParcelle" 2>/dev/null) || protected=
  if [[ -n $protected ]] && { [[ -n $top && $(@readlink@ -f "$top") == "$protected" ]] || [[ -n $gitdir && $(@readlink@ -f "$gitdir") == "$protected/.git" ]]; }; then
    refuse "git $sub is not allowed in $protected, the operator's checkout. Work in a worktree: git worktree add ~/myParcelle-wt/<name> -b <branch> origin/main"
  fi
fi
exec "$real" "$@"
