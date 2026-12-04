# The Clan var options the WSL CI module reads in isolated NixOS tests.
{ lib, ... }:
{
  options.clan.core.vars.generators = lib.mkOption {
    default = { };
    type = lib.types.attrsOf (
      lib.types.submodule (
        { name, ... }:
        let
          generator = name;
        in
        {
          freeformType = lib.types.attrsOf lib.types.anything;
          options.files = lib.mkOption {
            default = { };
            type = lib.types.attrsOf (
              lib.types.submodule (
                { name, ... }:
                {
                  freeformType = lib.types.attrsOf lib.types.anything;
                  options.path = lib.mkOption {
                    type = lib.types.str;
                    default = "/run/secrets/vars/${generator}/${name}";
                  };
                }
              )
            );
          };
        }
      )
    );
  };
}
