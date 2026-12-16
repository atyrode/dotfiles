# shellcheck shell=bash
# github-reviewer-review PR HEAD EVENT < BODY
#
# Submits one pull request review of tyrode-dev/myParcelle as the reviewer App
# (`myparcelle-reviewer`), through its broker socket. This is the one command
# dev-01's operator account may run as the dedicated reviewer account (sudoers
# rule in ./github-agent-broker.nix), because the socket serves that account
# alone. It checks its three arguments and the body before any request, refuses
# a head that is no longer the pull request's, and sends one review bound to the
# head examined. The broker still allows nothing else on that socket.
#
# PR     the pull request number.
# HEAD   the full 40-hex SHA of the head the review examined.
# EVENT  APPROVE, REQUEST_CHANGES or COMMENT.
# BODY   standard input: the review's text, required, at most 60000 bytes.
#
# `socket` is set by ./github-reviewer-review.nix.
# shellcheck disable=SC2154
usage() {
  echo 'usage: github-reviewer-review PR HEAD (APPROVE|REQUEST_CHANGES|COMMENT) < BODY' >&2
  exit 64
}
refuse() {
  echo "github-reviewer-review: $1" >&2
  exit 1
}
[[ $# == 3 ]] || usage
pr=$1
head=$2
event=$3
[[ $pr =~ ^[1-9][0-9]{0,8}$ ]] || refuse 'PR is a pull request number.'
[[ $head =~ ^[0-9a-f]{40}$ ]] || refuse 'HEAD is the full 40-character lower-case SHA of the head examined.'
case $event in
  APPROVE | REQUEST_CHANGES | COMMENT) ;;
  *) refuse 'EVENT is APPROVE, REQUEST_CHANGES or COMMENT.' ;;
esac
# Bytes, not characters; the sentinel keeps trailing newlines the substitution would drop.
export LC_ALL=C
body=$(head -c 60001 && printf x)
body=${body%x}
((${#body} <= 60000)) || refuse 'the body is over 60000 bytes.'
[[ $body =~ [^[:space:]] ]] || refuse 'the body (standard input) is the review text and cannot be empty.'

url=http://localhost/repos/tyrode-dev/myParcelle/pulls/$pr
broker() {
  curl -q --silent --show-error --max-time 60 --unix-socket "$socket" -H 'Host: api.github.com' -H 'Accept: application/vnd.github+json' --write-out '\n%{http_code}' "$@"
}
# One request's answer: the body in $answer, GitHub's status in $status.
call() {
  local raw
  raw=$(broker "$@") || refuse "the broker's socket ($socket) did not answer."
  status=${raw##*$'\n'}
  answer=${raw%$'\n'*}
}
failed() {
  local message
  message=$(jq -r '.message // empty' <<<"$answer" 2>/dev/null) || message=''
  logger -t github-reviewer-review -- "caller=${SUDO_USER:-unknown} pr=$pr head=$head event=$event refused status=$status" || :
  refuse "$1 answered $status${message:+: $message}"
}

call "$url"
[[ $status == 200 ]] || failed "reading pull request #$pr"
read -r state current < <(jq -r '[.state, .head.sha] | join(" ")' <<<"$answer")
[[ $state == open ]] || refuse "pull request #$pr is $state."
[[ $current == "$head" ]] || refuse "pull request #$pr is at ${current:0:12}, not ${head:0:12}: review the head it has now."

payload=$(jq -n --arg event "$event" --arg commit "$head" --arg body "$body" '{event: $event, commit_id: $commit, body: $body}')
call -X POST -H 'Content-Type: application/json' --data @- "$url/reviews" <<<"$payload"
[[ $status == 200 ]] || failed "submitting the review of #$pr"
logger -t github-reviewer-review -- "caller=${SUDO_USER:-unknown} pr=$pr head=$head event=$event submitted" || :
jq -r '"review \(.id) \(.state) on \(.commit_id): \(.html_url)"' <<<"$answer"
