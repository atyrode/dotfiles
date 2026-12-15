{ pkgs }:

# The private-term scan behind the global pre-commit and pre-push hooks, as a
# store path: like gitleaks, it must hold from an editor or a GUI client whose
# PATH has nothing of ours on it. git is deliberately left to the caller's PATH
# so the scan asks the same git that is running the hook.
#
# The locale is pinned, because case-insensitive matching folds what the
# locale says it folds: in a C locale an accented capital would not match its
# lowercase, and a hook started by a GUI client has no locale of its own.
pkgs.writeShellApplication {
  name = "private-term-guard";
  runtimeInputs = [
    pkgs.coreutils
    pkgs.gawk
    pkgs.gnugrep
    pkgs.gnused
  ];
  runtimeEnv.LC_ALL = if pkgs.stdenv.hostPlatform.isDarwin then "en_US.UTF-8" else "C.UTF-8";
  text = builtins.readFile ./private-term-guard.sh;
}
