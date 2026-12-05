#!/usr/bin/env bash
# Run only by the operator from the managed WSL console in a fresh dotfiles checkout.
set +ax
set -euo pipefail
[[ -t 0 ]] || {
  printf 'Run this from the managed terminal, not a pipe.\n' >&2
  exit 64
}
cd -- "$(git -C "$(dirname -- "$0")" rev-parse --show-toplevel)"
unset token
cleanup() { unset token; }
trap cleanup EXIT
IFS= read -r -s -p 'Fine-grained GitHub token (org Self-hosted runners: write): ' token
printf '\n' >&2
[[ $token =~ ^github_pat_[[:alnum:]_]{30,}$ ]] || {
  printf 'Not a fine-grained GitHub token.\n' >&2
  exit 65
}
printf '%s' "$token" | clan vars set wsl myparcelle-ci-wsl-gpu/token
