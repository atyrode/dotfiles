# Every runner slot of every CI host starts on `myparcelle-ci-<slot>`, the
# Docker network its own prepare step creates, and the engine-less runner
# joins it. Containers on one network reach each other without meeting the
# host's egress table: slot 6's jobs (workflow files from any ref) on slot 5's
# network could reach slot 5's protected joins and reports.
{
  lib,
  pkgs,
  nixosConfigs,
}:
let
  ciHosts = import ../../fleet/ci-hosts.nix;
  words = lib.splitString " ";
  slots =
    name:
    lib.filterAttrs (
      unit: _: lib.hasPrefix "myparcelle-ci-runner-" unit
    ) nixosConfigs.${name}.config.systemd.services;
  own = unit: "myparcelle-ci-${lib.removePrefix "myparcelle-ci-runner-" unit}";
  isolated =
    name:
    let
      units = slots name;
    in
    units != { }
    && lib.all (
      unit:
      let
        service = units.${unit}.serviceConfig;
      in
      lib.last (words service.ExecStart) == own unit
      && lib.last (words (lib.head service.ExecStartPre)) == own unit
    ) (lib.attrNames units);
  lightStarts = lib.unique (
    lib.concatMap (
      name:
      lib.filter (lib.hasInfix "myparcelle-ci-start-light-job") (
        map (service: lib.head (words service.serviceConfig.ExecStart)) (lib.attrValues (slots name))
      )
    ) ciHosts
  );
in
assert lib.assertMsg (lib.all isolated ciHosts)
  "every CI runner slot must start on myparcelle-ci-<slot>, the network its own prepare step creates";
assert lib.assertMsg (lightStarts != [ ]) "the CI hosts declare no engine-less runner slot";
pkgs.runCommand "check-ci-host-slot-networks" { } ''
  for start in ${lib.escapeShellArgs lightStarts}; do
    run=$(grep -o '/nix/store/[^ ]*/bin/myparcelle-ci-run-light-job' "$start" | head -n 1)
    grep -Fx 'network=$4' "$run"
    grep -F -- 'docker run --rm --name "$name" --network "$network" ' "$run"
  done
  touch "$out"
''
