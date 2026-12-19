# Release-first runner registration per CI host (tyrode-dev/myParcelle#6224,
# docs/hosts.md § CI host release-first runners). Only ci-01 is eligible for
# the read channel. Provisioning it and switching from off to queued, then
# to prearm, are separate changes. Unlisted hosts have no reader and stay off.
{
  ci-01 = {
    mode = "off";
    readAccess = false;
  };
}
