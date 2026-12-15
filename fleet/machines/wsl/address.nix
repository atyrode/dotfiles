# Public DNS and reserved destinations used by the WSL CI containment policy.
# No Windows, workstation or private LAN address is configured here.
{
  publicResolvers = [
    "1.1.1.1"
    "8.8.8.8"
  ];
  metadataIPv4 = "169.254.169.254";
  # The fixed port of the attestation's native canary. The elevated Windows
  # phase opens exactly this port to powershell.exe on the WSL switch.
  attestationPort = 45938;
  # Mirrored mode shares one loopback between Windows and the guest, and the
  # native canary answers on it at the port above. The guest-side loopback
  # canaries therefore move to this port, or the guest's own listener would
  # answer in Windows' place. Only the guest uses it: no firewall rule.
  mirroredHostCanaryPort = 45939;
  # How the WSL VM is networked, declared once: `atyrode apply` writes it to
  # `%UserProfile%\.wslconfig` and the CI guest only runs, and is only
  # attested, in this mode. "nat" is the former approved mode and the way back.
  networkingMode = "mirrored";
  # Synthetic cutover endpoints, never addresses of the host or its LAN.
  cutoverFixture = {
    lan4 = "10.254.254.254";
    outer4 = "198.18.90.1";
    inner4 = "198.18.90.2";
  };
  blockedAdditionalIPv4 = [
    "0.0.0.0/8"
    "127.0.0.0/8"
    "192.0.0.0/24"
    "198.18.0.0/15"
    "224.0.0.0/4"
    "240.0.0.0/4"
  ];
  windowsOnLinkAdditionalIPv4 = [
    "127.0.0.0/8"
    "224.0.0.0/4"
    "240.0.0.0/4"
  ];
}
