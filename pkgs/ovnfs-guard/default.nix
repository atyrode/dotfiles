# `ovnfs` for a host whose system service owns the daemon (dev-01, wsl): the
# upstream client starts a private `ovnfs serve` whenever the admin socket does
# not answer, which an agent shell does while the unit is stopped or still
# loading, and the private daemon (here without `fusermount3` on its PATH) takes
# the socket or fails to mount. This wrapper waits for the unit while it loads
# and otherwise refuses with the unit's state; where the unit does not exist
# (macbook, portable profiles) it is the plain client. The parameters are
# baked in at build time so the check can aim them at fixtures.
{
  bash,
  lib,
  ovnfs,
  replaceVars,
  runCommand,
  unitFile ? "/etc/systemd/system/ovnfs.service",
  systemctl ? "systemctl",
}:

runCommand "ovnfs-guard-${ovnfs.version}"
  {
    meta = {
      inherit (ovnfs.meta) description license platforms;
      mainProgram = "ovnfs";
    };
    guard = replaceVars ./guard.bash {
      inherit systemctl unitFile;
      ovnfs = lib.getExe ovnfs;
    };
  }
  ''
    mkdir -p "$out/bin"
    { echo '#!${lib.getExe bash}'; cat "$guard"; } > "$out/bin/ovnfs"
    chmod +x "$out/bin/ovnfs"
  ''
