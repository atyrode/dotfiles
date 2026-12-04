{
  homeConfigs,
  lib,
  pkgs,
}:

let
  agyVersion = lib.getVersion pkgs.agy;
  homes = lib.mapAttrsToList (
    name: home:
    let
      inherit (home) config;
    in
    {
      inherit name;
      homeDirectory = config.home.homeDirectory;
      hasAgyPackage = builtins.any (pkg: lib.getName pkg == "agy") config.home.packages;
      settingsText = config.home.file.".local/share/atyrode/agy-settings.json".text;
      activation = pkgs.writeText "${name}-install-agy-settings" config.home.activation.installAgySettings.data;
    }
  ) homeConfigs;
  manifest = pkgs.writeText "agy-homes-manifest.json" (builtins.toJSON homes);
in
pkgs.runCommand "check-agy"
  {
    nativeBuildInputs = [
      pkgs.bash
      pkgs.coreutils
      pkgs.jq
    ];
  }
  ''
    set -euo pipefail

    agy_bin=${lib.escapeShellArg (lib.getExe pkgs.agy)}
    actual_version="$("$agy_bin" --version)"
    test "$actual_version" = ${lib.escapeShellArg agyVersion}
    "$agy_bin" --help >/dev/null

    jq -e 'length > 0' ${manifest} >/dev/null
    while IFS= read -r item; do
      name="$(jq -r '.name' <<<"$item")"
      old_home="$(jq -r '.homeDirectory' <<<"$item")"
      has_pkg="$(jq -r '.hasAgyPackage' <<<"$item")"
      activation="$(jq -r '.activation' <<<"$item")"

      test "$has_pkg" = "true" || {
        echo "home $name is missing pkgs.agy" >&2
        exit 1
      }

      jq -e '
        .agentMode == "auto"
        and .toolPermission == "proceed-in-sandbox"
        and .enableTerminalSandbox == true
        and .artifactReviewPolicy == "asks-for-review"
        and .notifications == true
        and (.permissions.allow | type == "array" and length > 0)
        and (.permissions.ask | type == "array" and length > 0)
        and (.permissions.deny | type == "array" and length > 0)
        and ((.permissions.allow | index("command(*)")) == null)
        and ((.permissions.allow | index("write_file(*)")) == null)
      ' <(jq -r '.settingsText' <<<"$item") >/dev/null

      home="$TMPDIR/home-$name"
      mkdir -p "$home"
      fragment="$TMPDIR/activate-$name.sh"
      sed "s|$old_home|$home|g" "$activation" > "$fragment"

      # Dry run on a clean home leaves no settings file on disk.
      HOME="$home" DRY_RUN=1 bash -euc "source $fragment" >"$TMPDIR/dry-$name.log" 2>&1
      test ! -e "$home/.gemini/antigravity-cli/settings.json"

      # First activation creates settings.json with mode 0600 and declared keys.
      HOME="$home" bash -euc "source $fragment"
      settings="$home/.gemini/antigravity-cli/settings.json"
      test -f "$settings"
      test "$(stat -c '%a' "$settings")" = "600"
      jq -e '.agentMode == "auto" and .toolPermission == "proceed-in-sandbox"' "$settings" >/dev/null

      # Existing CLI-owned state survives reconciliation while drifted declared keys reset.
      jq '. + {agentMode: "", model: "custom-model", trustedWorkspaces: ["/tmp/repo"]}' "$settings" > "$settings.edit"
      mv "$settings.edit" "$settings"
      chmod 600 "$settings"
      HOME="$home" DRY_RUN=1 bash -euc "source $fragment" >"$TMPDIR/plan-$name.log" 2>&1
      grep -q 'agentMode' "$TMPDIR/plan-$name.log"
      jq -e '.agentMode == ""' "$settings" >/dev/null

      HOME="$home" bash -euc "source $fragment"
      jq -e '
        .agentMode == "auto"
        and .model == "custom-model"
        and .trustedWorkspaces == ["/tmp/repo"]
      ' "$settings" >/dev/null

      # Re-running is idempotent.
      cp "$settings" "$TMPDIR/before-$name.json"
      HOME="$home" bash -euc "source $fragment"
      cmp "$TMPDIR/before-$name.json" "$settings"

      # Malformed JSON warns without failing activation or overwriting the file.
      printf '{broken\n' > "$settings"
      HOME="$home" bash -euc "source $fragment" 2>"$TMPDIR/bad-$name.err"
      grep -q 'warning: Antigravity CLI settings reconciliation failed' "$TMPDIR/bad-$name.err"
      grep -qx '{broken' "$settings"
    done < <(jq -c '.[]' ${manifest})

    mkdir "$out"
  ''
