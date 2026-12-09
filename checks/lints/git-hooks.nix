{ lib, pkgs }:

# The fleet-wide git hooks run in every repository on every machine, so a
# defect in one is a defect everywhere at once. Each is exercised against a
# real repository: the pre-commit hook must refuse a credential-shaped stage
# and accept a clean one, and both hooks must hand over to a repository's own
# hook, which a global hooks path otherwise hides from git. The token planted
# below is assembled at run time so this source never contains the shape it
# tests for.
let
  preCommit = pkgs.writeScript "pre-commit" (
    builtins.replaceStrings [ "@gitleaks@" ] [ (lib.getExe pkgs.gitleaks) ] (
      builtins.readFile ../../modules/home/git/pre-commit
    )
  );
  prePush = pkgs.writeScript "pre-push" (builtins.readFile ../../modules/home/git/pre-push);
  commitMsg = pkgs.writeScript "commit-msg" (builtins.readFile ../../modules/home/git/commit-msg);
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

    mkdir "$out"
  ''
