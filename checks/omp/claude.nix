{
  homeConfigs,
  nixosHomeConfigs ? { },
  lib,
  pkgs,
}:

let
  mkHomeEntry =
    name: home:
    let
      inherit (home) config;
    in
    {
      inherit name;
      homeDirectory = config.home.homeDirectory;
      settingsText = config.home.file.".local/share/atyrode/claude-settings.json".text;
      activation = pkgs.writeText "${name}-install-claude-settings" config.home.activation.installClaudeSettings.data;
    };
  homes =
    lib.mapAttrsToList mkHomeEntry homeConfigs
    ++ lib.mapAttrsToList (name: mkHomeEntry "nixos-${name}") nixosHomeConfigs;
  manifest = pkgs.writeText "claude-homes-manifest.json" (builtins.toJSON homes);
in
pkgs.runCommand "check-claude"
  {
    nativeBuildInputs = [
      pkgs.bash
      pkgs.coreutils
      pkgs.jq
    ];
  }
  ''
    set -euo pipefail

    jq -e 'length > 0' ${manifest} >/dev/null
    while IFS= read -r item; do
      name="$(jq -r '.name' <<<"$item")"
      old_home="$(jq -r '.homeDirectory' <<<"$item")"
      activation="$(jq -r '.activation' <<<"$item")"

      jq -e '.permissions.allow == ["Bash(gh pr merge:*)"]' \
        <(jq -r '.settingsText' <<<"$item") >/dev/null

      home="$TMPDIR/home-$name"
      mkdir -p "$home"
      fragment="$TMPDIR/activate-$name.sh"
      sed "s|$old_home|$home|g" "$activation" > "$fragment"
      settings="$home/.claude/settings.json"

      # Dry run on a clean home leaves no settings file on disk.
      HOME="$home" DRY_RUN=1 bash -euc "source $fragment" >"$TMPDIR/dry-$name.log" 2>&1
      test ! -e "$settings"

      # First activation creates settings.json with mode 0600 and declared keys.
      HOME="$home" bash -euc "source $fragment"
      test -f "$settings"
      test "$(stat -c '%a' "$settings")" = "600"
      jq -e '.permissions.allow == ["Bash(gh pr merge:*)"]' "$settings" >/dev/null

      # User-added keys survive reconciliation while drifted declared keys reset.
      jq '. + {model: "custom-model", env: {FOO: "bar"}}
        | .permissions.deny = ["Bash(rm -rf /)"]
        | .permissions.allow += ["Bash(ls:*)"]' "$settings" > "$settings.edit"
      mv "$settings.edit" "$settings"
      chmod 600 "$settings"
      HOME="$home" DRY_RUN=1 bash -euc "source $fragment" >"$TMPDIR/plan-$name.log" 2>&1
      grep -q 'permissions.allow' "$TMPDIR/plan-$name.log"
      jq -e '.permissions.allow | index("Bash(ls:*)") != null' "$settings" >/dev/null

      HOME="$home" bash -euc "source $fragment"
      test "$(stat -c '%a' "$settings")" = "600"
      jq -e '
        .permissions.allow == ["Bash(gh pr merge:*)"]
        and .permissions.deny == ["Bash(rm -rf /)"]
        and .model == "custom-model"
        and .env == {FOO: "bar"}
      ' "$settings" >/dev/null

      # Re-running is idempotent.
      cp "$settings" "$TMPDIR/before-$name.json"
      HOME="$home" bash -euc "source $fragment"
      cmp "$TMPDIR/before-$name.json" "$settings"

      # Malformed JSON warns without failing activation or overwriting the file.
      printf '{broken\n' > "$settings"
      HOME="$home" bash -euc "source $fragment" 2>"$TMPDIR/bad-$name.err"
      grep -q 'warning: Claude settings reconciliation failed' "$TMPDIR/bad-$name.err"
      grep -qx '{broken' "$settings"

      # Symlink targets (including broken ones) are warned on dry-run and refused on apply.
      rm "$settings"
      ln -s "$TMPDIR/missing-$name.json" "$settings"
      HOME="$home" DRY_RUN=1 bash -euc "source $fragment" >"$TMPDIR/link-plan-$name.log" 2>&1
      grep -q 'expected a real regular file' "$TMPDIR/link-plan-$name.log"
      HOME="$home" bash -euc "source $fragment" 2>"$TMPDIR/link-$name.err"
      grep -q 'warning: Claude settings reconciliation failed' "$TMPDIR/link-$name.err"
      test -L "$settings"
    done < <(jq -c '.[]' ${manifest})

    mkdir "$out"
  ''
