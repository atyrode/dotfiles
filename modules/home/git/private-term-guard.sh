# shellcheck shell=bash
# Refuses text that names anything on the operator's local deny-list of private
# terms. Run by the global pre-commit and pre-push hooks (modules/home/git),
# so it holds in every repository on the machine. Nix wraps this body into
# private-term-guard.nix, which adds the shebang, strict mode and PATH.
#
#   private-term-guard commit        scan the staged changes
#   private-term-guard push          scan the commits a push introduces; the
#                                    pre-push ref list arrives on stdin
#
# The deny-list is a file outside every repository, one term per line, `#`
# comments and blank lines ignored, matched as case-insensitive fixed strings:
#   ${ATYRODE_PRIVATE_TERMS_FILE:-${XDG_CONFIG_HOME:-$HOME/.config}/atyrode/private-terms.txt}
# An absent file means the check is not set up on this machine and passes. A
# file that exists but is group- or world-accessible, or cannot be read, is
# refused: a deny-list that others can read is itself a disclosure.
#
# The terms are only ever read by grep through a file descriptor: they are not
# put in any argument list or in the environment, where `ps` would show them,
# and the findings name a location, never the term or the line it was in.

mode=${1:-}
case "$mode" in
  commit | push) ;;
  *)
    printf >&2 'usage: private-term-guard commit|push\n'
    exit 2
    ;;
esac

terms=${ATYRODE_PRIVATE_TERMS_FILE:-${XDG_CONFIG_HOME:-$HOME/.config}/atyrode/private-terms.txt}

if [[ ! -e "$terms" && ! -L "$terms" ]]; then
  exit 0
fi

refuse() {
  printf >&2 'private-term check refused: %s\n' "$1"
  exit 1
}

[[ -f "$terms" ]] || refuse "the private-terms file at $terms is not a regular file"
perms=$(stat -L -c %a -- "$terms") || refuse "the private-terms file at $terms cannot be inspected"
if ((8#$perms & 8#077)); then
  refuse "the private-terms file must be mode 600 (it is $perms): chmod 600 $terms"
fi
[[ -r "$terms" ]] || refuse "the private-terms file at $terms is not readable"

# The effective terms. A blank line must never reach grep -f, where it would
# match every line.
patterns() {
  tr -d '\r' <"$terms" | grep -v -e '^[[:space:]]*#' -e '^[[:space:]]*$' || true
}

if [[ $(patterns | wc -l) -eq 0 ]]; then
  exit 0
fi

# Case-insensitive fixed-string matching of stdin against the deny-list. Reads
# all of stdin, so an upstream writer never dies of SIGPIPE under pipefail.
matches() {
  grep -n -a -F -i -f <(patterns) | cut -d: -f1 || true
}

tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT

# stdin: one path per line; $1 says where they came from. A path that matches
# is not printed, because printing it would print the term.
check_paths() {
  local hits n bad=0
  hits=$(matches)
  while IFS= read -r n; do
    [[ -n "$n" ]] || continue
    printf >&2 'private term found in a file name (%s, entry %s)\n' "$1" "$n"
    bad=1
  done <<<"$hits"
  ((bad == 0))
}

# stdin: a zero-context unified diff. Hunk headers say how many lines each hunk
# removes and adds, so a content line that merely begins with `++` is not
# mistaken for a `+++` file header. Added lines go to the matcher; where each
# came from goes to $tmp, in the same order.
check_diff() {
  local hits
  : >"$tmp"
  hits=$(
    LC_ALL=C awk -v meta="$tmp" '
      del > 0 && /^-/ { del--; next }
      add > 0 && /^\+/ {
        print substr($0, 2)
        print path ":" line >> meta
        line++
        add--
        next
      }
      del == 0 && add == 0 && /^\+\+\+ / {
        path = substr($0, 5)
        sub(/^b\//, "", path)
        sub(/\t.*$/, "", path)
        next
      }
      /^@@ / {
        split($2, a, ",")
        split($3, b, ",")
        del = (a[2] == "") ? 1 : a[2] + 0
        add = (b[2] == "") ? 1 : b[2] + 0
        line = substr(b[1], 2) + 0
      }
    ' | matches
  )
  [[ -n "$hits" ]] || return 0
  printf '%s\n' "$hits" | LC_ALL=C awk -v meta="$tmp" '
    BEGIN { while ((getline l < meta) > 0) where[++k] = l }
    NR <= 20 { print "private term found in " where[$1] }
    END { if (NR > 20) print "private term found in " NR - 20 " more added lines" }
  ' >&2
  return 1
}

diff_flags=(-U0 --no-color --no-ext-diff --no-textconv --src-prefix=a/ --dst-prefix=b/)
failed=0

case "$mode" in
  commit)
    paths_clean=1
    git -c core.quotePath=false diff --cached --name-only --diff-filter=d |
      check_paths 'staged' || paths_clean=0
    if ((paths_clean)); then
      git diff --cached "${diff_flags[@]}" | check_diff || failed=1
    else
      failed=1
    fi
    ;;
  push)
    # The commits a push introduces are the ones no remote ref already holds,
    # which is what the identity check in pre-push judges as well: history the
    # push merely builds on was reviewed when it arrived.
    zero_oid=0000000000000000000000000000000000000000
    declare -A seen=()
    while read -r _ local_oid _ remote_oid; do
      [[ -n "$local_oid" && "$local_oid" != "$zero_oid" ]] || continue
      if [[ "$remote_oid" != "$zero_oid" ]] && git cat-file -e "$remote_oid^{commit}" 2>/dev/null; then
        range="$remote_oid..$local_oid"
      else
        range="$local_oid"
      fi
      mapfile -t commits < <(git rev-list "$range" --not --remotes)
      for commit in "${commits[@]}"; do
        [[ -z "${seen[$commit]:-}" ]] || continue
        seen[$commit]=1
        short=$(git rev-parse --short "$commit")
        if git show -s --format=%B "$commit" | grep -a -F -i -f <(patterns) >/dev/null; then
          printf >&2 'private term found in commit message %s\n' "$short"
          failed=1
        fi
        paths_clean=1
        git -c core.quotePath=false diff-tree -r --root --no-commit-id --name-only --diff-filter=d "$commit" |
          check_paths "commit $short" || paths_clean=0
        if ((paths_clean)); then
          git diff-tree -r -p --root --no-commit-id "${diff_flags[@]}" "$commit" | check_diff || failed=1
        else
          failed=1
        fi
      done
    done
    ;;
esac

exit "$failed"
