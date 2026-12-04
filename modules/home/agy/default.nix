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
    toolPermission = "proceed-in-sandbox";
    enableTerminalSandbox = true;
    artifactReviewPolicy = "asks-for-review";
    notifications = true;
    permissions = {
      allow = [
        "command(git status)"
        "command(git diff)"
        "command(git log)"
        "command(git branch)"
        "command(git show)"
        "command(nix flake check)"
        "command(nix build)"
        "command(nix eval)"
        "command(gh pr view)"
        "command(gh pr list)"
        "command(gh pr status)"
        "command(gh pr diff)"
        "command(gh pr checks)"
        "command(gh issue view)"
        "command(gh issue list)"
        "command(gh run view)"
        "command(gh run list)"
      ];
      ask = [
        "command(git push)"
        "command(gh pr create)"
        "command(gh pr merge)"
      ];
      deny = [
        "command(sudo)"
        "command(rm -rf /)"
        "command(regex:git .*--no-verify.*)"
        "command(regex:git .*core\\.hooksPath.*)"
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
