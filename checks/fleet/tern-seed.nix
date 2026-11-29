{
  hostConfigs,
  hosts,
  lib,
  pkgs,
  system,
}:

let
  platform = if pkgs.stdenv.hostPlatform.isDarwin then "darwin" else "linux";
  seed = pkgs.callPackage ../../modules/home/tern/package.nix { inherit platform; };
  activation =
    name: hostConfigs.${name}.config.home-manager.users.${hosts.${name}.username}.home.activation;
  wired = name: lib.hasInfix "/bin/atyrode-tern-seed apply" (activation name).ternSeed.data;
  host = if platform == "darwin" then "macbook" else "dev-01";
  activationScript = pkgs.writeText "tern-seed-activation" (activation host).ternSeed.data;
in
assert lib.assertMsg (
  platform != "darwin" || wired "macbook"
) "macbook must seed Tern during activation";
assert lib.assertMsg (
  system != "x86_64-linux" || (wired "dev-01" && wired "wsl" && !(activation "ci-01" ? ternSeed))
) "only the Linux Tern hosts should seed Tern during activation";
pkgs.runCommand "check-tern-seed"
  {
    nativeBuildInputs = [
      pkgs.jq
      pkgs.python3
    ];
  }
  ''
    ${lib.getExe seed} --help >/dev/null
    python3 ${./tern-seed.py} ${seed.bundle} ${platform} ${
      lib.optionalString (system != "aarch64-linux") "${activationScript}"
    }
    touch "$out"
  ''
