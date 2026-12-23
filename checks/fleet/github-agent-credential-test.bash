# shellcheck shell=bash
# The resolver myParcelle's guard runs before each agent gh call, against a
# fake broker. Enrolled: tyrode-dev (answers), atyrode (answers), broken
# (answers 503: no usable key), stopped (a socket nobody listens on), missing
# (no socket), unconfigured (answers, but has no gh configuration).
#   bash github-agent-credential-test.bash RESOLVER BROKERS
set -euo pipefail
resolver=$1
brokers=$2
rm -rf "$brokers" "$brokers-owners" "$brokers-gh"
mkdir -p "$brokers"
printf '%s\n' tyrode-dev atyrode broken stopped missing unconfigured >"$brokers-owners"
for o in tyrode-dev atyrode broken stopped missing; do
  mkdir -p "$brokers-gh/$o"
  printf 'http_unix_socket: %s\n' "$brokers/$o.sock" >"$brokers-gh/$o/config.yml"
done
python3 - "$brokers" <<'EOF' &
import os, sys, threading
from http.server import BaseHTTPRequestHandler
from socketserver import ThreadingMixIn, UnixStreamServer
class S(ThreadingMixIn, UnixStreamServer):
    daemon_threads = True
def handler(owner):
    class H(BaseHTTPRequestHandler):
        def do_GET(self):
            asked = self.path == "/health" and self.headers["Host"] == "github-agent-broker"
            ok = asked and owner in ("tyrode-dev", "atyrode", "unconfigured")
            body = '{"ok": true}' if ok else "nope"
            self.send_response(200 if ok else 503)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body.encode())
        def log_message(self, *_):
            pass
    return H
S(os.path.join(sys.argv[1], "stopped.sock"), handler("stopped")).server_close()
servers = [S(os.path.join(sys.argv[1], f"{o}.sock"), handler(o)) for o in ("tyrode-dev", "atyrode", "broken", "unconfigured")]
for server in servers[1:]:
    threading.Thread(target=server.serve_forever, daemon=True).start()
servers[0].serve_forever()
EOF
broker=$!
trap 'kill $broker' EXIT
for _ in $(seq 100); do
  [[ -S $brokers/broken.sock ]] && break
  sleep 0.1
done

expect() { [[ "$1" == "$2" ]] || {
  printf 'expected: %s\n     got: %s\n' "$2" "$1" >&2
  exit 1
}; }
# "<status> <exports on one line>"
resolve() {
  local out status=0
  out=$("$resolver" "$@" 2>"$TMPDIR/err") || status=$?
  printf '%s %s' "$status" "$(printf '%s' "$out" | tr '\n' ' ')"
}
o=tyrode-dev
# The broker's socket through a gh configuration, and a placeholder: never a token.
org="0 GH_CONFIG_DIR=$brokers-gh/${o} GH_TOKEN=github-agent-broker MYPARCELLE_GH_CREDENTIAL=app:${o} MYPARCELLE_GH_BROKER=proxy-v1"
user="0 GH_CONFIG_DIR=$brokers-gh/atyrode GH_TOKEN=github-agent-broker MYPARCELLE_GH_CREDENTIAL=app:atyrode MYPARCELLE_GH_BROKER=proxy-v1"
# No enrolled account to name: the first one listed, whose broker reads public repositories and refuses writes.
fallback=$org
refused="75 "

export GIT_CONFIG_GLOBAL=/dev/null HOME=$TMPDIR
mkdir -p "$TMPDIR/parcel" "$TMPDIR/other" "$TMPDIR/elsewhere" "$TMPDIR/ghe"
git -C "$TMPDIR/parcel" init -q
git -C "$TMPDIR/parcel" remote add origin git@github.com:tyrode-dev/myParcelle.git
git -C "$TMPDIR/other" init -q
git -C "$TMPDIR/other" remote add origin https://github.com/stencil-hq/ovnfs.git
git -C "$TMPDIR/ghe" init -q
git -C "$TMPDIR/ghe" remote add origin https://ghe.example/tyrode-dev/x.git

