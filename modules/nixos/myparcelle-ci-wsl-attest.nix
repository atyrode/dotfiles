{
  pkgs,
  operator,
  autoUnit,
  budget,
  networkingMode,
}:
let
  inherit (pkgs) lib;
  controllerPrefix = lib.removeSuffix "\n" (
    builtins.readFile ../../vars/per-machine/dev-01/wireguard-network-fleet/prefix/value
  );
  macTernHost = import ../../fleet/mac-tern-host.nix;
  # Keep the ephemeral attestation canary disjoint from the reserved Windows
  # fleet peer address in fleet/mac-tern-host.nix (0000:ffff:0000:0002).
  fleet6Suffix = "0:ffff:0:3";
  fleet6Canary = "${controllerPrefix}:${fleet6Suffix}";
  # Expand each hextet to 4 lowercase hex digits so 0:ffff:0:2 and 0000:ffff:0000:0002 compare equal.
  pad4 =
    g:
    let
      s = lib.toLower g;
    in
    builtins.substring (builtins.stringLength s) 4 "0000" + s;
  normAddr =
    addr: lib.concatStringsSep ":" (map pad4 (lib.filter (x: x != "") (lib.splitString ":" addr)));
  ciAddress = import ../../fleet/machines/ci-01/address.nix;
  wslAddress = import ../../fleet/machines/wsl/address.nix;
  fixture =
    assert lib.assertMsg (
      normAddr fleet6Canary != normAddr macTernHost.clientAddress
    ) "WSL CI attestation fleet6 canary must not collide with fleet/mac-tern-host.nix clientAddress";
    pkgs.writeShellApplication {
      name = "wsl-ci-attest-fixture";
      inheritPath = false;
      runtimeInputs = with pkgs; [
        coreutils
        gnugrep
        iproute2
        jq
        python3
        util-linux
      ];
      text = ''
        probe_seconds=${toString budget.probeSeconds}
        fleet4=${lib.escapeShellArg ciAddress.ipv4}
        fleet6=${lib.escapeShellArg fleet6Canary}
        imds4=${lib.escapeShellArg wslAddress.metadataIPv4}
        lan4=${lib.escapeShellArg wslAddress.cutoverFixture.lan4}
        outer4=${lib.escapeShellArg wslAddress.cutoverFixture.outer4}
        inner4=${lib.escapeShellArg wslAddress.cutoverFixture.inner4}
        imds6=fd00:ec2::254
        canary=${./myparcelle-ci-wsl-canary.py}
        host_mirrored_port=${toString wslAddress.mirroredHostCanaryPort}
        ${builtins.readFile ./myparcelle-ci-wsl-attest-fixture.sh}
      '';
    };
in
pkgs.writeShellApplication {
  name = "wsl-ci-attest";
  inheritPath = false;
  runtimeInputs = with pkgs; [
    coreutils
    glibc.bin
    gnugrep
    gnused
    iproute2
    jq
    systemd
    util-linux
  ];
  text = ''
    operator=${lib.escapeShellArg operator}
    auto_unit=${lib.escapeShellArg autoUnit}
    # shellcheck source=/dev/null
    source ${./myparcelle-ci-wsl-hold.sh}
    native_canary=${./myparcelle-ci-wsl-attest-native.ps1}
    networking_mode=${lib.escapeShellArg networkingMode}
    listener_seconds=${toString budget.listenerSeconds}
    native_kill_seconds=${toString budget.nativeKillSeconds}
    fixture=${lib.getExe fixture}
    nat_probe=${lib.escapeShellArg (builtins.head wslAddress.publicResolvers)}
    ${builtins.readFile ./myparcelle-ci-wsl-attest.sh}
  '';
}
