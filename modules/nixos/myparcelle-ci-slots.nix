# The runner slots of a CI host (fleet/ci-hosts.nix) and the labels each one
# registers with, in one place: ./myparcelle-ci-host.nix starts a runner per
# slot with them, and dev-01's registrar broker (./github-registrar-broker.nix)
# registers a host's runners with the same lists, never with a list the host
# sends. A host's slot numbers follow its registry entry's `ciHeavySlots`.
{
  lib,
  host,
  hostId,
}:
let
  labels = [
    "self-hosted"
    "linux"
    "x64"
    "ci-01"
    "ci-01-heavy"
    "ci-01-small"
    "ci-shared"
    "ci-01-host"
  ];
  # Slots that also take the advisory compare (see the header of ./myparcelle-ci-host.nix).
  compareSlots = [
    1
    2
  ];
  # Production Vite builds hit the ordinary engine's 2.5 GiB cgroup ceiling.
  # One larger engine leaves the other slots and the account's 29 GiB cap unchanged.
  productionImageSlot = 4;
  slotLabels =
    slot:
    labels
    ++ lib.optional (builtins.elem slot compareSlots) "ci-compare"
    ++ lib.optional (slot == productionImageSlot) "ci-01-production-image";

  # Heavy (engine-backed) slots: 1..heavySlotCount. Every host runs four unless
  # its registry entry (fleet/hosts.nix) sets `ciHeavySlots`. The count only
  # drops the highest-numbered slots, so the slots that remain keep their
  # number, network, lease, state directory and runner name. Dropping from the
  # top removes `productionImageSlot` (slot 4) first; a host without it still
  # serves every other label, and release image builds go to the hosts that
  # keep it (checks/fleet/ci-host-slot-capacity.nix pins this fleet-wide).
  heavySlotCount =
    let
      count = host.ciHeavySlots or 4;
    in
    # Slots 5 and 6 are the light runners, so heavy slots are 1..4 at most.
    if builtins.isInt count && count >= 1 && count <= 4 then
      count
    else
      throw "myparcelle-ci-host: ciHeavySlots for ${hostId} must be an integer from 1 to 4, not ${builtins.toJSON count}";
  # What the runner of any slot registers with.
  runnerLabels =
    slot: if lightSlots ? ${toString slot} then lightSlots.${toString slot}.labels else slotLabels slot;
  heavySlotNumbers = lib.range 1 heavySlotCount;
  slotNumbers = heavySlotNumbers ++ map lib.toInt (lib.attrNames lightSlots);

  # Engine-less runners: one capped container each, with no engine and no
  # Docker socket, since their jobs run no containers.
  lightSlots = {
    # The tiny jobs (typecheck aggregates, report jobs, push-scope, queue
    # hygiene), so they never queue behind four heavy ones. Its labels exclude
    # `ci-01`, so no gate or heavy route can reach it; a workflow opts in with
    # `ci-01-light`.
    "5" = {
      labels = [
        "self-hosted"
        "linux"
        "x64"
        "ci-01-light"
        "ci-01-host"
      ];
      memory = "1g";
      cpus = "0.5";
    };
    # Short jobs whose workflow file a dispatch may take from any ref (the
    # runner planners), so they neither starve slot 5's protected joins and
    # reports nor bill hosted minutes. No `ci-01*` label: no pool, light or
    # protected route reaches it; a workflow opts in with `ci-untrusted-light`.
    # Seventeen planner jobs sampled on slot 5 peaked at 258 MiB of cgroup
    # memory (page cache included; about 100 MiB anonymous), so 512 MiB leaves
    # twice that.
    "6" = {
      labels = [
        "self-hosted"
        "linux"
        "x64"
        "ci-untrusted-light"
      ];
      memory = "512m";
      cpus = "0.5";
    };
  };

  # What a release-first runner (`<host>-<slot>-rf-<epoch>`, tyrode-dev/myParcelle#6224)
  # registers with: only the release qualification's pool jobs fit it, no ci-01*
  # label and no compare. The slots that may register so are the heavy ones but
  # the production-image slot. The registrar and the host's own release-first
  # helper (./myparcelle-ci-release-signal.nix) read these.
  releaseFirstLabels = [
    "self-hosted"
    "linux"
    "x64"
    "ci-shared"
    "ci-release-first"
  ];
  releaseFirstSlots = lib.filter (slot: slot != productionImageSlot) heavySlotNumbers;
in
{
  inherit
    heavySlotNumbers
    labels
    lightSlots
    productionImageSlot
    releaseFirstLabels
    releaseFirstSlots
    runnerLabels
    slotLabels
    slotNumbers
    ;
}
