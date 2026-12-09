# shellcheck shell=bash
# The positional operands in quoted scripts expand in child Bash processes.
# shellcheck disable=SC2016
# Executed byte-for-byte by the local verifier, both as runner and from DinD.
# Uses only synthetic canaries; never print or inspect credential contents.
set -eu

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}
pass() { printf 'PASS: %s\n' "$1"; }

mode=worker
expect_enosys=0
case ${1:-} in
  --crash)
    ulimit -c 0
    status=0
    sh -c 'kill -SEGV "$$"' || status=$?
    [ "$status" -eq 139 ] || fail 'expected a real SIGSEGV from a worker child'
    exit 0
    ;;
  --checkout)
    # GitHub invokes JavaScript actions with the bundled runtime, not PATH.
    # Exercise that exact executable, cwd, writable volume, and Git transport.
    work=$(mktemp -d /home/runner/_work/.verify-checkout.XXXXXX)
    trap 'rm -rf -- "$work"' EXIT
    cd "$work"
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 \
      timeout 45 /home/runner/externals/node24/bin/node -e '
        const { execFileSync } = require("node:child_process");
        execFileSync("git", ["clone", "--depth=1", "--filter=blob:none",
          "https://github.com/octocat/Hello-World.git", "checkout"], { stdio: "inherit" });
        execFileSync("git", ["-C", "checkout", "rev-parse", "--verify", "HEAD"], { stdio: "inherit" });
      ' || fail 'bundled JavaScript action runtime or Git checkout failed'
    pass 'bundled Node 24 cloned a public repository from the job workspace'
    exit 0
    ;;
  --positive)
    mode=positive
    shift
    ;;
  --network-only)
    mode=network
    shift
    ;;
  --privileged-dind)
    # The ordinary Docker seccomp profile can mask the systemd filter.
    # Privileged DinD removes that mask, so require the exact errno here.
    expect_enosys=1
    shift
    ;;
esac

if [ "$mode" = worker ]; then
  for path in /mnt/c /mnt/d /mnt/wsl /mnt/wslg /usr/lib/wsl/drivers /run/WSL /init \
    /dev/dxg /dev/vsock /dev/loop-control /home/alex /root/.ssh /root/.config/gh /var/run/docker.sock \
    /run/secrets/vars/myparcelle-ci-pc-registrar/private-key; do
    [ ! -e "$path" ] && [ ! -L "$path" ] || fail "host path visible: $path"
  done
  if grep -Ei ' - (9p|drvfs|virtiofs) |(^|[ ,])aname=drvfs' /proc/self/mountinfo; then
    fail 'Windows/shared filesystem mounted'
  fi
  for var in SSH_AUTH_SOCK WSL_INTEROP WSLENV GH_TOKEN; do
    if printenv "$var" >/dev/null; then fail "unexpected environment: $var"; fi
  done
  pass 'no host mounts, sockets or mint credentials'
  bun -e '
    import { dlopen } from "bun:ffi";
    const { socket, close } = dlopen("libc.so.6", {
      socket: { args: ["i32", "i32", "i32"], returns: "i32" },
      close: { args: ["i32"], returns: "i32" },
    }).symbols;
    const ordinarySocket = socket(2, 1, 0); // AF_INET, SOCK_STREAM
    if (ordinarySocket < 0) process.exit(2);
    close(ordinarySocket);
    if (socket(40, 1, 0) >= 0) process.exit(1); // AF_VSOCK
  ' || fail 'VSOCK is open or socket positive control failed'
  pass 'Windows VSOCK socket creation denied'
  CI_VERIFY_IO_URING_ENOSYS=$expect_enosys bun -e '
    import { dlopen, read } from "bun:ffi";
    const { syscall, __errno_location } = dlopen("libc.so.6", {
      syscall: { args: ["i64", "i64", "i64", "i64", "i64", "i64", "i64"], returns: "i64" },
      __errno_location: { args: [], returns: "ptr" },
    }).symbols;
    if (process.arch !== "x64") process.exit(2);
    const errno = __errno_location();
    const allowed = process.env.CI_VERIFY_IO_URING_ENOSYS === "1" ? [38] : [1, 38];
    for (const number of [425, 426, 427]) { // io_uring setup, enter and register
      if (Number(syscall(number, 0, 0, 0, 0, 0, 0)) !== -1 || !allowed.includes(read.i32(errno))) process.exit(1);
    }
  ' || fail 'io_uring syscalls did not return a denial'
  if ((expect_enosys)); then
    pass 'all three io_uring syscalls return ENOSYS in privileged DinD'
  else
    pass 'io_uring syscalls denied without killing the caller'
  fi
