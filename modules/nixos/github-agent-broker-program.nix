# The same program runs in separate services for agents, CI registration
# and release reads, each with its own configuration, listeners and keys.
{ pkgs }:
pkgs.writeTextFile {
  name = "atyrode-github-agent-broker";
  destination = "/libexec/atyrode/github-agent-broker";
  executable = true;
  text =
    "#!${pkgs.python3.withPackages (p: [ p.cryptography ])}/bin/python3\n"
    + builtins.readFile ./github-agent-broker.py;
}
