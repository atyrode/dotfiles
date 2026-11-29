{ pkgs, ... }:

{
  home.packages = [
    (pkgs.callPackage ./package.nix {
      platform = if pkgs.stdenv.hostPlatform.isDarwin then "darwin" else "linux";
    })
  ];
}
