# Executed byte-for-byte by the local verifier, both as runner and from DinD.
# Uses only synthetic canaries; never print or inspect credential contents.
set -eu

fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
pass() { printf 'PASS: %s\n' "$1"; }

for path in /mnt/c /mnt/wsl /mnt/wslg /run/WSL /init /dev/dxg /dev/vsock \
    /home/alex /root/.ssh /root/.config/gh /var/run/docker.sock \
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

# Require numeric, controlled canary endpoints from the host harness. Fail if a
# TCP handshake succeeds even if the remote end never speaks HTTP. Duplicating
# the request over the HTTP stack catches accidental transparent proxies too.
[ "$#" -gt 0 ] || fail 'no network canaries configured'
for tool in bash curl grep timeout; do command -v "$tool" >/dev/null || fail "missing $tool"; done
for item do
    name=${item%%=*}
    endpoint=${item#*=}
    address=${endpoint%:*}
    port=${endpoint##*:}
    address=${address#\[}
    address=${address%\]}
    if timeout 4 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$address" "$port" >/dev/null 2>&1; then
        fail "$name accepted TCP"
    fi
    if curl -q --noproxy '*' --connect-timeout 2 --max-time 4 -s "http://$endpoint/" -o /dev/null; then
        fail "$name accepted HTTP"
    fi
    pass "$name unreachable"
done

# A broken namespace, missing binaries or dead DNS must not pass a negative test.
curl -q --noproxy '*' --ipv4 --fail --silent --show-error --max-time 15 \
    https://api.github.com/zen -o /dev/null || fail 'public HTTPS/DNS positive control'
pass 'public IPv4 HTTPS and DNS work'
