# Release-first runner registration per CI host (tyrode-dev/myParcelle#6224,
# docs/hosts.md § CI host release-first runners). A host not named here keeps the
# defaults: mode `off`, no signal token. ci-01 declares the token var and stays
# `off` until the rehearsal switches it, one reviewed change at a time, to
# `queued` and then `prearm`.
{
  ci-01 = {
    mode = "off";
    signalToken = true;
  };
}
