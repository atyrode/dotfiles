{
  config,
  lib,
  pkgs,
  ...
}:

{
  home.packages = [
    (pkgs.callPackage ./package.nix {
      platform = if pkgs.stdenv.hostPlatform.isDarwin then "darwin" else "linux";
    })
  ];

  # The operator's button for agent autonomy. Its host half runs in the session
  # daemon beside the switch file, which is on dev-01 only; Tern watches this
  # directory and loads the plugin without a restart. docs/agent-tools.md#autopilot
  xdg.configFile."tern/plugins/away-switch.path" = lib.mkIf (
    (config.home.sessionVariables.ATYRODE_HOST or null) == "dev-01"
  ) { text = "${./away-switch}\n"; };

  # Tern brings a chat back with the bare omp binary it saw; this sends it
  # through the launcher again. docs/tern-workspace.md#restored-chats
  xdg.configFile."tern/plugins/omp-launcher.path" = lib.mkIf pkgs.stdenv.hostPlatform.isLinux {
    text = "${./omp-launcher}\n";
  };
  home.file."Library/Application Support/Tern/plugins/omp-launcher.path" =
    lib.mkIf pkgs.stdenv.hostPlatform.isDarwin
      { text = "${./omp-launcher}\n"; };

  # Lightens the window on battery or a weak charger. It asks macOS, so it is
  # for Macs only. docs/tern-workspace.md#lighter-on-battery
  home.file."Library/Application Support/Tern/plugins/power-saver.path" =
    lib.mkIf pkgs.stdenv.hostPlatform.isDarwin
      { text = "${./power-saver}\n"; };
}
