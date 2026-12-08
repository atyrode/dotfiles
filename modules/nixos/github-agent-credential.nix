# The agents' GitHub credential resolver (./github-agent-credential.bash), with
# its broker sockets and enrolled-account list; the check builds it against a
# fixture.
{
  pkgs,
  brokers ? "/run/github-agent-broker",
  enrolled ? "/etc/github-agent-broker/owners",
}:
pkgs.runCommand "github-agent-credential" { } ''
  mkdir -p "$out/libexec/atyrode"
  substitute ${./github-agent-credential.bash} "$out/libexec/atyrode/github-agent-credential" \
    --subst-var-by bash ${pkgs.bash}/bin/bash \
    --subst-var-by brokers ${pkgs.lib.escapeShellArg brokers} \
    --subst-var-by enrolled ${pkgs.lib.escapeShellArg enrolled} \
    --subst-var-by curl ${pkgs.lib.getExe pkgs.curl} \
    --subst-var-by git ${pkgs.lib.getExe pkgs.git} \
    --subst-var-by grep ${pkgs.gnugrep}/bin/grep
  chmod +x "$out/libexec/atyrode/github-agent-credential"
''
