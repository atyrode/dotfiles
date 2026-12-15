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
#
# Under mirrored networking (fleet/machines/wsl/address.nix) the module also owns two things the guest's tunnel needs
# from WSL, in `wsl-fleet-pin.service`, which follows the tunnel unit:
#  - The overlay is pinned to the tunnel by policy routing. WSL copies the Windows host's interfaces and routes into the
#    guest and steers the guest's own TCP and UDP with policy rules of its own (IPv4 today, src/linux/init/
#    NetworkManager.cpp in microsoft/WSL), so the main table is no longer the guest's to rely on. A rule ahead of any
#    WSL rule (priority 0, after the kernel's `lookup local`, so the guest's own overlay address stays local) sends
#    what the tunnel carries to a table holding only the tunnel's routes.
#  - The tunnel's UDP port is reserved on the Windows host. Mirrored WSL learns which ports belong to the guest by
#    trapping bind() (GnsPortTracker), and the kernel's WireGuard socket never calls it, so the host has no reason to
#    deliver the controller's datagrams to the guest (microsoft/WSL#10842). A userspace bind() of the same port makes
#    the tracker reserve it; the bind itself fails with EADDRINUSE, which proves it named the tunnel's own port, and
#    the reservation lasts as long as the kernel socket. The watchdog repeats it after a rotation moves the port.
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
  mirrored =
    (fixture.networkingMode or (import ../../fleet/machines/wsl/address.nix).networkingMode)
    == "mirrored";
  # What the tunnel carries: the IPv6 allowed IPs of its peers (clan: the controller's /56).
  overlayRoutes =
    fixture.overlayRoutes or (lib.filter (lib.hasInfix ":") (
      lib.concatMap (peer: peer.allowedIPs) config.networking.wireguard.interfaces.${interface}.peers
    ));
  # Not WSL's: it uses 127, 128 and 1000 + an interface index.
  routeTable = 51820;
  pinRules = map (route: "to ${route} lookup ${toString routeTable}") overlayRoutes;

  # Reserves the tunnel's UDP port on the Windows host through WSL's bind() tracker. Exit 1 when the port is free on
  # both families: then it is not the tunnel's, and nothing was proven.
  reserve = pkgs.writers.writePython3 "wsl-fleet-reserve" { } ''
    import errno
    import socket
    import sys

    port = int(sys.argv[1])
    held = []
    for family, host, name in ((socket.AF_INET6, "::", "IPv6"),
                               (socket.AF_INET, "0.0.0.0", "IPv4")):
        with socket.socket(family, socket.SOCK_DGRAM) as probe:
            if family == socket.AF_INET6:
                probe.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
            try:
                probe.bind((host, port))
            except OSError as error:
                if error.errno != errno.EADDRINUSE:
                    raise
                held.append(name)
    if not held:
        print(f"UDP port {port} is not held by the tunnel")
        sys.exit(1)
    print(f"reserved UDP port {port} ({', '.join(held)} held by the tunnel)")
  '';

  pin = pkgs.writeShellApplication {
    name = "wsl-fleet-pin";
    runtimeInputs = [
      pkgs.iproute2
      pkgs.wireguard-tools
    ];
    text = ''
      rules=(${lib.concatMapStringsSep " " lib.escapeShellArg pinRules})
      unpin() {
        local rule
        for rule in "''${rules[@]}"; do
          # shellcheck disable=SC2086 # a rule is its words
          while ip -6 rule del pref 0 $rule 2>/dev/null; do :; done
        done
        ip -6 route flush table ${toString routeTable} 2>/dev/null || :
      }
      unpin
      [[ ''${1:-} == stop ]] && exit 0
      ${lib.concatMapStrings (route: ''
        ip -6 route replace ${route} dev ${interface} table ${toString routeTable}
      '') overlayRoutes}
      for rule in "''${rules[@]}"; do
        # shellcheck disable=SC2086
        ip -6 rule add pref 0 $rule
      done
      port=$(wg show ${interface} listen-port)
      ${reserve} "$port"
    '';
  };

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
      mirrored=${lib.boolToString mirrored}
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
        local peer endpoint handshake rx tx age dropped route overlay cutoff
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
        # The path the guest's own packets to the controller take: the tunnel, or something WSL put ahead of it.
        overlay=$(ip -6 -j route get "$controller" 2>/dev/null | jq -r '.[0].dev // "?"') || overlay='?'
        cutoff=$(nft -j list counter inet myparcelle_ci_wsl cut_dropped 2>/dev/null | jq -r '[.nftables[] | select(.counter) | .counter.packets][0] // "n/a"') || cutoff=n/a
        say "state: endpoint=''${endpoint:-none} handshake_age=$age rx=''${rx:-?}B tx=''${tx:-?}B ${interface}_tx_dropped=$dropped route=$route controller_dev=$overlay cutoff_dropped=$cutoff"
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
            # Mirrored WSL delivers the controller's datagrams only to a port reserved on the host.
            if [[ $mirrored == true ]]; then
              if reserved=$(${reserve} "$new" 2>&1); then say "$reserved"; else complain "could not reserve the new port: $reserved"; fi
            fi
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
    {
      assertion = !mirrored || overlayRoutes != [ ];
      message = "The fleet pin needs the IPv6 routes the ${interface} tunnel carries.";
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

  # Follows the tunnel unit: started with it, stopped with it and restarted with it (the device, and the routes that
  # name it, are recreated then, and the source port is new).
  systemd.services.wsl-fleet-pin = lib.mkIf mirrored {
    description = "Pin the fleet overlay to its tunnel and reserve the tunnel's port on the Windows host";
    wantedBy = [ unit ];
    bindsTo = [ unit ];
    partOf = [ unit ];
    after = [ unit ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = lib.getExe pin;
      ExecStop = "${lib.getExe pin} stop";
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
