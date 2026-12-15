# Loads the WSL guest's REAL egress table (modules/nixos/myparcelle-ci-wsl.nix, as the egress unit and `ci-burst
# off`/`on` load it) on a VM whose `fleet` WireGuard link carries the guest's real fwMark to a stand-in dev-01 that
# holds dev-01's real public addresses and overlay `::1`. It proves that the pool's UID rules apply to what a pool UID
# sends through the tunnel, never to the tunnel's own outer datagrams: WireGuard builds those on the inner packet's
# skb, so they keep its socket and its UID (15 December: the registrar's SSH to dev-01 died in the deny list, and the
# pool's conntrack mark on the tunnel's flow let the cutoff silence the whole tunnel).
# Keys and the vlan addresses are fixtures; the rule files, the mark and the UIDs are the guest's.
{ pkgs, wslConfig }:
let
  inherit (pkgs) lib;
  cfg = wslConfig.services.myparcelle-ci-wsl;
  inherit (cfg.egressRules) rules cutRules liftRules;
  fwMark = wslConfig.networking.wireguard.interfaces.fleet.fwMark;
  devAddress = import ../../fleet/machines/dev-01/address.nix;
  prefix = lib.removeSuffix "\n" (
    builtins.readFile ../../vars/per-machine/dev-01/wireguard-network-fleet/prefix/value
  );
  controller = "${prefix}::1";
  guest = (import ../../fleet/wsl-tern-host.nix).address;
  # An internet host the pool may reach: one of the guest's public resolvers, played by the stand-in.
  internet = builtins.head (import ../../fleet/machines/wsl/address.nix).publicResolvers;
  engineUid = 941;
  fetchUid = 942;
  registrarUid = 943;
  poolUsers = [
    "myparcelle-ci-wsl"
    "myparcelle-ci-wsl-fetch"
    "myparcelle-ci-wsl-registrar"
  ];
  # The mark only counts if no pool UID can set it: SO_MARK takes CAP_NET_ADMIN, or CAP_NET_RAW since Linux 5.17, over
  # the guest's network namespace. No unit of a pool user may carry ambient capabilities, and no wrapper may hand out
  # either.
  poolUnitCaps = lib.filterAttrs (
    _: unit:
    builtins.elem (unit.serviceConfig.User or null) poolUsers
    && (unit.serviceConfig.AmbientCapabilities or null) != null
  ) wslConfig.systemd.services;
  netCapWrappers = lib.filterAttrs (
    _: wrapper:
    builtins.match ".*cap_net_(admin|raw).*" (lib.toLower (wrapper.capabilities or "")) != null
  ) wslConfig.security.wrappers;
  # The controller's own cut and lift (`ci-burst off`/`on`, a failed-closed stop), sourced from the controller like
  # checks/fleet/wsl-ci-stop-test.sh does, with the rule files the guest's controller is given.
  controlScript = pkgs.writeShellScript "wsl-ci-wg-outer-controller" ''
    set -euo pipefail
    source ${../../modules/nixos/myparcelle-ci-wsl-hold.sh}
    source <(${lib.getExe pkgs.gnused} -n '/^hold_lock() {/,/^}/p;/^hold_unlock() {/,/^}/p;/^cut_seq() {/,/^}/p;/^cut_locked() {/,/^}/p;/^cut_pool() {/,/^}/p;/^lift_cut() {/,/^}/p' ${../../modules/nixos/myparcelle-ci-wsl-control.sh})
    declare -F hold_lock hold_unlock cut_seq cut_locked cut_pool lift_cut >/dev/null
    runtime=/run/wsl-ci-wg-outer
    hold=$runtime/operator-hold
    WSL_CI_CUT_RULES=${cutRules}
    WSL_CI_LIFT_RULES=${liftRules}
    mkdir -p "$runtime"
    case $1 in
      cut) cut_pool ;;
      lift) lift_cut "$(cut_seq)" absent ;;
    esac
  '';
