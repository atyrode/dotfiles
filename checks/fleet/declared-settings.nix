{
  hostConfigs,
  hosts,
  lib,
  pkgs,
  system,
}:

let
  platform = if pkgs.stdenv.hostPlatform.isDarwin then "darwin" else "linux";
  tern = pkgs.callPackage ../../modules/home/tern/package.nix { inherit platform; };
  home = name: hostConfigs.${name}.config.home-manager.users.${hosts.${name}.username}.home;
  hasTern = name: builtins.any (pkg: lib.getName pkg == "tern-settings") (home name).packages;
  python = pkgs.python3.withPackages (ps: [ ps.ruamel-yaml ]);
in
assert lib.assertMsg (
  platform != "darwin" || hasTern "macbook"
) "macbook must provide its Tern settings command";
assert lib.assertMsg (
  system != "x86_64-linux"
  || (hasTern "dev-01" && hasTern "wsl" && !(lib.any hasTern (import ../../fleet/ci-hosts.nix)))
) "only the Linux Tern hosts should provide the Tern settings command";
pkgs.runCommand "check-declared-settings"
  {
    nativeBuildInputs = [
      pkgs.bash
      pkgs.jq
      python
    ];
  }
  ''
    python3 ${./declared-settings.py} ${tern.bundle} ${pkgs.omp-settings}/libexec/atyrode/omp-settings \
      ${tern}/libexec/atyrode/tern-settings \
      ${../../pkgs/atyrode/lib}/apply.sh
    touch "$out"
  ''
