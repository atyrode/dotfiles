# Runs the real modules/nixos/wsl-fleet-watchdog.nix against a WireGuard `fleet` link to a stand-in controller. Keys
# are generated in the guests and every address is a fixture. The tunnel unit mimics the real one in the way that
# matters here: starting it applies its configured peer endpoint on a new random source port (`listenPort = null`),
# so restarting it replaces a stale endpoint and a dead source-port mapping.
{ pkgs }:
let
  inherit (pkgs) lib;
  interface = "fleet";
  wgPort = 51820;
  hubOverlay = "fd42:944:0:100::1";
  wslOverlay = "fd42:944:0:100::10";
  fixture = {
    inherit interface;
    controller = hubOverlay;
    intervalSeconds = 2;
    graceSeconds = 6;
    settleSeconds = 6;
    minRestartSeconds = 45;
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
        environment.systemPackages = [ pkgs.wireguard-tools ];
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
      ];
      networking.firewall.enable = false;
    };
  };
  testScript =
    { nodes, ... }:
    ''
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
          return lines

      # A dead source-port mapping (what the Windows NAT behind WSL is suspected of): the controller stops hearing the
      # tunnel's current source port. Rotating to a new random port heals it without restarting the unit, or anything
      # bound to it.
      base = len(journal())
      port = wsl.succeed("wg show ${interface} listen-port").strip()
      hub.succeed(f"iptables -I INPUT -p udp --sport {port} -j DROP")
      wsl.wait_until_fails("ping -6 -c1 -W2 ${hubOverlay}")
      wait_count("rotated the WireGuard source port", 1)
      wsl.wait_until_succeeds("ping -6 -c1 -W2 ${hubOverlay}", timeout=60)
      wait_count("answers again after", 1)
      window = journal()[base:]
      assert wsl.succeed("wg show ${interface} listen-port").strip() != port, "the source port did not change"
      assert invocation() == healthy, "a rotation restarted the tunnel unit"
      assert "restarted; the next restart" not in window and "did not change" not in window, window
      assert "(last remedy: rotate)" in window, window
      assert len(states(window, f"{HUB4}:")) == 2, window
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
      wait_count("answers again after", 2)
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
    '';
}
