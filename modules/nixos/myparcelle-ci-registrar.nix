# The CI host's side of the runner registrar on dev-01 (atyrode/dotfiles#1198,
# ./github-registrar-broker.nix is the other end): with
# `myparcelle.ciHost.registrar.enable`, the host registers and removes its runners through
# dev-01 and holds no GitHub credential, only an SSH key. Off by default: nothing here is
# declared, and ./myparcelle-ci-host.nix keeps its own token (`myparcelle-ci-github-token`),
# until phase 1 turns it on host by host.
#
# The host's account on dev-01 is `ci-reg-<host>`, key-only and bound to this host's
# addresses, with one forced command whose verbs are `mint NAME`, `find NAME`, `list`,
# `delete ID` and `drain ID` (docs/secrets.md#ci-registrar-github-app). The command below
# is the only way this host speaks to it: the runner slots (mint, forget) and the admission
# drain call it with a verb, and nothing else holds the key. dev-01's host key is pinned,
# as the PC's registrar pins it (./myparcelle-ci-wsl.nix).
#
# The command's exit statuses (0, 75 unreachable, 124 answer unknown, 255 ssh refused) are listed in
# ./myparcelle-ci-registrar-command.nix.
{
  config,
  hostId,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.myparcelle.ciHost.registrar;
  devAddress = import ../../fleet/machines/dev-01/address.nix;
  keyFile = "/run/secrets/vars/myparcelle-ci-registrar/private-key";
  reported = config.clan.core.vars.generators.myparcelle-ci-registrar.files.private-key.path;
  knownHosts = pkgs.writeText "myparcelle-ci-registrar-known-hosts" "${cfg.host} ${cfg.hostKey}\n";

  command = import ./myparcelle-ci-registrar-command.nix {
    inherit
      pkgs
      lib
      hostId
      keyFile
      knownHosts
      ;
    inherit (cfg) host boundSeconds;
  };
in
{
  options.myparcelle.ciHost.registrar = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Register and remove this host's runners through dev-01's registrar (an SSH key, no GitHub token) instead of the host's own `myparcelle-ci-github-token`. Phase 1 of atyrode/dotfiles#1198 turns it on per host; the registrar App must be live on dev-01 first.";
    };
    host = lib.mkOption {
      type = lib.types.str;
      default = "dev-01.${devAddress.domain}";
      description = "dev-01, by name, as the registrar's account is reached.";
    };
    hostKey = lib.mkOption {
      type = lib.types.str;
      default = lib.removeSuffix "\n" (
        builtins.readFile ../../fleet/machines/dev-01/ssh-host-ed25519.pub
      );
      description = "dev-01's SSH host key, pinned: the only key `host` is accepted with.";
    };
    boundSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 30;
      description = "How long one call may take. The slot's stop (90 s) also verifies cleanup before it forgets a runner, so keep it short.";
    };
    keyFile = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      internal = true;
      description = "Where sops-nix places the host's registrar key.";
    };
    command = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      readOnly = true;
      internal = true;
      description = "The command that speaks the registrar's verbs; null while the registrar is off.";
    };
  };

  config = lib.mkMerge [
    {
      myparcelle.ciHost.registrar = {
        inherit keyFile;
        command = if cfg.enable then lib.getExe command else null;
      };
    }
    (lib.mkIf cfg.enable {
      assertions = [
        {
          assertion = reported == "/no-such-path" || reported == keyFile;
          message = "myparcelle-ci-registrar expects ${keyFile}, but sops-nix places it at ${reported}";
        }
      ];

      # The host's SSH identity for dev-01's registrar: generated, never prompted, never leaving this host.
      # Its public half is published with the vars (vars/per-machine/<host>/myparcelle-ci-registrar/public-key)
      # and read by dev-01 (./github-registrar-broker.nix), the only key its account for this host accepts.
      clan.core.vars.generators.myparcelle-ci-registrar = {
        files.private-key = {
          secret = true;
          owner = "root";
          group = "root";
          mode = "0400";
        };
        files.public-key.secret = false;
        runtimeInputs = [ pkgs.openssh ];
        script = ''
          ssh-keygen -q -t ed25519 -N "" -C ci-registrar-${hostId} -f "$out/private-key"
          mv "$out/private-key.pub" "$out/public-key"
        '';
      };
    })
  ];
}
