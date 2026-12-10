# Where this machine is, as two facts of different kinds; see
# ../dev-01/address.nix for why both are public here.
#
# `domain` is how the fleet reaches it: `ci-03.<domain>` has to resolve.
#
# The uplink below is read by `network.nix`. The runner module also reads the
# reserved destination ranges for this machine's job egress policy.
{
  domain = "tyrode.dev";

  mac = "a6:2b:b4:32:76:0d";
  ipv4 = "159.195.8.220";
  ipv4PrefixLength = 22;
  ipv4Gateway = "159.195.8.1";
  ipv6 = "2a0a:4cc0:ff:72d:a42b:b4ff:fe32:760d";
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
