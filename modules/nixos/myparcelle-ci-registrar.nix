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
# Exit status of the command, for the callers:
#   0    the verb's answer is on stdout
#   75   the registrar could not be reached: the connection could not be made, or dev-01's broker
#        socket could not be connected to (curl's exit 7, the last command of the forced command):
#        no request was made. A caller that must not guess waits and retries.
#   124  the bound passed, or the broker was reached and did not answer whole (curl's 28, 52, 55, 56):
#        the request may have been made, and a mint may have registered a runner
#   else a refusal or an error: the message is on stderr.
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

  # ssh's own message names a connection that could not be made or kept, and no
  # authentication or host key refusal: only that is a transport failure (the PC's
  # registrar helper reads it the same way, ./myparcelle-ci-wsl-control.sh).
  command = pkgs.writeShellApplication {
    name = "myparcelle-ci-registrar";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.openssh
    ];
    text = ''
      [[ -s ${keyFile} ]] || {
        echo "myparcelle-ci-registrar: ${keyFile} is not placed" >&2
        exit 1
      }
      transport_lost() {
        case $1 in
          *'Host key verification failed'* | *'IDENTIFICATION HAS CHANGED'* | *'host key'* | *'Permission denied'* | *'Too many authentication failures'*) return 1 ;;
        esac
        case $1 in
          *'Connection timed out'* | *'timed out during banner exchange'* | *'No route to host'* | *'Network is unreachable'* | \
            *'Connection refused'* | *'Connection reset by peer'* | *'Could not resolve hostname'* | \
            *'kex_exchange_identification: Connection closed by remote host'* | *'Connection closed by'*) return 0 ;;
        esac
        return 1
      }
      rc=0
      # The answer stays on stdout (fd 3); stderr is read here, then passed on.
      {
        errors=$(timeout --kill-after=5s ${toString cfg.boundSeconds}s ssh -F /dev/null -T -i ${keyFile} \
          -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o GlobalKnownHostsFile=/dev/null \
          -o UserKnownHostsFile=${knownHosts} -o ConnectTimeout=10 -o ClearAllForwardings=yes \
          ci-reg-${hostId}@${cfg.host} "$@" </dev/null 2>&1 1>&3 3>&-) || rc=$?
      } 3>&1
      [[ -z $errors ]] || printf '%s\n' "$errors" >&2
      case $rc in
        255) if transport_lost "$errors"; then rc=75; fi ;;
        # curl's, from the forced command: 7, dev-01's broker socket could not be connected to, so no request was
        # made; the rest (timeout, empty reply, send or receive failure) may have reached the broker, and are
        # answered like the bound passing.
        7) rc=75 ;;
        28 | 52 | 55 | 56) rc=124 ;;
      esac
      exit "$rc"
    '';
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
