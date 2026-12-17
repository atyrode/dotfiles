# How many heavy (engine-backed) runner slots each CI host declares, and that
# every label myParcelle's workflows route to is still served by enough slots
# fleet-wide. ci-01 and ci-02 run four heavy slots; ci-03 runs three
# (`ciHeavySlots` in fleet/hosts.nix), which drops slot 4 and with it
# `ci-01-production-image` and the 6 GiB engine from that host only. Slots 1-3
# keep their number, network, lease, state directory and runner names, so their
# registrations stay stable (the networks and lease gate are ci-host-slot-networks
# and ci-host-slot-lease). Restoring ci-03 to four slots edits `expectedHeavy`
# here together with `ciHeavySlots`.
{
  lib,
  pkgs,
  nixosConfigs,
}:
let
  ciHosts = import ../../fleet/ci-hosts.nix;
  expectedHeavy = {
    ci-01 = 4;
    ci-02 = 4;
    ci-03 = 3;
  };
  lightSlotNumbers = [
    5
    6
  ];
  poolLabels = [
    "ci-01"
    "ci-01-heavy"
    "ci-01-small"
    "ci-shared"
    "ci-01-host"
  ];
  words = lib.splitString " ";

  prefix = "myparcelle-ci-runner-";
  units =
    name:
    lib.filterAttrs (unit: _: lib.hasPrefix prefix unit) nixosConfigs.${name}.config.systemd.services;
  # slot number -> what the unit mints and runs
  slotsOf =
    name:
    lib.mapAttrs' (
      unit: service:
      let
        mint = words (builtins.elemAt service.serviceConfig.ExecStartPre 2);
        start = words service.serviceConfig.ExecStart;
      in
      lib.nameValuePair (lib.removePrefix prefix unit) {
        labels = builtins.fromJSON (
          lib.removeSuffix "'" (lib.removePrefix "'" (builtins.unsafeDiscardStringContext (lib.last mint)))
        );
        state = service.serviceConfig.StateDirectory;
        runtime = service.serviceConfig.RuntimeDirectory;
        # `start-job <slot> <engine memory> <network>`; the light start has more arguments.
        engine = builtins.elemAt start 2;
      }
    ) (units name);

  slots = lib.genAttrs ciHosts slotsOf;
  hostsWith =
    label:
    lib.filter (
      name: lib.any (slot: lib.elem label slot.labels) (lib.attrValues slots.${name})
    ) ciHosts;
  slotsWith =
    name: label:
    lib.sort lib.lessThan (
      map lib.toInt (lib.attrNames (lib.filterAttrs (_: slot: lib.elem label slot.labels) slots.${name}))
    );

  heavyNumbers = name: lib.range 1 expectedHeavy.${name};
  expectedNumbers = name: map toString (heavyNumbers name ++ lightSlotNumbers);

  declared = lib.all (
    name:
    lib.sort lib.lessThan (lib.attrNames slots.${name}) == lib.sort lib.lessThan (expectedNumbers name)
  ) ciHosts;
  identity = lib.all (
    name:
    lib.all (
      slot:
      slots.${name}.${slot}.state == "myparcelle-ci-slot-${slot}"
      && slots.${name}.${slot}.runtime == "myparcelle-ci-runner-${slot}"
    ) (lib.attrNames slots.${name})
  ) ciHosts;
  pooled = lib.all (
    name:
    lib.all (n: lib.all (label: lib.elem label slots.${name}.${toString n}.labels) poolLabels) (
      heavyNumbers name
    )
  ) ciHosts;
  lightRoutes = lib.all (
    name: slotsWith name "ci-01-light" == [ 5 ] && slotsWith name "ci-untrusted-light" == [ 6 ]
  ) ciHosts;
  # No light slot carries a pool label, so no heavy route reaches it.
  lightsOutsidePool = lib.all (
    name: lib.all (n: !(lib.elem "ci-01" slots.${name}.${toString n}.labels)) lightSlotNumbers
  ) ciHosts;
  compare = lib.all (
    name:
    slotsWith name "ci-compare" == [
      1
      2
    ]
  ) ciHosts;
  # Slot 4 alone builds the release image, and it alone has the 6 GiB engine.
  production = lib.all (
    name:
    slotsWith name "ci-01-production-image" == lib.optional (expectedHeavy.${name} >= 4) 4
    && lib.all (n: slots.${name}.${toString n}.engine == (if n == 4 then "6g" else "2560m")) (
      heavyNumbers name
    )
  ) ciHosts;
  # Either of ci-01 and ci-02 can build a release image without ci-03.
  productionHosts = hostsWith "ci-01-production-image";
in
assert lib.assertMsg (
  lib.attrNames expectedHeavy == lib.sort lib.lessThan ciHosts
) "ci-host-slot-capacity must state the heavy slot count of every CI host";
assert lib.assertMsg declared
  "each CI host must declare heavy slots 1..N (ci-01 and ci-02 four, ci-03 three) plus light slots 5 and 6, and no other slot";
assert lib.assertMsg identity
  "every CI slot N must keep StateDirectory myparcelle-ci-slot-N and RuntimeDirectory myparcelle-ci-runner-N";
assert lib.assertMsg pooled "every heavy slot must carry every pool label";
assert lib.assertMsg lightRoutes
  "slot 5 alone must carry ci-01-light and slot 6 alone ci-untrusted-light on every CI host";
assert lib.assertMsg lightsOutsidePool "no light slot may carry a pool label";
assert lib.assertMsg compare "slots 1 and 2, and only they, must carry ci-compare on every CI host";
assert lib.assertMsg production
  "only slot 4 may carry ci-01-production-image and the 6g engine, and only on hosts with four heavy slots";
assert lib.assertMsg (
  lib.elem "ci-01" productionHosts && lib.elem "ci-02" productionHosts
) "ci-01 and ci-02 must keep a ci-01-production-image slot while ci-03 lacks one";
pkgs.runCommand "check-ci-host-slot-capacity" { } ''
  touch "$out"
''
