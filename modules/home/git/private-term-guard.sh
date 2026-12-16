# shellcheck shell=bash
# Refuses text that names anything on the operator's local deny-list of private
# terms. Run by the global pre-commit and pre-push hooks (modules/home/git),
# so it holds in every repository on the machine. Nix wraps this body into
# private-term-guard.nix, which adds the shebang, strict mode, PATH and locale.
#
#   private-term-guard commit           scan the staged changes
#   private-term-guard push <remote>    scan what a push to <remote> introduces;
#                                       the pre-push ref list arrives on stdin
#
# The deny-list is a file outside every repository, one term per line, `#`
# comments and blank lines ignored, matched as case-insensitive whole-word fixed
# strings (grep -F -i -w):
#   ${XDG_CONFIG_HOME:-$HOME/.config}/atyrode/private-terms.txt
# A match counts only when the characters around it are not word characters,
# which are letters (accented ones included, in the pinned UTF-8 locale),
# digits and the underscore: a name on the list is caught in `Name,` and in
# `a name here` but not inside a longer word, and `name_suffix` or `1name`
# are not caught either. A term of several words matches that phrase.
# An absent file means the check is not set up on this machine and passes. A
# file that exists but is group- or world-accessible, or cannot be read, is
# refused: a deny-list that others can read is itself a disclosure. Past that
# point the check fails closed: anything it cannot finish is a refusal, never a
# pass. Case folding is the locale's, so accented letters fold; two spellings
# of one accented letter (composed and decomposed Unicode) do not match each
# other, and a term must be listed in each spelling that is in use.
#
# The terms are read by grep from a mode-600 copy in a temporary file: they are
# not put in any argument list or in the environment, where `ps` would show
# them, and the findings name a location, never the term or the line it was in.

mode=${1:-}
remote=${2:-}
case "$mode" in
  commit) ;;
  push)
    if [[ -z "$remote" ]]; then
      printf >&2 'usage: private-term-guard push <remote>\n'
      exit 2
    fi
    ;;
  *)
    printf >&2 'usage: private-term-guard commit | push <remote>\n'
    exit 2
    ;;
esac

terms=${XDG_CONFIG_HOME:-$HOME/.config}/atyrode/private-terms.txt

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

umask 077
pat=$(mktemp) || refuse 'no temporary file for the private terms'
meta=$(mktemp) || refuse 'no temporary file for the diff locations'
trap 'rm -f "$pat" "$meta"' EXIT

# The effective terms, read once. A blank line must never reach grep -f, where
# it would match every line.
LC_ALL=C sed -e 's/\r$//' -e '/^[[:space:]]*#/d' -e '/^[[:space:]]*$/d' "$terms" >"$pat" ||
  refuse "the private-terms file at $terms could not be read"
[[ -s "$pat" ]] || exit 0

# stdin: records to match; the numbers of the records that match go to stdout,
# one per line, and nothing else ever does: anything that is not a number is an
# error, because it would be text of a record, and so possibly a term. Extra
# arguments go to grep (-z for NUL-separated records, which then stay NUL-
# separated until only numbers are left, since a record may hold a newline). A
# grep status above 1 is an error, not "no match": the check could not run, so
# it refuses. Reads all of stdin, so an upstream writer never dies of SIGPIPE.
# --substring as the first argument drops whole-word matching: used to decide
# whether a path is safe to print.
# shellcheck disable=SC2329 # reached through the checkers
hit_indices() {
  local st cutz=() word=(-w)
  if [[ "${1:-}" == --substring ]]; then
    word=()
    shift
  fi
  [[ "${1:-}" != -z ]] || cutz=(-z)
  set +e
  grep -n -a -F -i "${word[@]}" -f "$pat" "$@" | cut "${cutz[@]}" -d: -f1 | tr '\0' '\n' |
    awk '!/^[0-9]+$/ { bad = 1; next } { print } END { exit bad }'
  st=("${PIPESTATUS[@]}")
  set -e
  ((st[0] <= 1 && st[1] == 0 && st[2] == 0 && st[3] == 0))
}

# stdin: NUL-separated paths; $1 says where they came from. A path that matches
# is not printed, because printing it would print the term.
# shellcheck disable=SC2329 # reached through scan's "$checker"
check_paths() {
  local hits n bad=0
  hits=$(hit_indices -z) || return 2
  while IFS= read -r n; do
    [[ -n "$n" ]] || continue
    printf >&2 'private term found in a file name (%s, entry %s)\n' "$1" "$n"
    bad=1
  done <<<"$hits"
  ((bad == 0))
}

# stdin: free text (a commit or tag message); $1 names it in the finding.
# shellcheck disable=SC2329 # reached through scan's "$checker"
check_text() {
  local hits
  hits=$(hit_indices) || return 2
  [[ -z "$hits" ]] && return 0
  printf >&2 'private term found in %s\n' "$1"
  return 1
}

# stdin: a zero-context unified diff. Hunk headers say how many lines each hunk
# removes and adds, so a content line that merely begins with `++` is not
# mistaken for a `+++` file header. Prints the added lines; where each came
# from goes to $meta, in the same order.
# shellcheck disable=SC2329 # reached through scan's "$checker"
added_lines() {
  : >"$meta"
  LC_ALL=C awk -v meta="$meta" '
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
  '
}

