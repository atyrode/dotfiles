{
  host,
  lib,
  pkgs,
  ...
}:

{
  # The operator's checkout daemon needs this helper. Do not grant the
  # workspace service account access to another setuid executable.
  users.groups.ovnfs = { };
  users.users.${host.username}.extraGroups = [ "ovnfs" ];
  security.wrappers.fusermount3 = {
    source = "${lib.getBin pkgs.fuse3}/bin/fusermount3";
    owner = "root";
    group = "ovnfs";
    setuid = true;
    permissions = "u+rx,g+x";
  };
}
