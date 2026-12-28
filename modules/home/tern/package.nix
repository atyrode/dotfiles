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
    rev = "8b99b63cceab14656a49cf783d590df62620f856";
    hash = "sha256-VF45nNlKd2L7PYqNcKitESlRW5SgDd+or+3VJp4q7a0=";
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
