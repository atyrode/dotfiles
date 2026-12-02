{ pkgs, hostConfig }:
let
  inherit (pkgs) lib;
  # Change both tools' output paths without building alternate packages.
  bump =
    pkg:
    pkg.overrideAttrs (old: {
      pname = old.pname + "-tool-path-check";
    });
  bumpedHost = hostConfig.extendModules {
    modules = [
      {
        nixpkgs.overlays = [
          (_final: prev: {
            omp = bump prev.omp;
            git = bump prev.git;
          })
        ];
      }
    ];
  };
  services = [
    "tern-workspace-daemon"
    "tern-workspace-install"
    "tern-workspace-web"
    "tern-workspace-native"
  ];
  unitText = host: name: host.config.systemd.units."${name}.service".text;
  hasToolStorePath =
    text:
    lib.any (line: builtins.match ".*/nix/store/[0-9a-z]{32}-(omp|git)([-/].*)?" line != null) (
      lib.splitString "\n" text
    );
  etc = hostConfig.config.environment.etc;
  tools = etc."tern-workspace/tools".source;
  bumpedTools = bumpedHost.config.environment.etc."tern-workspace/tools".source;
  daemon = hostConfig.config.systemd.services.tern-workspace-daemon;
in
assert lib.assertMsg (
  toString tools != toString bumpedTools
) "A tool bump must change the profile that activation links into /etc";
assert lib.all (
  name:
  let
    baseline = unitText hostConfig name;
    bumped = unitText bumpedHost name;
  in
  lib.assertMsg (baseline == bumped) "${name}.service changed with the tool packages"
  && lib.assertMsg (!hasToolStorePath baseline) "${name}.service embeds a tool store path"
) services;
assert lib.assertMsg (lib.hasInfix ":/etc/static/tern-workspace/tools/bin:" daemon.environment.PATH)
  "The daemon must launch tools through the activation-managed profile";
assert lib.assertMsg (
  !daemon.restartIfChanged && !daemon.stopIfChanged && daemon.serviceConfig.SuccessExitStatus == 143
) "A switch must not restart or stop the daemon that owns the panes";
pkgs.runCommand "check-tern-workspace-tool-path" { } ''
  test -x ${tools}/bin/omp
  test -x ${tools}/bin/git
  test -x ${etc."tern-workspace/install".source}
  test -x ${etc."tern-workspace/wait-for-daemon".source}
  touch "$out"
''
