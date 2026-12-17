# The CI hosts' admission drain: every runner slot of every CI host is gated by
# the drain flag (beside its lease; ConditionPathExists for boot and manual starts
# and ExecCondition for the Restart= restart, where systemd tests no condition;
# ci-host-drain-systemd runs that restart), the root command that sets the flag is
# built from the host's own slot list, flag and token paths, and is at a fixed
# /etc path, never on PATH. The script itself runs against a fake GitHub and a
# fake systemctl, and the units' shipped conditions are evaluated by systemd.
{
  lib,
  pkgs,
  nixosConfigs,
}:
let
  ciHosts = import ../../fleet/ci-hosts.nix;
  flag = "/var/lib/myparcelle-ci-drain/drain";
  token = "/run/secrets/vars/myparcelle-ci-github-token/token";
  slotUnits =
    name:
    lib.filterAttrs (
      unit: _: lib.hasPrefix "myparcelle-ci-runner-" unit
    ) nixosConfigs.${name}.config.systemd.services;
  slotOf = unit: lib.removePrefix "myparcelle-ci-runner-" unit;
  conditions = service: lib.toList service.unitConfig.ConditionPathExists;
  gated =
    name:
    let
      units = slotUnits name;
    in
    units != { }
    && lib.all (
      unit:
      conditions units.${unit} == [
        "!/var/lib/myparcelle-ci-slot-${slotOf unit}/lease"
        "!${flag}"
      ]
    ) (lib.attrNames units);
  # systemd tests Condition*= only on a start from inactive, never on the
  # restart after a job, so each slot's ExecCondition must name the flag too.
  skipsOnFlag =
    name:
    let
      units = slotUnits name;
    in
    lib.all (
      unit:
      lib.any (condition: lib.hasSuffix "/bin/test ! -e ${flag}" condition) (
        lib.toList units.${unit}.serviceConfig.ExecCondition
      )
    ) (lib.attrNames units);
  commandOf = name: nixosConfigs.${name}.config.environment.etc."myparcelle-ci/drain".source;
  offPath =
    name:
    !(lib.any (
      p: lib.hasInfix "myparcelle-ci-drain" (toString p)
    ) nixosConfigs.${name}.config.environment.systemPackages);
  slotList = name: lib.concatStringsSep " " (map slotOf (lib.attrNames (slotUnits name)));

  # The shipped conditions of one slot, with the state directory moved into the check.
  shipped = map (c: "ConditionPathExists=${lib.replaceStrings [ "/var/lib/" ] [ "$root/" ] c}") (
    conditions nixosConfigs.ci-01.config.systemd.services.myparcelle-ci-runner-1
  );

  root = "/tmp/check-ci-host-drain";
  port = 18431;
  fakeSystemctl = pkgs.writeShellScript "fake-systemctl" ''
    exec ${pkgs.python3}/bin/python3 ${./ci-host-drain-systemctl.py} "$@"
  '';
  fakeRunnerLog = pkgs.writeShellScript "fake-runner-log" ''
    exec cat ${root}/logs/"$1"
  '';
  drain = import ../../modules/nixos/myparcelle-ci-drain.nix {
    inherit pkgs;
    runnerLog = "${fakeRunnerLog}";
    slots = lib.range 1 6;
    repository = "tyrode-dev/myParcelle";
    tokenFile = "${root}/token";
    flag = "${root}${flag}";
    apiBase = "http://127.0.0.1:${toString port}";
    systemctl = "${fakeSystemctl}";
    stateRoot = "${root}/var/lib";
    runtimeRoot = "${root}/run";
    pollSeconds = 0.1;
    startWaitSeconds = 5;
  };
in
assert lib.assertMsg (lib.all gated ciHosts)
  "every CI runner slot must carry both !<its lease> and !${flag} in ConditionPathExists";
assert lib.assertMsg (lib.all skipsOnFlag ciHosts)
  "every CI runner slot must carry ExecCondition = test ! -e ${flag}: Restart=always does not re-check ConditionPathExists";
assert lib.assertMsg (lib.all offPath ciHosts)
  "the drain command is a libexec helper at a fixed /etc path, never on PATH";
pkgs.runCommand "check-ci-host-drain"
  {
    nativeBuildInputs = [
      pkgs.python3
      pkgs.systemd
    ];
  }
  ''
    # The script that ships on each host names the flag the units are gated on,
    # the slots the host declares and the token the host places.
    ${lib.concatMapStringsSep "\n" (name: ''
      script=${commandOf name}
      case "$script" in */libexec/atyrode/myparcelle-ci-drain) ;; *) echo "${name}: unexpected drain command $script" >&2; exit 1 ;; esac
      grep -Fx 'flag=${flag}' "$script"
      grep -Fx 'token_file=${token}' "$script"
      grep -Fx 'slots=(${slotList name})' "$script"
    '') ciHosts}

    # What systemd makes of the shipped conditions: met without the flag or
    # the lease, unmet with either. The met case first: a probe that cannot run
    # at all reports every condition unmet, which would make the rest pass.
    export XDG_RUNTIME_DIR="$TMPDIR"
    root="$TMPDIR/var-lib"
    mkdir -p "$root/myparcelle-ci-slot-1" "$root/myparcelle-ci-drain"
    systemd-analyze --user condition ${
      lib.concatMapStringsSep " " (c: "\"${c}\"") shipped
    } >/dev/null || {
      echo 'the shipped conditions are unmet without a flag or lease, or unusable here' >&2
      exit 1
    }
    touch "$root/myparcelle-ci-drain/drain"
    if systemd-analyze --user condition ${
      lib.concatMapStringsSep " " (c: "\"${c}\"") shipped
    } >/dev/null 2>&1; then
      echo 'a slot starts with the drain flag set' >&2
      exit 1
    fi
    rm "$root/myparcelle-ci-drain/drain"
    touch "$root/myparcelle-ci-slot-1/lease"
    if systemd-analyze --user condition ${
      lib.concatMapStringsSep " " (c: "\"${c}\"") shipped
    } >/dev/null 2>&1; then
      echo 'a slot starts with its lease set' >&2
      exit 1
    fi

    python3 ${./ci-host-drain-test.py} ${drain}/libexec/atyrode/myparcelle-ci-drain ${root} ${toString port}
    touch "$out"
  ''
