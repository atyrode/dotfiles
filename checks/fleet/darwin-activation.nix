# nix-darwin shellchecks the composed activation script inside the derivation
# that builds the system, so a warning in our own postActivation shell is a
# build failure rather than an evaluation failure. Nothing in CI builds a
# Darwin system closure -- the darwin-evaluation check forces drvPath, which
# instantiates without building -- so that gate first fired on the Mac being
# bootstrapped, after it had already downloaded the world. Rendering the same
# script and running the same shellcheck costs one evaluation, needs no Darwin
# builder, and moves the failure back to `nix flake check`.
{
  darwinConfigs,
  lib,
  pkgs,
}:

let
  # The exclusions nix-darwin passes (modules/system/default.nix); linting
  # stricter than upstream would fail scripts the Mac accepts, which is the
  # same false signal in the other direction.
  exclusions = "SC2016,SC1112";

  lintHost =
    name: darwinConfig:
    let
      # The script names the Darwin bash that will run it and the Darwin
      # binaries it calls. Keeping the string context would make this lint
      # depend on building those, which no Linux runner can do -- and the
      # point is to read the text, not execute it.
      text = builtins.unsafeDiscardStringContext darwinConfig.config.system.activationScripts.script.text;
      rendered = pkgs.writeText "activate-${name}" text;
    in
    ''
      echo "linting the ${name} activation script" >&2
      # nix-darwin substitutes the system path in before it lints, so an
      # unsubstituted placeholder is not the text the Mac checks.
      substitute ${rendered} "$TMPDIR/activate-${name}" \
        --subst-var-by out /nix/store/00000000000000000000000000000000-darwin-system
      shellcheck --exclude=${exclusions} "$TMPDIR/activate-${name}"
      run_twilight_step "$TMPDIR/activate-${name}"
    '';

  # Run the Zen Twilight step against a fake Homebrew. `brew outdated NAME`
  # exits nonzero exactly when NAME is outdated, and the script runs under
  # `set -e` and `pipefail`, so an outdated Twilight must be found without a
  # named argument and must not abort activation.
  twilightFixture = ''
    run_twilight_step() {
      local work="$TMPDIR/twilight" script="$1"
      rm -rf "$work"
      mkdir -p "$work/prefix/bin"
      awk '/# Keep the rapidly moving Twilight channel/ { printing = 1 } printing { print } printing && /^fi$/ { exit }' \
        "$script" \
        | sed -e "s#/usr/bin/sudo#$work/sudo#" -e "s#/usr/bin/env#$work/env#" \
          -e 's#/usr/bin/grep#grep#' > "$work/step.sh"
      grep -q 'outdated --cask --greedy --quiet' "$work/step.sh"
      # Stand-ins for sudo and env drop their own options and run brew.
      printf '#!%s\nwhile [ "$#" -gt 0 ]; do case "$1" in --*) shift;; *) break;; esac; done\nexec "$@"\n' \
        ${pkgs.runtimeShell} > "$work/sudo"
      printf '#!%s\nwhile [ "$#" -gt 0 ]; do case "$1" in *=*) shift;; *) break;; esac; done\nexec "$@"\n' \
        ${pkgs.runtimeShell} > "$work/env"
      cat > "$work/prefix/bin/brew" <<'EOF'
    #!${pkgs.runtimeShell}
    printf '%s\n' "$*" >> "$BREW_LOG"
    case "$*" in
      "outdated --cask --greedy --quiet")
        for cask in $BREW_OUTDATED; do printf '%s\n' "$cask"; done ;;
      "outdated --cask --greedy --quiet "*) exit 1 ;; # Homebrew: named cask outdated
      "upgrade --cask --greedy zen@twilight") ;;
      *) exit 2 ;;
    esac
    EOF
      chmod +x "$work/sudo" "$work/env" "$work/prefix/bin/brew"
      step() {
        : > "$work/log"
        BREW_LOG="$work/log" BREW_OUTDATED="$1" shell_user=nobody \
          homebrew_prefix="$work/prefix" ${pkgs.runtimeShell} -euo pipefail "$work/step.sh"
      }
      step "other-cask zen@twilight"
      grep -qx 'upgrade --cask --greedy zen@twilight' "$work/log"
      step "other-cask zen@twilight-extra"
      if grep -q '^upgrade' "$work/log"; then return 1; fi
      step ""
      if grep -q '^upgrade' "$work/log"; then return 1; fi
    }
  '';
in
pkgs.runCommand "check-darwin-activation"
  {
    nativeBuildInputs = [
      pkgs.gawk
      pkgs.shellcheck
    ];
  }
  ''
    ${twilightFixture}
    ${lib.concatStringsSep "\n" (lib.mapAttrsToList lintHost darwinConfigs)}
    mkdir "$out"
  ''
