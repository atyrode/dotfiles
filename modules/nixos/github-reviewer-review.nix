# The one command dev-01's operator account runs as the dedicated reviewer
# account (./github-agent-broker.nix): it submits a pull request review through
# the reviewer's broker socket. The check builds it against a fixture socket.
{
  pkgs,
  socket ? "/run/github-agent-broker/reviewer.sock",
}:
pkgs.writeShellApplication {
  name = "github-reviewer-review";
  runtimeInputs = [
    pkgs.coreutils
    pkgs.curl
    pkgs.jq
    pkgs.util-linux
  ];
  text =
    "socket=${pkgs.lib.escapeShellArg socket}\n" + builtins.readFile ./github-reviewer-review.bash;
}
