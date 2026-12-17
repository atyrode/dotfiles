# The broker's program (./github-agent-broker.py), shared by the agents' broker
# (./github-agent-broker.nix) and the CI registrar's second instance
# (./github-registrar-broker.nix): one codebase, two services.
{ pkgs }:
pkgs.writeTextFile {
  name = "atyrode-github-agent-broker";
  destination = "/libexec/atyrode/github-agent-broker";
  executable = true;
  text =
    "#!${pkgs.python3.withPackages (p: [ p.cryptography ])}/bin/python3\n"
    + builtins.readFile ./github-agent-broker.py;
}
