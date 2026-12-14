# Keeps the WSL guest's fleet tunnel usable. The guest's WireGuard can stop reaching dev-01 while the guest itself
# stays up (14 December: no packet left it for over 14 minutes; dev-01 could not start a session toward the PC, so the CI
# toggle, the runner registrar and the attestation all failed). `systemctl restart wireguard-fleet.service` ended it at
# once, but the link then lasted only two to five minutes (14 December, 19:55 and 21:51), so the watchdog is a
# mitigation, not a cure.
#
# Hypothesis, not proven: the Windows NAT mapping behind WSL's NAT mode stops carrying the tunnel's UDP flow after a few
# minutes although it is in use (microsoft/WSL#8369), and a restart helps because the interface comes back on a new
# random source port, hence a new mapping. The watchdog therefore tries the gentler remedy first: it rebinds the
# WireGuard socket to a new random port (`wg set <interface> listen-port 0`), which changes nothing else, and only if
# the controller still does not answer `settleSeconds` later does it restart the tunnel unit. Each silence logs `state:`
# lines (peer endpoint, handshake age, byte counters, the tunnel's transmit drops, the route to the endpoint and the
# packet-cutoff counter) so the journal can confirm or refute the hypothesis.
#
# Every `intervalSeconds` it pings the fleet controller over the tunnel. After `graceSeconds` of unbroken silence it
# rotates the source port; after `settleSeconds` more it restarts the unit, never twice within `minRestartSeconds`, and
# when that fails too the cycle starts again. While the controller answers, a tick changes nothing and says nothing:
# the unit's own Starting/Finished lines are below `LogLevelMax`, and the watchdog's lines are notices. A tunnel unit
# that is not active is left alone (a stop is somebody's decision, and the restart is a `try-restart`, so a stop that
# lands during the check is not undone). The controller itself being down only costs a rotation and one harmless
# restart per cycle.
#
# Restarting the tunnel unit restarts what is bound to it: the toggle `sshd`, the Tern frontend `wsl-tern-native`
# (its connections drop and reconnect) and the tunnel's own per-peer units; a rotation restarts nothing.
#
# Everything it says is a journal line of `wsl-fleet-watchdog.service` (identifier `wsl-fleet-watchdog`).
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
    fixture.controller
      or "${lib.removeSuffix "\n" (builtins.readFile ../../vars/per-machine/dev-01/wireguard-network-fleet/prefix/value)}::1";
  intervalSeconds = fixture.intervalSeconds or 15;
  graceSeconds = fixture.graceSeconds or 60;
  settleSeconds = fixture.settleSeconds or 30;
  minRestartSeconds = fixture.minRestartSeconds or 120;
  unit = "wireguard-${interface}.service";

  watchdog = pkgs.writeShellApplication {
    name = "wsl-fleet-watchdog";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gawk
      pkgs.iproute2
      pkgs.iputils
      pkgs.jq
      pkgs.nftables
      pkgs.wireguard-tools
      config.systemd.package
    ];
    text = ''
      controller=${controller}
      unit=${unit}
      interface=${interface}
      grace=${toString graceSeconds}
      settle=${toString settleSeconds}
      min_gap=${toString minRestartSeconds}
      state=''${RUNTIME_DIRECTORY:-/run/wsl-fleet-watchdog}
      # The guest's own uptime: unaffected by a clock that moves.
      now=$(cut -d. -f1 /proc/uptime)

      # `<5>` is the journal's notice level, `<3>` an error: the unit logs notices and above only.
      say() { printf '<5>wsl-fleet-watchdog: %s\n' "$*"; }
      complain() { printf '<3>wsl-fleet-watchdog: %s\n' "$*"; }

      # What the tunnel and the firewall look like now, on one line, for whoever reads the journal afterwards. Read-only,
      # and a failing probe prints a placeholder: it never decides anything.
      state_line() {
        local peer endpoint handshake rx tx age dropped route cutoff
        peer=$(wg show "$interface" dump 2>/dev/null | awk -F'\t' 'NR == 2') || peer=
        endpoint=$(cut -f3 <<<"$peer")
        handshake=$(cut -f5 <<<"$peer")
        rx=$(cut -f6 <<<"$peer")
        tx=$(cut -f7 <<<"$peer")
        age=never
        if [[ $handshake =~ ^[1-9][0-9]*$ ]]; then age="$(($(date +%s) - handshake)) s"; fi
        dropped=$(ip -s -j link show "$interface" 2>/dev/null | jq -r '.[0].stats64.tx.dropped // "?"') || dropped='?'
        route=none
        if [[ -n $endpoint && $endpoint != '(none)' ]]; then
          route=$(ip -j route get "''${endpoint%:*}" 2>/dev/null | jq -r '.[0] | "\(.dev) via \(.gateway // "-")"') || route='?'
        fi
        cutoff=$(nft -j list counter inet myparcelle_ci_wsl cut_dropped 2>/dev/null | jq -r '[.nftables[] | select(.counter) | .counter.packets][0] // "n/a"') || cutoff=n/a
        say "state: endpoint=''${endpoint:-none} handshake_age=$age rx=''${rx:-?}B tx=''${tx:-?}B ${interface}_tx_dropped=$dropped route=$route cutoff_dropped=$cutoff"
      }
      number() { cat "$state/$1" 2>/dev/null || :; }

      # Somebody stopped the tunnel on purpose, or it never started: not this timer's to decide.
      if ! systemctl is-active --quiet "$unit"; then
        rm -f -- "$state/silent-since"
        exit 0
      fi

      if ping -6 -n -q -c 2 -W 3 -- "$controller" >/dev/null 2>&1; then
        if since=$(number silent-since) && [[ -n $since ]]; then
          last=$(number last-action)
          remedy=none
          if [[ -n $last && $last -ge $since ]]; then remedy=$(number last-kind); fi
          say "$controller answers again after $((now - since)) s of silence (last remedy: $remedy)"
          rm -f -- "$state/silent-since"
        fi
        exit 0
      fi

      since=$(number silent-since)
      if [[ -z $since ]]; then
        since=$now
        printf '%s\n' "$now" >"$state/silent-since"
        say "$controller does not answer over ${interface}; rotating its source port after $grace s of silence, restarting $unit $settle s later if that does not help"
        state_line
      fi
      last=$(number last-action)
      kind=
      # The silence is counted again from the last remedy of this outage, not from the first miss: a rotation gets
      # `settle` seconds to work, a restart (or the first remedy) `grace`.
      from=$since
      needed=$grace
      if [[ -n $last && $last -ge $since ]]; then
        from=$last
        kind=$(number last-kind)
        if [[ $kind == rotate ]]; then needed=$settle; fi
      fi
      ((now - from >= needed)) || exit 0

      action=rotate
      if [[ $kind == rotate ]]; then action=restart; fi
      if [[ $action == restart ]]; then
        lr=$(number last-restart)
        if [[ -n $lr ]] && ((now - lr < min_gap)); then exit 0; fi
      fi

      state_line
      if [[ $action == rotate ]]; then
        old=$(wg show "$interface" listen-port 2>/dev/null || :)
        if wg set "$interface" listen-port 0 2>/dev/null; then
          printf '%s\n' "$now" >"$state/last-action"
          printf '%s\n' rotate >"$state/last-kind"
          new=$(wg show "$interface" listen-port 2>/dev/null || :)
          # A port that did not change (the link is down, so the socket is not bound) is said so: it is not a rotation.
          if [[ $new =~ ^[1-9][0-9]*$ && $new != "$old" ]]; then
            say "$controller silent for $((now - since)) s over ${interface}; rotated the WireGuard source port (was ''${old:-?}, now $new); restarting $unit in $settle s if that does not help"
          else
            say "$controller silent for $((now - since)) s over ${interface}; the WireGuard source port did not change (was ''${old:-?}, now ''${new:-?}); restarting $unit in $settle s if that does not help"
          fi
          exit 0
        fi
        complain "could not rotate the source port of $interface; restarting $unit instead"
      fi

      printf '%s\n' "$now" >"$state/last-action"
      printf '%s\n' restart >"$state/last-kind"
      printf '%s\n' "$now" >"$state/last-restart"
      say "$controller silent for $((now - since)) s over ${interface}; restarting $unit"
      if ! systemctl try-restart "$unit"; then
        complain "restarting $unit failed"
        exit 1
      fi
      if systemctl is-active --quiet "$unit"; then
        say "$unit restarted; the next restart is not before $min_gap s from now"
      else
        say "$unit was stopped meanwhile; left stopped"
      fi
    '';
  };
in
{
  assertions = [
    {
      assertion =
        graceSeconds >= 2 * intervalSeconds
        && settleSeconds >= 2 * intervalSeconds
        && minRestartSeconds >= graceSeconds;
      message = "The fleet watchdog needs a grace and a settle time of at least two intervals and a restart gap of at least the grace.";
    }
  ];

  systemd.services.wsl-fleet-watchdog = {
    description = "Rotate or restart the WSL fleet tunnel when the controller stops answering over it";
    # A switch must neither run it nor stop one in flight.
    restartIfChanged = false;
    serviceConfig = {
      Type = "oneshot";
      LogLevelMax = "notice";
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
