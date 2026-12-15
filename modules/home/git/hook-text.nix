{ lib, pkgs }:

# The two hooks that call a scanner, with the scanners' store paths filled in.
# The Home Manager module installs these texts and checks/lints/git-hooks.nix
# runs the same ones, so the test exercises what the machines get.
let
  substitute =
    file:
    builtins.replaceStrings
      [ "@gitleaks@" "@private_term_guard@" ]
      [
        (lib.getExe pkgs.gitleaks)
        (lib.getExe (import ./private-term-guard.nix { inherit pkgs; }))
      ]
      (builtins.readFile file);
in
{
  preCommit = substitute ./pre-commit;
  prePush = substitute ./pre-push;
}
