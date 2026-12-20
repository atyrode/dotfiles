#!/usr/bin/env bash
# Prints unclaimed tool updates and an optional idle-checkout advisory, or
# says there is nothing to do. It never contacts the checkout daemon.
# It asks GitHub through the authenticated `gh` and changes no pin, package or
# machine. Pins are read from each owner's default branch, not a checkout.
#
# Whether a candidate was already claimed on this machine is kept in a user-local
# ledger, $XDG_STATE_HOME/atyrode/update-check/offered/ (default
# ~/.local/state/...): one symlink per entry, created atomically inside a
# private directory, so there is no lock to expire and nothing is rewritten.
# Each distinct set of current candidates is claimed as one round, and each
# candidate inside it as one key; whoever creates the entry prints, so later and
# concurrent sessions stay silent about it until it changes: a new release, a
# different pin, a different version on this machine, another pending pull
# request, another merge state or a new idle episode. A claim precedes output,
# so the guarantee is at most one claim and one emission per machine, not that
# an agent relayed them: if the claiming session ends first, nobody asks until
# the set changes. The ledger never records an answer and is never approval.
#
# `--all` lists every current candidate without reading or writing the ledger.
# Requires gh and jq; any failed query or unusable ledger fails the whole
# check without recording anything. Bash 3.2 compatible.
set -euo pipefail

mode=ask
case "${1:-}" in
  '') ;;
  --all) mode=all ;;
  *)
    echo "usage: check.sh [--all]" >&2
    exit 2
    ;;
esac

tab=$'\t'
candidates=""
candidate() { # key text
  candidates="$candidates$1$tab$2
"
}

raw() { # repo path
  gh api -H 'Accept: application/vnd.github.raw' "repos/$1/contents/$2"
}

