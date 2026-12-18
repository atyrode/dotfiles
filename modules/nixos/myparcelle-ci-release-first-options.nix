# The per-host switches of release-first runner registration (see
# ./myparcelle-ci-host.nix and ./myparcelle-ci-release-signal.nix); set per host
# from fleet/ci-release-first.nix.
{ lib, ... }:
{
  options.myparcelle.ciHost.releaseFirst = {
    mode = lib.mkOption {
      type = lib.types.enum [
        "off"
        "queued"
        "prearm"
      ];
      default = "off";
      description = ''
        `off`: the slots always register with their normal labels, and the helper
        answers without reading anything. `queued`: a slot registers release-first
        for queued release-qualification jobs no idle release-first runner covers.
        `prearm`: also for the jobs a qualification has not published yet (idles
        slots on purpose, needs its own approval).
      '';
    };
    assignment = lib.mkOption {
      type = lib.types.enum [
        "parity"
        "all"
      ];
      default = "parity";
      description = ''
        `parity`: a qualification is release-first when the last hex digit of its
        head SHA is even (the rehearsal's A/B); `all`: every qualification.
      '';
    };
    readAccess = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Generate ci-01's own SSH key for reading release runs and jobs through
        dev-01. It can be staged in `off`; active modes require this access and
        repository-level runner registration.
      '';
    };
    readCommand = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      readOnly = true;
      internal = true;
      description = "Absolute path of the release-read SSH client, null without read access.";
    };
  };
}
