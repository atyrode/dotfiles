#!@bash@
# shellcheck shell=bash
# git for omp's agents. The operator's own checkout, $HOME/myParcelle, is not
# an agent's to change: a command that mutates it is refused with one line, and
# agents work in worktrees (`git worktree add ~/myParcelle-wt/<name>`). Everywhere,
# a command that skips the hooks is refused too, as is overriding or rewriting
# core.hooksPath. Everything else, including every read-only command,
# runs the real git unchanged. Like the gh shim this is a guard against accidents
# on the agent's PATH, not a sandbox. Whatever reaches this file is an agent's
# call, so it commits under the agents' identity.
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
# the two other variables, and what it starts without them touches only its isolation checkouts and overrides no hook.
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

# Git config names are case-insensitive.
is_hooks_path() {
  [[ ${1,,} == core.hookspath ]]
}
refuse_override() {
  refuse 'overriding core.hooksPath is not allowed; fix what the hook refuses.'
}

# Preserve global options in the repository probe so Git resolves exactly the checkout named by the command.
prefix=()
sub=
rest=()
override=false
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
        value=${args[i + 1]}
        prefix+=("$value")
        ((i++))
        if [[ $arg == -c ]] && is_hooks_path "${value%%=*}"; then
          override=true
        elif [[ $arg == --config-env ]] && is_hooks_path "${value%=*}"; then
          override=true
        fi
      fi
      ;;
    --config-env=*)
      prefix+=("$arg")
      value=${arg#*=}
      if is_hooks_path "${value%=*}"; then override=true; fi
      ;;
    --bare | --git-dir=* | --work-tree=* | --namespace=* | -C?* | -c?*) prefix+=("$arg") ;;
    -*) ;;
    *) sub=$arg ;;
  esac
done
[[ -z $sub ]] && exec "$real" "$@"

# Inspect ordinary Git aliases too (the fleet installs `ci = commit`). Run the original
# invocation after inspection so Git still owns option parsing and alias execution.
case $sub in
  commit | reset | checkout | switch | stash | add | rm | mv | restore | clean | rebase | merge | pull | push | apply | cherry-pick | revert | am | worktree | status | log | diff | show | rev-parse | branch | bisect | sparse-checkout | submodule | config | clone) ;;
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

# A `-c` or `--config-env` override lasts one command, so it skips a gate only where that command's hooks guard a
# commit or a push: pre-commit, prepare-commit-msg, commit-msg, pre-merge-commit, pre-rebase, the applypatch hooks and
# pre-push. Elsewhere (fetch, checkout, worktree) switching the hooks off keeps a repository's own code from running.
if [[ $override == true ]]; then
  case $sub in
    commit | push | merge | pull | rebase | am | cherry-pick | revert | subtree) refuse_override ;;
  esac
fi

# The same override written into a repository: `clone -c` sets it in the new one.
if [[ $sub == clone ]]; then
  for ((k = 0; k < ${#rest[@]}; k++)); do
    arg=${rest[k]}
    value=
    case $arg in
      --) break ;;
      --co*=*) [[ --config == "${arg%%=*}"* ]] && value=${arg#*=} ;;
      --co*) [[ --config == "$arg"* ]] && value=${rest[k + 1]-} ;;
      --*) ;;
      # Short options bundle: -o, -b, -u and -j take what follows them, so a c after one of those is not -c.
      -*) [[ $arg =~ ^-[^obujc]*c(.*)$ ]] && value=${BASH_REMATCH[1]:-${rest[k + 1]-}} ;;
    esac
    if is_hooks_path "${value%%=*}"; then refuse_override; fi
  done
fi

# Test suites write core.hooksPath into repositories they made and throw away. A write is let through only there: the
# written files lie below the temporary directory, the repository's configuration included, and none of its remotes is
# reached over the network. A --global or --system write never qualifies, nor does a relative --file.
in_throwaway_repository() {
  local k arg common remotes url path root below
  local -a written=()
  [[ -z ${GIT_CONFIG:-} ]] || written+=("$GIT_CONFIG")
  for ((k = 0; k < ${#rest[@]}; k++)); do
    arg=${rest[k]}
    case $arg in
      --) break ;;
      --gl* | --sy*) return 1 ;;
      --fil*=*) written+=("${arg#*=}") ;;
      --fil*) written+=("${rest[++k]-}") ;;
      --*) ;;
      -f?*) written+=("${arg#-f}") ;;
      -*f) written+=("${rest[++k]-}") ;;
    esac
  done
  for path in "${written[@]}"; do
    [[ $path == /* ]] || return 1
  done
  common=$("$real" "${prefix[@]}" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  for path in "${written[@]}" "$common/config"; do
    path=$(@readlink@ -f "$path") || return 1
    below=false
    for root in "${TMPDIR:-/tmp}" /tmp; do
      root=$(@readlink@ -f "$root") && [[ $path == "$root"/* ]] && below=true
    done
    [[ $below == true ]] || return 1
  done
  # `remote -v` shows the addresses git would use, after any url.*.insteadOf.
  remotes=$("$real" "${prefix[@]}" remote -v 2>/dev/null) || return 1
  while IFS=$'\t' read -r _ url; do
    url=${url% (*}
    case $url in
      file://*) ;;
      *://* | *::*) return 1 ;;
      # host:path, unless a slash comes first.
      *) [[ ! $url =~ ^[^/]+: ]] || return 1 ;;
    esac
  done <<<"$remotes"
}

# Writing, unsetting or renaming it through `git config`, in the old flag form or the subcommand form.
if [[ $sub == config ]]; then
  action=
  names=()
  literal=false
  for ((k = 0; k < ${#rest[@]}; k++)); do
    arg=${rest[k]}
    if [[ $literal == true ]]; then
      names+=("$arg")
      continue
    fi
    case $arg in
      --) literal=true ;;
      --get | --get-all | --get-regexp | --get-urlmatch | --get-color | --get-colorbool | --list | -l) action='read' ;;
      --*)
        # git accepts any unambiguous prefix of a long option.
        if [[ --add == "$arg"* || --replace-all == "$arg"* || --unset == "$arg"* || --unset-all == "$arg"* ]]; then
          action='write'
        elif [[ --remove-section == "$arg"* || --rename-section == "$arg"* ]]; then
          action=section
        elif [[ --file == "$arg"* || --blob == "$arg"* || --type == "$arg"* || --default == "$arg"* || --comment == "$arg"* || --value == "$arg"* || --url == "$arg"* ]]; then
          ((k++))
        fi
        ;;
      -*) [[ $arg =~ ^-[a-eg-su-z]*[ft]$ ]] && ((k++)) ;;
      *) names+=("$arg") ;;
    esac
  done
  if [[ -z $action ]]; then
    case ${names[0]-} in
      get | list | edit) action='read' ;;
      set | unset)
        action='write'
        names=("${names[@]:1}")
        ;;
      rename-section | remove-section)
        action=section
        names=("${names[@]:1}")
        ;;
      *) ((${#names[@]} > 1)) && action='write' ;;
    esac
  fi
  touches=false
  if [[ $action == write ]] && is_hooks_path "${names[0]-}"; then
    touches=true
  fi
  # Dropping [core], or renaming a section to or from it, moves its hooksPath.
  if [[ $action == section ]]; then
    for arg in "${names[@]}"; do
      [[ ${arg,,} != core ]] || touches=true
    done
  fi
  if [[ $touches == true ]] && ! in_throwaway_repository; then
    refuse_override
  fi
fi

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
