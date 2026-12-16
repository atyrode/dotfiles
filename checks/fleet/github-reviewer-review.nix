# The reviewer's one sudo-able command (../../modules/nixos/github-reviewer-review.bash)
# against a fake broker socket, and the account wiring on dev-01: the reviewer's
# socket and broker caller are a dedicated account that is never the operator's,
# the operator's account may run that one command (a libexec helper at a fixed
# /etc path, not on PATH) as it and nothing else, and no other host carries any of it.
{
  lib,
  pkgs,
  nixosConfigs,
}:
let
  dev = nixosConfigs.dev-01;
  operator = (import ../../fleet/hosts.nix).dev-01.username;
  socket = "/tmp/check-github-reviewer-review.sock";
  wrapper = import ../../modules/nixos/github-reviewer-review.nix { inherit pkgs socket; };
  inherit (dev.config) users;
  reviewerSocket = dev.config.systemd.sockets.github-agent-broker-reviewer;
  brokerConfig =
    (builtins.fromJSON (
      builtins.unsafeDiscardStringContext (
        builtins.readFile (
          lib.last (
            lib.splitString " " dev.config.systemd.services.github-agent-broker.serviceConfig.ExecStart
          )
        )
      )
    )).reviewer;
  rules = lib.filter (
    r: lib.elem "myparcelle-reviewer" (lib.toList (r.runAs or "root"))
  ) dev.config.security.sudo.extraRules;
  # Its App ID cleared, the account and the rule go with the route.
  withoutRoute = dev.extendModules {
    modules = [ { atyrode.githubAgentBroker.reviewer.appId = lib.mkForce null; } ];
  };
  # The operator's own account as its caller would put the socket in reach of every agent session.
  asOperator = dev.extendModules {
    modules = [ { atyrode.githubAgentBroker.reviewer.callerUser = operator; } ];
  };
  others = lib.filterAttrs (name: _: name != "dev-01") nixosConfigs;
in
assert lib.assertMsg
  (
    operator != "myparcelle-reviewer"
    && brokerConfig.callerUser == "myparcelle-reviewer"
    && reviewerSocket.socketConfig.SocketUser == "myparcelle-reviewer"
    && reviewerSocket.socketConfig.SocketMode == "0600"
    && !(dev.config.environment.etc ? "github-agent-broker/gh/reviewer/config.yml")
  )
  "the reviewer's socket and the broker's caller check are a dedicated account, not the operator's, and no gh configuration gives the operator a way to it";
assert lib.assertMsg
  (
    users.users.myparcelle-reviewer.isSystemUser
    && users.users.myparcelle-reviewer.group == "myparcelle-reviewer"
    && users.users.myparcelle-reviewer.shell == "/run/current-system/sw/bin/nologin"
    && users.users.myparcelle-reviewer.extraGroups == [ ]
    && users.users.myparcelle-reviewer.hashedPassword == null
    && users.users.myparcelle-reviewer.openssh.authorizedKeys.keys == [ ]
  )
  "the reviewer's account is a system account with no login, no password, no key and no group but its own";
assert lib.assertMsg
  (
    lib.length rules == 1
    && (lib.head rules).users == [ operator ]
    && (lib.head rules).groups == [ ]
    &&
      (lib.head rules).commands == [
        {
          command = "/etc/github-agent-broker/reviewer-review";
          options = [ "NOPASSWD" ];
        }
      ]
    && lib.hasSuffix "/libexec/atyrode/github-reviewer-review" (
      toString dev.config.environment.etc."github-agent-broker/reviewer-review".source
    )
    && !(lib.any (p: lib.getName p == "github-reviewer-review") dev.config.environment.systemPackages)
  )
  "the operator's account may run github-reviewer-review as the reviewer, that command alone, at its fixed /etc path under libexec/atyrode and never on PATH";
assert lib.assertMsg (
  !(withoutRoute.config.users.users ? myparcelle-reviewer)
  && !(withoutRoute.config.users.groups ? myparcelle-reviewer)
  && lib.all (
    r: (r.runAs or "root") != "myparcelle-reviewer"
  ) withoutRoute.config.security.sudo.extraRules
  && !(withoutRoute.config.environment.etc ? "github-agent-broker/reviewer-review")
) "no reviewer account, rule or command without the reviewer route";
assert lib.assertMsg (lib.any (
  a: !a.assertion && lib.hasInfix "must not be the operator's" a.message
) asOperator.config.assertions) "the reviewer's caller account cannot be set to the operator's";
assert lib.assertMsg (lib.all (c: !(c.config.users.users ? myparcelle-reviewer)) (
  lib.attrValues others
)) "only dev-01 has the reviewer's account";
pkgs.runCommand "check-github-reviewer-review"
  {
    nativeBuildInputs = [ pkgs.python3 ];
  }
  ''
    python3 ${./github-reviewer-review-test.py} ${wrapper}/libexec/atyrode/github-reviewer-review ${socket}
    mkdir "$out"
  ''