cd "$TMPDIR/parcel"
expect "$(resolve run list)" "$org"
expect "$(resolve -R atyrode/dotfiles run list)" "$user"
expect "$(resolve -R stencil-hq/ovnfs run list)" "$fallback"
grep -q 'not installed on stencil-hq: only public reads' "$TMPDIR/err"
# A call that names no account gets the first one listed, and says so.
expect "$(cd "$TMPDIR/elsewhere" && resolve search prs x)" "$fallback"
grep -q 'names no account: using .* on tyrode-dev' "$TMPDIR/err"
expect "$(resolve api repos/atyrode/dotfiles/pulls)" "$user"
expect "$(resolve api https://api.github.com/repos/atyrode/dotfiles/pulls)" "$user"
# gh fills `{owner}` from the repository context.
expect "$(resolve api 'repos/{owner}/{repo}/pulls')" "$org"
expect "$(GH_REPO=atyrode/dotfiles resolve api 'repos/{owner}/{repo}/pulls')" "$user"
expect "$(resolve api 'repos/:owner/:repo/pulls')" "$org"
expect "$(GH_REPO=atyrode/dotfiles resolve api repos/:owner/:repo/pulls)" "$user"
# Account names are case-insensitive.
expect "$(resolve api repos/ATyrode/dotfiles/pulls)" "$user"
expect "$(resolve -R Tyrode-Dev/myParcelle pr list)" "$org"
# Repository-shaped data is not a destination; only the API path or --repo is.
expect "$(resolve pr create --title repos/stencil-hq/x --body x)" "$org"
expect "$(resolve api -f q=repos/stencil-hq/x graphql)" "$org"
# Another host is refused; a repository named on one is no GitHub account's, and the App's token goes to GitHub alone
# (the broker refuses any other host).
expect "$(resolve api --hostname ghe.example repos/tyrode-dev/x)" "$refused"
grep -q 'on github.com alone' "$TMPDIR/err"
expect "$(GH_HOST=ghe.example resolve run list)" "$refused"
expect "$(resolve -R ghe.example/tyrode-dev/x run list)" "$fallback"
cd "$TMPDIR/ghe"
expect "$(resolve run list)" "$fallback"
cd "$TMPDIR/other"
expect "$(resolve run list)" "$fallback"
expect "$(resolve --repo=tyrode-dev/myParcelle run list)" "$org"
expect "$(GH_REPO=tyrode-dev/website resolve pr list)" "$org"
cd "$TMPDIR/elsewhere"
expect "$(resolve api /repos/tyrode-dev/myParcelle/actions/runs)" "$org"
expect "$(resolve -R https://github.com/tyrode-dev/myParcelle pr view 1)" "$org"
# A pull request or issue URL as the selector of a `pr` or `issue` command names its repository, over the checkout's
# remotes and --repo, as in gh.
cd "$TMPDIR/parcel"
expect "$(resolve pr comment https://github.com/atyrode/dotfiles/pull/1085 --body x)" "$user"
expect "$(resolve -R tyrode-dev/myParcelle issue comment https://GitHub.com/ATyrode/dotfiles/issues/3 -b x)" "$user"
expect "$(resolve pr view https://github.com/atyrode/dotfiles/pull/1)" "$user"
expect "$(resolve pr merge --squash https://github.com/atyrode/dotfiles/pull/1)" "$user"
expect "$(resolve issue close https://github.com/atyrode/dotfiles/issues/3)" "$user"
# Only the selector: the first argument, never an option's value.
expect "$(resolve issue edit 12 --parent https://github.com/atyrode/dotfiles/issues/3)" "$org"
expect "$(resolve issue edit --parent https://github.com/atyrode/dotfiles/issues/3 12)" "$org"
expect "$(resolve issue comment 12 https://github.com/atyrode/dotfiles/issues/3)" "$org"
expect "$(resolve pr comment https://github.com/atyrode/dotfiles/pull/1x -b x)" "$org"
expect "$(resolve pr comment https://github.com/atyrode/dotfiles/pull/1/files -b x)" "$user"
# `repo` commands name their repository as OWNER/REPO or a URL, over the checkout's remotes.
expect "$(resolve repo view atyrode/dotfiles)" "$user"
expect "$(resolve repo view -b feature/x atyrode/dotfiles)" "$user"
expect "$(resolve repo clone -u upstream https://github.com/atyrode/dotfiles.git out/dir -- --depth 1)" "$user"
expect "$(resolve repo sync --source stencil-hq/x atyrode/dotfiles)" "$user"
expect "$(resolve repo list atyrode --source)" "$user"
expect "$(resolve repo list --source atyrode)" "$user"
expect "$(resolve repo view)" "$org"
expect "$(resolve repo view --json name)" "$org"
expect "$(resolve repo rename new/name)" "$org"
expect "$(cd "$TMPDIR/elsewhere" && resolve repo clone tyrode-dev/myParcelle)" "$org"
# A text that starts with a dash is no `-R`, on a command with no option list either.
expect "$(resolve release create v1 -R atyrode/dotfiles --notes '- Refresh the docs')" "$user"
expect "$(resolve workflow run x.yml -fREF=main)" "$org"
expect "$(resolve release view -Ratyrode/dotfiles v1)" "$user"
# Only those selectors: a run or release argument is an ID or a tag, a search term no selector.
expect "$(resolve run view https://github.com/atyrode/dotfiles/actions/runs/9)" "$org"
expect "$(resolve search prs https://github.com/atyrode/dotfiles/pull/1)" "$org"
expect "$(resolve pr list https://github.com/atyrode/dotfiles/pull/1)" "$org"
# `read-file` and `read-dir` take a path in the repository, not a repository.
expect "$(resolve repo read-file docs/secrets.md -R atyrode/dotfiles)" "$user"
expect "$(resolve repo read-dir atyrode/notes)" "$org"
# A flag without a value on the command at hand takes nothing after it: a review text is never the selector.
expect "$(resolve pr review --comment -b 'https://github.com/atyrode/dotfiles/pull/1/files looks right')" "$org"
expect "$(resolve pr review -c -R atyrode/dotfiles 12)" "$user"
expect "$(resolve pr merge -r https://github.com/atyrode/dotfiles/pull/1)" "$user"
expect "$(resolve pr merge -sd https://github.com/atyrode/dotfiles/pull/1)" "$user"
expect "$(resolve pr view -c https://github.com/atyrode/dotfiles/pull/1)" "$user"
expect "$(resolve pr review --comment https://github.com/atyrode/dotfiles/pull/1 --body x)" "$user"
expect "$(resolve pr review 12 --comment -R atyrode/dotfiles --body x)" "$user"
expect "$(resolve pr review -a https://github.com/atyrode/dotfiles/pull/1)" "$user"
expect "$(resolve issue view -c https://github.com/atyrode/dotfiles/issues/3)" "$user"
# An option's value hides no selector, whichever the option.
expect "$(resolve repo list --limit 100 atyrode)" "$user"
expect "$(resolve repo list -L 100 --visibility public atyrode)" "$user"
expect "$(resolve repo ls --source atyrode)" "$user"
expect "$(resolve pr checks --interval 10 https://github.com/atyrode/dotfiles/pull/1)" "$user"
expect "$(resolve issue edit --type Bug https://github.com/atyrode/dotfiles/issues/3)" "$user"
# A branch is no repository.
expect "$(resolve pr view atyrode/dotfiles)" "$org"
# Option values are no selector, before or after it.
expect "$(resolve pr comment 12 --body https://github.com/atyrode/dotfiles/pull/1)" "$org"
expect "$(resolve pr comment -F https://github.com/atyrode/dotfiles/pull/1 12)" "$org"
expect "$(resolve pr merge --match-head-commit https://github.com/atyrode/dotfiles/pull/1 12)" "$org"
expect "$(resolve pr edit -t https://github.com/atyrode/dotfiles/pull/1 12)" "$org"

