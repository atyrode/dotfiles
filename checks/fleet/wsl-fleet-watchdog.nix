# Runs the real modules/nixos/wsl-fleet-watchdog.nix against a WireGuard `fleet` link to a stand-in controller. Keys
# are generated in the guests and every address is a fixture. The tunnel unit mimics the real one in the way that
# matters here: starting it applies its configured peer endpoint on a new random source port (`listenPort = null`),
# so restarting it replaces a stale endpoint and a dead source-port mapping. The fixture is mirrored, as the PC is:
# stand-ins for what WSL puts in the guest (a more specific route to the controller on another device, and a TCP
# rule of its own ahead of the main table) must not take the controller away from the tunnel.
{ pkgs }:
let
  inherit (pkgs) lib;
  interface = "fleet";
  wgPort = 51820;
  hubOverlay = "fd42:944:0:100::1";
  wslOverlay = "fd42:944:0:100::10";
  # Stands for the attestation's fleet6 canary: another address of the overlay prefix.
  canary = "fd42:944:0:100:0:ffff:0:2";
  fixture = {
    inherit interface;
    controller = hubOverlay;
    # The production probe interval and miss count, so the timing assertions below are the PC's.
    intervalSeconds = 5;
    missesToRotate = 3;
    settleSeconds = 12;
    minRestartSeconds = 45;
    networkingMode = "mirrored";
    pinned = [ hubOverlay ];
  };
  keyFile = "/var/lib/fleet-fixture.key";
