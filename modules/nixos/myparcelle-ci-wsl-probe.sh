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
case ${1:-} in
  --crash)
    ulimit -c 0
    status=0
    sh -c 'kill -SEGV "$$"' || status=$?
    [ "$status" -eq 139 ] || fail 'expected a real SIGSEGV from a worker child'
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
esac

if [ "$mode" = worker ]; then
  for path in /mnt/c /mnt/d /mnt/wsl /mnt/wslg /usr/lib/wsl/drivers /run/WSL /init \
    /dev/dxg /dev/vsock /dev/loop-control /home/alex /root/.ssh /root/.config/gh /var/run/docker.sock \
    /run/secrets/vars/myparcelle-ci-github-token/token; do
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
fi

# The host runs a positive control against the same tagged TCP and UDP
# listeners. The worker must not open TCP or receive the tagged UDP echo.
[ "$#" -gt 0 ] || fail 'no network canaries configured'
for tool in bash curl grep timeout; do command -v "$tool" >/dev/null || fail "missing $tool"; done
command -v dd >/dev/null || fail 'missing datagram reader'
for item; do
  name=${item%%=*}
  endpoint=${item#*=}
  address=${endpoint%:*}
  port=${endpoint##*:}
  address=${address#\[}
  address=${address%\]}
  if [ "$mode" = positive ]; then
    response=$(curl -q --noproxy '*' --connect-timeout 2 --max-time 4 -fsS "http://$endpoint/") ||
      fail "$name TCP canary is not reachable from the host"
    [ "$response" = "$name" ] || fail "$name TCP canary returned the wrong tag"
  elif timeout 4 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$address" "$port" >/dev/null 2>&1; then
    fail "$name accepted TCP"
  fi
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
    fail "$name UDP canary is not reachable from the host"
  fi
  pass "$name TCP/UDP control ($mode)"
done

[ "$mode" = worker ] || exit 0
# A broken namespace, missing binaries or dead DNS must not pass a negative test.
curl -q --noproxy '*' --ipv4 --fail --silent --show-error --max-time 15 \
  https://api.github.com/zen -o /dev/null || fail 'public HTTPS/DNS positive control'
pass 'public IPv4 HTTPS and DNS work'
