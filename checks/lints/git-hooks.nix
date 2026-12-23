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
  commitMsg = pkgs.writeScript "commit-msg" hooks.commitMsg;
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
    # Not patched here: each hook must name its own interpreter, since a Mac's
    # `env bash` may be Bash 3.2.
    for hook in "$HOME/hooks/"*; do
      head -n 1 "$hook" | grep -qxF '#!${lib.getExe pkgs.bash}' \
        || { echo "$hook must run on Nix's Bash" >&2; exit 1; }
    done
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
    if grep -q -- '--no-verify' "$TMPDIR/refused.err"; then
      echo "the refusal must not suggest --no-verify" >&2
      cat "$TMPDIR/refused.err" >&2
      exit 1
    fi
    grep -q '\.gitleaksignore' "$TMPDIR/refused.err" \
      || { echo "the refusal must mention .gitleaksignore" >&2; cat "$TMPDIR/refused.err" >&2; exit 1; }
    git rm -q --cached leak.txt
    rm leak.txt

    # A repository's own pre-commit hook still runs once after the scan.
    mkdir -p .git/hooks
    printf '#!/bin/sh\necho ran >> "$TMPDIR/local-pre-commit-ran"\n' > .git/hooks/pre-commit
    chmod +x .git/hooks/pre-commit
    printf 'more\n' >> clean.txt
    git add clean.txt
    git commit -q -m chained
    test "$(wc -l < "$TMPDIR/local-pre-commit-ran")" -eq 1 \
      || { echo "the repository's own pre-commit hook must run exactly once" >&2; exit 1; }

    # The pre-push hook passes non-GitHub pushes through to the local hook once
    # with the ref list intact.
    printf '#!/bin/sh\necho ran >> "$TMPDIR/local-pre-push-count"\ncat > "$TMPDIR/local-pre-push-stdin"\n' > .git/hooks/pre-push
    chmod +x .git/hooks/pre-push
    printf 'refs/heads/main %s refs/heads/main %s\n' "$(git rev-parse HEAD)" "$(printf '0%.0s' $(seq 1 40))" \
      | "$HOME/hooks/pre-push" origin https://example.invalid/repo.git
    test "$(wc -l < "$TMPDIR/local-pre-push-count")" -eq 1 \
      || { echo "the repository's own pre-push hook must run exactly once" >&2; exit 1; }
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

    # In a linked worktree, the repository's common commit-msg, pre-commit, and
    # pre-push hooks still run.
    printf '#!/bin/sh\ntouch "$TMPDIR/common-commit-msg-ran"\n' > .git/hooks/commit-msg
    chmod +x .git/hooks/commit-msg
    rm -f "$TMPDIR/local-pre-commit-ran" "$TMPDIR/local-pre-push-count" "$TMPDIR/local-pre-push-stdin"
    git worktree add -q "$TMPDIR/wt"
    (cd "$TMPDIR/wt" && agent git commit -q --allow-empty -m in-worktree)
    test -e "$TMPDIR/common-commit-msg-ran" \
      || { echo "the common commit-msg hook must be chained from a linked worktree" >&2; exit 1; }
    test "$(wc -l < "$TMPDIR/local-pre-commit-ran")" -eq 1 \
      || { echo "the common pre-commit hook must be chained from a linked worktree" >&2; exit 1; }
    git -C "$TMPDIR/wt" show -s --format=%B HEAD | grep -qxF "Co-authored-by: $coauthor"
    (
      cd "$TMPDIR/wt"
      printf 'refs/heads/wt %s refs/heads/wt %s\n' "$(git rev-parse HEAD)" "$(printf '0%.0s' $(seq 1 40))" \
        | "$HOME/hooks/pre-push" origin https://example.invalid/repo.git
    )
    test "$(wc -l < "$TMPDIR/local-pre-push-count")" -eq 1 \
      || { echo "the common pre-push hook must be chained from a linked worktree" >&2; exit 1; }
    grep -q '^refs/heads/wt ' "$TMPDIR/local-pre-push-stdin" \
      || { echo "the common pre-push hook must receive the ref list from a linked worktree" >&2; exit 1; }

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
    unsigned_head=$(git rev-parse HEAD)
    if ATYRODE_GIT_COAUTHOR="$coauthor" push "$unsigned_head" 2>/dev/null; then
      echo "the operator's unsigned commit must be refused, even in an agent session" >&2
      exit 1
    fi
    # A commit tracked only by another remote is still new to origin and must
    # still be checked (both for a new ref and for an existing-ref update).
    git update-ref refs/remotes/other/main "$unsigned_head"
    if ATYRODE_GIT_COAUTHOR="$coauthor" push "$unsigned_head" 2>/dev/null; then
      echo "an unsigned commit tracked only by another remote must be refused for origin (new ref)" >&2
      exit 1
    fi
    git checkout -q --orphan other-base
    git -c user.name='Alex TYRODE' -c user.email=alex@tyrode.dev commit -q --allow-empty -m base
    other_base=$(git rev-parse HEAD)
    git merge -q --allow-unrelated-histories -m merge-unsigned "$unsigned_head"
    if printf 'refs/heads/x %s refs/heads/x %s\n' "$(git rev-parse HEAD)" "$other_base" \
      | ATYRODE_GIT_COAUTHOR="$coauthor" "$HOME/hooks/pre-push" origin git@github.com:o/r.git 2>/dev/null; then
      echo "an unsigned commit tracked only by another remote must be refused for origin (existing ref)" >&2
      exit 1
    fi
    # Once origin itself tracks that commit, a valid agent commit on top passes.
    git update-ref refs/remotes/origin/main "$unsigned_head"
    git checkout -q --detach "$unsigned_head"
    agent git commit -q --allow-empty -m agent-on-origin
    ATYRODE_GIT_COAUTHOR="$coauthor" push "$(git rev-parse HEAD)" \
      || { echo "a valid agent commit atop origin's tracked history must pass" >&2; exit 1; }

    # Private-term guard. A throwaway deny-list holds made-up terms, in a
    # different case from the text that names them (one has an accented
    # capital, one a CRLF line ending), between a comment and a blank line. A
    # refusal must say where, and must never say what: no output of the guard
    # may contain the word "placeholder".
    term='zz-placeholder-term'
    guard=${privateTermGuard}
    use_terms() { # use_terms <name> <mode>: a deny-list in $TMPDIR/xdg-<name>
      mkdir -p "$TMPDIR/xdg-$1/atyrode"
      printf '# placeholder deny-list\n\nZZ-Placeholder-Term\r\nzz-ÉCOLE-placeholder\n' > "$TMPDIR/xdg-$1/atyrode/private-terms.txt"
      chmod "$2" "$TMPDIR/xdg-$1/atyrode/private-terms.txt"
      export XDG_CONFIG_HOME="$TMPDIR/xdg-$1"
    }
    use_terms main 600
    refused() { # refused <description> <expected output line>
      grep -qxF "$2" "$TMPDIR/pt.out" \
        || { echo "$1: expected the output to say: $2" >&2; cat "$TMPDIR/pt.out" >&2; exit 1; }
      if grep -qi placeholder "$TMPDIR/pt.out"; then
        echo "$1: the refusal must not echo the term" >&2
        cat "$TMPDIR/pt.out" >&2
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

    # The deny-list is where the machine's configuration puts it and nowhere
    # else: an environment variable cannot point the hook at another file.
    if ATYRODE_PRIVATE_TERMS_FILE="$TMPDIR/absent.txt" "$guard" commit >"$TMPDIR/pt.out" 2>&1; then
      echo "the deny-list location must not be overridable" >&2
      exit 1
    fi
    refused 'override attempt' 'private term found in leak.txt:3'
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

    # Case folding follows the locale the guard pins, so an accented capital
    # in the list matches its lowercase spelling.
    printf 'says zz-école-placeholder here\n' > accent.txt
    git add accent.txt
    if git commit -q -m accent >"$TMPDIR/pt.out" 2>&1; then
      echo "an accented term must match in another case" >&2
      exit 1
    fi
    refused 'accented line' 'private term found in accent.txt:1'
    git rm -q -f --cached accent.txt
    rm accent.txt

    # Terms match whole words only: the characters around a match must not be
    # letters (accented ones too), digits or underscores. A made-up list of a
    # name, a two-word phrase whose words are not terms themselves, and an
    # accented name checks both directions.
    mkdir -p "$TMPDIR/xdg-words/atyrode"
    printf 'zorbin\nvexa plimm\nzélie\n' > "$TMPDIR/xdg-words/atyrode/private-terms.txt"
    chmod 600 "$TMPDIR/xdg-words/atyrode/private-terms.txt"
    wordcase() { # wordcase <refused|passes> <text>: the text staged as a new line
      printf '%s\n' "$2" > words.txt
      git add words.txt
      if XDG_CONFIG_HOME="$TMPDIR/xdg-words" "$guard" commit >"$TMPDIR/pt.out" 2>&1; then
        got=passes
      else
        got=refused
      fi
      if [ "$got" != "$1" ]; then
        echo "whole-word match: '$2' must be $1, was $got" >&2
        cat "$TMPDIR/pt.out" >&2
        exit 1
      fi
      if grep -qiE 'zorbin|zélie|vexa|plimm' "$TMPDIR/pt.out"; then
        echo "whole-word match: the refusal must not echo the term" >&2
        exit 1
      fi
      git rm -q -f --cached words.txt
      rm words.txt
    }
    wordcase refused 'Zorbin'
    wordcase refused 'zorbin.'
    wordcase refused 'x zorbin y'
    wordcase refused 'x-zorbin-y'
    wordcase refused 'a vexa plimm b'
    wordcase passes 'a vexa b'
    wordcase passes 'a plimm b'
    wordcase passes 'vexaplimm'
    wordcase passes 'vexa-plimm'
    wordcase refused 'Zélie,'
    wordcase refused 'ZÉLIE'
    wordcase passes 'zorbine'
    wordcase passes 'azorbin'
    wordcase passes 'zorbin_x'
    wordcase passes 'x_zorbin'
    wordcase passes 'zorbin2'
    wordcase passes 'ézorbin'
    wordcase passes 'zorbiné'
    wordcase passes 'azélie'
    wordcase passes 'zélies'
    wordcase passes 'zélie2'
    # File names are scanned the same way, with NUL-separated records.
    for name in zorbin-notes.txt zorbin.txt 'a zorbin.txt'; do
      printf 'clean\n' > "$name"
      git add -- "$name"
      if XDG_CONFIG_HOME="$TMPDIR/xdg-words" "$guard" commit >"$TMPDIR/pt.out" 2>&1; then
        echo "a file name with the whole word zorbin must be refused: $name" >&2
        exit 1
      fi
      git rm -q -f --cached -- "$name"
      rm -- "$name"
    done
    for name in azorbin.txt zorbin_x.txt zorbine.txt; do
      printf 'clean\n' > "$name"
      git add -- "$name"
      XDG_CONFIG_HOME="$TMPDIR/xdg-words" "$guard" commit >"$TMPDIR/pt.out" 2>&1 \
        || { echo "a file name holding zorbin inside a longer word must pass: $name" >&2; cat "$TMPDIR/pt.out" >&2; exit 1; }
      git rm -q -f --cached -- "$name"
      rm -- "$name"
    done
    # Content naming the whole word, in a file whose name only holds the term
    # inside a longer word: the file name passes the whole-word scan, but a
    # finding must not print it. The location says where, and no more. The
    # accented name would be escaped as octal by git's default quoting, and a
    # name with a double quote is quoted whatever the setting: neither may leak.
    git config core.quotePath true
    for name in zorbin_notes.txt ZORBIN_notes.txt azorbin/notes.txt zélie_notes.txt 'q"uote.txt'; do
      mkdir -p "$(dirname "$name")"
      printf 'clean\nsays zorbin here\n' > "$name"
      git add -- "$name"
      if XDG_CONFIG_HOME="$TMPDIR/xdg-words" "$guard" commit >"$TMPDIR/pt.out" 2>&1; then
        echo "whole-word content in a file whose name holds a term must be refused: $name" >&2
        exit 1
      fi
      if [ "$(cat "$TMPDIR/pt.out")" != 'private term found in a file whose name holds a listed term, line 2' ]; then
        echo "a finding must not print a path that holds a term: $name" >&2
        cat "$TMPDIR/pt.out" >&2
        exit 1
      fi
      git rm -q -f --cached -- "$name"
      rm -rf -- "$name" azorbin
    done
    # A path without a term is still printed.
    printf 'says zorbin here\n' > notes.txt
    git add notes.txt
    XDG_CONFIG_HOME="$TMPDIR/xdg-words" "$guard" commit >"$TMPDIR/pt.out" 2>&1 && exit 1
    grep -qxF 'private term found in notes.txt:1' "$TMPDIR/pt.out" \
      || { echo "a path without a term must be printed with its line" >&2; cat "$TMPDIR/pt.out" >&2; exit 1; }
    git rm -q -f --cached notes.txt
    rm notes.txt

    # Content git would call binary is scanned as text: a NUL byte, and the
    # binary and -diff attributes.
    printf 'a\0says %s\n' "$term" > bin.dat
    printf '*.attr binary\n*.nd -diff\n' > .gitattributes
    printf 'says %s\n' "$term" > a.attr
    printf 'says %s\n' "$term" > b.nd
    git add .
    if git commit -q -m binary >"$TMPDIR/pt.out" 2>&1; then
      echo "binary-looking content naming a private term must be refused" >&2
      exit 1
    fi
    refused 'NUL byte' 'private term found in bin.dat:1'
    refused 'binary attribute' 'private term found in a.attr:1'
    refused 'diff attribute' 'private term found in b.nd:1'
    git rm -q -f --cached bin.dat a.attr b.nd .gitattributes
    rm bin.dat a.attr b.nd .gitattributes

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

    # A name may hold a newline. The record stays whole, and what is printed
    # is still only a number.
    nlname=$(printf 'x\n%s.txt' "$term")
    printf 'clean\n' > "$nlname"
    git add .
    if git commit -q -m newline >"$TMPDIR/pt.out" 2>&1; then
      echo "a staged file name with a newline and a private term must be refused" >&2
      exit 1
    fi
    refused 'staged newline name' 'private term found in a file name (staged, entry 1)'
    git rm -q -f --cached "$nlname"
    rm "$nlname"

    # A deny-list of only comments and blank lines refuses nothing.
    printf 'says %s here\n' "$term" > leak.txt
    git add leak.txt
    mkdir -p "$TMPDIR/xdg-empty/atyrode"
    printf '# nothing yet\n\n' > "$TMPDIR/xdg-empty/atyrode/private-terms.txt"
    chmod 600 "$TMPDIR/xdg-empty/atyrode/private-terms.txt"
    XDG_CONFIG_HOME="$TMPDIR/xdg-empty" "$guard" commit \
      || { echo "a deny-list with no terms must refuse nothing" >&2; exit 1; }

    # No file at all: the check is not set up here, so it passes in silence,
    # including at the default location.
    XDG_CONFIG_HOME="$TMPDIR/xdg-absent" "$guard" commit >"$TMPDIR/pt.out" 2>&1 \
      || { echo "an absent deny-list must pass" >&2; exit 1; }
    test ! -s "$TMPDIR/pt.out" || { echo "an absent deny-list must pass in silence" >&2; cat "$TMPDIR/pt.out" >&2; exit 1; }
    env -u XDG_CONFIG_HOME "$guard" commit >"$TMPDIR/pt.out" 2>&1 \
      || { echo "an absent default deny-list must pass" >&2; exit 1; }
    test ! -s "$TMPDIR/pt.out" || { echo "an absent default deny-list must pass in silence" >&2; exit 1; }

    # A deny-list other accounts can read is a disclosure of its own, and one
    # that cannot be read is a check that is not running: both refuse, and
    # neither prints a term.
    use_terms open 644
    if "$guard" commit >"$TMPDIR/pt.out" 2>&1; then
      echo "a group- or world-readable deny-list must be refused" >&2
      exit 1
    fi
    grep -q 'must be mode 600' "$TMPDIR/pt.out" \
      || { echo "the refusal must name the mode problem" >&2; cat "$TMPDIR/pt.out" >&2; exit 1; }
    if grep -qi placeholder "$TMPDIR/pt.out"; then
      echo "the mode refusal must not echo the term" >&2
      exit 1
    fi
    if git commit -q -m mode >/dev/null 2>&1; then
      echo "the hook must refuse while the deny-list is mode 644" >&2
      exit 1
    fi
    if test "$(id -u)" != 0; then
      use_terms closed 000
      if "$guard" commit >"$TMPDIR/pt.out" 2>&1; then
        echo "an unreadable deny-list must be refused" >&2
        exit 1
      fi
      grep -q 'not readable' "$TMPDIR/pt.out" \
        || { echo "the refusal must say the deny-list is unreadable" >&2; cat "$TMPDIR/pt.out" >&2; exit 1; }
    fi
    use_terms main 600

    # Fail closed: a scan that cannot run is a refusal, not a pass. Outside a
    # repository git cannot produce the staged diff.
    mkdir -p "$TMPDIR/ptnogit"
    if (cd "$TMPDIR/ptnogit" && GIT_CEILING_DIRECTORIES="$TMPDIR" "$guard" commit) >"$TMPDIR/pt.out" 2>&1; then
      echo "a scan that cannot run must refuse" >&2
      exit 1
    fi
    grep -q 'private-term check refused: could not scan' "$TMPDIR/pt.out" \
      || { echo "a failed scan must say so" >&2; cat "$TMPDIR/pt.out" >&2; exit 1; }

    # Pushes, in a repository with no hooks of its own so the fixture commits
    # land unscanned and only the pre-push hook is under test. What a push
    # introduces is what its destination does not hold yet.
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
    ptpush() { # ptpush <remote oid> <local oid> [remote name] [ref]
      printf '%s %s %s %s\n' "''${4:-refs/heads/main}" "$2" "''${4:-refs/heads/main}" "$1" \
        | "$HOME/hooks/pre-push" "''${3:-origin}" "https://example.invalid/''${3:-origin}.git"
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
    if grep -qi placeholder "$TMPDIR/pt.out"; then
      echo "the file name refusal must not echo the term" >&2
      exit 1
    fi

    # Once the destination holds a commit it is history, not something this
    # push introduces: a clean commit on top of it goes through. Another
    # remote's copy of that history is no such excuse: it is new to a remote
    # that does not have it, and is scanned again for that one.
    git update-ref refs/remotes/origin/main "$(git rev-parse HEAD)"
    git rm -q -f "$term.txt"
    git commit -q -m 'drop name'
    ptpush "$zero" "$(git rev-parse HEAD)" >"$TMPDIR/pt.out" 2>&1 \
      || { echo "history the destination already holds must not be judged again" >&2; cat "$TMPDIR/pt.out" >&2; exit 1; }
    if ptpush "$zero" "$(git rev-parse HEAD)" public >"$TMPDIR/pt.out" 2>&1; then
      echo "history only another remote holds must be scanned for this one" >&2
      exit 1
    fi
    refused 'second remote' 'private term found in g.txt:2'

    # Binary-looking content in a pushed commit is scanned as text too.
    printf 'a\0says %s\n' "$term" > bin.dat
    git add bin.dat
    git commit -q -m 'add binary'
    if ptpush "$(git rev-parse HEAD~1)" "$(git rev-parse HEAD)" >"$TMPDIR/pt.out" 2>&1; then
      echo "a pushed NUL-byte file naming a term must be refused" >&2
      exit 1
    fi
    refused 'pushed NUL byte' 'private term found in bin.dat:1'
    printf '*.attr binary\n*.nd -diff\n' > .gitattributes
    printf 'says %s\n' "$term" > a.attr
    printf 'says %s\n' "$term" > b.nd
    git add .gitattributes a.attr b.nd
    git commit -q -m 'add attributes'
    if ptpush "$(git rev-parse HEAD~1)" "$(git rev-parse HEAD)" >"$TMPDIR/pt.out" 2>&1; then
      echo "pushed binary-attribute files naming a term must be refused" >&2
      exit 1
    fi
    refused 'pushed binary attribute' 'private term found in a.attr:1'
    refused 'pushed diff attribute' 'private term found in b.nd:1'

    # A merge is judged against its first parent: a term that only the merge
    # introduces is found, and a clean merge of clean branches passes.
    rm -rf "$TMPDIR/ptmerge"
    mkdir "$TMPDIR/ptmerge"
    cd "$TMPDIR/ptmerge"
    git init -q -b main
    git config user.name fixture
    git config user.email fixture@example.invalid
    printf 'base\n' > m.txt
    git add m.txt
    git commit -q -m base
    git checkout -q -b side
    printf 'side\n' > s.txt
    git add s.txt
    git commit -q -m side
    git checkout -q main
    printf 'main\n' > n.txt
    git add n.txt
    git commit -q -m main
    pre=$(git rev-parse HEAD)
    git checkout -q -b clean-merge
    git merge -q --no-ff -m 'clean merge' side
    clean_merge=$(git rev-parse HEAD)
    git checkout -q main
    git merge -q --no-ff --no-commit side
    printf 'says %s\n' "$term" > evil.txt
    git add evil.txt
    git commit -q -m 'merge'
    ptpush "$zero" "$clean_merge" >"$TMPDIR/pt.out" 2>&1 \
      || { echo "a clean merge must pass" >&2; cat "$TMPDIR/pt.out" >&2; exit 1; }
    if ptpush "$pre" "$(git rev-parse HEAD)" >"$TMPDIR/pt.out" 2>&1; then
      echo "a merge that introduces a term must be refused" >&2
      exit 1
    fi
    refused 'evil merge' 'private term found in evil.txt:1'

    # Tag messages leave the machine with the tag, and a tag that names
    # something other than a commit is not something this scan can judge.
    git checkout -q clean-merge
    git tag -a -m 'release notes' vclean
    git tag -a -m "release $term" vterm
    git tag blob-tag "$(git rev-parse HEAD:s.txt)"
    ptpush "$zero" "$(git rev-parse refs/tags/vclean)" origin refs/tags/vclean >"$TMPDIR/pt.out" 2>&1 \
      || { echo "a clean annotated tag must pass" >&2; cat "$TMPDIR/pt.out" >&2; exit 1; }
    vterm=$(git rev-parse refs/tags/vterm)
    if ptpush "$zero" "$vterm" origin refs/tags/vterm >"$TMPDIR/pt.out" 2>&1; then
      echo "a tag message naming a term must be refused" >&2
      exit 1
    fi
    refused 'tag message' "private term found in tag message $(git rev-parse --short "$vterm")"
    if ptpush "$zero" "$(git rev-parse refs/tags/blob-tag)" origin refs/tags/blob-tag >"$TMPDIR/pt.out" 2>&1; then
      echo "a tag that does not peel to a commit must be refused" >&2
      exit 1
    fi
    grep -q 'does not point to a commit' "$TMPDIR/pt.out" \
      || { echo "the refusal must say the ref is not a commit" >&2; cat "$TMPDIR/pt.out" >&2; exit 1; }

    # The same newline name in a pushed commit.
    printf 'clean\n' > "$nlname"
    git add .
    git commit -q -m 'add newline name'
    if ptpush "$(git rev-parse HEAD~1)" "$(git rev-parse HEAD)" >"$TMPDIR/pt.out" 2>&1; then
      echo "a pushed file name with a newline and a private term must be refused" >&2
      exit 1
    fi
    grep -q 'private term found in a file name (commit ' "$TMPDIR/pt.out" \
      || { echo "the push refusal must name a file name" >&2; cat "$TMPDIR/pt.out" >&2; exit 1; }
    if grep -qi placeholder "$TMPDIR/pt.out"; then
      echo "the newline file name refusal must not echo the term" >&2
      cat "$TMPDIR/pt.out" >&2
      exit 1
    fi

    mkdir "$out"
  ''
