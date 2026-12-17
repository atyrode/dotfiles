# shellcheck shell=bash
# The registrar command (modules/nixos/myparcelle-ci-registrar-command.nix) against a fake `ssh` that says what
# the test tells it to: how each way of failing is reported to the caller. 75 only when no request was made, 124
# when the answer is not known, 255 for ssh's refusals, the forced command's own status otherwise.
#
#   bash ci-host-registrar-command-test.bash COMMAND
# The environment names the fake's state directory, T, and the key file the command is built for, KEY.
set -euo pipefail
command=$1
: "${T:?}" "${KEY:?}"
die() {
  echo "FAIL: $*" >&2
  exit 1
}
mkdir -p "$(dirname "$KEY")"
echo placed >"$KEY"

# ssh RC STDERR [STDOUT]: what the fake ssh does, then one call of the command.
ssh() {
  printf '%s' "$1" >"$T/ssh-rc"
  printf '%s\n' "$2" >"$T/ssh-stderr"
  printf '%s' "${3:-}" >"$T/ssh-stdout"
  rm -f "$T/ssh-argv"
  status=0
  out=$("$command" list 2>"$T/err") || status=$?
}
expect() {
  local want=$1
  shift
  ssh "$@"
  [[ $status == "$want" ]] || die "$want expected, $status given, for: $2"
}

# The answer is stdout's, whatever stderr says; ssh is told the account, the key and the pinned host.
ssh 0 "" '{"runners":[]}'
[[ $status == 0 && $out == '{"runners":[]}' ]] || die "the answer was not passed through: $status $out"
for argument in 'ci-reg-ci-03@dev' "$KEY" 'StrictHostKeyChecking=yes'; do
  grep -qF -e "$argument" "$T/ssh-argv" || die "ssh was not given $argument: $(cat "$T/ssh-argv")"
done
[[ $(tail -n 1 "$T/ssh-argv") == list ]] || die "the verb was not the last argument"

# 75: nothing reached the forced command.
for message in \
  'ssh: connect to host dev port 22: Connection refused' \
  'ssh: connect to host dev port 22: Connection timed out' \
  'ssh: connect to host dev port 22: No route to host' \
  'ssh: connect to host dev port 22: Network is unreachable' \
  'ssh: Could not resolve hostname dev: Name or service not known' \
  'Connection timed out during banner exchange' \
  'kex_exchange_identification: read: Connection reset by peer' \
  'kex_exchange_identification: Connection closed by remote host' \
  'Connection closed by 2001:db8::1 port 22' \
  'Connection reset by 2001:db8::1 port 22'; do
  expect 75 255 "$message"
done
# curl 7, from the forced command: the broker's socket could not be connected to, no request was made.
expect 75 7 'curl: (7) Failed to connect'

# 124: the connection was lost once the command was dispatched, or the broker was reached and did not answer whole.
for message in \
  $'Read from remote host dev: Connection reset by peer\nConnection to dev closed.' \
  'Read from remote host dev: Connection timed out' \
  'client_loop: send disconnect: Broken pipe' \
  'client_loop: send disconnect: Connection reset' \
  'packet_write_wait: Connection to 2001:db8::1 port 22: Broken pipe' \
  'Connection to dev closed by remote host.'; do
  expect 124 255 "$message"
done
for curl in 28 52 55 56; do
  expect 124 "$curl" "curl: ($curl) did not answer whole"
done

# ssh's own refusals stay loud, and a message is no excuse: a refused key or host key is 255, not an outage.
expect 255 255 'Host key verification failed.'
expect 255 255 'ci-reg-ci-03@dev: Permission denied (publickey).'
expect 255 255 'something ssh has never said'
# The forced command's own statuses pass through, with its message.
expect 64 64 'Only mint NAME, find NAME, list, delete ID and drain ID are available on this SSH endpoint.'
grep -q 'Only mint NAME' "$T/err" || die "the refusal line was not passed on"
expect 1 1 'whatever'

# The bound: an ssh that does not come back is 124 (timeout), and the answer is not known.
touch "$T/ssh-hang"
start=$SECONDS
ssh 0 ""
rm -f "$T/ssh-hang"
[[ $status == 124 ]] || die "a hung ssh gave $status"
((SECONDS - start < 20)) || die "the bound did not hold: $((SECONDS - start)) s"

# No key placed: refused before ssh is run.
rm -f "$KEY" "$T/ssh-argv"
status=0
"$command" list 2>"$T/err" || status=$?
[[ $status == 1 && ! -e $T/ssh-argv ]] || die "a missing key ran ssh or gave $status"
grep -q 'is not placed' "$T/err" || die "no message for a missing key"
echo "ci-host-registrar-command: ok"
