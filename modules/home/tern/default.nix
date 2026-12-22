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
  # directory and loads the plugin without a restart. docs/agent-tools.md#away-switch
  xdg.configFile."tern/plugins/away-switch.path" = lib.mkIf (
    (config.home.sessionVariables.ATYRODE_HOST or null) == "dev-01"
  ) { text = "${./away-switch}\n"; };
}