in
pkgs.testers.runNixOSTest {
  name = "wsl-fleet-watchdog";
  requiredFeatures.kvm = false;
  nodes = {
    wsl =
      { config, ... }:
      {
        imports = [
          (import ../../modules/nixos/wsl-fleet-watchdog.nix {
            inherit config lib pkgs;
            wslFleetWatchdogFixture = fixture;
          })
        ];
        environment.systemPackages = [
          pkgs.wireguard-tools
          pkgs.curl
        ];
        networking.firewall.enable = false;
        # The unit's name is what the module restarts; its script is the real tunnel's shape: key, peer endpoint and
        # address are applied at every start from /var/lib/fleet-fixture.{hub,endpoint}.
        systemd.services."wireguard-${interface}" = {
          path = [
            pkgs.wireguard-tools
            pkgs.iproute2
          ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          script = ''
            [ -s ${keyFile} ] || wg genkey >${keyFile}
            ip link add ${interface} type wireguard
            wg set ${interface} private-key ${keyFile} \
              peer "$(cat /var/lib/fleet-fixture.hub)" allowed-ips ${hubOverlay}/128 \
              endpoint "$(cat /var/lib/fleet-fixture.endpoint)" persistent-keepalive 1
            ip -6 addr add ${wslOverlay}/64 dev ${interface}
            ip link set ${interface} up
          '';
          preStop = "ip link del ${interface}";
        };
      };
    hub = _: {
      environment.systemPackages = [
        pkgs.wireguard-tools
        pkgs.iproute2
        pkgs.iptables
        pkgs.python3
      ];
      networking.firewall.enable = false;
    };
  };
  testScript =
    { nodes, ... }:
    ''
      import json
      import time

      HUB4 = "${nodes.hub.networking.primaryIPAddress}"
      UNIT = "wireguard-${interface}.service"
      TIMER = "wsl-fleet-watchdog.timer"

      start_all()
      hub.wait_for_unit("multi-user.target")
      wsl.wait_for_unit("multi-user.target")

      # The controller side, then the guest's tunnel with the controller's key and a good endpoint.
      hub.succeed("wg genkey > /tmp/hub.key")
      hub_pub = hub.succeed("wg pubkey < /tmp/hub.key").strip()
      wsl.succeed("wg genkey | tee /tmp/wsl.key | wg pubkey > /tmp/wsl.pub")
      wsl_pub = wsl.succeed("cat /tmp/wsl.pub").strip()
      hub.succeed(
          "ip link add ${interface} type wireguard && "
          "wg set ${interface} private-key /tmp/hub.key listen-port ${toString wgPort} "
          f"peer {wsl_pub} allowed-ips ${wslOverlay}/128 && "
          "ip -6 addr add ${hubOverlay}/64 dev ${interface} && ip link set ${interface} up"
      )
      wsl.succeed("cp /tmp/wsl.key ${keyFile}")
      wsl.succeed(f"echo {hub_pub} > /var/lib/fleet-fixture.hub; echo {HUB4}:${toString wgPort} > /var/lib/fleet-fixture.endpoint")
      wsl.succeed(f"systemctl start {UNIT}")
      wsl.wait_until_succeeds("ping -6 -c1 -W2 ${hubOverlay}")

      def dev(destination, proto=""):
          return json.loads(wsl.succeed(f"ip -6 -j route get {destination} {proto}"))[0]["dev"]

      def pin_journal():
          return wsl.succeed("journalctl -u wsl-fleet-pin.service --no-pager -o cat")

      # The pin came up with the tunnel and offered the tunnel's own port to WSL: the bind it made was refused on that
      # port. (That is all a refusal shows; reachability is what proves delivery.)
      wsl.wait_for_unit("wsl-fleet-pin.service")
      start_port = wsl.succeed("wg show ${interface} listen-port").strip()
      assert f"attempted a reservation of UDP port {start_port} (bind refused on IPv6, IPv4)" in pin_journal(), pin_journal()

      # What mirrored WSL puts in the guest, as stand-ins: a Windows route to the controller on another device (more
      # specific than the tunnel's), and a rule that sends the guest's TCP to a table of its own first.
      wsl.succeed(
          "ip link add mirror0 type dummy && ip link set mirror0 up && "
          "ip -6 route add ${hubOverlay}/128 dev mirror0 && "
          "ip -6 route add ${hubOverlay}/128 dev mirror0 table 128 && "
          "ip -6 rule add pref 1 ipproto tcp lookup 128"
      )
      hub.succeed("python3 -m http.server --bind ${hubOverlay} 8000 >/dev/null 2>&1 &")
      hub.wait_for_open_port(8000, addr="${hubOverlay}")
      for proto in ("", "ipproto tcp", "ipproto udp"):
          assert dev("${hubOverlay}", proto) == "${interface}", proto
      assert dev("${wslOverlay}") == "lo", "the guest's own overlay address must stay local"
      # The attestation's fleet6 canary is another overlay address; its fixture routes root's TCP and UDP to it
      # elsewhere at priority 1910 (myparcelle-ci-wsl-attest-fixture.sh), and that must still win over the pin.
      wsl.succeed(
          "ip -6 route add ${canary}/128 dev mirror0 table 1910 && "
          "ip -6 rule add priority 1910 uidrange 0-0 to ${canary}/128 ipproto tcp dport 45938 lookup 1910 && "
          "ip -6 rule add priority 1910 uidrange 0-0 to ${canary}/128 ipproto udp dport 45938 lookup 1910"
      )
      for proto in ("tcp", "udp"):
          assert dev("${canary}", f"ipproto {proto} dport 45938 uid 0") == "mirror0", proto
      wsl.succeed("ping -6 -c1 -W2 ${hubOverlay}")
      wsl.succeed("curl -g -sf --max-time 5 -o /dev/null 'http://[${hubOverlay}]:8000/'")

      # Without the pin the stand-ins win, so the assertions above prove the pin; stopping it leaves nothing behind.
      wsl.succeed("systemctl stop wsl-fleet-pin.service")
      assert dev("${hubOverlay}") == "mirror0" and dev("${hubOverlay}", "ipproto tcp") == "mirror0"
      wsl.fail("ip -6 rule show | grep -F 'lookup 51820'")
      assert wsl.succeed("ip -6 route show table 51820").strip() == ""
      wsl.succeed("systemctl start wsl-fleet-pin.service")
      assert dev("${hubOverlay}", "ipproto tcp") == "${interface}"

      # A restart of the tunnel recreates the device and its port: the pin follows, once, and offers the new port.
      wsl.succeed(f"systemctl restart {UNIT}")
      wsl.wait_for_unit("wsl-fleet-pin.service")
      wsl.wait_until_succeeds("ping -6 -c1 -W2 ${hubOverlay}")
      assert wsl.succeed("ip -6 rule show | grep -cF 'lookup 51820'").strip() == "1"
      assert dev("${hubOverlay}", "ipproto tcp") == "${interface}"
      assert dev("${canary}", "ipproto tcp dport 45938 uid 0") == "mirror0"
      wsl.succeed("curl -g -sf --max-time 5 -o /dev/null 'http://[${hubOverlay}]:8000/'")
      restart_port = wsl.succeed("wg show ${interface} listen-port").strip()
      assert f"attempted a reservation of UDP port {restart_port} (" in pin_journal(), pin_journal()

      # The stand-ins have served. The watchdog's timing below runs on a plain tunnel: a route that wins whenever the
      # pin is being restarted with the tunnel would make a 5 s probe miss for reasons the PC does not have.
      wsl.succeed(
          "ip -6 rule del pref 1 ipproto tcp lookup 128 && "
          "ip -6 rule del priority 1910 uidrange 0-0 to ${canary}/128 ipproto tcp dport 45938 lookup 1910 && "
          "ip -6 rule del priority 1910 uidrange 0-0 to ${canary}/128 ipproto udp dport 45938 lookup 1910 && "
          "ip link del mirror0"
      )
      wsl.wait_until_succeeds("ping -6 -c1 -W2 ${hubOverlay}")

      def invocation():
          return wsl.succeed(f"systemctl show -p InvocationID --value {UNIT}").strip()

      def journal():
          return wsl.succeed("journalctl -t wsl-fleet-watchdog --no-pager -o cat")

      # Only the timer drives the check: it is active, and on a healthy link its ticks change nothing and the unit's journal
      # stays empty (the watchdog says nothing, and LogLevelMax keeps systemd's own Starting/Finished lines out).
      wsl.succeed(f"systemctl start {TIMER}")
      wsl.succeed(f"systemctl is-active {TIMER}")
      healthy = invocation()
      wsl.sleep(15)
      assert wsl.succeed("systemctl show -p ExecMainStartTimestamp --value wsl-fleet-watchdog.service").strip() != "", "the timer never ran the check"
      assert invocation() == healthy
      assert wsl.succeed("journalctl -u wsl-fleet-watchdog.service --no-pager -q -o cat").strip() == ""
      assert journal().strip() == ""

      def wait_count(text, n, timeout=90):
          wsl.wait_until_succeeds(f"test \"$(journalctl -t wsl-fleet-watchdog --no-pager -o cat | grep -cF '{text}')\" = {n}", timeout=timeout)

      def states(window, endpoint):
          # The evidence lines: the peer's endpoint (the fixture's, or none once the peer is gone), its counters and the
          # tunnel's transmit drops are read, and the cutoff counter, whose table this fixture does not have, is a
          # placeholder, not a failure.
          lines = [line for line in window.splitlines() if line.startswith("wsl-fleet-watchdog: state: ")]
          for line in lines:
              assert f"endpoint={endpoint}" in line and "cutoff_dropped=n/a" in line and "${interface}_tx_dropped=" in line, line
              assert "controller_dev=${interface}" in line, line
          return lines

      # One missed probe is not an outage: the controller stops answering echoes for one probe only, and the watchdog
      # logs the silence and its end but neither rotates nor restarts.
      base = len(journal())
      port = wsl.succeed("wg show ${interface} listen-port").strip()
      drop_echo = "ip6tables -i ${interface} -p icmpv6 --icmpv6-type echo-request -j DROP"
      hub.succeed(drop_echo.replace("ip6tables", "ip6tables -I INPUT", 1))
      wait_count("does not answer over", 1, timeout=30)
      hub.succeed(drop_echo.replace("ip6tables", "ip6tables -D INPUT", 1))
      wait_count("answers again after", 1, timeout=30)
      window = journal()[base:]
      assert "rotated the WireGuard" not in window and "silent for" not in window and "restarted;" not in window, window
      assert wsl.succeed("wg show ${interface} listen-port").strip() == port, "a single missed probe rotated the port"
      assert invocation() == healthy
      assert "(last remedy: none)" in window, window

      # A dead source-port mapping (what the Windows NAT behind WSL is suspected of): the controller stops hearing the
      # tunnel's current source port. Rotating to a new random port heals it within about 20 s of the cut, without
      # restarting the unit or anything bound to it.
      base = len(journal())
      port = wsl.succeed("wg show ${interface} listen-port").strip()
      cut = time.monotonic()
      hub.succeed(f"iptables -I INPUT -p udp --sport {port} -j DROP")
      wait_count("rotated the WireGuard source port", 1, timeout=60)
      rotated_after = time.monotonic() - cut
      assert rotated_after <= 25, f"rotation took {rotated_after:.1f} s after the cut"
      wsl.wait_until_succeeds("ping -6 -c1 -W2 ${hubOverlay}", timeout=60)
      wait_count("answers again after", 2)
      window = journal()[base:]
      assert wsl.succeed("wg show ${interface} listen-port").strip() != port, "the source port did not change"
      assert invocation() == healthy, "a rotation restarted the tunnel unit"
      assert "restarted; the next restart" not in window and "did not change" not in window, window
      assert "(last remedy: rotate)" in window, window
      assert len(states(window, f"{HUB4}:")) == 2, window
      assert f"attempted a reservation of UDP port {wsl.succeed('wg show ${interface} listen-port').strip()} (" in window, window
      hub.succeed("iptables -F INPUT")

      # The guest's tunnel state goes wrong in a way a new port cannot fix (here the peer is gone from the interface; on
      # 14 December the guest sent nothing at all): the rotation does not help, and the unit restart that follows
      # `settleSeconds` later re-applies the configured tunnel and heals it.
      base = len(journal())
      wsl.succeed("wg set ${interface} peer " + hub_pub + " remove")
      wsl.fail("ping -6 -c1 -W2 ${hubOverlay}")
      wait_count("rotated the WireGuard source port", 2)
      wait_count("restarted; the next restart is not before ${toString fixture.minRestartSeconds} s", 1)
      wsl.wait_until_succeeds("ping -6 -c1 -W2 ${hubOverlay}", timeout=60)
      healed = invocation()
      assert healed != healthy
      wait_count("answers again after", 3)
      window = journal()[base:]
      assert window.index("rotated the WireGuard source port") < window.index("restarted; the next restart"), window
      assert "(last remedy: restart)" in window, window
      assert len(states(window, "none")) == 3, window

      # A controller that stays silent: the restart is repeated only after the minimum gap, never sooner.
      first = int(wsl.succeed("cat /run/wsl-fleet-watchdog/last-restart"))
      hub.succeed("wg set ${interface} peer " + wsl_pub + " remove")
      wsl.wait_until_fails("ping -6 -c1 -W2 ${hubOverlay}")
      wait_count("restarted; the next restart is not before ${toString fixture.minRestartSeconds} s", 2, timeout=150)
      second = int(wsl.succeed("cat /run/wsl-fleet-watchdog/last-restart"))
      assert second - first >= ${toString fixture.minRestartSeconds}, (first, second)

      # A tunnel that is stopped on purpose is left alone, whatever the controller does.
      wsl.succeed(f"systemctl stop {UNIT}")
      before = journal()
      wsl.sleep(15)
      assert wsl.succeed(f"systemctl is-active {UNIT} || true").strip() != "active"
      assert journal() == before
      wsl.fail("ip -6 rule show | grep -F 'lookup 51820'")
    '';
}
