#!@bash@
# shellcheck shell=bash
# git for omp's agent shells. The operator's own checkout, $HOME/myParcelle, is not
# an agent's to change: a command that mutates it is refused with one line, and
# agents work in worktrees (`git worktree add ~/myParcelle-wt/<name>`). Everywhere,
# a commit or push that skips the hooks is refused too. Everything else, including
# every read-only command, runs the real git unchanged. Like the gh shim this is a
# guard against accidents on the agent's PATH, not a sandbox.
set -u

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
# Only an agent shell is guarded: omp's bash tool sets one of these.
if [[ -z ${OMP_BASH_SESSION:-}${OMPCODE:-} ]]; then
  exec "$real" "$@"
fi

refuse() {
  printf '%s\n' "git guard: $1" >&2
  exit 1
}

# The subcommand and the directories the call is about, past git's global options.
dirs=()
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
    -C)
      dirs+=("${args[i + 1]:-.}")
      ((i++))
      ;;
    -C?*) dirs+=("${arg#-C}") ;;
    -c | --exec-path | --namespace | --super-prefix | --config-env | --git-dir | --work-tree) ((i++)) ;;
    -*) ;;
    *) sub=$arg ;;
  esac
done
[[ -z $sub ]] && exec "$real" "$@"

# Skipping the hooks: the long flag on commit and push, and on commit its short form too
# (bundled as in -an or -nm; `push -n` is a dry run and stays allowed).
if [[ $sub == commit || $sub == push ]]; then
  skips=false
  for ((k = 0; k < ${#rest[@]}; k++)); do
    arg=${rest[k]}
    [[ $arg == -- ]] && break
    # An option that takes its value as the next word: that word is a value, whatever it looks like.
    if [[ $arg =~ ^-[mFCct]$ || $arg =~ ^--(message|file|author|date|reuse-message|reedit-message|template|cleanup|trailer|fixup|squash|pathspec-from-file)$ ]]; then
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
        [[ $letter == [mFCctu] ]] && break
        [[ $letter == n ]] && skips=true
      done
    fi
  done
  if [[ $skips == true ]]; then
    refuse "git $sub without its hooks is not allowed; fix what the hook refuses."
  fi
fi

# Mutating commands in the operator's checkout.
mutating=false
case $sub in
  commit | reset | checkout | switch | add | rm | mv | restore | clean | rebase | merge | pull | push | apply | cherry-pick | revert | am) mutating=true ;;
  stash) [[ ${rest[0]:-} != list && ${rest[0]:-} != show ]] && mutating=true ;;
  worktree) [[ ${rest[0]:-} == remove || ${rest[0]:-} == prune || ${rest[0]:-} == move ]] && mutating=true ;;
esac
if [[ $mutating == true ]]; then
  chain=()
  for dir in "${dirs[@]}"; do chain+=(-C "$dir"); done
  top=$("$real" "${chain[@]}" rev-parse --show-toplevel 2>/dev/null) || top=
  protected=$(@readlink@ -f "$HOME/myParcelle" 2>/dev/null) || protected=
  if [[ -n $top && -n $protected && $(@readlink@ -f "$top") == "$protected" ]]; then
    refuse "git $sub is not allowed in $protected, the operator's checkout. Work in a worktree: git worktree add ~/myParcelle-wt/<name> -b <branch> origin/main"
  fi
fi
exec "$real" "$@"
