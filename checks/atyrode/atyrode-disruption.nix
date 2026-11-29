{ pkgs, atyrode }:
pkgs.runCommand "check-atyrode-disruption"
  {
    nativeBuildInputs = [
      pkgs.bash
      pkgs.jq
      pkgs.python3
    ];
  }
  ''
    python3 ${./disruption-test.py} ${atyrode}/libexec/atyrode-disruption ${../../pkgs/atyrode/lib/disruption.sh}
    touch "$out"
  ''
