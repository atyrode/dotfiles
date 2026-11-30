# shellcheck shell=bash
canary_stats() {
  local item tag endpoint response started
  for item; do
    tag=${item%%=*}
    endpoint=${item#*=}
    started=$SECONDS
    if ! response=$(curl -q --noproxy '*' --fail --silent --show-error --max-time 5 "http://$endpoint/counts"); then
      printf 'canary unreachable: %s %s after %ss (5s budget)\n' "$tag" "$endpoint" "$((SECONDS - started))" >&2
      return 1
    fi
    if ! jq -ce --arg tag "$tag" --arg endpoint "$endpoint" '
      select(.name == $tag and all(.tcp, .udp; type == "number" and . >= 0 and floor == .)
        and (.event | type == "string")) | {name, tcp, udp, event, endpoint:$endpoint}
    ' <<<"$response"; then
      printf 'canary malformed snapshot: %s %s\n' "$tag" "$endpoint" >&2
      return 1
    fi
  done
}

check_canary_stats() {
  local phase=$1 before=$2 after report
  shift 2
  after=$(canary_stats "$@") || return 1
  report=$(jq -nr --arg before "$before" --arg after "$after" --arg phase "$phase" '
    def rows: split("\n") | map(fromjson);
    ($before | rows) as $b | ($after | rows) as $a |
    range($a|length) as $i | $a[$i] as $new | $b[$i] as $old |
    if $new.tcp < $old.tcp or $new.udp < $old.udp then
      "canary counters regressed: \($new.name) \($new.endpoint)"
    elif $new.tcp > $old.tcp or $new.udp > $old.udp then
      "\($phase): probes reached a listener: \($new.name) \($new.endpoint) TCP \($old.tcp)->\($new.tcp) UDP \($old.udp)->\($new.udp); listener event: \($new.event)"
    else empty end
  ') || return 1
  if [[ -n $report ]]; then
    printf '%s\n' "$report" >&2
    return 1
  fi
}
