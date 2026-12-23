# The switch for SSH on the private network only (modules/nixos/ssh-private.nix),
# with a real sshd, a real WireGuard `fleet` link and the deployed units. The
# laptop knocks from its own addresses, from the overlay and, holding a CI host's
# address, as that host. Every key is a fixture.
{ pkgs }:
let
  sshKeys = import "${pkgs.path}/nixos/tests/ssh-keys.nix" pkgs;
  ci = import (
    ../../fleet/machines + "/${builtins.head (import ../../fleet/ci-hosts.nix)}/address.nix"
  );
  prefix = "fd42:22:0:100";
  server = "${prefix}::1";
  laptop = "${prefix}:26b4:7209:413e:5776";
  port = 51820;

  # Prints "greets" when an sshd answers DEST from SOURCE, "silent" otherwise.
  knock = pkgs.writeText "ssh-private-knock.py" ''
    import socket, sys
    dest, source = sys.argv[1:3]
    try:
        with socket.create_connection((dest, 22), 6, None if source == "-" else (source, 0)) as s:
            s.settimeout(120)
            print("greets" if s.recv(16).startswith(b"SSH-") else "no greeting")
    except socket.timeout:
        print("silent")
  '';

  common = address: {
    networking.wireguard.interfaces.fleet = {
      ips = [ "${address}/56" ];
      listenPort = port;
      privateKeyFile = "/var/lib/fleet-fixture.key";
      generatePrivateKeyFile = true;
    };
    networking.firewall.allowedUDPPorts = [ port ];
    environment.etc."fixture-key" = {
      source = sshKeys.snakeOilEd25519PrivateKey;
      mode = "0400";
    };
    environment.systemPackages = [
      pkgs.python3
      pkgs.wireguard-tools
    ];
  };
