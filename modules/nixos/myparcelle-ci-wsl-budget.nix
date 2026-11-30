# One source for every `sudo ci-burst attest` deadline, from the receipt of
# 30 Nov 2026: host checks took 81 s; a slot took 294 s, including two pulls
# of the pinned images (78 s and 94 s). The slot budget adds one full retry
# cycle to each of those two pull phases: 10 + 30 + 60 s of backoff and a
# repeated pull of up to 94 s, i.e. 294 + 2 * 194 = 682 s, rounded up.
# checks/fleet/wsl-ci-attest.nix asserts the strict ordering
# orchestrator < probe timeout < listener lifetime < native kill timeout.
rec {
  hostSeconds = 240;
  slotSeconds = 720;
  orchestratorSeconds = hostSeconds + 3 * slotSeconds;
  probeSeconds = orchestratorSeconds + 300;
  listenerSeconds = probeSeconds + 300;
  nativeKillSeconds = listenerSeconds + 120;
}
