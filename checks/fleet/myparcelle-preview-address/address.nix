# RFC 5737 documentation-only networks for the isolated NixOS VM fixture.
{
  ipv4 = "192.0.2.10";
  publicPeer = "198.51.100.2";
  publicGateway = "198.51.100.1";
  previewIPv4 = {
    subnet = "203.0.113.0/30";
    gateway = "203.0.113.1";
    guest = "203.0.113.2";
  };
}
