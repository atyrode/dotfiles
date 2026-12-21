{
  config,
  lib,
  pkgs,
  ...
}@args:

let
  homeDir = config.home.homeDirectory;
  isLinux = pkgs.stdenv.hostPlatform.isLinux;
  # Home Manager passes `osConfig` as a special argument only when the
  # module is embedded in a nixos or nix-darwin configuration; a module
  # argument with a default would still be looked up and fail, so it is read
  # from the argument set instead. Combined with `isLinux`, that identifies
  # NixOS hosts (where `/run/current-system` and `/etc/profiles/per-user` exist).
  isNixos = isLinux && args ? osConfig;
  # Upstream agy's internal Linux exebox pivot_root sandbox omits /nix by
  # default, so execve("/proc/self/exe") fails with ENOENT resolving PT_INTERP.
  # Granular read_file(...) allow rules instruct exebox to bind-mount the Nix
  # store and profile paths (including Home Manager's per-user profile on
  # NixOS with useUserPackages = true) read-only before pivot_root, preserving
  # write and network isolation without exposing /nix wholesale (keeping
  # /nix/var/nix/daemon-socket, /nix/var/nix/db, and gcroots hidden).
  nixReadAllowRules = lib.optionals isLinux (
    [
      "read_file(${builtins.storeDir})"
      "read_file(/nix/var/nix/profiles)"
      "read_file(${homeDir}/.nix-profile)"
      "read_file(${homeDir}/.local/state/nix/profiles)"
    ]
    ++ lib.optionals isNixos [
      "read_file(/run/current-system)"
      "read_file(/etc/profiles/per-user/${config.home.username})"
    ]
  );
  settingsDirectory = "${homeDir}/.gemini/antigravity-cli";
  settingsPath = "${settingsDirectory}/settings.json";
  settingsText = builtins.toJSON {
    "$schema" = "https://antigravity.google/schemas/v1/settings.json";
    agentMode = "auto";
    toolPermission = "always-proceed";
    # On Linux, nixReadAllowRules above bind-mounts the Nix store and profile
    # paths read-only before pivot_root so sandboxed commands can run Nix-linked
    # binaries. Keep Darwin unchanged until verified there.
    enableTerminalSandbox = isLinux;
    artifactReviewPolicy = "asks-for-review";
    notifications = true;
    permissions =
      lib.optionalAttrs (nixReadAllowRules != [ ]) {
        allow = nixReadAllowRules;
      }
      // {
        ask = [
          "command(atyrode apply)"
          "command(nixos-rebuild)"
          "command(regex:deploy/clever/.*)"
        ];
        deny = [
          "command(sudo)"
          "command(rm -rf /)"
          "command(regex:git .*--no-verify.*)"
          "command(regex:git .*core\\.hooksPath.*)"
          "command(regex:git .*push.*(--force|-f)(\\s|$))"
          "command(regex:gh pr merge.*--admin)"
          "read_file(${homeDir}/.ssh)"
          "write_file(${homeDir}/.ssh)"
          "read_file(${homeDir}/.gnupg)"
          "write_file(${homeDir}/.gnupg)"
          "write_file(${settingsPath})"
        ];
      };
  };
  settingsTemplate = pkgs.writeText "agy-settings.json" settingsText;
in
{
  # Nix owns the declared baseline of Antigravity CLI's settings (execution
  # mode, terminal sandbox, artifact review, and scoped permission rules).
  # Activation merges only these declared keys into
  # ~/.gemini/antigravity-cli/settings.json via the shared JSON applicator,
  # preserving CLI-owned mutable keys such as trustedWorkspaces, model, and
  # gcp. A reference copy stays in ~/.local/share for inspection and checks.
  home.file.".local/share/atyrode/agy-settings.json".text = settingsText;

  home.activation.installAgySettings =
    lib.hm.dag.entryAfter
      [
        "installPackages"
        "linkGeneration"
      ]
      ''
        if [[ -v DRY_RUN ]]; then
          if [[ -e ${lib.escapeShellArg settingsPath} ]]; then
            ${pkgs.python3}/bin/python3 ${../../../pkgs/apply-settings/apply_settings.py} \
              --target ${lib.escapeShellArg settingsPath} --settings ${settingsTemplate} plan || true
          else
            echo "Would install declared Antigravity CLI settings at ${settingsPath}"
          fi
        else
          if ! ${pkgs.python3}/bin/python3 ${../../../pkgs/apply-settings/apply_settings.py} \
            --target ${lib.escapeShellArg settingsPath} --settings ${settingsTemplate} apply; then
            echo "warning: Antigravity CLI settings reconciliation failed at ${settingsPath}" >&2
          fi
        fi
      '';
}
