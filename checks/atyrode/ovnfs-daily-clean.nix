{ atyrode, pkgs }:

pkgs.runCommand "check-atyrode-ovnfs-daily-clean"
  {
    nativeBuildInputs = [
      atyrode
      pkgs.git
      pkgs.python3
    ];
  }
  ''
    python3 ${./ovnfs-daily-clean-test.py} ${../../modules/home/ovnfs/daily-clean.py}
    touch $out
  ''
