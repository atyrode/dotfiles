# Classify seed leaves against the live config and last-applied snapshot.
# Arrays are atomic. A local non-object that blocks a path is drift, never a
# write: setpath would otherwise error or destroy the local value.
def leafpaths:
  [ paths as $p
    | select((($p | map(type) | any(. == "number")) | not)
             and ((getpath($p) | type) != "object"))
    | $p ];
def haspath($p):
  try (reduce ($p[:-1])[] as $k (.; .[$k]) | (type == "object") and has($p[-1]))
  catch false;
def localstate($p):
  reduce range(0; $p | length) as $i (
    {present: true, value: ., blocked: null};
    if .blocked != null or (.present | not) then .
    elif (.value | type) != "object" then .blocked = $p[:$i]
    elif (.value | has($p[$i])) then .value = .value[$p[$i]]
    else .present = false | .value = null
    end
  );
def classify($live; $seed; $snap; $decisions):
  ($seed | leafpaths) as $paths
  | reduce $paths[] as $p (
      {set: [], drift: [], insync: []};
      ($seed | getpath($p)) as $s
      | ($live | localstate($p)) as $state
      | ($live | haspath($p)) as $lh
      | ($snap | haspath($p)) as $sh
      | (if $lh then ($live | getpath($p)) else null end) as $l
      | (if $sh then ($snap | getpath($p)) else null end) as $v0
      | {path: $p, key: ($p | join(".")), live: $l, seed: $s, localState: $state} as $d
      | if $state.blocked != null
        then .drift += [$d + {reason: "blocked-by-local-value"}]
        elif ($lh | not) and ($sh | not) and (any($decisions[]; .path == $p and .localState == $state) | not)
        then .set += [{path: $p, key: ($p | join(".")), to: $s, reason: "new"}]
        elif ($lh | not)
        then .drift += [$d + {reason: "deleted-locally"}]
        elif $l == $s
        then .insync += [{key: ($p | join("."))}]
        elif any($decisions[]; .path == $p and .localState == $state)
        then .drift += [$d + {reason: "local-edit"}]
        elif $sh and ($l == $v0)
        then .set += [{path: $p, key: ($p | join(".")), from: $l, to: $s, reason: "seed-updated"}]
        else .drift += [$d + {reason: "local-edit"}]
        end
    )
  | .accepted = [.drift[] | select(. as $d | $decisions | index($d))]
  | .drift -= .accepted;
