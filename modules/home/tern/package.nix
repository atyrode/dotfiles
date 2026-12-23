{
  fetchFromGitHub,
  lib,
  platform,
  python3,
  runCommand,
  writeShellApplication,
}:

let
  name = "tern-settings" + lib.optionalString (platform == "windows") "-windows";
  plugin = fetchFromGitHub {
    owner = "atyrode";
    repo = "tern-omp-quota";
    rev = "f73d7ed688dc832b116a629974dee855e0a89f9f";
    hash = "sha256-Y64ZwANdc2XJlISkZ7i02KZCtZv3cUsHoOehZlNy1mo=";
  };
  # On a Mac the power-saver plugin chooses the material by the charger.
  settings =
    if platform == "darwin" then
      builtins.toFile "tern-settings.json" (
        builtins.toJSON (removeAttrs (lib.importJSON ./settings.json) [ "material" ])
      )
    else
      ./settings.json;
  sources = runCommand "tern-settings-tool" { } ''
    mkdir "$out"
    cp ${./tern.py} "$out/tern.py"
    cp ${../../../pkgs/apply-settings/apply_settings.py} "$out/apply_settings.py"
  '';
  bundle = runCommand "tern-settings-bundle" { } ''
    mkdir "$out"
    cp ${sources}/*.py "$out/"
    cp ${settings} "$out/settings.json"
    cp -R ${plugin} "$out/omp-quota"
  '';
in
(writeShellApplication {
  inherit name;
  text = ''
    exec ${python3.interpreter} ${sources}/tern.py --platform ${platform} \
      --settings ${settings} --plugin ${plugin} "$@"
  '';
}).overrideAttrs
  (previous: {
    destination = "/libexec/atyrode/${name}";
    passthru = (previous.passthru or { }) // {
      inherit bundle;
    };
  })
