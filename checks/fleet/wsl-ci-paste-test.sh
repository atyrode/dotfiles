# shellcheck shell=bash
# Runs the operator's one-line install (the first fenced `bash -c` line of
# docs/hosts.md) against stub sudo, ci-burst, atyrode and readlink: the
# order of its steps, and what it prints and returns when each one fails.
# Usage: wsl-ci-paste-test.sh HOSTS_MD
set -euo pipefail
docs=$1
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
mkdir -p "$root/bin"
line=$(grep -m1 "^bash -c 'ka=" "$docs") || {
  echo 'FAILED: no paste line in docs/hosts.md' >&2
  exit 1
}
[[ $(grep -c "^bash -c 'ka=" "$docs") == 1 ]] || {
  echo 'FAILED: more than one paste line' >&2
  exit 1
}
line=${line//<merged commit SHA>/abc123}
line=${line//\/run\/current-system/$root/current}
for tool in sudo ci-burst atyrode sleep; do
  # shellcheck disable=SC2016 # The stub's own shell expands $ROOT and "$@".
  printf '#!%s\nprintf "%%s\\n" "%s $*" >>"$ROOT/calls"\nexec %s "$ROOT/stub-%s" "$@"\n' "$(command -v bash)" "$tool" "$(command -v bash)" "$tool" >"$root/bin/$tool"
  chmod +x "$root/bin/$tool"
done
# sudo runs what follows it, like the real one; -v and -n -v succeed.
cat >"$root/stub-sudo" <<'STUB'
case "$*" in
  '-v' | '-n -v') exit 0 ;;
esac
[ -z "${FAKE_SUDO_FAILS:-}" ] || exit 1
exec "$@"
STUB
: >"$root/stub-ci-burst"
cat >"$root/stub-atyrode" <<'STUB'
[ "${FAKE_APPLY:-ok}" = fail ] && exit 5
ln -sfn "/nix/store/new-$$" "$ROOT/current"
[ "${FAKE_APPLY:-ok}" = late ] && exit 7
exit 0
STUB
: >"$root/stub-sleep"
run() {
  # Usage: run [env...]; prints the exit status; output in $root/out.
  local status=0
  rm -f "$root/calls"
  ln -sfn /nix/store/old "$root/current"
  env "$@" ROOT="$root" PATH="$root/bin:$PATH" bash -c "$line" >"$root/out" 2>&1 </dev/null || status=$?
  printf '%s\n' "$status"
}
die() {
  cat "$root/out" "$root/calls" >&2 || :
  printf 'FAILED: %s\n' "$*" >&2
  exit 1
}

status=$(run FAKE_APPLY=ok)
calls=$(grep -v -e '^sleep' -e '^sudo -n -v' "$root/calls" | tr '\n' '|')
{ [[ $status == 0 ]] && grep -q 'WSL CI: APPLIED' "$root/out" &&
  [[ $calls == 'sudo -v|sudo ci-burst off --hold|ci-burst off --hold|atyrode apply wsl --ref abc123|' ]]; } || die 'the clean path'
status=$(run FAKE_APPLY=late)
{ [[ $status == 0 ]] && grep -q 'WSL CI: APPLIED' "$root/out" && grep -q 'apply exit 7' "$root/out"; } || die 'an apply that failed after activating'
status=$(run FAKE_SUDO_FAILS=1)
{ [[ $status == 1 ]] && grep -q 'WSL CI: STOPPED at ci-burst off --hold' "$root/out" && ! grep -q '^atyrode' "$root/calls"; } ||
  die 'a pool that could not be held'
status=$(run FAKE_APPLY=fail)
{ [[ $status == 1 ]] && grep -q 'WSL CI: STOPPED at atyrode apply (exit 5)' "$root/out" && grep -q 'sudo ci-burst release' "$root/out"; } ||
  die 'an apply that activated nothing'
echo 'PASS: the one-line install holds the pool, applies the revision, and says what it did or why it stopped'
