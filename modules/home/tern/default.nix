{ windows }:
{
  lib,
  pkgs,
  ...
}:

let
  seed = pkgs.callPackage ./package.nix {
    platform = if pkgs.stdenv.hostPlatform.isDarwin then "darwin" else "linux";
  };
  nativeSeed = pkgs.callPackage ./package.nix { platform = "windows"; };
in
{
  home.packages = [ seed ] ++ lib.optional windows nativeSeed;
  home.activation.ternSeed = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    run ${lib.getExe seed} apply
  '';
}
