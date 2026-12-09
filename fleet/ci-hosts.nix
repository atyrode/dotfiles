# The dedicated myParcelle CI hosts: identical NixOS machines that import
# modules/nixos/myparcelle-ci-host.nix and nothing of the operator's. Each
# runs pull-request code, so each holds only its own runner token and osquery
# enrollment secret plus the operator-alerts credential, and none is on the
# fleet overlay. Every name here is also a `nixos` entry of hosts.nix.
[
  "ci-01"
  "ci-02"
  "ci-03"
]
