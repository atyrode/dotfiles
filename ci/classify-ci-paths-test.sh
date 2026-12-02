#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
classifier="${CLASSIFIER:-$repo_root/ci/classify-ci-paths.sh}"

assert_classification() {
  local expected actual
  expected="$1"
  shift
  actual="$(printf '%s\0' "$@" | bash "$classifier")"
  if [ "$actual" != "$expected" ]; then
    printf 'classification mismatch for: %s\nexpected:\n%s\nactual:\n%s\n' "$*" "$expected" "$actual" >&2
    return 1
  fi
}

assert_classification $'code=false\ndarwin=false' README.md docs/guide.md
assert_classification $'code=true\ndarwin=true' modules/darwin/default.nix
assert_classification $'code=true\ndarwin=true' flake.nix flake.lock
assert_classification $'code=true\ndarwin=true' modules/shared/capability-contract.nix
assert_classification $'code=true\ndarwin=true' pkgs/atyrode-preview/preview/parser.go
assert_classification $'code=true\ndarwin=true' checks/lints/docs-links.nix
assert_classification $'code=true\ndarwin=true' fleet/hosts.tsv
assert_classification $'code=true\ndarwin=true' .github/workflows/nix.yml
assert_classification $'code=true\ndarwin=false' modules/home/desktop/linux.nix
assert_classification $'code=true\ndarwin=false' modules/home/desktop/linux.nix docs/guide.md
assert_classification $'code=true\ndarwin=true' modules/home/desktop/linux.nix unknown/new-file
assert_classification $'code=true\ndarwin=false' modules/nixos/myparcelle-ci-ci-01.nix
assert_classification $'code=true\ndarwin=false' modules/nixos/myparcelle-ci-ci-01.nix docs/hosts.md
assert_classification $'code=true\ndarwin=true' lib/configurations.nix modules/nixos/myparcelle-ci-ci-01.nix
assert_classification $'code=true\ndarwin=true' modules/nixos/myparcelle-ci-ci-01.nix modules/nixos/unknown.nix
assert_classification $'code=true\ndarwin=true' modules/nixos/myparcelle-ci-ci-01.nix .github/workflows/nix.yml
assert_classification $'code=true\ndarwin=true' ci/classify-ci-paths.sh modules/nixos/myparcelle-ci-ci-01.nix
assert_classification $'code=true\ndarwin=true' modules/nixos/myparcelle-ci-ci-01.nix ci/classify-ci-paths-test.sh
assert_classification $'code=true\ndarwin=true' modules/nixos/myparcelle-ci-ci-01.nix modules/shared/previous-name.nix
assert_classification $'code=true\ndarwin=true' $'modules/nixos/myparcelle-ci-ci-01.nix\ndocs/hosts.md'
assert_classification $'code=true\ndarwin=true' unknown/new-file

empty_output="$(printf '' | bash "$classifier")"
if [ "$empty_output" != $'code=true\ndarwin=true' ]; then
  printf 'empty input must fail safe; got:\n%s\n' "$empty_output" >&2
  exit 1
fi

partial_output="$(printf 'docs/hosts.md\0modules/shared/partial' | bash "$classifier")"
if [ "$partial_output" != $'code=true\ndarwin=true' ]; then
  printf 'unterminated input must fail safe; got:\n%s\n' "$partial_output" >&2
  exit 1
fi

assert_scenarios() {
  local expected actual
  expected="$1"
  shift
  actual="$(printf '%s\0' "$@" | bash "$classifier" --wsl-rehearsal)"
  if [ "$actual" != "scenarios=$expected" ]; then
    printf 'scenario mismatch for: %s\nexpected: %s\nactual: %s\n' "$*" "$expected" "$actual" >&2
    return 1
  fi
}

