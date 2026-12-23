{ lib, pkgs }:

# The global hooks, with Nix's Bash as their interpreter and the scanners' store
# paths filled in. `env bash` finds macOS's Bash 3.2 where no newer one is on
# PATH, and pre-push needs Bash 4. The Home Manager module installs these texts
# and checks/lints/git-hooks.nix runs the same ones, so the test exercises what
# the machines get.
let
  substitute =
    file:
    builtins.replaceStrings
      [ "#!/usr/bin/env bash" "@gitleaks@" "@private_term_guard@" ]
      [
        "#!${lib.getExe pkgs.bash}"
        (lib.getExe pkgs.gitleaks)
        (lib.getExe (import ./private-term-guard.nix { inherit pkgs; }))
      ]
      (builtins.readFile file);
in
{
  commitMsg = substitute ./commit-msg;
  preCommit = substitute ./pre-commit;
  prePush = substitute ./pre-push;
}
