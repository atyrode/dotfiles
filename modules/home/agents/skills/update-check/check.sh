#!/usr/bin/env bash
# Prints one line per update of the fast-moving tools the operator relies on
# that has not yet been put to the operator, or says there is nothing to do.
# It asks GitHub through the authenticated `gh` and changes no pin, package or
# machine. Pins are read from each owner's default branch, not a checkout.
#
# Whether a candidate was already put to the operator is kept in a user-local
# ledger, $XDG_STATE_HOME/atyrode/update-check/offered (default
# ~/.local/state/...), one candidate identity per line. A candidate is printed
# once on this machine, to whichever session claims it first under a lock, so
# later and concurrent sessions stay silent about it until it changes: a new
# release, a different pin, a different version on this machine, another
# pending pull request or another merge state. The ledger only records that
# the question was put. It never records an answer and is never approval.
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
case "${XDG_STATE_HOME:-}" in
  /*) state_base="$XDG_STATE_HOME" ;;
  *) state_base="$HOME/.local/state" ;;
esac
state_dir="$state_base/atyrode/update-check"
(umask 077 && mkdir -p "$state_dir")
if [ -L "$state_dir" ] || [ ! -d "$state_dir" ] || [ ! -O "$state_dir" ]; then
  echo "update-check: $state_dir is not a directory this user owns" >&2
  exit 1
fi
chmod 700 "$state_dir"
ledger="$state_dir/offered"
lock="$state_dir/lock"
keep=200

# The lock is a symlink whose target is the time it was taken: created in one
# atomic step, so a holder that dies leaves a lock that says how old it is.
# Held only while the ledger is read and appended, never across the network.
locked=0
release() {
  if [ "$locked" -eq 1 ]; then
    rm -f "$lock"
    locked=0
  fi
}
trap release EXIT
tries=0
while ! ln -s "$(date +%s)" "$lock" 2>/dev/null; do
  tries=$((tries + 1))
  if [ "$tries" -ge 100 ]; then
    echo "update-check: ledger lock is held" >&2
    exit 1
  fi
  taken="$(readlink "$lock" 2>/dev/null || true)"
  case "$taken" in
    '' | *[!0-9]*) ;;
    *)
      if [ $(($(date +%s) - taken)) -gt 30 ]; then
        # Take a dead holder's lock aside; only one waiter wins the rename.
        if mv "$lock" "$lock.stale.$$" 2>/dev/null; then
          rm -f "$lock.stale.$$"
        fi
        continue
      fi
      ;;
  esac
  sleep 0.1
done
locked=1

touch "$ledger"
chmod 600 "$ledger"
fresh=""
claimed=""
while IFS="$tab" read -r key text; do
  [ -n "$key" ] || continue
  if ! grep -qxF -- "$key" "$ledger"; then
    claimed="$claimed$key
"
    fresh="$fresh$text
"
  fi
done <<EOF_CANDIDATES
$candidates
EOF_CANDIDATES

if [ -z "$fresh" ]; then
  release
  echo "updates: nothing new (every candidate was already put to the operator; --all lists them)"
  exit 0
fi

printf '%s' "$claimed" >>"$ledger"
if [ "$(wc -l <"$ledger")" -gt "$keep" ]; then
  tail -n "$keep" "$ledger" >"$ledger.tmp"
  mv "$ledger.tmp" "$ledger"
fi
release
printf '%s' "$fresh"
