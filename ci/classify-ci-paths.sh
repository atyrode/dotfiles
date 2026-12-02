#!/usr/bin/env bash
# Read NUL-delimited repository-relative paths from stdin and write GitHub
# Actions outputs. An empty or unterminated listing keeps full verification.
#
# With --wsl-rehearsal it writes the one output `scenarios`, a JSON array of
# the WSL CI rehearsal scenario groups (checks/fleet/wsl-ci-rehearsal.nix) the
# paths require, instead of the native matrix.
set -euo pipefail

if [ "${1:-}" = --wsl-rehearsal ]; then
  # Each group is one matrix job (one pair of VMs). A group's flag is set by
  # the files its scenarios exercise:
  #   cold,warm,held  clean attestation: host and slot canaries, nft rules,
  #                   slot lifecycle, hold release, the one-time image fetch
  #   held-cold       strict warm preparation under an unchanged operator hold
  #   fetch-retry     image fetch (stalled registry) and its retry
  #   slot2-fault     a failed slot is cleaned up; the attestation resumes
  #   auto,autofail   the post-apply unit; fail closed (pool off and held)
  #   bandwidth       the pool's two ceilings, the traffic ledger, the fetch
  #   no-interop      no Windows session (WAITING), then the logon retry
  #   jobs            what a job downloads in a real slot, with and without the
  #                   warm set, against a byte budget; the next job's cleanliness
  # The isolation proof is cold,warm,held (every canary denied on the host and
  # in each slot), slot2-fault and auto,autofail (a failing slot leaves the
  # pool off and held). Anything that can change isolation, egress, the nft
  # rules or the slot lifecycle sets all three.
  cold=false held_cold=false fetch=false slot2=false auto=false bandwidth=false nointerop=false jobs=false
  saw_path=false
  every=false

  isolation() { cold=true slot2=true auto=true; }

  while IFS= read -r -d '' path; do
    [ -n "$path" ] || continue
    saw_path=true
    case "$path" in
      checks/fleet/wsl-ci-rehearsal-held*)
        held_cold=true
        ;;
      # Strict preparation's console entry, wrapper and hold identity.
      modules/nixos/myparcelle-ci-wsl-attest.sh | modules/nixos/myparcelle-ci-wsl-attest.nix | modules/nixos/myparcelle-ci-wsl-hold.sh)
        isolation
        held_cold=true
        ;;
      # Attestation, probes, canaries and slot lifecycle.
      modules/nixos/myparcelle-ci-wsl-attest-fixture.sh | modules/nixos/myparcelle-ci-wsl-attest-native.ps1 | \
        modules/nixos/myparcelle-ci-wsl-probe.sh | modules/nixos/myparcelle-ci-wsl-canary.py | \
        modules/nixos/myparcelle-ci-wsl-counts.sh | modules/nixos/myparcelle-ci-wsl-budget.nix | \
        modules/nixos/myparcelle-ci-wsl-slot-report.sh | \
        modules/nixos/myparcelle-ci-wsl-processes.py)
        isolation
        ;;
      # Slot lifecycle; it also loads the fetched archives.
      modules/nixos/myparcelle-ci-wsl-slots.sh)
        isolation
        held_cold=true fetch=true jobs=true
        ;;
      # verify_apply_interlock depends on apply.sh's refusal messages; a
      # nixpkgs bump changes the kernel, nftables and docker that isolation
      # relies on, so neither waits for the nightly run.
      pkgs/atyrode/lib/apply.sh | flake.lock)
        isolation
        ;;
      modules/nixos/myparcelle-ci-wsl-images.py)
        cold=true held_cold=true fetch=true bandwidth=true jobs=true
        ;;
      modules/nixos/myparcelle-ci-wsl-auto.sh)
        isolation
        nointerop=true
        ;;
      modules/nixos/myparcelle-ci-wsl-report.sh)
        auto=true nointerop=true bandwidth=true
        ;;
      # Runs only on the Windows host's dev machine (dev-host-services.nix);
      # its flake check covers it and no rehearsal scenario reads it.
      modules/nixos/myparcelle-ci-wsl-autoscale.py)
        ;;
      # The rest of the WSL CI surface (the module with its nft rules and
      # units, the ci-burst entry point, the rehearsal itself, this
      # classifier) and every other input the module and rehearsal read (the
      # machine addresses that build the egress deny set, the runner image
      # pins, the Tern overlay and its keys, the fleet prefix), and any file
      # that has no mapping
      # above fail safe to every scenario.
      .github/workflows/wsl-ci-rehearsal.yml | ci/classify-ci-paths.sh | checks/fleet/wsl-ci-rehearsal* | \
        checks/fleet/wsl-ci-attest.nix | fleet/machines/wsl/* | modules/nixos/myparcelle-ci-wsl* | \
        fleet/machines/ci-01/address.nix | fleet/machines/dev-01/address.nix | \
        fleet/machines/dev-01/tern-network.json | fleet/tern-workspace.nix | fleet/wsl-tern-host.nix | \
        modules/nixos/myparcelle-ci-images.nix | \
        vars/per-machine/dev-01/wireguard-network-fleet/prefix/value | \
        vars/per-machine/*/tern-workspace-wireguard/publickey/value | \
        vars/per-machine/*/wireguard-network-fleet/*)
        every=true
        ;;
      # Outside the WSL CI surface (including the unit-test scripts under
      # checks/fleet, which flake checks run).
      *)
        ;;
    esac
  done

  if ! "$saw_path" || [ -n "$path" ]; then
    every=true
  fi
  if "$every"; then
    cold=true held_cold=true fetch=true slot2=true auto=true bandwidth=true nointerop=true jobs=true
  fi

  groups=()
  "$cold" && groups+=('"cold,warm,held"')
  "$held_cold" && groups+=('"held-cold"')
  "$fetch" && groups+=('"fetch-retry"')
  "$slot2" && groups+=('"slot2-fault"')
  "$auto" && groups+=('"auto,autofail"')
  "$bandwidth" && groups+=('"bandwidth"')
  "$nointerop" && groups+=('"no-interop"')
  "$jobs" && groups+=('"jobs"')
  list=$(
    IFS=,
    printf '%s' "${groups[*]:-}"
  )
  printf 'scenarios=[%s]\n' "$list"
  exit 0
fi

code=false
darwin=false
saw_path=false

while IFS= read -r -d '' path; do
  [ -n "$path" ] || continue
  saw_path=true

  case "$path" in
    # Documentation-only changes are guarded by docs-drift-guard.sh before the
    # full matrix is skipped.
    README.md | docs/*)
      ;;

    # This module contributes configuration only when pkgs.stdenv.hostPlatform.isLinux.
    # The Linux CI legs still evaluate it; native Darwin has no affected
    # configuration to verify.
    modules/home/desktop/linux.nix)
      code=true
      ;;

    # Imported only by the ci-01 NixOS constructor in lib/configurations.nix.
    # Other NixOS files, including the constructor, are not allowlisted here.
    modules/nixos/myparcelle-ci-ci-01.nix)
      code=true
      ;;

    # Every other path is shared, Darwin-specific, or not yet proven inert.
    # New paths must opt in here only after establishing their platform scope.
    *)
      code=true
      darwin=true
      ;;
  esac
done

if ! "$saw_path" || [ -n "$path" ]; then
  code=true
  darwin=true
fi

printf 'code=%s\ndarwin=%s\n' "$code" "$darwin"
