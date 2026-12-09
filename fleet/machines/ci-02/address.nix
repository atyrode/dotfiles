# Where this machine is, as two facts of different kinds; see
# ../dev-01/address.nix for why both are public here.
#
# `domain` is how the fleet reaches it: `ci-02.<domain>` has to resolve.
#
# The uplink below is read by `network.nix`. The runner module also reads the
# reserved destination ranges for this machine's job egress policy.
{
  domain = "tyrode.dev";

  mac = "aa:cb:8a:cf:93:d7";
  ipv4 = "62.83.157.37";
  ipv4PrefixLength = 22;
  ipv4Gateway = "62.83.156.1";
  ipv6 = "2a03:4000:1e:1ffb:a8cb:8aff:fecf:93d7";
  ipv6PrefixLength = 64;
  ipv6Gateway = "fe80::1";

  blockedJobIPv4 = [
    "10.0.0.0/8"
    "100.64.0.0/10"
    "169.254.0.0/16"
    "172.16.0.0/12"
    "192.168.0.0/16"
  ];
  blockedJobIPv6 = [
    "fc00::/7"
    "fe80::/10"
  ];
}
