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
# Every `intervalSeconds` (5 s, start to start) it probes the fleet controller over the tunnel: two ICMPv6 echoes half a
# second apart, each given 2 s to answer, and one answer is enough, so a single lost packet is not a miss. A probe
# costs two 64-byte echoes and their replies (well under 100 B/s each way, also a keepalive for the NAT mapping). After
# `missesToRotate` consecutive missed probes (3: about 10 to 15 s of silence, since WinNAT was seen dropping the flow
# every minute or two) it rotates the source port; if the controller still does not answer `settleSeconds` later it
# restarts the unit, never twice within `minRestartSeconds`, and when that fails too the cycle starts again, counting
# misses from the restart. One missed probe followed by an answer only logs the silence. While the controller
# answers, a tick changes nothing and says nothing: the unit's own Starting/Finished lines are below `LogLevelMax`, and
# the watchdog's lines are notices. A tunnel unit that is not active is left alone (a stop is somebody's decision, and
# the restart is a `try-restart`, so a stop that lands during the check is not undone). The controller itself being
# down only costs a rotation and one harmless restart per cycle.
#
# Restarting the tunnel unit restarts what is bound to it: the toggle `sshd`, the Tern frontend `wsl-tern-native`
# (its connections drop and reconnect) and the tunnel's own per-peer units; a rotation restarts nothing.
#
# Everything it says is a journal line of `wsl-fleet-watchdog.service` (identifier `wsl-fleet-watchdog`).
#
# Under mirrored networking (fleet/machines/wsl/address.nix) the module also owns two things the guest's tunnel needs
# from WSL, in `wsl-fleet-pin.service`, which follows the tunnel unit:
#  - The overlay addresses the guest itself talks to are pinned to the tunnel by policy routing. WSL copies the Windows
#    host's interfaces and routes into the guest and steers the guest's own TCP and UDP with policy rules of its own
#    (IPv4 today, src/linux/init/NetworkManager.cpp in microsoft/WSL), so the main table is no longer the guest's to
#    rely on. A rule per address ahead of any WSL rule (priority 0, after the kernel's `lookup local`) sends dev-01
#    and the Mac (the Tern client the guest answers) to a table holding only their routes through the tunnel. Single
#    /128s, never the whole prefix: the attestation's `fleet6` canary is another overlay address, which its fixture
#    routes elsewhere for root's positive control (myparcelle-ci-wsl-attest-fixture.sh), and that must keep winning.
#  - The tunnel's UDP port is offered to WSL for reservation on the Windows host. Mirrored WSL learns which ports
#    belong to the guest by trapping bind() (GnsPortTracker), and the kernel's WireGuard socket never calls it, so the
#    host has no reason to deliver the controller's datagrams to the guest (microsoft/WSL#10842). A userspace bind()
#    of the same port asks the tracker to reserve it. The bind fails with EADDRINUSE either way, and WSL returns the
#    same error when the host refuses the reservation, so it proves nothing: it is logged as an attempt, and only the
#    controller answering over the tunnel (the watchdog's ping, the operator's TCP pre-flight) shows it worked. A bind
#    that succeeds shows the port is not the tunnel's. The watchdog repeats the attempt after a rotation.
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
  intervalSeconds = fixture.intervalSeconds or 5;
  missesToRotate = fixture.missesToRotate or 3;
  settleSeconds = fixture.settleSeconds or 30;
  minRestartSeconds = fixture.minRestartSeconds or 120;
  unit = "wireguard-${interface}.service";
  mirrored =
    (fixture.networkingMode or (import ../../fleet/machines/wsl/address.nix).networkingMode)
    == "mirrored";
  # The overlay addresses the guest originates to: dev-01 and the Mac's Tern client.
  pinned =
    fixture.pinned or [
      controller
      (import ../../fleet/wsl-tern-host.nix).clientAddress
    ];
  # Not WSL's: it uses 127, 128 and 1000 + an interface index.
  routeTable = 51820;
  pinRules = map (address: "to ${address}/128 lookup ${toString routeTable}") pinned;

  # Asks WSL's bind() tracker to reserve the tunnel's UDP port on the Windows host. Exit 1 when the port is free on
  # both families: then it is not the tunnel's. EADDRINUSE is no proof of a reservation (see the header).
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
    print(f"attempted a reservation of UDP port {port} "
          f"(bind refused on {', '.join(held)})")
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
      ${lib.concatMapStrings (address: ''
        ip -6 route replace ${address}/128 dev ${interface} table ${toString routeTable}
      '') pinned}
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
      misses_to_rotate=${toString missesToRotate}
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
        rm -f -- "$state/silent-since" "$state/misses"
        exit 0
      fi

      if ping -6 -n -q -c 2 -i 0.5 -W 2 -- "$controller" >/dev/null 2>&1; then
        if since=$(number silent-since) && [[ -n $since ]]; then
          last=$(number last-action)
          remedy=none
          if [[ -n $last && $last -ge $since ]]; then remedy=$(number last-kind); fi
          say "$controller answers again after $((now - since)) s of silence (last remedy: $remedy)"
          rm -f -- "$state/silent-since" "$state/misses"
        fi
        exit 0
      fi

      since=$(number silent-since)
      if [[ -z $since ]]; then
        since=$now
        printf '%s\n' "$now" >"$state/silent-since"
        say "$controller does not answer over ${interface}; rotating its source port after $misses_to_rotate missed probes in a row, restarting $unit $settle s later if that does not help"
        state_line
      fi
      # Consecutive misses since the silence began or since the last remedy of this outage.
      misses=$(($(number misses) + 1))
      printf '%s\n' "$misses" >"$state/misses"
      last=$(number last-action)
      kind=
      if [[ -n $last && $last -ge $since ]]; then kind=$(number last-kind); fi
      # A rotation gets `settle` seconds to work; the first remedy, and the one after a restart, waits for the misses.
      if [[ $kind == rotate ]]; then
        ((now - last >= settle)) || exit 0
      else
        ((misses >= misses_to_rotate)) || exit 0
      fi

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
          printf '%s\n' 0 >"$state/misses"
          printf '%s\n' rotate >"$state/last-kind"
          new=$(wg show "$interface" listen-port 2>/dev/null || :)
          # A port that did not change (the link is down, so the socket is not bound) is said so: it is not a rotation.
          if [[ $new =~ ^[1-9][0-9]*$ && $new != "$old" ]]; then
            say "$controller silent for $((now - since)) s over ${interface}; rotated the WireGuard source port (was ''${old:-?}, now $new); restarting $unit in $settle s if that does not help"
            # Mirrored WSL delivers the controller's datagrams only to a port reserved on the host; whether this one is
            # shows only in the controller answering on a later tick.
            if [[ $mirrored == true ]]; then
              if attempt=$(${reserve} "$new" 2>&1); then say "$attempt"; else complain "the new port is not the tunnel's: $attempt"; fi
            fi
          else
            say "$controller silent for $((now - since)) s over ${interface}; the WireGuard source port did not change (was ''${old:-?}, now ''${new:-?}); restarting $unit in $settle s if that does not help"
          fi
          exit 0
        fi
        complain "could not rotate the source port of $interface; restarting $unit instead"
      fi

      printf '%s\n' "$now" >"$state/last-action"
      printf '%s\n' 0 >"$state/misses"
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
        missesToRotate >= 2 && settleSeconds >= 2 * intervalSeconds && minRestartSeconds >= settleSeconds;
      message = "The fleet watchdog needs at least two missed probes before a rotation, a settle time of at least two intervals and a restart gap of at least the settle time.";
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
      # Post, not ExecStop: a stop that lands while the start is still running (a tunnel stopped just after a restart)
      # kills the start after it may have added rules, and systemd runs ExecStop only for a unit that became active.
      ExecStopPost = "${lib.getExe pin} stop";
    };
  };

  systemd.timers.wsl-fleet-watchdog = {
    description = "Check the WSL fleet tunnel";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "${toString (2 * settleSeconds)}s";
      # Start to start, so a slow failing probe does not stretch the interval; the accuracy keeps it near 5 s.
      OnUnitActiveSec = "${toString intervalSeconds}s";
      AccuracySec = "1s";
    };
  };
}
