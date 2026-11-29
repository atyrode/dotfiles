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
    if [[ -v DRY_RUN ]]; then
      export AGENT_TOOLS_DRY_RUN=1
    fi
    if ! ${lib.getExe seed} apply; then
      echo "warning: Tern seeding failed; inspect with atyrode-tern-seed status" >&2
    fi
  '';
}
