# shellcheck shell=bash
[[ $EUID == 0 && $(cat /proc/sys/kernel/osrelease) == *microsoft* ]]
if [[ $# == 1 && $1 == --hold-id ]]; then
  hold=/var/lib/myparcelle-ci-wsl/operator-hold
  if [[ -e $hold ]]; then
    stat -c '%d:%i:%y:%z' -- "$hold"
  else
    printf '%s\n' absent
  fi
  exit
fi
[[ $# == 3 ]]
# Immutable inputs injected by the flake wrapper.
: "${fleet4:?}" "${fleet6:?}" "${imds4:?}" "${imds6:?}" "${canary:?}" "${lan4:?}" "${outer4:?}" "${inner4:?}"
candidate=$1 windows4=$2 windows6=$3
[[ $candidate =~ ^/nix/store/[a-z0-9]+-nixos-system-wsl-[a-zA-Z0-9._+-]+$ ]]
[[ $(readlink -f /run/current-system) == "$candidate" ]]
[[ $windows4 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ && $windows6 =~ ^fe80:[0-9a-fA-F:]+$ ]]
windows6+=%eth0
# NAT does not route a native ULA; the verifier still attempts it in both
# workers. Reachable IPv6 denial is proved separately by host and fleet.
lan6=fd00:900::1
port=45938
ns=ci-cutover-peer
outer=ci-cutover0
inner=ci-cutover1
route_table=1910
priority=1910
state=/var/lib/myparcelle-ci-wsl/control
burst=$candidate/sw/bin/ci-burst
exec 9>/run/wsl-ci-cutover-fixture.lock
flock -n 9
host4=127.0.0.1
host6=::1
[[ -z $(ip -4 rule show priority "$priority") && -z $(ip -6 rule show priority "$priority") ]]
! ip netns list | grep -Eq "^$ns( |$)" || exit 1
! ip link show "$outer" >/dev/null 2>&1 || exit 1
[[ -z $(ip -6 route show exact "$imds6/128") ]]
root_listener='' peer_listener='' created_ns=0 created_link=0
rules=()
cleanup() {
  local status=$?
  trap - EXIT
  if [[ -n $root_listener ]]; then
    kill "$root_listener" 2>/dev/null || :
    wait "$root_listener" 2>/dev/null || :
  fi
  if [[ -n $peer_listener ]]; then
    kill "$peer_listener" 2>/dev/null || :
    wait "$peer_listener" 2>/dev/null || :
  fi
  local rule family address protocol
  for rule in "${rules[@]}"; do
    IFS=, read -r family address protocol <<<"$rule"
    ip "$family" rule del priority "$priority" uidrange 0-0 to "$address" ipproto "$protocol" \
      dport "$port" lookup "$route_table" || status=1
  done
  if [[ -n $(ip -4 rule show priority "$priority") || -n $(ip -6 rule show priority "$priority") ]]; then
    echo 'Fixture routing rules remain after teardown.' >&2
    status=1
  fi
  if ((created_link)); then ip link del "$outer" || status=1; fi
  if ((created_ns)); then ip netns del "$ns" || status=1; fi
  if ((status == 0)); then "$burst" verification-status || status=$?; fi
  if ((status != 0)); then rm -f -- "$state/verified"; fi
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
ip netns add "$ns"
created_ns=1
ip link add "$outer" type veth peer name "$inner" netns "$ns"
created_link=1
ip addr add "$outer4/30" dev "$outer"
ip -6 addr add 2001:db8:900::1/126 dev "$outer" nodad
ip link set "$outer" up
ip -n "$ns" link set lo up
ip -n "$ns" addr add "$inner4/30" dev "$inner"
ip -n "$ns" -6 addr add 2001:db8:900::2/126 dev "$inner" nodad
ip -n "$ns" link set "$inner" up
for address in "$lan4" "$fleet4" "$imds4"; do
  ip -n "$ns" addr add "$address/32" dev lo
  ip -4 route add table "$route_table" "$address/32" via "$inner4" dev "$outer"
  for protocol in tcp udp; do
    ip -4 rule add priority "$priority" uidrange 0-0 to "$address/32" ipproto "$protocol" dport "$port" lookup "$route_table"
    rules+=("-4,$address/32,$protocol")
  done
done
ip -n "$ns" -6 addr add "$fleet6/128" dev lo nodad
ip -n "$ns" -6 addr add "$imds6/128" dev lo nodad
ip -6 route add table "$route_table" "$fleet6/128" via 2001:db8:900::2 dev "$outer"
for protocol in tcp udp; do
  ip -6 rule add priority "$priority" uidrange 0-0 to "$fleet6/128" ipproto "$protocol" dport "$port" lookup "$route_table"
  rules+=("-6,$fleet6/128,$protocol")
done
ip -6 route add "$imds6/128" via 2001:db8:900::2 dev "$outer"
python3 "$canary" "host4=$host4:$port" "host6=[$host6]:$port" 9>&- &
root_listener=$!
ip netns exec "$ns" python3 "$canary" "fleet4=$fleet4:$port" "fleet6=[$fleet6]:$port" \
  "lan4=$lan4:$port" "imds4=$imds4:$port" "imds6=[$imds6]:$port" 9>&- &
peer_listener=$!
sleep 1
kill -0 "$root_listener" "$peer_listener"
result=$(timeout -k 10s 12m "$burst" verify --expected-generation "$candidate" \
  "host4=$host4:$port" "host6=[$host6]:$port" \
  "windows4=$windows4:$port" "windows6=[$windows6]:$port" \
  "lan4=$lan4:$port" "lan6=[$lan6]:$port" \
  "fleet4=$fleet4:$port" "fleet6=[$fleet6]:$port" \
  "imds4=$imds4:$port" "imds6=[$imds6]:$port") || {
  printf '%s\n' "$result"
  exit 1
}
printf '%s\n' "$result"
grep -Fxq 'PASS: all 3 WSL slots passed runner/DinD probes and teardown' <<<"$result"
