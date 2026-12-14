# Keeps the WSL guest's fleet tunnel usable. The guest's WireGuard can stop reaching dev-01 while the guest itself
# stays up (14 December: no packet left it for over 14 minutes; dev-01 could not start a session toward the PC, so the CI
# toggle, the runner registrar and the attestation all failed). `systemctl restart wireguard-fleet.service` ended it at
# once and moved the NAT mapping. This timer does that restart by itself.
#
# Every `intervalSeconds` it pings the fleet controller over the tunnel. After `graceSeconds` of unbroken silence it
# restarts the tunnel unit, and never twice within `minRestartSeconds`. While the controller answers, a tick changes
# nothing and logs nothing. A tunnel unit that is not active is left alone (a stop is somebody's decision). The
# controller itself being down only costs one harmless restart per `minRestartSeconds`.
#
# Everything it says is a journal line of `wsl-fleet-watchdog.service`.
{
  config,
  lib,
  pkgs,
  ...
}@args:
let
  fixture = args.wslFleetWatchdogFixture or { };
  interface = fixture.interface or (import ../../fleet/wsl-tern-host.nix).interface;
  # dev-01 is the fleet's only controller and takes ::1 of the overlay prefix, as in myparcelle-ci-wsl.nix.
  controller =
    fixture.controller or "${
      lib.removeSuffix "\n" (
        builtins.readFile ../../vars/per-machine/dev-01/wireguard-network-fleet/prefix/value
      )
    }::1";
  intervalSeconds = fixture.intervalSeconds or 30;
  graceSeconds = fixture.graceSeconds or 120;
  minRestartSeconds = fixture.minRestartSeconds or 300;
  unit = "wireguard-${interface}.service";

  watchdog = pkgs.writeShellApplication {
    name = "wsl-fleet-watchdog";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.iputils
      config.systemd.package
    ];
    text = ''
      controller=${controller}
      unit=${unit}
      grace=${toString graceSeconds}
      min_gap=${toString minRestartSeconds}
      state=''${STATE_DIRECTORY:-/run/wsl-fleet-watchdog}
      # The guest's own uptime: unaffected by a clock that moves.
      now=$(cut -d. -f1 /proc/uptime)

      say() { printf 'wsl-fleet-watchdog: %s\n' "$*"; }
      number() { cat "$state/$1" 2>/dev/null || :; }

      # Somebody stopped the tunnel on purpose, or it never started: not this timer's to decide.
      if ! systemctl is-active --quiet "$unit"; then
        rm -f -- "$state/silent-since"
        exit 0
      fi

      if ping -6 -n -q -c 2 -W 3 -- "$controller" >/dev/null 2>&1; then
        if since=$(number silent-since) && [[ -n $since ]]; then
          say "$controller answers again after $((now - since)) s of silence"
          rm -f -- "$state/silent-since"
        fi
        exit 0
      fi

      since=$(number silent-since)
      if [[ -z $since ]]; then
        since=$now
        printf '%s\n' "$now" >"$state/silent-since"
        say "$controller does not answer over ${interface}; restarting $unit if it stays silent for $grace s"
      fi
      last=$(number last-restart)
      # After a restart the silence is counted again from the restart, not from the first miss.
      from=$since
      if [[ -n $last && $last -gt $since ]]; then from=$last; fi
      ((now - from >= grace)) || exit 0
      if [[ -n $last ]] && ((now - last < min_gap)); then exit 0; fi

      printf '%s\n' "$now" >"$state/last-restart"
      say "$controller silent for $((now - since)) s over ${interface}; restarting $unit"
      if systemctl restart "$unit"; then
        say "$unit restarted; the next restart is not before $min_gap s from now"
      else
        say "restarting $unit failed"
        exit 1
      fi
    '';
  };
in
{
  assertions = [
    {
      assertion = graceSeconds >= 2 * intervalSeconds && minRestartSeconds >= graceSeconds;
      message = "The fleet watchdog needs a grace of at least two intervals and a restart gap of at least the grace.";
    }
  ];

  systemd.services.wsl-fleet-watchdog = {
    description = "Restart the WSL fleet tunnel when the controller stops answering over it";
    # A switch must neither run it nor stop one in flight.
    restartIfChanged = false;
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe watchdog;
      RuntimeDirectory = "wsl-fleet-watchdog";
      RuntimeDirectoryMode = "0700";
      RuntimeDirectoryPreserve = "yes";
      TimeoutStartSec = "90s";
      Nice = 10;
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectHome = true;
      ProtectSystem = "strict";
      ProtectKernelModules = true;
      ProtectKernelTunables = true;
      ProtectControlGroups = true;
    };
  };

  systemd.timers.wsl-fleet-watchdog = {
    description = "Check the WSL fleet tunnel";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "${toString (2 * graceSeconds)}s";
      OnUnitInactiveSec = "${toString intervalSeconds}s";
      AccuracySec = "5s";
    };
  };
}
