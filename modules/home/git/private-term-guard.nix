{ pkgs }:

# The private-term scan behind the global pre-commit and pre-push hooks, as a
# store path: like gitleaks, it must hold from an editor or a GUI client whose
# PATH has nothing of ours on it. git is deliberately left to the caller's PATH
# so the scan asks the same git that is running the hook.
pkgs.writeShellApplication {
  name = "private-term-guard";
  runtimeInputs = [
    pkgs.coreutils
    pkgs.gawk
    pkgs.gnugrep
  ];
  text = builtins.readFile ./private-term-guard.sh;
}