all='["cold,warm,held","held-cold","fetch-retry","slot2-fault","auto,autofail","bandwidth","no-interop","jobs"]'
isolation='["cold,warm,held","slot2-fault","auto,autofail"]'
held_isolation='["cold,warm,held","held-cold","slot2-fault","auto,autofail"]'
assert_scenarios "$all" modules/nixos/myparcelle-ci-wsl.nix
assert_scenarios "$all" modules/nixos/myparcelle-ci-wsl-control.sh
assert_scenarios "$all" modules/nixos/myparcelle-ci-wsl-unmapped-new-file
assert_scenarios "$all" fleet/machines/wsl/address.nix
assert_scenarios "$all" .github/workflows/wsl-ci-rehearsal.yml
assert_scenarios "$all" checks/fleet/wsl-ci-rehearsal.nix
assert_scenarios "$all" ci/classify-ci-paths.sh
for input in fleet/machines/ci-01/address.nix fleet/machines/dev-01/address.nix fleet/machines/dev-01/tern-network.json \
  fleet/tern-workspace.nix fleet/wsl-tern-host.nix modules/nixos/myparcelle-ci-images.nix \
  vars/per-machine/dev-01/wireguard-network-fleet/prefix/value \
  vars/per-machine/macbook/tern-workspace-wireguard/publickey/value; do
  assert_scenarios "$all" "$input"
  assert_scenarios "$all" "$input" modules/nixos/myparcelle-ci-wsl-report.sh
done
assert_scenarios "$all" modules/nixos/myparcelle-ci-wsl-probe.sh modules/nixos/myparcelle-ci-wsl.nix
assert_scenarios "$all" modules/nixos/myparcelle-ci-wsl-probe.sh modules/nixos/myparcelle-ci-wsl-unmapped-new-file
assert_scenarios '["held-cold"]' checks/fleet/wsl-ci-rehearsal-held-fixture.nix
assert_scenarios "$held_isolation" modules/nixos/myparcelle-ci-wsl-attest.sh
assert_scenarios "$held_isolation" modules/nixos/myparcelle-ci-wsl-attest.nix
assert_scenarios "$isolation" modules/nixos/myparcelle-ci-wsl-probe.sh modules/nixos/myparcelle-ci-wsl-canary.py
assert_scenarios "$held_isolation" modules/nixos/myparcelle-ci-wsl-hold.sh docs/hosts.md
assert_scenarios '["cold,warm,held","held-cold","fetch-retry","slot2-fault","auto,autofail","jobs"]' modules/nixos/myparcelle-ci-wsl-slots.sh
assert_scenarios '["cold,warm,held","held-cold","fetch-retry","bandwidth","jobs"]' modules/nixos/myparcelle-ci-wsl-images.py
assert_scenarios '["cold,warm,held","slot2-fault","auto,autofail","no-interop"]' modules/nixos/myparcelle-ci-wsl-auto.sh
assert_scenarios '["auto,autofail","bandwidth","no-interop"]' modules/nixos/myparcelle-ci-wsl-report.sh
assert_scenarios "$all" \
  modules/nixos/myparcelle-ci-wsl-slots.sh modules/nixos/myparcelle-ci-wsl-report.sh
assert_scenarios "$all" vars/per-machine/ci-01/wireguard-network-fleet/prefix/secret
assert_scenarios "$isolation" pkgs/atyrode/lib/apply.sh
assert_scenarios "$isolation" flake.lock
assert_scenarios "$isolation" flake.lock pkgs/atyrode/lib/apply.sh docs/hosts.md
assert_scenarios "$all" flake.lock modules/nixos/myparcelle-ci-wsl.nix
assert_scenarios '[]' modules/nixos/myparcelle-ci-wsl-autoscale.py docs/hosts.md
assert_scenarios '[]' checks/fleet/wsl-ci-slots-test.sh
assert_scenarios "$all" modules/nixos/myparcelle-ci-wsl-autoscale.py modules/nixos/myparcelle-ci-wsl-control.sh

all_empty="$(printf '' | bash "$classifier" --wsl-rehearsal)"
partial_wsl="$(printf 'modules/nixos/myparcelle-ci-wsl-auto.sh' | bash "$classifier" --wsl-rehearsal)"
if [ "$all_empty" != "scenarios=$all" ] || [ "$partial_wsl" != "scenarios=$all" ]; then
  printf 'empty or unterminated WSL input must run every scenario; got:\n%s\n%s\n' "$all_empty" "$partial_wsl" >&2
  exit 1
fi