in
assert lib.assertMsg (fwMark != null) "the guest's fleet tunnel must carry an fwMark";
assert lib.assertMsg (
  poolUnitCaps == { }
) "pool units carry ambient capabilities: ${toString (builtins.attrNames poolUnitCaps)}";
assert lib.assertMsg (
  netCapWrappers == { }
) "wrappers grant network capabilities: ${toString (builtins.attrNames netCapWrappers)}";
pkgs.testers.runNixOSTest {
  name = "wsl-ci-wg-outer";
  requiredFeatures.kvm = false;
  nodes = {
    wsl = _: {
      environment.systemPackages = [
        pkgs.wireguard-tools
        pkgs.nftables
        pkgs.curl
        pkgs.python3
        pkgs.util-linux
      ];
      networking.firewall.enable = false;
    };
    hub = _: {
      environment.systemPackages = [
        pkgs.wireguard-tools
        pkgs.python3
      ];
      networking.firewall.enable = false;
      services.openssh.enable = true;
    };
  };
  testScript =
    { nodes, ... }:
    ''
      import json

      HUB4 = "${nodes.hub.networking.primaryIPAddress}"
      HUB6 = "${nodes.hub.networking.primaryIPv6Address}"

      start_all()
      hub.wait_for_unit("sshd.service")
      wsl.wait_for_unit("multi-user.target")

      # dev-01's public addresses and an internet host live on the stand-in; the guest reaches them over its uplink.
      hub.succeed(
          "ip addr add ${devAddress.ipv4}/32 dev eth1 && ip addr add ${internet}/32 dev eth1 && "
          "ip -6 addr add ${devAddress.ipv6}/128 dev eth1 nodad"
      )
      wsl.succeed(
          f"ip route add ${devAddress.ipv4}/32 via {HUB4} dev eth1 && ip route add ${internet}/32 via {HUB4} dev eth1 && "
          f"ip -6 route add ${devAddress.ipv6}/128 via {HUB6} dev eth1"
      )
      hub.succeed("wg genkey > /tmp/hub.key; wg genkey > /tmp/other.key")
      hub_pub = hub.succeed("wg pubkey < /tmp/hub.key").strip()
      wsl.succeed("wg genkey > /tmp/wsl.key")
      wsl_pub = wsl.succeed("wg pubkey < /tmp/wsl.key").strip()
      hub.succeed(
          "ip link add fleet type wireguard && "
          f"wg set fleet private-key /tmp/hub.key listen-port 51820 peer {wsl_pub} allowed-ips ${guest}/128 && "
          "ip -6 addr add ${controller}/56 dev fleet && ip link set fleet up"
      )
      # The guest's tunnel as the guest declares it: the controller's prefix, dev-01's public endpoint, the real mark.
      wsl.succeed(
          "ip link add fleet type wireguard && "
          f"wg set fleet private-key /tmp/wsl.key fwmark ${fwMark} peer {hub_pub} allowed-ips ${prefix}::/56 "
          "endpoint ${devAddress.ipv4}:51820 persistent-keepalive 25 && "
          "ip -6 addr add ${guest}/56 dev fleet && ip link set fleet up"
      )
      wsl.wait_until_succeeds("ping -6 -c1 -W2 ${controller}")
      hub.succeed("python3 -m http.server 80 --bind 0.0.0.0 >/dev/null 2>&1 &")
      hub.succeed("python3 -m http.server 8000 --bind :: >/dev/null 2>&1 &")
      hub.wait_for_open_port(80)
      hub.wait_for_open_port(8000)

      def as_uid(uid, command):
          return f"setpriv --reuid={uid} --regid={uid} --clear-groups -- {command}"

      def ssh_banner(uid=None):
          # The first bytes of dev-01's SSH greeting over the overlay: a whole round trip, not just a SYN.
          probe = "timeout 10 bash -c 'exec 3<>/dev/tcp/${controller}/22; head -c 4 <&3'"
          command = probe if uid is None else as_uid(uid, probe)
          status, out = wsl.execute(command)
          return status == 0 and out == "SSH-"

      def http(uid, url):
          return wsl.execute(as_uid(uid, f"curl -g -sf --max-time 5 -o /dev/null '{url}'"))[0] == 0

      def denied4():
          data = json.loads(wsl.succeed("nft -j list set inet myparcelle_ci_wsl denied4"))
          elems = [e for e in data["nftables"] if "set" in e][0]["set"].get("elem", [])
          return json.dumps(elems)

      def cut_dropped():
          data = json.loads(wsl.succeed("nft -j list counter inet myparcelle_ci_wsl cut_dropped"))
          return [e for e in data["nftables"] if "counter" in e][0]["counter"]["packets"]

      def load(path, table=False):
          # The egress table names the uplink, as the egress unit loads it; the cut and lift files do not.
          define = "-D uplink=eth1 " if table else ""
          wsl.succeed(f"nft {define}-f {path}")

      # (c) A pool UID cannot set the mark: SO_MARK fails for it, also from a user namespace it creates itself, while
      # root can. The user namespace is the kernel check a rootless engine's own namespaces are subject to (the mark
      # needs the capability over the guest's network namespace, which init's user namespace owns); this check runs
      # no rootless dockerd. A pool UID's datagram to dev-01's WireGuard port is unmarked, hence the pool's: denied
      # while lifted, cut while cut.
      so_mark = (
          "python3 -c 'import socket; s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); "
          "s.setsockopt(socket.SOL_SOCKET, socket.SO_MARK, ${toString (lib.fromHexString fwMark)})'"
      )
      to_wireguard = "python3 -c 'import socket; socket.socket(socket.AF_INET,socket.SOCK_DGRAM).sendto(b\"x\", (\"${devAddress.ipv4}\", 51820))'"

      def check_mark(lifted):
          for uid in (${toString engineUid}, ${toString fetchUid}, ${toString registrarUid}):
              for command in (so_mark, f"unshare --user --map-root-user {so_mark}"):
                  status, out = wsl.execute(as_uid(uid, command) + " 2>&1")
                  assert status != 0 and "PermissionError" in out, (uid, command, out)
          wsl.succeed(so_mark)
          before = cut_dropped()
          wsl.execute(as_uid(${toString engineUid}, to_wireguard))
          if lifted:
              assert "51820" in denied4(), denied4()
              wsl.succeed("nft flush set inet myparcelle_ci_wsl denied4")
          else:
              assert cut_dropped() > before, "the unmarked datagram was not cut"

      def check_pool(lifted):
          # (b) The pool's own reach is what it always was. Lifted: the pool UIDs reach the internet over the uplink
          # and none of dev-01's addresses. Cut: nothing at all. Either way, (a) the registrar's SSH to dev-01 over the
          # tunnel, and the tunnel itself for everybody else.
          for uid in (${toString engineUid}, ${toString fetchUid}, ${toString registrarUid}):
              assert http(uid, "http://${internet}/") == lifted, (uid, "internet")
              assert not http(uid, "http://${devAddress.ipv4}/"), (uid, "dev-01 public IPv4")
              assert not http(uid, "http://[${devAddress.ipv6}]:8000/"), (uid, "dev-01 public IPv6")
              assert not http(uid, "http://[${controller}]:8000/"), (uid, "dev-01 overlay, another port")
          for uid in (${toString engineUid}, ${toString fetchUid}):
              assert not ssh_banner(uid), (uid, "dev-01 SSH")
          assert ssh_banner(${toString registrarUid}), "the registrar's SSH to dev-01 over fleet"
          assert ssh_banner(), "root's SSH to dev-01 over fleet"
          # The tunnel's own datagrams, even those built on a pool UID's packet, are never the pool's.
          assert "51820" not in denied4(), denied4()

      # Lifted, as after `ci-burst on` or during an attestation: the egress table alone.
      load("${rules}", table=True)
      check_pool(lifted=True)
      check_mark(lifted=True)

      # Cut, as after `ci-burst off` or a failed-closed stop: through the controller's own transaction.
      def control(action):
          wsl.succeed(f"${controlScript} {action}")

      def exemptions_on_top(chain):
          lines = [line.strip() for line in wsl.succeed(f"nft list chain inet myparcelle_ci_wsl {chain}").splitlines()]
          rules = [line for line in lines if line and not line.startswith(("table", "chain", "type", "}"))]
          assert rules[0] == f"meta mark 0x{int('${fwMark}', 16):08x} udp dport 51820 accept", (chain, rules)
          assert rules[1] == 'meta skuid ${toString registrarUid} oifname "fleet" ip6 daddr ${controller} tcp dport 22 accept', (chain, rules)

      control("cut")
      exemptions_on_top("cut_out")
      exemptions_on_top("output")
      before = cut_dropped()
      check_pool(lifted=False)
      check_mark(lifted=False)
      assert cut_dropped() > before, "the cut dropped nothing of the pool"

      # Lifted again (`ci-burst on`), and the same proof holds.
      control("lift")
      exemptions_on_top("output")
      check_pool(lifted=True)
      check_mark(lifted=True)

      # Every cut rebuilds `cut_out` from the same transaction: the exemptions are its first rules each time.
      for action in ("cut", "lift", "cut", "lift"):
          control(action)
          exemptions_on_top("output")
          if action == "cut":
              exemptions_on_top("cut_out")
              assert ssh_banner(${toString registrarUid}) and ssh_banner(), action

      # Mutation: without the tunnel's own accept, the registrar's SSH dies in the deny list again, the tunnel's flow
      # takes the pool's mark, and the cut then silences the tunnel for everybody.
      accept = "meta mark ${fwMark} udp dport"
      wsl.succeed(f"grep -vF '{accept}' ${rules} > /tmp/rules.mut && grep -vF '{accept}' ${cutRules} > /tmp/cut.mut")
      load("/tmp/rules.mut", table=True)
      assert not ssh_banner(${toString registrarUid}), "the mutation did not break the registrar"
      assert "51820" in denied4(), denied4()
      load("/tmp/cut.mut")
      assert not ssh_banner(), "the mutation did not let the cut silence the tunnel"

      # Restored: a flow that already carries the pool's mark keeps it (conntrack outlives the rules), so the tunnel
      # comes back on a new source port, as the watchdog's rotation gives it; then everything holds again.
      load("${rules}", table=True)
      control("cut")
      wsl.succeed("wg set fleet listen-port 0")
      wsl.wait_until_succeeds("ping -6 -c1 -W2 ${controller}", timeout=60)
      check_pool(lifted=False)
    '';
}
