#!@bash@
# shellcheck shell=bash
# git's credential helper for the agents' pushes through their GitHub App
# (./github-agent-broker.py, POST /git-credential): for https://github.com/OWNER/REPO
# (git configured with credential.useHttpPath) it asks the broker's socket for
# OWNER, which answers only the Unix users it lists, with a token for that one
# repository (contents and workflows write). Anything else, or a refusal,
# prints nothing: git then has no credential and the push fails.
set -u
[[ ${1:-} == get ]] || exit 0
request=$(cat)
protocol='' host='' path=''
while IFS='=' read -r name value; do
  case $name in protocol) protocol=$value ;; host) host=$value ;; path) path=$value ;; esac
done <<<"$request"
[[ $protocol == https && ${host,,} == github.com && $path == */* ]] || exit 0
owner=${path%%/*}
socket=@brokers@/${owner,,}.sock
[[ -S $socket ]] || exit 0
# --disable first: the user's curlrc must not trace or redirect the answer.
exec @curl@ --disable --silent --fail --max-time 30 --unix-socket "$socket" \
  -H 'Content-Type: text/plain' --data-binary "$request" http://github-agent-broker/git-credential
