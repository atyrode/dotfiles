{
  fetchFromGitHub,
  jq,
  lib,
  platform,
  python3,
  runCommand,
  writeShellApplication,
}:

let
  name = "atyrode-tern-seed" + lib.optionalString (platform == "windows") "-windows";
  seed = lib.recursiveUpdate (lib.importJSON ./settings.json) (import ./overrides.nix).${platform};
  plugin = fetchFromGitHub {
    owner = "atyrode";
    repo = "tern-omp-quota";
    rev = "f73d7ed688dc832b116a629974dee855e0a89f9f";
    hash = "sha256-Y64ZwANdc2XJlISkZ7i02KZCtZv3cUsHoOehZlNy1mo=";
  };
  seedFile = builtins.toFile "tern-${platform}-defaults.json" (builtins.toJSON seed);
  classifier = ../../../pkgs/omp-seed/classify.jq;
  bundle = runCommand "tern-seed-${platform}-bundle" { } ''
    mkdir "$out"
    cp ${./seed.py} "$out/seed.py"
    cp ${seedFile} "$out/settings.json"
    cp ${classifier} "$out/classify.jq"
    cp -R ${plugin} "$out/omp-quota"
  '';
in
(writeShellApplication {
  inherit name;
  runtimeInputs = [ jq ];
  text = ''
    exec ${python3.interpreter} ${./seed.py} --platform ${platform} \
      --seed ${seedFile} --plugin ${plugin} --classifier ${classifier} "$@"
  '';
  meta.mainProgram = name;
}).overrideAttrs
  (previous: {
    passthru = (previous.passthru or { }) // {
      inherit bundle;
    };
  })