# The same version line ci/update-pins.sh rewrites.
pinned=""
bump() { # name file release_repo tag_prefix
  local tag
  pinned="$(raw atyrode/dotfiles "$2" | sed -nE 's/^[[:space:]]*version = "([^"]+)";$/\1/p' | head -n 1)"
  tag="$(gh api "repos/$3/releases/latest" --jq .tag_name)"
  if [ "$pinned" != "${tag#"$4"}" ]; then
    candidate "bump $1 $pinned ${tag#"$4"}" \
      "$1 $pinned -> ${tag#"$4"}: atyrode/dotfiles $2"
  fi
}

# A machine behind the published pin needs activation, not another bump.
# The ledger is this machine's own, so the machine is not part of the key; what
# makes a machine line new is the version it runs or the pin it lags.
here() { # name version_on_this_machine
  if [ -n "$2" ] && [ "$2" != "$pinned" ]; then
    candidate "machine $1 $2 $pinned" \
      "$1 $2 on this machine, dotfiles main pins $pinned: activation"
  fi
}

bump omp pkgs/omp/default.nix can1357/oh-my-pi v
if command -v omp >/dev/null; then
  here omp "$(omp --version | sed -nE 's#^omp/##p')"
fi

bump codex pkgs/codex/default.nix openai/codex rust-v
if command -v codex >/dev/null; then
  here codex "$(codex --version | sed -nE 's/^codex-cli //p')"
fi

bump ovnfs pkgs/ovnfs/default.nix stencil-hq/ovnfs v

# An open bot bump is already proposed; its merge state says what it waits on,
# so a change of state is a new thing to know. GitHub answers UNKNOWN while it
# is still computing the state of a fresh or just-updated PR; that is not news.
pending="$(gh pr list -R atyrode/dotfiles --head bot/update-pins --state open \
  --json url,createdAt,mergeStateStatus \
  --jq '.[] | [.url, .createdAt[:10], .mergeStateStatus] | @tsv')"
while IFS="$tab" read -r url since state; do
  if [ -n "$url" ] && [ "$state" != UNKNOWN ]; then
    candidate "pending $url $state" \
      "pending $url open since $since, merge state $state"
  fi
done <<EOF_PENDING
$pending
EOF_PENDING

case "${XDG_STATE_HOME:-}" in
  /*) state_base="$XDG_STATE_HOME" ;;
  *) state_base="$HOME/.local/state" ;;
esac

# The observer, not this command, decides when a zero ends an episode. Unknown
# or stale observations must neither block updates nor rearm a previous notice.
idle_key=""
idle_checkouts() {
  local dir="$state_base/atyrode/ovnfs" file unsafe trusted record episode count
  file="$dir/idle.json"
  [ -f "$file" ] || return 0

  # Inspect just these paths, without following links or descending into state.
  unsafe=$(find "$state_base" "$state_base/atyrode" "$dir" -prune \
    \( ! -type d -o ! -uid "$EUID" -o -perm -020 -o -perm -002 \) -print) || return 0
  [ -z "$unsafe" ] || return 0
  trusted=$(find "$file" -prune -type f -uid "$EUID" -links 1 -size -4097c \
    \( -perm 600 -o -perm 400 \) -print) || return 0
  [ -n "$trusted" ] || return 0

  # Require three distinct top-level leaves and one object end. An ordinary
  # object parse would silently keep only the last value of a duplicate key.
  record=$(jq --stream -ers '
    def positive: type == "number" and . > 0 and . == floor;
    (now | floor) as $now |
    select(length == 4 and (.[3] | length == 1)) |
    .[:3] |
    select((map(.[0]) | sort) == [["episode"], ["idleCount"], ["observedAt"]]) |
    map({key: .[0][0], value: .[1]}) | from_entries |
    select((.observedAt | positive) and
      .observedAt <= $now and .observedAt >= ($now - 7 * 3600) and
      (.episode | positive) and .episode <= .observedAt and
      (.idleCount | positive)) |
    [.episode, .idleCount] | map(floor) | @tsv
  ' "$file") || return 0
  IFS="$tab" read -r episode count <<<"$record"
  idle_key="checkouts idle $episode"
  candidate "$idle_key" \
    "checkouts: $count with no writes for at least 24h; review with ovnfs ls --idle 24h"
}
idle_checkouts 2>/dev/null

if [ -z "$candidates" ]; then
  echo "updates: nothing to do"
  exit 0
fi

if [ "$mode" = all ]; then
  printf '%s' "$candidates" | cut -f2-
  exit 0
fi

# Ledger. Private to the user; refuse anything that is not a directory this
# user owns, so the state cannot be redirected or read by someone else.
state_dir="$state_base/atyrode/update-check"
ledger="$state_dir/offered"
private_dir() { # path: create it private, refuse one this user does not own
  (umask 077 && mkdir -p "$1")
  if [ -L "$1" ] || [ ! -d "$1" ] || [ ! -O "$1" ]; then
    echo "update-check: $1 is not a directory this user owns" >&2
    exit 1
  fi
  chmod 700 "$1"
}
private_dir "$state_dir"
private_dir "$ledger"
keep=200

digest() {
  if command -v sha256sum >/dev/null; then
    printf '%s' "$1" | sha256sum | cut -d' ' -f1
  else
    printf '%s' "$1" | shasum -a 256 | cut -d' ' -f1
  fi
}

# Creating a symlink either succeeds or finds the entry already there, in one
# step, so exactly one session claims an entry. Any other failure undoes this
# run's claims and fails the check, so a later session asks.
made=""
claim() { # name target: 0 when this call created it, 1 when it was already there
  if ln -s -- "$2" "$ledger/$1" 2>/dev/null; then
    made="$made $1"
    return 0
  fi
  if [ -L "$ledger/$1" ]; then
    return 1
  fi
  for name in $made; do
    rm -f "$ledger/$name"
  done
  echo "update-check: cannot record in $ledger" >&2
  exit 1
}

# Sessions that see the same candidates race for one round, so one of them tells
# the whole set; a session that sees a different set claims its own round, and
# the per-candidate keys still keep any single candidate from being told twice.
round="round-$(digest "$(printf '%s' "$candidates" | cut -f1)")"
active="$round"
if ! claim "$round" "$(date +%s)"; then
  echo "updates: nothing new (every candidate was already claimed on this machine; --all lists them)"
  exit 0
fi

fresh=""
while IFS="$tab" read -r key text; do
  [ -n "$key" ] || continue
  name="key-$(digest "$key")"
  if [ "$key" = "$idle_key" ]; then
    name="idle-$name"
  fi
  active="$active $name"
  if claim "$name" "$key"; then
    fresh="$fresh$text
"
  fi
done <<EOF_CANDIDATES
$candidates
EOF_CANDIDATES

if [ -z "$fresh" ]; then
  echo "updates: nothing new (every candidate was already claimed on this machine; --all lists them)"
else
  printf '%s' "$fresh"
fi

# Bound the history after the answer is out, keeping what is current however old
# it is, so an unresolved candidate is not told again for being long-standing.
# Failing to trim never changes what was said.
prune() {
  # shellcheck disable=SC2012 # mtime order; the names are fixed prefixes and hex
  ls -t "$ledger" | tail -n +"$((keep + 1))" | while read -r name; do
    # Keep the last idle claim across gaps in observation, even if a long
    # outage lets unrelated updates push it beyond the history limit.
    case "$name" in
      idle-*) [ -n "$idle_key" ] || continue ;;
    esac
    case " $active " in
      *" $name "*) ;;
      *) rm -f "$ledger/$name" ;;
    esac
  done
}
prune || true
