# One source for every attestation deadline. The receipt of 30 Nov 2026
# measured 81 s of host checks and 294 s per slot when each slot still pulled
# its images twice; the budgets keep about 1.4x headroom over those figures
# (loading from the local archive is shorter). Strict ordering is checked by
# checks/fleet/wsl-ci-attest.nix: orchestrator < probe timeout < listener
# lifetime < native kill timeout.
{ hostSeconds, slotSeconds }:
rec {
  inherit hostSeconds slotSeconds;
  orchestratorSeconds = hostSeconds + 3 * slotSeconds;
  probeSeconds = orchestratorSeconds + 300;
  listenerSeconds = probeSeconds + 300;
  nativeKillSeconds = listenerSeconds + 120;
}
