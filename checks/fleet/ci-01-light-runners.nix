{
  config,
  lib,
  pkgs,
}:
let
  unitName = slot: "myparcelle-ci-runner-${toString slot}.service";
  unit = slot: config.systemd.units.${unitName slot}.text;
  existing = unit 5;
  added = unit 6;
  # The job command, labels and cleanup are the same once the slot-local
  # service, lease, bridge and command arguments are accounted for.
  renumbered =
    builtins.replaceStrings
      [
        "myparcelle-ci-runner-5"
        "myparcelle-ci-slot-5"
        "myparcelle-ci-5"
        "ci-01-5"
        " 5\n"
        " 5 '"
        " 5 myparcelle-ci-5"
      ]
      [
        "myparcelle-ci-runner-6"
        "myparcelle-ci-slot-6"
        "myparcelle-ci-6"
        "ci-01-6"
        " 6\n"
        " 6 '"
        " 6 myparcelle-ci-6"
      ]
      existing;
  labels = builtins.toJSON [
    "self-hosted"
    "linux"
    "x64"
    "ci-01-light"
    "ci-01-host"
  ];
in
assert lib.assertMsg (
  added == renumbered
) "ci-01 slot 6 must match the existing light worker with its own slot-local state";
assert lib.assertMsg (lib.hasInfix "myparcelle-ci-mint-runner 6 '${labels}'\n" added)
  "ci-01 slot 6 must retain only light and dedicated-host eligibility";
assert lib.assertMsg (
  lib.hasInfix "myparcelle-ci-start-light-job 6 myparcelle-ci-6\n" added
  && lib.hasInfix "X-RestartIfChanged=false\n" added
  && lib.hasInfix "WantedBy=multi-user.target\n" added
) "ci-01 slot 6 must start as a light worker and not restart on a unit change";
pkgs.runCommand "check-ci-01-light-runners" { } ''
  touch "$out"
''