# shellcheck disable=SC2329 # reached through scan's "$checker"
diff_hits() {
  local st
  set +e
  added_lines | hit_indices
  st=("${PIPESTATUS[@]}")
  set -e
  ((st[0] == 0 && st[1] == 0))
}

# shellcheck disable=SC2329 # reached through scan's "$checker"
check_diff() {
  local hits locs red total
  hits=$(diff_hits) || return 2
  [[ -n "$hits" ]] || return 0
  total=$(LC_ALL=C awk 'END { print NR }' <<<"$hits") || return 2
  locs=$(LC_ALL=C awk -v meta="$meta" '
    BEGIN { while ((getline l < meta) > 0) where[++k] = l }
    NR <= 20 { print where[$1] }
  ' <<<"$hits") || return 2
  # A path is printed only if no listed term occurs anywhere in it, as part of
  # a word or not: whole-word matching decides what is a finding, not what is
  # safe to print, and a file named name_notes.txt is not a whole-word hit. A
  # path git still quotes (it starts with a double quote, its odd bytes escaped
  # as octal) could hide a term from the comparison, so it is never printed.
  red=$(LC_ALL=C awk '{ sub(/:[0-9]*$/, ""); print }' <<<"$locs" | hit_indices --substring) || return 2
  LC_ALL=C awk -v red="$red" -v total="$total" '
    BEGIN { n = split(red, r, "\n"); for (i = 1; i <= n; i++) hide[r[i]] = 1 }
    NR in hide || substr($0, 1, 1) == "\"" { ln = $0; sub(/^.*:/, "", ln); print "private term found in a file whose name holds a listed term, line " ln; next }
    { print "private term found in " $0 }
    END { if (total > 20) print "private term found in " total - 20 " more added lines" }
  ' <<<"$locs" >&2 || return 2
  return 1
}

# scan <checker> <label> <git arguments...>: runs git and pipes what it prints
# through the checker. 0 is clean and 1 a finding, which the checker has
# already printed; 2 is a scan that did not complete, whether git or the checker
# failed, and counts as a refusal just the same. Paths come out raw, never
# escaped as octal, whatever the repository's core.quotePath says.
scan() {
  local checker=$1 label=$2 st
  shift 2
  set +e
  git -c core.quotePath=false "$@" | "$checker" "$label"
  st=("${PIPESTATUS[@]}")
  set -e
  if ((st[0] != 0 || st[1] > 1)); then
    printf >&2 'private-term check refused: could not scan %s\n' "$label"
    return 2
  fi
  return "${st[1]}"
}

# Binary-looking content (a NUL byte, a binary attribute) is scanned as text,
# hunks never merge, and nothing a repository's diff configuration adds around
# a change reaches the scan.
diff_flags=(-U0 --inter-hunk-context=0 --text --no-color --no-ext-diff --no-textconv --src-prefix=a/ --dst-prefix=b/)
failed=0

case "$mode" in
  commit)
    if scan check_paths 'staged' diff --cached --name-only -z --diff-filter=d; then
      scan check_diff 'the staged changes' diff --cached "${diff_flags[@]}" || failed=1
    else
      failed=1
    fi
    ;;
  push)
    # The commits a push introduces are the ones its destination does not hold
    # yet. What another remote holds says nothing about this one: history
    # that is private on one remote is new to a public one.
    zero_oid=0000000000000000000000000000000000000000
    declare -A seen=()
    while read -r _ local_oid _ remote_oid; do
      [[ -n "$local_oid" && "$local_oid" != "$zero_oid" ]] || continue

      # A tag ref may hold a chain of tag objects, whose messages are text that
      # leaves the machine like a commit message. What the ref finally names
      # must be a commit; anything else this scan cannot judge.
      tip=$local_oid
      while [[ $(git cat-file -t "$tip" 2>/dev/null) == tag ]]; do
        scan check_text "tag message $(git rev-parse --short "$tip")" cat-file tag "$tip" || failed=1
        tip=$(git cat-file tag "$tip" | awk '/^object / { print $2; exit }')
      done
      if [[ $(git cat-file -t "$tip" 2>/dev/null) != commit ]]; then
        printf >&2 'private-term check refused: a pushed ref does not point to a commit\n'
        failed=1
        continue
      fi

      if [[ "$remote_oid" != "$zero_oid" ]] && git cat-file -e "$remote_oid^{commit}" 2>/dev/null; then
        range="$remote_oid..$tip"
      else
        range="$tip"
      fi
      if ! commits=$(git rev-list "$range" --not "--remotes=$remote"); then
        printf >&2 'private-term check refused: could not list the commits of the push\n'
        failed=1
        continue
      fi

      while IFS= read -r commit; do
        [[ -n "$commit" && -z "${seen[$commit]:-}" ]] || continue
        seen[$commit]=1
        short=$(git rev-parse --short "$commit")
        scan check_text "commit message $short" show -s --format=%B "$commit" || failed=1
        # A merge is judged against its first parent, so what the merge itself
        # introduces, an evil merge's change included, is scanned.
        if scan check_paths "commit $short" diff-tree -r -z --root --no-commit-id --name-only --diff-filter=d --diff-merges=first-parent "$commit"; then
          scan check_diff "the added lines of commit $short" diff-tree -r -p --root --no-commit-id --diff-merges=first-parent "${diff_flags[@]}" "$commit" || failed=1
        else
          failed=1
        fi
      done <<<"$commits"
    done
    ;;
esac

exit "$failed"
