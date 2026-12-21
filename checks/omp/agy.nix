{
  homeConfigs,
  nixosHomeConfigs ? { },
  lib,
  pkgs,
}:

let
  agyVersion = lib.getVersion pkgs.agy;
  isLinux = pkgs.stdenv.hostPlatform.isLinux;
  mkHomeEntry =
    expectNixosSystemPath: name: home:
    let
      inherit (home) config;
    in
    {
      inherit name expectNixosSystemPath;
      username = config.home.username;
      homeDirectory = config.home.homeDirectory;
      hasAgyPackage = builtins.any (pkg: lib.getName pkg == "agy") config.home.packages;
      settingsText = config.home.file.".local/share/atyrode/agy-settings.json".text;
      activation = pkgs.writeText "${name}-install-agy-settings" config.home.activation.installAgySettings.data;
    };
  homes =
    lib.mapAttrsToList (mkHomeEntry false) homeConfigs
    ++ lib.mapAttrsToList (name: mkHomeEntry true "nixos-${name}") nixosHomeConfigs;
  manifest = pkgs.writeText "agy-homes-manifest.json" (builtins.toJSON homes);
  inherit (builtins) storeDir;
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

    is_linux=${if isLinux then "true" else "false"}
    store_dir=${lib.escapeShellArg storeDir}

    jq -e 'length > 0' ${manifest} >/dev/null
    while IFS= read -r item; do
      name="$(jq -r '.name' <<<"$item")"
      user="$(jq -r '.username' <<<"$item")"
      old_home="$(jq -r '.homeDirectory' <<<"$item")"
      expect_nixos="$(jq -r '.expectNixosSystemPath' <<<"$item")"
      has_pkg="$(jq -r '.hasAgyPackage' <<<"$item")"
      activation="$(jq -r '.activation' <<<"$item")"

      test "$has_pkg" = "true" || {
        echo "home $name is missing pkgs.agy" >&2
        exit 1
      }

      jq -e \
        --arg home "$old_home" \
        --arg user "$user" \
        --arg store "$store_dir" \
        --argjson is_linux "$is_linux" \
        --argjson expect_nixos "$expect_nixos" '
        def expected_allow:
          [
            "read_file(" + $store + ")",
            "read_file(/nix/var/nix/profiles)",
            "read_file(" + $home + "/.nix-profile)",
            "read_file(" + $home + "/.local/state/nix/profiles)"
          ] + (if $expect_nixos then [
            "read_file(/run/current-system)",
            "read_file(/etc/profiles/per-user/" + $user + ")"
          ] else [] end);
        .agentMode == "auto"
        and .toolPermission == "always-proceed"
        and .enableTerminalSandbox == $is_linux
        and .artifactReviewPolicy == "asks-for-review"
        and .notifications == true
        and (
          if $is_linux then
            (.permissions.allow | type == "array")
            and .permissions.allow == expected_allow
            and (.permissions.allow | index("read_file(/nix)") == null)
            and (.permissions.allow | index("read_file(/nix/)") == null)
            and (.permissions.allow | all(test("daemon-socket|/nix/var/nix/db|gcroots") | not))
          else
            (.permissions | has("allow")) | not
          end
        )
        and (.permissions.ask | type == "array" and length > 0)
        and (.permissions.deny | type == "array" and length > 0)
        and (.permissions.ask | index("command(atyrode apply)") != null)
        and (.permissions.ask | index("command(nixos-rebuild)") != null)
        and (.permissions.ask | index("command(regex:deploy/clever/.*)") != null)
        and (.permissions.deny | index("command(sudo)") != null)
        and (.permissions.deny | index("command(rm -rf /)") != null)
        and (.permissions.deny | index("command(regex:git .*--no-verify.*)") != null)
        and (.permissions.deny | index("command(regex:git .*core\\.hooksPath.*)") != null)
        and (.permissions.deny | index("command(regex:git .*push.*(--force|-f)(\\s|$))") != null)
        and (.permissions.deny | index("command(regex:gh pr merge.*--admin)") != null)
        and (.permissions.deny | index("write_file(" + $home + "/.gemini/antigravity-cli/settings.json)") != null)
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
      jq -e \
        --arg home "$old_home" \
        --arg user "$user" \
        --arg store "$store_dir" \
        --argjson is_linux "$is_linux" \
        --argjson expect_nixos "$expect_nixos" '
        .agentMode == "auto"
        and .toolPermission == "always-proceed"
        and .enableTerminalSandbox == $is_linux
        and (
          if $is_linux then
            (.permissions.allow | index("read_file(" + $store + ")") != null)
            and ((.permissions.allow | index("read_file(/run/current-system)") != null) == $expect_nixos)
            and ((.permissions.allow | index("read_file(/etc/profiles/per-user/" + $user + ")") != null) == $expect_nixos)
            and (.permissions.allow | index("read_file(/nix)") == null)
          else
            (.permissions | has("allow")) | not
          end
        )
      ' "$settings" >/dev/null

      # Existing CLI-owned state survives reconciliation while drifted declared keys reset.
      jq --argjson is_linux "$is_linux" '
        . + {agentMode: "", model: "custom-model", trustedWorkspaces: ["/tmp/repo"]}
        | if $is_linux then .permissions.allow += ["read_file(/nix)"] else . end
      ' "$settings" > "$settings.edit"
      mv "$settings.edit" "$settings"
      chmod 600 "$settings"
      HOME="$home" DRY_RUN=1 bash -euc "source $fragment" >"$TMPDIR/plan-$name.log" 2>&1
      grep -q 'agentMode' "$TMPDIR/plan-$name.log"
      if [ "$is_linux" = "true" ]; then
        grep -q 'permissions.allow' "$TMPDIR/plan-$name.log"
      fi
      jq -e '.agentMode == ""' "$settings" >/dev/null

      HOME="$home" bash -euc "source $fragment"
      jq -e --argjson is_linux "$is_linux" '
        .agentMode == "auto"
        and .model == "custom-model"
        and .trustedWorkspaces == ["/tmp/repo"]
        and (if $is_linux then (.permissions.allow | index("read_file(/nix)") == null) else ((.permissions | has("allow")) | not) end)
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
