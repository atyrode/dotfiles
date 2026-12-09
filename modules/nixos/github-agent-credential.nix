# The agents' GitHub credential resolver (./github-agent-credential.bash), with
# its broker sockets, enrolled-account list and gh configurations; the check builds it against a
# fixture.
{
  pkgs,
  brokers ? "/run/github-agent-broker",
  enrolled ? "/etc/github-agent-broker/owners",
  configs ? "/etc/github-agent-broker/gh",
}:
pkgs.runCommand "github-agent-credential" { } ''
  mkdir -p "$out/libexec/atyrode"
  substitute ${./github-agent-credential.bash} "$out/libexec/atyrode/github-agent-credential" \
    --subst-var-by bash ${pkgs.bash}/bin/bash \
    --subst-var-by brokers ${pkgs.lib.escapeShellArg brokers} \
    --subst-var-by enrolled ${pkgs.lib.escapeShellArg enrolled} \
    --subst-var-by configs ${pkgs.lib.escapeShellArg configs} \
    --subst-var-by curl ${pkgs.lib.getExe pkgs.curl} \
    --subst-var-by git ${pkgs.lib.getExe pkgs.git} \
    --subst-var-by grep ${pkgs.gnugrep}/bin/grep
  chmod +x "$out/libexec/atyrode/github-agent-credential"
''
