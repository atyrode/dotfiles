# `ovnfs` for a host whose system service owns the daemon (dev-01, wsl): the
# upstream client starts a private `ovnfs serve` whenever the admin socket does
# not answer, which an agent shell does while the unit is stopped or still
# loading, and the private daemon (here without `fusermount3` on its PATH) takes
# the socket or fails to mount. This wrapper waits for the unit while it loads
# and otherwise refuses with the unit's state. `serve` and `restart` are always
# refused there; `start`, which omp runs before each isolated task, is answered
# from the unit's running daemon without running the client's own. Where the
# unit does not exist (macbook, portable profiles) it is the plain client. On every host, and for a
# private daemon too, it also refuses (exit 77) each command that would write
# into a protected source folder: `apply` and `land` of a checkout opened on
# it, `ctl apply|land`, and `config` edits of the folder's own file run
# inside it. The parameters are baked in at build time so the check can aim
# them at fixtures.
{
  bash,
  coreutils,
  jq,
  lib,
  ovnfs,
  replaceVars,
  runCommand,
  unitFile ? "/etc/systemd/system/ovnfs.service",
  systemctl ? "systemctl",
  protectedSources ? [ ],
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
      jq = lib.getExe jq;
      realpath = lib.getExe' coreutils "realpath";
      protectedSources = lib.escapeShellArgs protectedSources;
    };
  }
  ''
    mkdir -p "$out/bin"
    { echo '#!${lib.getExe bash}'; cat "$guard"; } > "$out/bin/ovnfs"
    chmod +x "$out/bin/ovnfs"
  ''