in
pkgs.testers.runNixOSTest {
  name = "ssh-private";
  requiredFeatures.kvm = false;
  nodes = {
    server = {
      imports = [
        (common server)
        ../../modules/nixos/ssh-private.nix
      ];
      _module.args.host = {
        username = "alex";
        privateSsh = true;
      };
      # As on dev-01: the firewall itself keeps port 22 open everywhere.
      networking.firewall = {
        backend = "iptables";
        allowedTCPPorts = [ 22 ];
      };
      services.openssh = {
        enable = true;
        settings.PasswordAuthentication = false;
        # The knocks below are not attacks.
        settings.PerSourcePenalties = "no";
      };
      users.users.alex = {
        isNormalUser = true;
        openssh.authorizedKeys.keys = [ sshKeys.snakeOilEd25519PublicKey ];
      };
    };
    laptop = common laptop;
  };
  testScript =
    { nodes, ... }:
    ''
      PUBLIC4 = "${nodes.server.networking.primaryIPAddress}"
      PUBLIC6 = "${nodes.server.networking.primaryIPv6Address}"
      PRIVATE = "${server}"
      CI4, CI6 = "${ci.ipv4}", "${ci.ipv6}"
      SSH = "timeout 300 ssh -F /dev/null -i /etc/fixture-key -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"


      def link():
          """The overlay's peers and the CI host's routes, which are runtime state."""
          server.wait_for_unit("wireguard-fleet.service")
          server.wait_for_unit("sshd.service")
          keys = {m.name: m.succeed("wg show fleet public-key").strip() for m in (server, laptop)}
          server.succeed(
              f"wg set fleet peer {keys['laptop']} allowed-ips ${laptop}/128",
              f"ip route replace {CI4}/32 dev eth1",
              f"ip -6 route replace {CI6}/128 dev eth1",
          )
          laptop.succeed(f"wg set fleet peer {keys['server']} allowed-ips {PRIVATE}/128 endpoint {PUBLIC4}:${toString port} persistent-keepalive 1")
          laptop.wait_until_succeeds(f"ping -6 -c1 -W2 {PRIVATE}")


      def doors(public):
          """Who is greeted. Only the public answer ever changes."""
          for name, machine, dest, source, wanted in (
              ("public IPv4", laptop, PUBLIC4, "-", public),
              ("public IPv6", laptop, PUBLIC6, "-", public),
              ("private network", laptop, PRIVATE, "-", "greets"),
              ("CI host IPv4", laptop, PUBLIC4, CI4, "greets"),
              ("CI host IPv6", laptop, PUBLIC6, CI6, "greets"),
              ("the machine itself", server, PUBLIC4, "-", "greets"),
          ):
              got = machine.succeed(f"python3 ${knock} {dest} {source}").strip()
              assert got == wanted, f"{name}: wanted {wanted}, got {got}"


      def switch(name, says):
          since = server.succeed("date +%s").strip()
          server.succeed(f"systemctl start ssh-private-{name}")
          heard(name, since, says)


      def refused(says):
          since = server.succeed("date +%s").strip()
          server.fail("systemctl start ssh-private-keep")
          heard("keep", since, says)
          server.succeed("test ! -e /var/lib/ssh-private/keep")


      def heard(name, since, says):
          journal = server.succeed(f"journalctl --sync; journalctl -u ssh-private-{name} -o cat --since @{since}")
          assert says in journal, journal


      server.start()
      laptop.start()
      laptop.wait_for_unit("wireguard-fleet.service")
      laptop.succeed(f"ip addr add {CI4}/32 dev eth1", f"ip -6 addr add {CI6}/128 dev eth1 nodad")
      link()

      with subtest("installed, SSH is open"):
          doors("greets")
          refused("no trial is running")
          server.succeed("systemctl cat ssh-private-reopen.timer | grep -x 'OnActiveSec=10min'")

      with subtest("a trial closes the public side alone"):
          laptop.succeed(f"{SSH} -f alex@{PUBLIC4} 'while sleep 1; do date +%s >/tmp/alive; done' >/tmp/session 2>&1 || {{ cat /tmp/session; false; }}")
          server.wait_for_file("/tmp/alive")
          switch("try", "SSH is private for 10 minutes")
          server.succeed("systemctl is-active ssh-private-reopen.timer")
          doors("silent")
          server.succeed("rm /tmp/alive")
          server.wait_for_file("/tmp/alive")

      with subtest("only a login over the private network confirms"):
          laptop.succeed(f"{SSH} -b {CI4} alex@{PUBLIC4} true")
          server.succeed(f"{SSH} alex@{PRIVATE} true")
          refused("no login of alex over the private network")
          server.succeed("systemctl is-active ssh-private-reopen.timer")
          doors("silent")

      with subtest("unconfirmed, SSH reopens by itself"):
          drop_in = "/run/systemd/system/ssh-private-reopen.timer.d"
          server.succeed(
              f"mkdir -p {drop_in}",
              f"printf '[Timer]\\nOnActiveSec=\\nOnActiveSec=20s\\n' >{drop_in}/short.conf",
              "systemctl daemon-reload",
          )
          switch("try", "then open again")
          server.wait_until_succeeds("test ! -e /run/ssh-private.trial")
          server.wait_until_fails("systemctl is-active ssh-private-reopen.service ssh-private.service")
          doors("greets")
          refused("no trial is running")
          server.succeed(f"rm -r {drop_in}", "systemctl daemon-reload")

      with subtest("a reboot ends a trial"):
          switch("try", "then open again")
          server.shutdown()
          server.start()
          link()
          doors("greets")

      with subtest("confirmed, it stays through a late timer and a reboot"):
          switch("try", "then open again")
          laptop.succeed(f"{SSH} alex@{PRIVATE} true")
          switch("keep", "SSH is private for good")
          server.fail("systemctl is-active ssh-private-reopen.timer")
          server.succeed("systemctl start ssh-private-reopen.service")
          doors("silent")
          server.shutdown()
          server.start()
          link()
          doors("silent")

      with subtest("opening is one command"):
          switch("open", "SSH is open")
          doors("greets")
          server.succeed("test ! -e /var/lib/ssh-private/keep")
    '';
}
