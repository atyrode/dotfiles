{ lib, pkgs }:

# The fleet-wide git hooks run in every repository on every machine, so a
# defect in one is a defect everywhere at once. Each is exercised against a
# real repository: the pre-commit hook must refuse a credential-shaped stage
# and accept a clean one, and both hooks must hand over to a repository's own
# hook, which a global hooks path otherwise hides from git. The token planted
# below is assembled at run time so this source never contains the shape it
# tests for. The private-term guard is tested with a made-up placeholder term in
# a throwaway deny-list; no real term belongs in this file.
let
  hooks = import ../../modules/home/git/hook-text.nix { inherit lib pkgs; };
  preCommit = pkgs.writeScript "pre-commit" hooks.preCommit;
  prePush = pkgs.writeScript "pre-push" hooks.prePush;
  commitMsg = pkgs.writeScript "commit-msg" (builtins.readFile ../../modules/home/git/commit-msg);
  privateTermGuard = lib.getExe (
    import ../../modules/home/git/private-term-guard.nix { inherit pkgs; }
  );
in
pkgs.runCommand "check-git-hooks"
  {
    nativeBuildInputs = [
      pkgs.git
      pkgs.bash
    ];
  }
  ''
    set -euo pipefail
    export HOME="$TMPDIR/home"
    mkdir -p "$HOME/hooks" "$TMPDIR/repo"
    cp ${preCommit} "$HOME/hooks/pre-commit"
    cp ${prePush} "$HOME/hooks/pre-push"
    cp ${commitMsg} "$HOME/hooks/commit-msg"
    chmod +x "$HOME/hooks/"*
    patchShebangs "$HOME/hooks"
    cd "$TMPDIR/repo"
    git init -q
    git config user.name fixture
    git config user.email fixture@example.invalid
    git config core.hooksPath "$HOME/hooks"

    printf 'plain text\n' > clean.txt
    git add clean.txt
    git commit -q -m clean || { echo "a clean stage must commit" >&2; exit 1; }

    # Two halves so the assembled string exists only in memory.
    planted="ghp_9Kq2ZxT3vB7nM4pL8w""R5yH6cJ1sA0dF9eGtU2Lx"
    printf 'token = "%s"\n' "$planted" > leak.txt
    git add leak.txt
    if git commit -q -m leak 2>"$TMPDIR/refused.err"; then
      echo "a credential-shaped stage must be refused" >&2
      exit 1
    fi
    grep -qE 'RuleID: +github-pat' "$TMPDIR/refused.err" \
      || { echo "the refusal must name the rule" >&2; cat "$TMPDIR/refused.err" >&2; exit 1; }
    if grep -q "$planted" "$TMPDIR/refused.err"; then
      echo "the refusal must not echo the value" >&2
      exit 1
    fi
    git rm -q --cached leak.txt
    rm leak.txt

    # A repository's own pre-commit hook still runs after the scan.
    mkdir -p .git/hooks
    printf '#!/bin/sh\ntouch "$TMPDIR/local-pre-commit-ran"\n' > .git/hooks/pre-commit
    chmod +x .git/hooks/pre-commit
    printf 'more\n' >> clean.txt
    git add clean.txt
    git commit -q -m chained
    test -e "$TMPDIR/local-pre-commit-ran" \
      || { echo "the repository's own pre-commit hook must be chained" >&2; exit 1; }

    # The pre-push hook passes non-GitHub pushes through to the local hook
    # with the ref list intact.
    printf '#!/bin/sh\ncat > "$TMPDIR/local-pre-push-stdin"\n' > .git/hooks/pre-push
    chmod +x .git/hooks/pre-push
    printf 'refs/heads/main %s refs/heads/main %s\n' "$(git rev-parse HEAD)" "$(printf '0%.0s' $(seq 1 40))" \
      | "$HOME/hooks/pre-push" origin https://example.invalid/repo.git
    grep -q '^refs/heads/main ' "$TMPDIR/local-pre-push-stdin" \
      || { echo "the repository's own pre-push hook must receive the ref list" >&2; exit 1; }

    # Agent sessions: the bot's commits carry one Co-authored-by trailer; the
    # operator's own commits get none.
    coauthor='Alex Tyrode <20166883+atyrode@users.noreply.github.com>'
    bot='tyrode-dev-agents[bot]'
    botmail='366742266+tyrode-dev-agents[bot]@users.noreply.github.com'
    asbot() {
      env GIT_AUTHOR_NAME="$bot" GIT_COMMITTER_NAME="$bot" GIT_AUTHOR_EMAIL="$botmail" GIT_COMMITTER_EMAIL="$botmail" "$@"
    }
    agent() { asbot env ATYRODE_GIT_COAUTHOR="$coauthor" "$@"; }
    printf 'agent\n' >> clean.txt
    git add clean.txt
    agent git commit -q -m agent
    agent git commit -q --amend --no-edit
    test "$(git show -s --format=%B HEAD | grep -cxF "Co-authored-by: $coauthor")" = 1 \
      || { echo "an agent commit must carry the trailer exactly once" >&2; exit 1; }
    git commit -q --allow-empty -m human
    if git show -s --format=%B HEAD | grep -q Co-authored-by; then
      echo "the operator's commits must get no trailer" >&2
      exit 1
    fi

    # In a linked worktree, the repository's common commit-msg hook still runs.
    printf '#!/bin/sh\ntouch "$TMPDIR/common-commit-msg-ran"\n' > .git/hooks/commit-msg
    chmod +x .git/hooks/commit-msg
    git worktree add -q "$TMPDIR/wt"
    (cd "$TMPDIR/wt" && agent git commit -q --allow-empty -m in-worktree)
    test -e "$TMPDIR/common-commit-msg-ran" \
      || { echo "the common commit-msg hook must be chained from a linked worktree" >&2; exit 1; }
    git -C "$TMPDIR/wt" show -s --format=%B HEAD | grep -qxF "Co-authored-by: $coauthor"

    # pre-push to GitHub: only in an agent session, an unsigned commit that is
    # exactly the bot's and credits the operator passes; the operator's
    # unsigned commits and the bot's elsewhere are refused.
    rm .git/hooks/pre-push
    zero=$(printf '0%.0s' $(seq 1 40))
    push() { printf 'refs/heads/x %s refs/heads/x %s\n' "$1" "$zero" | "$HOME/hooks/pre-push" origin git@github.com:o/r.git; }
    git checkout -q --orphan agent-only
    agent git commit -q --allow-empty -m bot-only
    ATYRODE_GIT_COAUTHOR="$coauthor" push "$(git rev-parse HEAD)" || { echo "an agent's own commit must pass in its session" >&2; exit 1; }
    if push "$(git rev-parse HEAD)" 2>/dev/null; then
      echo "the bot's commit must be refused outside an agent session" >&2
      exit 1
    fi
    asbot git commit -q --allow-empty -m no-trailer
    if ATYRODE_GIT_COAUTHOR="$coauthor" push "$(git rev-parse HEAD)" 2>/dev/null; then
      echo "an agent commit without the trailer must be refused" >&2
      exit 1
    fi
    # Crediting someone else is no exemption, whatever the session claims (alone on its branch).
    git checkout -q --orphan other-credit
    env GIT_AUTHOR_NAME="$bot" GIT_COMMITTER_NAME="$bot" GIT_AUTHOR_EMAIL="$botmail" GIT_COMMITTER_EMAIL="$botmail" \
      ATYRODE_GIT_COAUTHOR='Someone Else <1+else@users.noreply.github.com>' git commit -q --allow-empty -m other-credit
    for claim in "$coauthor" 'Someone Else <1+else@users.noreply.github.com>'; do
      if ATYRODE_GIT_COAUTHOR="$claim" push "$(git rev-parse HEAD)" 2>/dev/null; then
        echo "a bot commit crediting another identity must be refused" >&2
        exit 1
      fi
    done
    git checkout -q --orphan human-only
    git -c user.name='Alex TYRODE' -c user.email=alex@tyrode.dev commit -q --allow-empty -m unsigned
    if ATYRODE_GIT_COAUTHOR="$coauthor" push "$(git rev-parse HEAD)" 2>/dev/null; then
      echo "the operator's unsigned commit must be refused, even in an agent session" >&2
      exit 1
    fi

    # Private-term guard. A throwaway deny-list holds one made-up term, in a
    # different case from the text that names it, between a comment and a blank
    # line. A refusal must say where, and must never say what.
    term='zz-placeholder-term'
    guard=${privateTermGuard}
    terms="$TMPDIR/private-terms.txt"
    printf '# placeholder deny-list\n\nZZ-Placeholder-Term\n' > "$terms"
    chmod 600 "$terms"
    export ATYRODE_PRIVATE_TERMS_FILE="$terms"
    refused() { # refused <description> <expected output line>
      grep -qxF "$2" "$TMPDIR/pt.out" \
        || { echo "$1: expected the output to say: $2" >&2; cat "$TMPDIR/pt.out" >&2; exit 1; }
      if grep -qi "$term" "$TMPDIR/pt.out"; then
        echo "$1: the refusal must not echo the term" >&2
        exit 1
      fi
    }

    rm -rf "$TMPDIR/ptrepo"
    mkdir "$TMPDIR/ptrepo"
    cd "$TMPDIR/ptrepo"
    git init -q
    git config user.name fixture
    git config user.email fixture@example.invalid
    git config core.hooksPath "$HOME/hooks"

    printf 'clean\n' > ok.txt
    git add ok.txt
    git commit -q -m clean || { echo "a clean diff must pass the private-term guard" >&2; exit 1; }

    # An added line is refused with its path and line, whatever its case. The
    # line before it begins with ++ and must not be taken for a file header.
    printf 'clean\n++ not a header\nsays %s here\n' "$term" > leak.txt
    git add leak.txt
    if git commit -q -m leak >"$TMPDIR/pt.out" 2>&1; then
      echo "a staged line naming a private term must be refused" >&2
      exit 1
    fi
    refused 'staged line' 'private term found in leak.txt:3'
    git rm -q --cached leak.txt
    rm leak.txt

    # The line number is the line in the new file, not in the hunk.
    printf 'a\nb\nx %s\n' "$term" >> ok.txt
    git add ok.txt
    if git commit -q -m leak >"$TMPDIR/pt.out" 2>&1; then
      echo "a line appended to a tracked file must be refused" >&2
      exit 1
    fi
    refused 'appended line' 'private term found in ok.txt:4'
    git reset -q --hard

    # A file name is a place a term can hide; the refusal cannot print it.
    printf 'clean\n' > "$term-notes.txt"
    git add .
    if git commit -q -m name >"$TMPDIR/pt.out" 2>&1; then
      echo "a staged file name naming a private term must be refused" >&2
      exit 1
    fi
    refused 'staged file name' 'private term found in a file name (staged, entry 1)'
    git rm -q -f --cached "$term-notes.txt"
    rm "$term-notes.txt"

    # A deny-list of only comments and blank lines refuses nothing.
    printf 'says %s here\n' "$term" > leak.txt
    git add leak.txt
    printf '# nothing yet\n\n' > "$TMPDIR/empty-terms.txt"
    chmod 600 "$TMPDIR/empty-terms.txt"
    ATYRODE_PRIVATE_TERMS_FILE="$TMPDIR/empty-terms.txt" "$guard" commit \
      || { echo "a deny-list with no terms must refuse nothing" >&2; exit 1; }

    # No file at all: the check is not set up here, so it passes in silence,
    # including at the default location.
    ATYRODE_PRIVATE_TERMS_FILE="$TMPDIR/absent.txt" "$guard" commit >"$TMPDIR/pt.out" 2>&1 \
      || { echo "an absent deny-list must pass" >&2; exit 1; }
    test ! -s "$TMPDIR/pt.out" || { echo "an absent deny-list must pass in silence" >&2; cat "$TMPDIR/pt.out" >&2; exit 1; }
    env -u ATYRODE_PRIVATE_TERMS_FILE "$guard" commit >"$TMPDIR/pt.out" 2>&1 \
      || { echo "an absent default deny-list must pass" >&2; exit 1; }
    test ! -s "$TMPDIR/pt.out" || { echo "an absent default deny-list must pass in silence" >&2; exit 1; }

    # A deny-list other accounts can read is a disclosure of its own, and one
    # that cannot be read is a check that is not running: both refuse, and
    # neither prints a term.
    chmod 644 "$terms"
    if "$guard" commit >"$TMPDIR/pt.out" 2>&1; then
      echo "a group- or world-readable deny-list must be refused" >&2
      exit 1
    fi
    grep -q 'must be mode 600' "$TMPDIR/pt.out" \
      || { echo "the refusal must name the mode problem" >&2; cat "$TMPDIR/pt.out" >&2; exit 1; }
    if grep -qi "$term" "$TMPDIR/pt.out"; then
      echo "the mode refusal must not echo the term" >&2
      exit 1
    fi
    if git commit -q -m mode >/dev/null 2>&1; then
      echo "the hook must refuse while the deny-list is mode 644" >&2
      exit 1
    fi
    if test "$(id -u)" != 0; then
      chmod 000 "$terms"
      if "$guard" commit >"$TMPDIR/pt.out" 2>&1; then
        echo "an unreadable deny-list must be refused" >&2
        exit 1
      fi
      grep -q 'not readable' "$TMPDIR/pt.out" \
        || { echo "the refusal must say the deny-list is unreadable" >&2; cat "$TMPDIR/pt.out" >&2; exit 1; }
    fi
    chmod 600 "$terms"

    # Pushes, in a repository with no hooks of its own so the fixture commits
    # land unscanned and only the pre-push hook is under test. The range is
    # what no remote ref holds; history the push builds on is not judged again.
    rm -rf "$TMPDIR/ptpush"
    mkdir "$TMPDIR/ptpush"
    cd "$TMPDIR/ptpush"
    git init -q
    git config user.name fixture
    git config user.email fixture@example.invalid
    git commit -q --allow-empty -m base
    base=$(git rev-parse HEAD)
    printf 'fine\n' > f.txt
    git add f.txt
    git commit -q -m fine
    zero=$(printf '0%.0s' $(seq 1 40))
    ptpush() { # ptpush <remote oid> <local oid>
      printf 'refs/heads/main %s refs/heads/main %s\n' "$2" "$1" \
        | "$HOME/hooks/pre-push" origin https://example.invalid/r.git
    }
    ptpush "$base" "$(git rev-parse HEAD)" >"$TMPDIR/pt.out" 2>&1 \
      || { echo "a clean push range must pass" >&2; cat "$TMPDIR/pt.out" >&2; exit 1; }

    git commit -q --allow-empty -m "mentions $term"
    msg=$(git rev-parse HEAD)
    if ptpush "$base" "$msg" >"$TMPDIR/pt.out" 2>&1; then
      echo "a push range with a term in a commit message must be refused" >&2
      exit 1
    fi
    refused 'commit message' "private term found in commit message $(git rev-parse --short "$msg")"
    if ptpush "$zero" "$msg" >"$TMPDIR/pt.out" 2>&1; then
      echo "a new branch with a term in a commit message must be refused" >&2
      exit 1
    fi

    # Added lines and file names in a pushed commit.
    printf 'a\n%s\n' "$term" > g.txt
    git add g.txt
    git commit -q -m 'add g'
    if ptpush "$msg" "$(git rev-parse HEAD)" >"$TMPDIR/pt.out" 2>&1; then
      echo "a pushed commit adding a term must be refused" >&2
      exit 1
    fi
    refused 'pushed line' 'private term found in g.txt:2'
    git rm -q g.txt
    printf 'clean\n' > "$term.txt"
    git add .
    git commit -q -m 'add name'
    if ptpush "$msg" "$(git rev-parse HEAD)" >"$TMPDIR/pt.out" 2>&1; then
      echo "a pushed commit adding a file named with a term must be refused" >&2
      exit 1
    fi
    grep -q 'private term found in a file name (commit ' "$TMPDIR/pt.out" \
      || { echo "the push refusal must name a file name" >&2; cat "$TMPDIR/pt.out" >&2; exit 1; }
    if grep -qi "$term" "$TMPDIR/pt.out"; then
      echo "the file name refusal must not echo the term" >&2
      exit 1
    fi

    # Once a remote ref holds a commit it is history, not something this push
    # introduces: a clean commit on top of it goes through.
    git update-ref refs/remotes/origin/main "$(git rev-parse HEAD)"
    git rm -q -f "$term.txt"
    git commit -q -m 'drop name'
    ptpush "$zero" "$(git rev-parse HEAD)" >"$TMPDIR/pt.out" 2>&1 \
      || { echo "history a remote ref already holds must not be judged again" >&2; cat "$TMPDIR/pt.out" >&2; exit 1; }

    mkdir "$out"
  ''
