# Release-first runner registration (tyrode-dev/myParcelle#6224): what every CI
# host ships, and the helper's behavior. The units' shipped facts are asserted
# from the evaluated configurations: the labels a slot may register with, the cap
# from the heavy slots, the `-rf-` runner name, the disarm in ExecStopPost, the
# disabled defaults and ci-01's gated reader. The script runs against a fake
# reader, runner API (refusing any other endpoint), systemctl, systemd-run
# and runner log.
{
  lib,
  pkgs,
  nixosConfigs,
}:
let
  ciHosts = import ../../fleet/ci-hosts.nix;
  inventory = import ../../fleet/ci-release-first.nix;
  settings = name: inventory.${name} or { };
  modeOf = name: (settings name).mode or "off";
  etcPath = name: nixosConfigs.${name}.config.environment.etc."myparcelle-ci/release-signal".source;
  slots =
    name:
    lib.filterAttrs (
      unit: _: lib.hasPrefix "myparcelle-ci-runner-" unit
    ) nixosConfigs.${name}.config.systemd.services;
  slotOf = unit: lib.removePrefix "myparcelle-ci-runner-" unit;
  words = lib.splitString " ";
  heavy =
    name:
    lib.filter (
      unit:
      lib.hasInfix "myparcelle-ci-start-job" (
        lib.head (lib.toList (slots name).${unit}.serviceConfig.ExecStart)
      )
    ) (lib.attrNames (slots name));
  # `<mint> <slot> <release labels or -> <normal labels JSON>`: the last word is the normal JSON.
  mintWords =
    name: unit: words (lib.elemAt (lib.toList (slots name).${unit}.serviceConfig.ExecStartPre) 2);
  mintScript = name: unit: lib.head (mintWords name unit);
  quoted = s: "'${s}'";
  queueLabels = builtins.toJSON [
    "self-hosted"
    "linux"
    "x64"
    "ci-shared"
    "ci-release-first"
  ];
  releaseArgument = name: unit: lib.elemAt (mintWords name unit) 2;
  # The heavy slots but the production-image slot (4) may register release-first; the light slots never.
  switchableOf =
    name: lib.filter (slot: slot != 4) (map (unit: lib.toInt (slotOf unit)) (heavy name));
  routed =
    name:
    lib.all (
      unit:
      releaseArgument name unit
      == (if lib.elem (lib.toInt (slotOf unit)) (switchableOf name) then quoted queueLabels else "-")
    ) (lib.attrNames (slots name));
  # ci-03 with one heavy slot (`ciHeavySlots = 1` is allowed): it evaluates, its cap is 0 and no slot switches.
  oneHeavy = nixosConfigs.ci-03.extendModules {
    modules = [
      {
        _module.args.host = lib.mkForce ((import ../../fleet/hosts.nix).ci-03 // { ciHeavySlots = 1; });
      }
    ];
  };
  oneHeavyUnits = lib.filterAttrs (
    unit: _: lib.hasPrefix "myparcelle-ci-runner-" unit
  ) oneHeavy.config.systemd.services;
  disarms =
    name:
    lib.all (
      unit:
      lib.any (lib.hasSuffix "/libexec/atyrode/myparcelle-ci-release-signal disarm ${slotOf unit}") (
        lib.toList (slots name).${unit}.serviceConfig.ExecStopPost
      )
    ) (lib.attrNames (slots name));
  inert =
    name:
    let
      inherit (nixosConfigs.${name}) config;
      cfg = config.myparcelle.ciHost.releaseFirst;
    in
    cfg.mode == "off"
    && !cfg.readAccess
    && cfg.readCommand == null
    && !(config.clan.core.vars.generators ? myparcelle-ci-release-read);
  hostConfig =
    name:
    {
      access ? true,
      mode ? "queued",
      registrar ? false,
    }:
    (nixosConfigs.${name}.extendModules {
      modules = [
        {
          myparcelle.ciHost = {
            releaseFirst.readAccess = lib.mkForce access;
            releaseFirst.mode = lib.mkForce mode;
            registrar.enable = lib.mkForce registrar;
          };
        }
      ];
    }).config;
  valid = config: lib.all (a: a.assertion) config.assertions;
  withRead =
    config:
    let
      declared = config.clan.core.vars.generators;
      keys = declared.myparcelle-ci-release-read.files;
      runner = declared.myparcelle-ci-github-token.files.token;
      command = config.myparcelle.ciHost.releaseFirst.readCommand;
    in
    valid config
    && command != null
    && lib.hasPrefix "/" command
    && keys.private-key.secret
    && keys.private-key.owner == "root"
    && keys.private-key.group == "root"
    && keys.private-key.mode == "0400"
    && !keys.public-key.secret
    && runner.secret
    && runner.owner == "root"
    && runner.mode == "0400"
    && !(declared ? myparcelle-ci-registrar);
  staged = hostConfig "ci-01" { mode = "off"; };
  active = hostConfig "ci-01" { };
  registrarOnly = hostConfig "ci-01" {
    mode = "off";
    access = false;
    registrar = true;
  };

  root = "/tmp/check-ci-release-signal";
  port = 18432;
  # Relay the exact argument vector, including empty arguments, to the test.
  fakeRead = pkgs.writeShellScript "fake-read" ''
    echo called >>"$FAKE/reader.log"
    key=$FAKE/reader-key
    [[ -f $key && -r $key && -s $key ]] || exit 1
    if [[ $# == 1 && $1 == --check-key ]]; then exit 0; fi
    cat "$FAKE/reader-diagnostic" >&2
    if [[ -e "$FAKE/hang" ]]; then exec sleep 15; fi
    if [[ -e "$FAKE/delay" ]]; then sleep 2; fi
    printf '%s\0' "$@" |
      ${pkgs.curl}/bin/curl -q --silent --fail-with-body --data-binary @- http://127.0.0.1:${toString port}/read
  '';
  fakeSystemctl = pkgs.writeShellScript "fake-systemctl" ''
    echo "$*" >>"$FAKE/systemctl.log"
  '';
  fakeSystemdRun = pkgs.writeShellScript "fake-systemd-run" ''
    echo "$*" >>"$FAKE/systemd-run.log"
    [[ ! -e "$FAKE/systemd-run-fails" ]]
  '';
  fakeRunnerLog = pkgs.writeShellScript "fake-runner-log" ''
    exec cat ${root}/logs/"$1"
  '';
  helper =
    args:
    import ../../modules/nixos/myparcelle-ci-release-signal.nix (
      {
        inherit pkgs;
        host = "ci-01";
        repository = "tyrode-dev/myParcelle";
        mode = "queued";
        switchable = [
          1
          2
          3
        ];
        cap = 3;
        queueLabels = [
          "self-hosted"
          "linux"
          "x64"
          "ci-shared"
          "ci-release-first"
        ];
        normalLabels = [
          "self-hosted"
          "linux"
          "x64"
          "ci-01"
          "ci-01-heavy"
          "ci-01-small"
          "ci-shared"
          "ci-01-host"
          "ci-compare"
          "ci-01-production-image"
        ];
        tokenFile = "${root}/runner-token";
        readCommand = "${fakeRead}";
        stateDirectory = "${root}/var/lib/myparcelle-ci-release-first";
        runDirectory = "${root}/release-run";
        drainFlag = "${root}/var/lib/myparcelle-ci-drain/drain";
        runnerLog = "${fakeRunnerLog}";
        apiBase = "http://127.0.0.1:${toString port}";
        systemctl = "${fakeSystemctl}";
        systemdRun = "${fakeSystemdRun}";
        runtimeRoot = "${root}/run";
        callSeconds = 3;
        callDeadlineSeconds = 3;
        lockWaitSeconds = 2;
      }
      // args
    );
  variants = {
    off = helper { mode = "off"; };
    queued = helper { };
    queued-all = helper { assignment = "all"; };
    queued-cap2 = helper { cap = 2; };
    queued-budget = helper { budgetAbort = 4; };
    queued-budget6 = helper { budgetAbort = 6; };
    queued-no-reader = helper { readCommand = null; };
    queued-missing = helper { readCommand = "${root}/missing-reader"; };
    queued-registrar = helper { tokenFile = null; };
    queued-timeout = helper { callSeconds = 1; };
    queued-deadline = helper { callDeadlineSeconds = 2; };
    queued-unreachable = helper { apiBase = "http://127.0.0.1:1"; };
    prearm = helper { mode = "prearm"; };
  };
  variantArguments = lib.concatStringsSep " " (
    lib.mapAttrsToList (
      name: drv: "${name}=${drv}/libexec/atyrode/myparcelle-ci-release-signal"
    ) variants
  );
  source = ../../modules/nixos/myparcelle-ci-release-signal.bash;
  removal = ../../modules/nixos/myparcelle-ci-runner-removal.bash;
in
assert lib.assertMsg (lib.all
  (name: nixosConfigs.${name}.config.myparcelle.ciHost.releaseFirst.mode == modeOf name)
  ciHosts
) "every CI host's release-first mode must be what fleet/ci-release-first.nix says (default off)";
assert lib.assertMsg (lib.all routed ciHosts)
  "only the heavy slots but the production-image slot may be minted with the release-first labels; the light slots never";
assert lib.assertMsg
  (
    lib.all (a: a.assertion) oneHeavy.config.assertions
    &&
      lib.attrNames oneHeavyUnits == [
        "myparcelle-ci-runner-1"
        "myparcelle-ci-runner-5"
        "myparcelle-ci-runner-6"
      ]
  )
  "a CI host with one heavy slot must evaluate: slots 1, 5 and 6, every assertion true (release-first cap 0)";
assert lib.assertMsg (lib.all disarms ciHosts)
  "every CI slot's ExecStopPost must disarm its release-first timer";
assert lib.assertMsg (lib.all inert ciHosts)
  "no CI host should activate the release reader or declare its key by default";
assert lib.assertMsg (withRead staged && withRead active)
  "ci-01 read access must add just the private root reader identity alongside the existing runner credential";
assert lib.assertMsg
  (
    valid registrarOnly
    && registrarOnly.myparcelle.ciHost.releaseFirst.readCommand == null
    && !(registrarOnly.clan.core.vars.generators ? myparcelle-ci-release-read)
    && !(registrarOnly.clan.core.vars.generators ? myparcelle-ci-github-token)
    && !valid (hostConfig "ci-01" { registrar = true; })
    && !valid (hostConfig "ci-01" { access = false; })
    && lib.all (name: !valid (hostConfig name { mode = "off"; })) (lib.remove "ci-01" ciHosts)
  )
  "only ci-01 may have read access, and active mode needs both read access and repository runner administration";
pkgs.runCommand "check-ci-release-signal"
  {
    nativeBuildInputs = [
      pkgs.python3
      pkgs.gnugrep
    ];
  }
  ''
    # What each host ships: the mint step names the `-rf-` runner, the helper's cap
    # is the host's heavy slots less one and its switchable slots exclude the
    # production-image slot, and the mode is the inventory's.
    ${lib.concatMapStringsSep "\n" (name: ''
      script=${etcPath name}
      case "$script" in */libexec/atyrode/myparcelle-ci-release-signal) ;; *) echo "${name}: unexpected helper $script" >&2; exit 1 ;; esac
      grep -Fx 'mode=${modeOf name}' "$script"
      grep -Fx 'host=${name}' "$script"
      grep -Fx 'cap=${toString (lib.length (heavy name) - 1)}' "$script"
      grep -Fx 'switchable=(${lib.concatMapStringsSep " " toString (switchableOf name)})' "$script"
      grep -Fx "read_command=${lib.escapeShellArg ""}" "$script"
      grep -Fx 'token_file=/run/secrets/vars/myparcelle-ci-github-token/token' "$script"
      grep -F 'suffix=-rf' ${mintScript name "myparcelle-ci-runner-1"}
      grep -F '$slot$suffix-$(date +%s)' ${mintScript name "myparcelle-ci-runner-1"}
    '') ciHosts}

    # The enabled helper receives the command, not the identity or a token
    # for the read side. The registrar path cannot use a leftover runner token.
    grep -Fx 'read_command=${active.myparcelle.ciHost.releaseFirst.readCommand}' \
      ${active.environment.etc."myparcelle-ci/release-signal".source}
    grep -Fx "token_file=${lib.escapeShellArg ""}" ${
      registrarOnly.environment.etc."myparcelle-ci/release-signal".source
    }

    # One heavy slot: the helper's cap is 0, which its decision treats as never switching.
    one=${oneHeavy.config.environment.etc."myparcelle-ci/release-signal".source}
    grep -Fx 'cap=0' "$one"
    grep -Fx 'switchable=(1)' "$one"

    # Off: the shipped script, run with no network or state, answers normal
    # for every slot and touches nothing.
    ${lib.concatMapStringsSep "\n" (name: ''
      inert=$(mktemp -d)
      (
        cd "$inert"
        for slot in 1 2 3 4 5 6; do
          test "$(${etcPath name} decide $slot)" = normal
        done
        ${etcPath name} disarm 1
        ${etcPath name} recheck 1
      )
      test -z "$(ls -A "$inert")"
      test ! -e /run/myparcelle-ci-release-first
    '') (lib.filter (name: modeOf name == "off") ciHosts)}

    # One place makes each kind of call: inventory in `request`, the removal
    # protocol's single-runner read and delete in the shared library. A new curl
    # call anywhere else is a new endpoint and needs this check to learn it.
    test "$(grep -c '^ *curl -q ' ${source})" = 1
    test "$(grep -c '^ *curl -q ' ${removal})" = 1
    if grep -n -e '/logs' -e '/artifacts' -e 'download' ${source} ${removal}; then
      echo 'the helper must never call a log or artifact endpoint' >&2
      exit 1
    fi

    mkdir -p ${root}
    python3 ${./ci-release-signal-test.py} ${root} ${toString port} ${variantArguments}
    touch "$out"
  ''
