{
  config,
  lib,
  pkgs,
  ...
}:

let
  settingsText = builtins.toJSON {
    permissions.allow = [ "Bash(gh pr merge:*)" ];
  };
  settingsTemplate = pkgs.writeText "claude-settings.json" settingsText;
  settingsDirectory = "${config.home.homeDirectory}/.claude";
  settingsPath = "${settingsDirectory}/settings.json";
in
{
  # Nix owns Claude Code's durable operator policy: instructions come from the
  # generated agent context (modules/home/agents) and declared permission rules
  # from here. Activation merges only these declared keys into
  # ~/.claude/settings.json via the shared JSON applicator, preserving
  # user- and CLI-owned keys. A reference copy stays in ~/.local/share for
  # inspection and checks.
  home.file.".local/share/atyrode/claude-settings.json".text = settingsText;

  home.activation.installClaudeSettings =
    lib.hm.dag.entryAfter
      [
        "installPackages"
        "linkGeneration"
      ]
      ''
        if [[ -v DRY_RUN ]]; then
          if [[ -e ${lib.escapeShellArg settingsPath} || -L ${lib.escapeShellArg settingsPath} ]]; then
            ${pkgs.python3}/bin/python3 ${../../../pkgs/apply-settings/apply_settings.py} \
              --target ${lib.escapeShellArg settingsPath} --settings ${settingsTemplate} plan || true
          else
            echo "Would install declared Claude settings at ${settingsPath}"
          fi
        else
          if ! ${pkgs.python3}/bin/python3 ${../../../pkgs/apply-settings/apply_settings.py} \
            --target ${lib.escapeShellArg settingsPath} --settings ${settingsTemplate} apply; then
            echo "warning: Claude settings reconciliation failed at ${settingsPath}" >&2
          fi
        fi
      '';
}