cd "$TMPDIR/elsewhere"
expect "$(resolve api orgs/tyrode-dev)" "$org"
expect "$(resolve api user)" "$fallback"
grep -q 'names no account' "$TMPDIR/err"
expect "$(resolve api 'repos/{owner}/{repo}/pulls')" "$fallback"

# Remotes of several accounts, one enrolled: which one gh would use is not guessed.
cd "$TMPDIR/parcel"
git remote add fork https://github.com/stencil-hq/myParcelle.git
expect "$(resolve pr list)" "$refused"
grep -q 'several accounts' "$TMPDIR/err"
expect "$(resolve -R tyrode-dev/myParcelle pr list)" "$org"
git remote remove fork
git remote add upstream https://github.com/Tyrode-Dev/myParcelle.git
expect "$(resolve pr list)" "$org"
git remote remove upstream
# A remote on another host (scp-style, like Clever Cloud's) is not an account.
git remote add clever git@push-n3-par-clevercloud-customers.services.clever-cloud.com:app_0000.git
git remote add deploy ssh://git@deploy.example:22/app.git
# An `@` in another host's path names no GitHub account either.
git remote add mirror https://deploy.example/a@github.com/stencil-hq/x.git
git remote add mirror2 ssh://git@deploy.example/user@github.com:stencil-hq/x.git
# scp without a user, on another host and on GitHub.
git remote add bare deploy.example:app.git
expect "$(resolve pr list)" "$org"
git remote remove clever
git remote remove deploy
git remote remove mirror
git remote remove mirror2
git remote remove bare
# Local remotes name no account.
git remote add local1 file:///stencil-hq/x.git
git remote add local2 /stencil-hq/x.git
git remote add local3 ../stencil-hq/x.git
git remote add local4 ATyrode/dotfiles.git
git remote add local5 file://github.com/stencil-hq/x.git
expect "$(resolve pr list)" "$org"
git remote remove local1
git remote remove local2
git remote remove local3
git remote remove local4
git remote remove local5
# GitHub's scp form without a user, as the only remote, names its account.
mkdir -p "$TMPDIR/scp"
git -C "$TMPDIR/scp" init -q
git -C "$TMPDIR/scp" remote add origin github.com:ATyrode/dotfiles.git
(cd "$TMPDIR/scp" && expect "$(resolve pr list)" "$user")

# An enrolled account whose broker fails, is stopped or has no socket: refused, never the operator's login.
cd "$TMPDIR/elsewhere"
for down in broken stopped missing unconfigured; do
  expect "$(resolve api "repos/$down/x")" "$refused"
  grep -q "broker did not answer for $down" "$TMPDIR/err"
done

# The user's curlrc does not reach the broker check.
printf 'trace-ascii %s\n' "$TMPDIR/curl-trace" >"$HOME/.curlrc"
expect "$(resolve api repos/tyrode-dev/x)" "$org"
test ! -e "$TMPDIR/curl-trace"
echo "github-agent-credential: ok"
