# Offline systemd/NixOS switch test. The actual CI manager and its generated
# units run in one VM; only the expensive isolation proof is supplied as a
# fixture receipt. No runner registration, Windows interop or registry fetch.
{ pkgs }:
let
  inherit (pkgs) lib;
  prefix = "myparcelle-ci-wsl";
  unit = "${prefix}-attest-auto";
  store = "/var/lib/${prefix}";
  lease = "/run/atyrode-wsl-ci-activation.lock";
  legacyDropins = "/run/systemd/system";
  workerPid = "/run/wsl-generation-worker-pid";
  wslAddress = import ../../fleet/machines/wsl/address.nix;
  natProbe = lib.head wslAddress.publicResolvers;
  wslinfo = pkgs.writeShellScript "wslinfo-generation-fixture" ''
    [[ $# == 1 && $1 == --networking-mode ]] || exit 64
    echo nat
  '';
  # The fixture supplies proof, not a bypass: load a generated wrapper's
  # actual inputs to read (or seed) its fingerprint without running the live
  # Windows/canary/image phases. $0 must be the installed controller, which
  # is among the fingerprint inputs. The auto worker runs unmodified.
  receiptFixture = pkgs.writeShellScriptBin "wsl-generation-fingerprint" ''
    set -euo pipefail
    manager=$1
    export FIXTURE_RECEIPT_MODE=''${2:-read}
    set --
    exec() {
      local shell=$1
      shift
      [[ ''${1:-} == -e && ''${2:-} == -u && ''${3:-} == -o && ''${4:-} == pipefail ]]
      shift 4
      "$shell" -euo pipefail -c '
        source <(${lib.getExe pkgs.gnused} "/^# Leftovers of a SIGKILLed fetch/,$ d" "$0")
        open_state
        systemctl start "$prefix-egress.service"
        input=$(fingerprint_input)
        hash=$(fingerprint_hash "$input")
        if [[ $FIXTURE_RECEIPT_MODE == seed ]]; then
          printf "%s 3\n%s\n" "$hash" "$input" >"$state/verified"
        fi
        printf "%s\n" "$hash"
      ' "$@"
    }
    source "$manager"
  '';
  waitForWorker = pkgs.writeShellScript "wsl-generation-wait-for-worker" ''
    set -eu
    while :; do
      pid=$(${lib.getExe' pkgs.systemd "systemctl"} show -p MainPID --value ${unit}.service)
      if ((pid > 0)); then
        for child in $(${lib.getExe' pkgs.coreutils "cat"} "/proc/$pid/task/$pid/children"); do
          case "$(${lib.getExe' pkgs.coreutils "readlink"} "/proc/$child/exe")" in
            */bin/flock) printf '%s\n' "$pid"; exit 0 ;;
          esac
        done
      fi
      ${lib.getExe' pkgs.coreutils "sleep"} .1
    done
  '';
in
pkgs.testers.runNixOSTest {
  name = "wsl-ci-generation-rehearsal";
  globalTimeout = 300;
  nodes.wsl = { config, ... }: {
    imports = [
      ../../modules/nixos/myparcelle-ci-wsl.nix
      ./wsl-ci-clan-stub.nix
    ];
    system.switch.enable = true;
    services.openssh.enable = lib.mkForce false;
    systemd.services.sshd.enable = false;
    services.myparcelle-ci-wsl.maxSlots = 3;
    services.myparcelle-ci-wsl.networkingMode = "nat";
    # NixOS-WSL's interop registration, which the module requires; harmless here (nothing runs an MZ binary).
    boot.binfmt.registrations.WSLInterop = {
      magicOrExtension = "MZ";
      interpreter = "${pkgs.coreutils}/bin/false";
      fixBinary = true;
      wrapInterpreterInShell = false;
      preserveArgvZero = true;
    };
    # The guest's operator account, which the module gives dev-01's agent key (#1168).
    users.users.alex.isNormalUser = true;
    # See the same RFC1918 next-hop shape as WSL without any NAT backend.
    # The test harness assigns eth0 a private /24 on a VDE-only VLAN. Reserve
    # its last usable host as a next hop; no peer or forwarding is needed.
    networking.useDHCP = false;
    networking.defaultGateway = {
      interface = "eth0";
      address =
        let
          uplink = lib.head config.networking.interfaces.eth0.ipv4.addresses;
          network = lib.take 3 (lib.splitString "." uplink.address);
        in
        assert uplink.prefixLength == 24;
        lib.concatStringsSep "." (network ++ [ "254" ]);
    };
    virtualisation = {
      memorySize = 1024;
      vlans = [ ];
      interfaces.eth0 = {
        vlan = 1;
        assignIP = true;
      };
      qemu.networkingOptions = lib.mkForce [ ];
    };
    systemd.timers."${prefix}-warm".wantedBy = lib.mkForce [ ];
    environment.systemPackages = [ receiptFixture ];
    systemd.tmpfiles.rules = [ "L+ /bin/wslinfo - - - - ${wslinfo}" ];

    systemd.services."${prefix}-store".serviceConfig = {
      ExecStart = lib.mkForce "${pkgs.util-linux}/bin/mount -t tmpfs none ${store}/control";
      ExecStopPost = lib.mkForce "${pkgs.util-linux}/bin/umount ${store}/control";
    };
    specialisation = {
      first.configuration = {
        services.myparcelle-ci-wsl.bandwidthMbit = lib.mkForce 31;
        system.activationScripts.generation-fixture-legacy-watcher = {
          deps = [ "${prefix}-attest-request" ];
          text = ''
            rm -f ${legacyDropins}/${unit}.path.d/legacy.conf ${legacyDropins}/${unit}.service.d/legacy.conf
          '';
        };
      };
      later.configuration = {
        services.myparcelle-ci-wsl.attestBudget.slotSeconds = 421;
        system.activationScripts.generation-fixture-wait-for-worker = {
          deps = [ "${prefix}-attest-request" ];
          # The production wake starts the service after the switch has
          # snapshotted active units but before it reloads them. The old
          # ExecStart can get as far as flock, not past the shared lease.
          text = ''
            case "''${NIXOS_ACTION:-}" in
              switch | test)
                ${lib.getExe' pkgs.coreutils "timeout"} 10s ${waitForWorker} >${workerPid}
                ;;
            esac
          '';
        };
      };
    };
  };

  testScript = ''
    import shlex
    from datetime import timedelta

    unit = "${unit}"
    store = "${store}"
    legacy = f"{store}/attest-request"
    pending = f"{store}/attest-pending"
    wake = "/run/${prefix}/attest-wake"
    result = f"{store}/attest-result"
    restore = f"{store}/apply-restore"
    hold = f"{store}/operator-hold"
    lease = "${lease}"
    result_line = "receipt unchanged, nothing to re-run; operator hold from before the apply is kept; pool stays off"

    wsl.start()
    wsl.wait_for_unit("multi-user.target")
    network_snapshot = (
        "${lib.getExe pkgs.jq} -cen"
        ' --argjson addresses "$(ip -j -4 address show dev eth0 scope global)"'
        ' --argjson routes "$(ip -j -4 route show default)"'
        ' --argjson probe "$(ip -j -4 route get ${natProbe})"'
        """ '[$addresses[].addr_info[] | {local, prefixlen}] as $ips
             | [$routes[] | select(.dev == "eth0") | .gateway // empty] as $gateways
             | select(($ips | length) == 1 and ($gateways | length) == 1
                 and $probe[0].dev == "eth0" and $probe[0].gateway == $gateways[0])
             | {address: $ips[0], gateway: $gateways[0]}'"""
    )
    initial_network = wsl.wait_until_succeeds(network_snapshot, timeout=timedelta(seconds=30)).strip()
    wsl.succeed(f"install -m 0600 /dev/null {store}/jobs.img && (umask 077; cat /proc/sys/kernel/random/uuid > {hold})")
    hold_id = wsl.succeed(f"cat {hold}").strip()
    base = wsl.succeed("readlink -e /run/current-system").strip()
    first = wsl.succeed(f"readlink -e {base}/specialisation/first").strip()
    later = wsl.succeed(f"readlink -e {base}/specialisation/later").strip()
    assert len({base, first, later}) == 3

    def apply_under_lease(target, after=""):
        # Drain first, as the console apply does. The real worker must consume
        # this restore record without treating the existing hold as its own.
        wsl.succeed("script -qec 'ci-burst apply-drain' /dev/null >&2")
        wsl.succeed(f"grep -Fxq hold=kept {restore} && grep -Fxq holdid={hold_id} {restore}")
        body = f"""
            {target}/bin/switch-to-configuration test >&2
            test "$(readlink -e /run/current-system)" = {target}
            test "$({network_snapshot})" = {shlex.quote(initial_network)}
            test "$(head -n1 {pending})" = {target}
            seeded=$(wsl-generation-fingerprint {target}/sw/bin/ci-burst seed)
            {after}
            test "$(cat {hold})" = {hold_id}
        """
        wsl.succeed(f"timeout 60s flock -so {lease} bash -euc " + shlex.quote(body))

    def assert_admitted(target):
        expected = f" for {target}; {result_line}"
        wsl.wait_until_succeeds(f"grep -Fq {shlex.quote(expected)} {result}", timeout=timedelta(seconds=30))
        wsl.wait_until_succeeds(f"! systemctl is-active --quiet {unit}.service", timeout=timedelta(seconds=10))
        wsl.succeed(f"test ! -e {pending} && test ! -e {wake} && test ! -e {restore} && test \"$(cat {hold})\" = {hold_id}")
        assert wsl.succeed("ci-burst status 2>/dev/null").strip() == "WSL burst off: 0 active slots; operator hold=yes; configured slots=0"

    # On a first upgrade, the previously loaded units listen to the legacy
    # file. The drop-ins vanish during activation, *after* the request write
    # but *before* daemon-reload. A wake written before reload must still run.
    wsl.succeed(f"""
        set -e
        install -d ${legacyDropins}/{unit}.path.d ${legacyDropins}/{unit}.service.d
        printf 'legacy-request\\n' > {legacy}
        cat > ${legacyDropins}/{unit}.path.d/legacy.conf <<'EOF'
    [Path]
    PathExists=
    PathChanged={legacy}
    EOF
        cat > ${legacyDropins}/{unit}.service.d/legacy.conf <<'EOF'
    [Unit]
    ConditionPathExists=
    ConditionPathExists={legacy}
    [Service]
    ExecStart=
    ExecStartPre=
    ExecStart=${lib.getExe' pkgs.coreutils "touch"} /run/legacy-wsl-worker-fired
    EOF
        systemctl daemon-reload
        systemctl restart {unit}.path
        test "$(systemctl show -p SubState --value {unit}.path)" = waiting
    """)
    apply_under_lease(first)
    assert_admitted(first)
    wsl.succeed(f"test \"$(cat {legacy})\" = legacy-request && test ! -e /run/legacy-wsl-worker-fired")
    print("PASS: a switch with the legacy watcher loaded admits the first generation, leaving the operator hold")

    # The later attestation budget changes a tool fingerprint, so the old
    # manager cannot admit the receipt. Check that the very worker observed
    # before the reload survives the switch and reports the new decision.
    apply_under_lease(
        later,
        after=f"""
            old_pid=$(cat ${workerPid})
            old_manager=$(readlink -e {first}/sw/bin/ci-burst)
            tr '\\0' '\\n' < "/proc/$old_pid/environ" | grep -Fxq "WSL_CI_AUTO_MANAGER=$old_manager"
            test "$(systemctl show -p MainPID --value {unit}.service)" = "$old_pid"
            old_fingerprint=$(wsl-generation-fingerprint "$old_manager")
            test "$old_fingerprint" != "$seeded"
        """,
    )
    assert_admitted(later)
    wsl.wait_until_succeeds(
        f"journalctl -b -u {unit}.service _PID=$(cat ${workerPid}) -o cat | grep -Fq "
        + shlex.quote(f" for {later}; {result_line}"),
        timeout=timedelta(seconds=10),
    )
    print("PASS: the queued worker keeps its PID across the switch and admits the later generation's receipt")
  '';
}
