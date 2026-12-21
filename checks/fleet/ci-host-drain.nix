# The CI hosts' admission drain: every runner slot of every CI host is gated by
# the drain flag (beside its lease; ConditionPathExists for boot and manual starts
# and ExecCondition for the Restart= restart, where systemd tests no condition;
# ci-host-drain-systemd runs that restart), the root command that sets the flag is
# built from the host's own slot list, flag and token paths, and is at a fixed
# /etc path, never on PATH. The script itself runs against a fake GitHub and a
# fake systemctl, and the units' shipped conditions are evaluated by systemd.
# With the host's registrar on (myparcelle.ciHost.registrar, off on every host
# today), the same script reads and deletes runners through the registrar's
# verbs against a fake registrar command: see ./ci-host-drain-registrar-test.py;
# the declared vars, and the slot's mint and forget steps, change with it.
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
  # ci-03 enables the registrar in Phase 1; ci-01 and ci-02 keep their GitHub tokens until Phase 2.
  registrarHosts = lib.filter (
    name: nixosConfigs.${name}.config.myparcelle.ciHost.registrar.enable
  ) ciHosts;
  tokenHosts = lib.filter (
    name: !nixosConfigs.${name}.config.myparcelle.ciHost.registrar.enable
  ) ciHosts;
  # The same host with the registrar on, as a check.
  withRegistrar =
    name:
    nixosConfigs.${name}.extendModules {
      modules = [ { myparcelle.ciHost.registrar.enable = true; } ];
    };
  generators = name: nixosConfigs.${name}.config.clan.core.vars.generators;
  registrarOff =
    name:
    let
      config = nixosConfigs.${name}.config;
    in
    !config.myparcelle.ciHost.registrar.enable
    && config.myparcelle.ciHost.registrar.command == null
    && (generators name) ? myparcelle-ci-github-token
    && !((generators name) ? myparcelle-ci-registrar);
  # On: no GitHub token anywhere, one generated SSH key (root only) with a published public half.
  registrarOnFor =
    config:
    let
      declared = config.clan.core.vars.generators;
      key = declared.myparcelle-ci-registrar.files;
    in
    config.myparcelle.ciHost.registrar.enable
    && !(declared ? myparcelle-ci-github-token)
    && key.private-key.secret
    && key.private-key.owner == "root"
    && key.private-key.group == "root"
    && key.private-key.mode == "0400"
    && !key.public-key.secret
    &&
      config.myparcelle.ciHost.registrar.keyFile
      == "/run/secrets/vars/myparcelle-ci-registrar/private-key"
    && lib.all (a: a.assertion) config.assertions;
  registrarOn = name: registrarOnFor (withRegistrar name).config;
  # The shipped steps of slot 2 and its drain command, registrar on: the paths of the scripts the units run.
  stepOf =
    name: unit: key: index:
    builtins.head (
      lib.splitString " " (
        builtins.elemAt (lib.toList
          (withRegistrar name).config.systemd.services.${unit}.serviceConfig.${key}
        ) index
      )
    );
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
  fakeRegistrar = pkgs.writeShellScript "fake-registrar" ''
    exec ${pkgs.python3}/bin/python3 ${./ci-host-drain-registrar-fake.py} "$@"
  '';
  # A slot's mint step with the registrar on, against a fake registrar command and a fake sleep.
  fakeRegistrarVerbs = pkgs.writeShellScript "fake-registrar-verbs" ''
    echo "$*" >>"$T/calls"
    case $1 in
      mint)
        rc=$(<"$T/mint-rc")
        ((rc != 0)) || cat "$T/mint-answer"
        exit "$rc"
        ;;
      find) cat "$T/find-answer" ;;
      delete) echo 204 ;;
    esac
  '';
  # The drain flag of the mint step under test; the fake sleep sets it after `flag-after` steps, as `drain on` would.
  mintDrainFlag = "/tmp/check-ci-host-registrar-mint/drain";
  fakeSleep = pkgs.writeShellScript "fake-sleep" ''
    echo "$1" >>"$T/sleeps"
    if [[ -s $T/flag-after ]] && (($(wc -l <"$T/sleeps") >= $(<"$T/flag-after"))); then
      : >${mintDrainFlag}
    fi
  '';
  mintStep = pkgs.writeShellApplication {
    name = "mint-under-test";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.jq
    ];
    text = import ../../modules/nixos/myparcelle-ci-registrar-mint.nix {
      hostId = "ci-03";
      command = "${fakeRegistrarVerbs}";
      sleep = "${fakeSleep}";
      flag = mintDrainFlag;
    };
  };
  # The registrar command with a fake ssh: it records its arguments and answers as `$T/ssh-*` say.
  commandKey = "/tmp/check-ci-host-registrar-command/key";
  fakeSsh = pkgs.writeShellScript "fake-ssh" ''
    printf '%s\n' "$@" >"$T/ssh-argv"
    if [[ -e $T/ssh-hang ]]; then exec sleep 30; fi
    cat "$T/ssh-stdout"
    cat "$T/ssh-stderr" >&2
    exit "$(<"$T/ssh-rc")"
  '';
  commandUnderTest = import ../../modules/nixos/myparcelle-ci-registrar-command.nix {
    inherit pkgs lib;
    hostId = "ci-03";
    host = "dev";
    keyFile = commandKey;
    knownHosts = "/dev/null";
    boundSeconds = 2;
    ssh = "${fakeSsh}";
  };
  registrarDrain = import ../../modules/nixos/myparcelle-ci-drain.nix {
    inherit pkgs;
    runnerLog = "${fakeRunnerLog}";
    slots = lib.range 1 6;
    repository = "tyrode-dev/myParcelle";
    registrar = {
      command = "${fakeRegistrar}";
      keyFile = "${root}/key";
    };
    flag = "${root}${flag}";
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
assert lib.assertMsg
  (
    tokenHosts == [
      "ci-01"
      "ci-02"
    ]
    && registrarHosts == [ "ci-03" ]
    && lib.all registrarOff tokenHosts
    && lib.all (name: registrarOnFor nixosConfigs.${name}.config) registrarHosts
  )
  "ci-03 enables myparcelle.ciHost.registrar (Phase 1 canary); ci-01 and ci-02 keep their GitHub token var";
assert lib.assertMsg (lib.all registrarOn ciHosts)
  "with the registrar on, a CI host declares no GitHub token var, and a root-only generated registrar key with a published public half";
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
    # the slots the host declares and the credential the host places.
    ${lib.concatMapStringsSep "\n" (name: ''
      script=${commandOf name}
      case "$script" in */libexec/atyrode/myparcelle-ci-drain) ;; *) echo "${name}: unexpected drain command $script" >&2; exit 1 ;; esac
      grep -Fx 'flag=${flag}' "$script"
      grep -Fx 'token_file=${token}' "$script"
      grep -Fx 'slots=(${slotList name})' "$script"
    '') tokenHosts}
    ${lib.concatMapStringsSep "\n" (name: ''
      script=${commandOf name}
      case "$script" in */libexec/atyrode/myparcelle-ci-drain) ;; *) echo "${name}: unexpected drain command $script" >&2; exit 1 ;; esac
      grep -Fx 'flag=${flag}' "$script"
      grep -Fx 'registrar=${nixosConfigs.${name}.config.myparcelle.ciHost.registrar.command}' "$script"
      grep -Fx 'token_file=/run/secrets/vars/myparcelle-ci-registrar/private-key' "$script"
      grep -Fx 'slots=(${slotList name})' "$script"
      if grep -q -e '^api=' -e '^repository=' "$script"; then
        echo "${name}: the drain with the registrar still names GitHub" >&2
        exit 1
      fi
    '') registrarHosts}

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

    # The registrar on: each host's slot mints and forgets through the registrar command and holds no
    # token, and its drain command is the one the registrar script above runs.
    ${lib.concatMapStringsSep "\n" (name: ''
      command=${(withRegistrar name).config.myparcelle.ciHost.registrar.command}
      mint=${stepOf name "myparcelle-ci-runner-2" "ExecStartPre" 2}
      stop=${stepOf name "myparcelle-ci-runner-2" "ExecStopPost" 0}
      forget=$(grep -o '/nix/store/[^ ]*myparcelle-ci-forget-runner/bin/myparcelle-ci-forget-runner' "$stop")
      grep -F "name=\"${name}-\$slot-\$(date +%s)\"" "$mint"
      grep -F "$command mint \"\$name\"" "$mint"
      grep -F "$command find \"\$name\"" "$mint"
      grep -F "$command delete \"\$id\"" "$mint"
      grep -F "$command delete \"\$id\"" "$forget"
      for script in "$mint" "$forget"; do
        if grep -q -e 'api.github.com' -e 'github-token' "$script"; then
          echo "${name}: the registrar's mint or forget step names GitHub or the token: $script" >&2
          exit 1
        fi
      done
      drain=${(withRegistrar name).config.environment.etc."myparcelle-ci/drain".source}
      grep -Fx "registrar=$command" "$drain"
      grep -Fx 'token_file=/run/secrets/vars/myparcelle-ci-registrar/private-key' "$drain"
      if grep -q -e '^api=' -e '^repository=' "$drain"; then
        echo "${name}: the drain with the registrar still names GitHub" >&2
        exit 1
      fi
    '') ciHosts}
    export T="$TMPDIR/command" KEY=${commandKey}
    mkdir -p "$T"
    bash ${./ci-host-registrar-command-test.bash} ${commandUnderTest}/bin/myparcelle-ci-registrar
    export T="$TMPDIR/mint" DRAIN_FLAG=${mintDrainFlag}
    mkdir -p "$T" "$(dirname "$DRAIN_FLAG")"
    bash ${./ci-host-registrar-mint-test.bash} ${mintStep}/bin/mint-under-test
    mkdir -p ${root}
    python3 ${./ci-host-drain-registrar-test.py} ${registrarDrain}/libexec/atyrode/myparcelle-ci-drain ${root}
    touch "$out"
  ''
