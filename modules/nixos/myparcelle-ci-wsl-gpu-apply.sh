#!/usr/bin/env bash
# Second sitting. Preview the reviewed fleet generation, then prove the live slot.
set +ax
set -euo pipefail
# shellcheck source=modules/nixos/myparcelle-ci-wsl-gpu-console.sh
source "$(dirname -- "$0")/myparcelle-ci-wsl-gpu-console.sh"
require_elevated_gpu_console

printf '%s\n' 'Verifying the current dotfiles main commit.'
if ! remote=$(git -C "$(dirname -- "$0")" ls-remote --exit-code origin refs/heads/main) ||
  ! ref=$(gh api --hostname github.com repos/atyrode/dotfiles/commits/main --jq .sha) ||
  [[ ! $ref =~ ^[a-f0-9]{40}$ || $remote != "$ref"$'\t'refs/heads/main ]]; then
  printf '%s\n' 'Could not verify origin/main against atyrode/dotfiles on GitHub; nothing was applied.' >&2
  exit 1
fi
printf 'Verified dotfiles main: %s\n' "$ref"
printf '%s\n' "Preparing the disruption preview. Nix may take a few minutes; don't interrupt."
preview=$(atyrode apply wsl --ref "$ref" --preview-json --settings keep)
if ! jq -er '
  .disruption as $d |
  "Disruption: \($d.status).",
  "Current generation: \($d.currentGeneration)",
  "Candidate generation: \($d.candidateGeneration)",
  (if ($d.effects | length) == 0 then "No service changes." else
    ($d.effects[] | "  \(.scope):\(.service) — \(.action): \(.reason)") end),
  ($d.reasons[] | "  Refusal: \(.)"),
  "Windows readiness: \(if .windowsPlan.canApply then "ready" else "not ready" end)."
' <<<"$preview"; then
  printf '%s\n' 'Could not read the disruption report; nothing was applied.' >&2
  exit 1
fi
fingerprint=$(jq -er 'select(.disruption.status == "safe" and .windowsPlan.canApply == true) | .disruption.fingerprint' <<<"$preview") || {
  printf '%s\n' 'The preview did not authorize this switch; nothing was applied.' >&2
  exit 1
}
generation=$(jq -er '.disruption.candidateGeneration' <<<"$preview")
[[ $fingerprint =~ ^[a-f0-9]{64}$ && $generation =~ ^/nix/store/[a-z0-9]{32}-nixos-system-wsl-[A-Za-z0-9.+_-]+$ ]] || exit 1
printf '%s\n' 'This also enables the attested WSL CI burst so the live GPU slot can be checked. Any existing operator hold is preserved.'
IFS= read -r -p 'Apply this reviewed generation and prove the GPU? [y/N] ' consent
case $consent in
  y | Y | yes | YES) ;;
  *)
    printf '%s\n' 'No activation requested.'
    exit 0
    ;;
esac
if ! jq -e '.disruption.currentGeneration == .disruption.candidateGeneration' <<<"$preview" >/dev/null; then
  printf '%s\n' "Applying the reviewed generation and waiting for WSL CI attestation. This can take several minutes; don't interrupt."
  atyrode apply wsl --ref "$ref" --expected-disruption "$fingerprint" --settings keep
fi
if [[ $(readlink -f /run/current-system) != "$generation" ]]; then
  printf '%s\n' 'The active generation differs from the preview; GPU proof was not run.' >&2
  exit 1
fi
burst=/run/current-system/sw/bin/ci-burst
status=$("$burst" status 2>&1) || {
  printf '%s\n' "$status" 'Could not read the attestation status; GPU proof was not run.' >&2
  exit 1
}
printf '%s\n' "$status"
if ! awk -v generation="$generation" '
  $1 == "attest:" && $2 == "PASS" && $3 == "at" && $5 == "for" &&
    ($6 == generation || $6 == generation ";") { passed = 1 }
  END { exit !passed }
' <<<"$status"; then
  printf '%s\n' 'No attestation PASS for the previewed generation; GPU proof was not run.' >&2
  exit 1
fi
# The controller checks again under the same lease that excludes apply,
# including when the preview said the candidate was already active.
printf '%s\n' 'Waiting up to three minutes for the live GPU proof.'
"$burst" gpu-proof "$generation"
