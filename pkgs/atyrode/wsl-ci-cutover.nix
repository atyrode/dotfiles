{
  pkgs,
  revision,
}:
let
  inherit (pkgs) lib;
  controllerPrefix = lib.removeSuffix "\n" (
    builtins.readFile ../../vars/per-machine/dev-01/wireguard-network-fleet/prefix/value
  );
  ciAddress = import ../../fleet/machines/ci-01/address.nix;
  metadata = (import ../../fleet/machines/wsl/address.nix).metadataIPv4;
  fixture = pkgs.writeShellApplication {
    name = "wsl-ci-cutover-fixture";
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
      fleet4=${lib.escapeShellArg ciAddress.ipv4}
      fleet6=${lib.escapeShellArg "${controllerPrefix}:0:ffff:0:2"}
      imds4=${lib.escapeShellArg metadata}
      imds6=fd00:ec2::254
      canary=${../../modules/nixos/myparcelle-ci-wsl-canary.py}
      ${builtins.readFile ./wsl-ci-cutover-fixture.sh}
    '';
  };
in
pkgs.writeShellApplication {
  name = "wsl-ci-cutover";
  runtimeInputs = with pkgs; [
    coreutils
    gnugrep
    gnused
    iproute2
    jq
    libiconv
  ];
  text = ''
    revision=${lib.escapeShellArg revision}
    atyrode=${lib.getExe pkgs.atyrode}
    native_canary=${./wsl-ci-cutover-native.ps1}
    fixture=${lib.getExe fixture}
    ${builtins.readFile ./wsl-ci-cutover.sh}
  '';
}
