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
  wslAddress = import ../../fleet/machines/wsl/address.nix;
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
      imds4=${lib.escapeShellArg wslAddress.metadataIPv4}
      lan4=${lib.escapeShellArg wslAddress.cutoverFixture.lan4}
      outer4=${lib.escapeShellArg wslAddress.cutoverFixture.outer4}
      inner4=${lib.escapeShellArg wslAddress.cutoverFixture.inner4}
      imds6=fd00:ec2::254
      canary=${../../modules/nixos/myparcelle-ci-wsl-canary.py}
      # shellcheck source=/dev/null
      source ${../../modules/nixos/myparcelle-ci-wsl-hold.sh}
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
    nat_probe=${lib.escapeShellArg (builtins.head wslAddress.publicResolvers)}
    ${builtins.readFile ./wsl-ci-cutover.sh}
  '';
}
