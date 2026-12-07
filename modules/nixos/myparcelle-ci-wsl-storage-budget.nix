{
  # The WebKit-enabled runner fills 16 GiB when the sealed outer image and its
  # freshly loaded DinD copy share one slot. The live seed checks usable space.
  slotGiB = 22;
  seedHeadroomGiB = 2;
}
