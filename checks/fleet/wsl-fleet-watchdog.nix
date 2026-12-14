# Runs the real modules/nixos/wsl-fleet-watchdog.nix against a WireGuard `fleet` link to a stand-in controller. Keys
# are generated in the guests and every address is a fixture. The tunnel unit mimics the real one in the way that
# matters here: starting it applies its configured peer endpoint, so restarting it replaces a stale one.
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
            wg set ${interface} private-key ${keyFile} listen-port ${toString wgPort} \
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

      # The guest's tunnel state goes wrong while its unit stays active (here the link is down with its peer still
      # configured; on 14 December the guest sent nothing at all): the controller stops answering. One restart
      # re-applies the configured tunnel and heals it.
      wsl.succeed("ip link set ${interface} down")
      wsl.fail("ping -6 -c1 -W2 ${hubOverlay}")
      wsl.wait_until_succeeds("journalctl -t wsl-fleet-watchdog --no-pager -o cat | grep -E ' silent for [0-9]+ s over'", timeout=60)
      wsl.wait_until_succeeds("ping -6 -c1 -W2 ${hubOverlay}", timeout=60)
      healed = invocation()
      assert healed != healthy
      wsl.wait_until_succeeds("journalctl -t wsl-fleet-watchdog --no-pager -o cat | grep -F 'answers again after'", timeout=60)
      out = journal()
      assert out.count("restarted; the next restart is not before ${toString fixture.minRestartSeconds} s") == 1, out
      assert "does not answer over ${interface}" in out, out
      # One evidence line when the silence is first seen and one just before the restart: the peer's endpoint is
      # known (the fixture's), its transfer counters and the tunnel's transmit drops are read, and the cutoff counter,
      # whose table this fixture does not have, is a placeholder rather than a failure.
      states = [line for line in out.splitlines() if line.startswith("wsl-fleet-watchdog: state: ")]
      assert len(states) == 2, out
      for line in states:
          assert f"endpoint={HUB4}:${toString wgPort} " in line and "cutoff_dropped=n/a" in line and "${interface}_tx_dropped=" in line, line

      # A controller that stays silent: the restart is repeated only after the minimum gap, never sooner.
      first = int(wsl.succeed("cat /run/wsl-fleet-watchdog/last-restart"))
      hub.succeed("wg set ${interface} peer " + wsl_pub + " remove")
      wsl.wait_until_fails("ping -6 -c1 -W2 ${hubOverlay}")
      wsl.wait_until_succeeds("test \"$(journalctl -t wsl-fleet-watchdog --no-pager -o cat | grep -c 'restarted; the next restart')\" = 2", timeout=150)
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
