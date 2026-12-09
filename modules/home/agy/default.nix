{
  config,
  lib,
  pkgs,
  ...
}:

let
  homeDir = config.home.homeDirectory;
  settingsDirectory = "${homeDir}/.gemini/antigravity-cli";
  settingsPath = "${settingsDirectory}/settings.json";
  settingsText = builtins.toJSON {
    "$schema" = "https://antigravity.google/schemas/v1/settings.json";
    agentMode = "auto";
    toolPermission = "always-proceed";
    # Upstream agy's internal exebox pivot_root sandbox omits /nix on NixOS,
    # breaking commands that resolve /nix/store paths. Flip back to true once
    # upstream bind-mounts /nix.
    enableTerminalSandbox = false;
    artifactReviewPolicy = "asks-for-review";
    notifications = true;
    permissions = {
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
