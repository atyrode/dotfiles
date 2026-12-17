# A slot whose teardown could not be verified keeps its durable lease, and the
# lease must keep the slot down. systemd evaluates `ConditionPathExists` only on
# a start from inactive, not on the automatic restart `Restart=always` makes,
# so every slot of every CI host also needs the same test as an
# `ExecCondition`, which runs on every start and whose skip is not restarted
# (the behaviour itself is ci-slot-lease-gate).
{
  lib,
  pkgs,
  nixosConfigs,
}:
let
  ciHosts = import ../../fleet/ci-hosts.nix;
  slots =
    name:
    lib.filterAttrs (
      unit: _: lib.hasPrefix "myparcelle-ci-runner-" unit
    ) nixosConfigs.${name}.config.systemd.services;
  lease = unit: "/var/lib/myparcelle-ci-slot-${lib.removePrefix "myparcelle-ci-runner-" unit}/lease";
  gated =
    name:
    let
      units = slots name;
    in
    units != { }
    && lib.all (
      unit:
      let
        service = units.${unit};
      in
      lib.elem "!${lease unit}" (lib.toList service.unitConfig.ConditionPathExists)
      && lib.any (condition: lib.hasSuffix "/bin/test ! -e ${lease unit}" condition) (
        lib.toList (service.serviceConfig.ExecCondition or [ ])
      )
    ) (lib.attrNames units);
in
assert lib.assertMsg (lib.all gated ciHosts)
  "every CI runner slot must carry the lease ConditionPathExists and an ExecCondition on the same lease file";
pkgs.runCommand "check-ci-host-slot-lease" { } ''
  touch "$out"
''