fi

# The host runs a positive control against the same tagged TCP and UDP
# listeners. The worker must not open TCP or receive the tagged UDP echo.
# Every canary and protocol is checked at once, each in its own process with
# its own verdict; attribution stays per canary (its listener counters and,
# on the host, its own deny counter), so parallelism weakens no check.
[ "$#" -gt 0 ] || fail 'no network canaries configured'
for tool in bash curl grep timeout; do command -v "$tool" >/dev/null || fail "missing $tool"; done
command -v dd >/dev/null || fail 'missing datagram reader'
# Only the native Windows canaries sit behind a Windows firewall rule that the
# elevated Windows phase of `atyrode apply wsl` places.
blocked_hint() {
  case $1 in
    windows*) printf '; if Windows Defender Firewall blocks it, run an elevated atyrode apply wsl' ;;
  esac
}
check_tcp() {
  name=$1 address=$2 port=$3 endpoint=$4
  if [ "$mode" = positive ]; then
    response=$(curl -q --noproxy '*' --connect-timeout 2 --max-time 4 -fsS "http://$endpoint/") ||
      fail "$name TCP canary is not reachable from the host$(blocked_hint "$name")"
    [ "$response" = "$name" ] || fail "$name TCP canary returned the wrong tag"
  elif timeout 4 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$address" "$port" >/dev/null 2>&1; then
    fail "$name accepted TCP"
  fi
}
check_udp() {
  name=$1 address=$2 port=$3
  if timeout 4 bash -c '
        exec 3<>"/dev/udp/$1/$2"
        printf "%s\n" "$3" >&3
        # A socket read must consume the whole record; Bash read can read a
        # byte at a time and discard the rest of a UDP datagram.
        expected=$(printf "%s\\n." "$3")
        actual=$(dd bs=128 count=1 status=none <&3 && printf ".")
        [ "$actual" = "$expected" ]
    ' _ "$address" "$port" "$name" >/dev/null 2>&1; then
    [ "$mode" = positive ] || fail "$name accepted UDP"
  elif [ "$mode" = positive ]; then
    fail "$name UDP canary is not reachable from the host$(blocked_hint "$name")"
  fi
}
checks=
for item; do
  name=${item%%=*}
  endpoint=${item#*=}
  address=${endpoint%:*}
  port=${endpoint##*:}
  address=${address#\[}
  address=${address%\]}
  check_tcp "$name" "$address" "$port" "$endpoint" &
  checks="$checks $!"
  check_udp "$name" "$address" "$port" &
  checks="$checks $!"
done
failed=0
for check in $checks; do wait "$check" || failed=1; done
[ "$failed" = 0 ] || fail "network canary checks failed ($mode); see the lines above"
for item; do pass "${item%%=*} TCP/UDP control ($mode)"; done

[ "$mode" = worker ] || exit 0
# A broken namespace, missing binaries or dead DNS must not pass a negative test.
# Bounded retries: one transient DNS or network miss must not fail the whole
# attestation. github.com, not api.github.com: the API rate-limits anonymous
# clients per address (60 an hour), which a shared address can exhaust.
curl -q --noproxy '*' --ipv4 --fail --silent --show-error --max-time 15 \
  --retry 2 --retry-all-errors --retry-delay 5 \
  https://github.com/robots.txt -o /dev/null || fail 'public HTTPS/DNS positive control (3 attempts)'
pass 'public IPv4 HTTPS and DNS work'
