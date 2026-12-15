# The one command dev-01's operator account runs as the dedicated reviewer
# account (./github-agent-broker.nix): it submits a pull request review through
# the reviewer's broker socket. A helper, not a command: it sits under
# libexec/atyrode and is reached at a fixed root-owned path in /etc, never on
# PATH. The check builds it against a fixture socket.
{
  pkgs,
  socket ? "/run/github-agent-broker/reviewer.sock",
}:
let
  script = pkgs.writeShellApplication {
    name = "github-reviewer-review";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.jq
      pkgs.util-linux
    ];
    text =
      "socket=${pkgs.lib.escapeShellArg socket}\n" + builtins.readFile ./github-reviewer-review.bash;
  };
in
pkgs.runCommand "github-reviewer-review" { } ''
  install -D -m 0555 ${script}/bin/github-reviewer-review "$out/libexec/atyrode/github-reviewer-review"
''
