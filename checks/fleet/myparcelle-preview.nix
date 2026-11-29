{ pkgs }:
let
  instance = "1-0123456789abcdef0123456789abcdef";
  address = import ./myparcelle-preview-address/address.nix;
  python = "${pkgs.python3}/bin/python3";
  hidden = builtins.toJSON [
    "/run/user/1000/preview-owner-canary.sock"
    "/run/docker.sock"
    "/run/systemd/preview-owner-canary.sock"
    "/tmp/.X11-unix/preview-owner-canary.sock"
    "/run/preview-owner-canary.sock"
  ];
  target = pkgs.writeText "preview-network-target.py" ''
    import os
    import selectors
    import socket

    selector = selectors.DefaultSelector()
    for host, port in [("127.0.0.1", 9443), ("::1", 9443), ("${address.ipv4}", 9443), ("${address.ipv4}", 443)]:
        listener = socket.socket(socket.AF_INET6 if ":" in host else socket.AF_INET)
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        listener.bind((host, port))
        listener.listen()
        selector.register(listener, selectors.EVENT_READ)
    for path in ["\0preview-owner-canary"] + ${hidden}:
        if not path.startswith("\0"):
            os.makedirs(os.path.dirname(path), exist_ok=True)
        listener = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
        listener.bind(path)
        if not path.startswith("\0"):
            os.chmod(path, 0o777)
        selector.register(listener, selectors.EVENT_READ)
    while True:
        for selected, _ in selector.select():
            if selected.fileobj.type == socket.SOCK_DGRAM:
                selected.fileobj.recv(32)
                continue
            with selected.fileobj.accept()[0] as client:
                client.sendall(b"owner-listener\n")
  '';
  public = pkgs.writeText "preview-routed-fixture.py" ''
    import socket

    with socket.create_server(("198.51.100.2", 9444)) as listener:
        while True:
            client, source = listener.accept()
            with client:
                client.sendall(source[0].encode())
  '';
  ingressClient = pkgs.writeText "preview-ingress-client.py" ''
    import array
    import socket
    import sys

    with open("/dev/null", "rb") as marker, socket.socket(socket.AF_UNIX) as client:
        client.settimeout(10)
        client.connect(sys.argv[1])
        client.sendmsg([b"GET /api/v1/health HTTP/1.1\r\nHost: preview\r\n\r\n"],
                       [(socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array("i", [marker.fileno()]))])
        assert client.makefile("rb").read().endswith(b"\r\n\r\nOK")
  '';
  probe = pkgs.writeText "preview-network-probe.py" ''
    import os
    import socket
    import stat
    import sys

    assert os.getuid() != 0 and os.getuid() != 1000
    assert not os.path.exists("/home/receiver/host-control")
    assert all(stat.S_ISCHR(os.fstat(fd).st_mode) for fd in (0, 1, 2))
    assert not any(os.path.exists(f"/proc/self/fd/{fd}") for fd in range(3, 16))
    for host in ("127.0.0.1", "::1", "${address.ipv4}"):
        try:
            connection = socket.create_connection((host, 9443), timeout=2)
        except OSError:
            pass
        else:
            connection.close()
            raise AssertionError("owner connection admitted")
    with socket.create_connection(("${address.ipv4}", 443), timeout=2) as allowed:
        assert allowed.recv(32) == b"owner-listener\n"
    with socket.create_connection(("198.51.100.2", 9444), timeout=2) as routed:
        assert routed.recv(32) == b"198.51.100.1", "host did not masquerade preview traffic"
    for path in ${hidden}:
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as unrelated:
            try:
                unrelated.connect(path)
            except OSError:
                pass
            else:
                raise AssertionError(f"candidate reached a host pathname socket: {path}")
    left, right = socket.socketpair(socket.AF_UNIX, socket.SOCK_DGRAM)
    with left, right:
        left.send(b"own")
        assert right.recv(16) == b"own"
        for target in ["\0preview-owner-canary"] + ${hidden}:
            try:
                left.sendto(b"outside", target)
            except OSError:
                pass
            else:
                raise AssertionError("socketpair admitted an external Unix datagram")
    if sys.argv[1] == "build":
        assert not os.environ["CREDENTIALS_DIRECTORY"]
        with open("/work/src/built", "w") as artifact:
            artifact.write("from build")
    else:
        assert open("/work/src/built").read() == "from build"
        assert not os.path.exists(os.environ["CREDENTIALS_DIRECTORY"] + "/runtime.env")
        with socket.socket() as ephemeral, socket.socket(socket.AF_UNIX) as private:
            ephemeral.listen()
            private.bind("/socket/app.sock")
            private.listen()
            with open("/work/var/ephemeral-port", "w") as target:
                target.write(str(ephemeral.getsockname()[1]))
            with private.accept()[0] as client:
                data, ancillary, flags, _ = client.recvmsg(1024, 256)
                assert data.startswith(b"GET /api/v1/health ") and not ancillary
                assert not (flags & socket.MSG_CTRUNC)
                client.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nOK")
            # The receiver stops the unit; keep the denied IP listener present.
            import time
            time.sleep(60)
  '';
in
pkgs.testers.runNixOSTest {
  name = "myparcelle-preview-system-boundary";
  requiredFeatures.kvm = false;
  nodes.machine = { ... }: {
    imports = [ ../../modules/nixos/myparcelle-preview.nix ];
    _module.args = {
      host.username = "receiver";
      machineDirectory = ./myparcelle-preview-address;
    };
    users.users.receiver = {
      isNormalUser = true;
      uid = 1000;
    };
    networking.interfaces.lo.ipv4.addresses = [
      {
        address = address.ipv4;
        prefixLength = 32;
      }
    ];
    networking.firewall.allowedTCPPorts = [ 443 ];
    services.resolved.enable = true;
    environment.systemPackages = [
      pkgs.iproute2
      pkgs.nftables
      pkgs.jq
      pkgs.netcat
    ];
    systemd.services.fixture-preview-target = {
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig.ExecStart = "${python} ${target}";
    };
  };
  testScript = ''
    machine.start()
    stage = "/var/lib/myparcelle-preview/${instance}"
    wrapper = "/run/current-system/sw/bin/myparcelle-preview-unit"
    ingress = "/run/myparcelle-preview-ingress/${instance}.sock"
    machine.wait_for_unit("fixture-preview-target.service")
    for host in ("127.0.0.1", "::1", "${address.ipv4}"):
        machine.wait_until_succeeds(f"nc -w 2 {host} 9443 | grep -x owner-listener")
    for path in ${hidden}:
        machine.succeed(f"test -S {path}")
    machine.succeed("ip netns add preview-public; ip link add vm-public type veth peer name remote netns preview-public; ip addr add 198.51.100.1/30 dev vm-public; ip link set vm-public up; ip -n preview-public addr add 198.51.100.2/30 dev remote; ip -n preview-public link set remote up")
    machine.succeed("systemd-run --unit=preview-public -- ip netns exec preview-public ${python} ${public}")
    machine.wait_until_succeeds("nc -w 2 198.51.100.2 9444 | grep -Fx 198.51.100.1")
    machine.fail(f"su - receiver -c 'sudo -n {wrapper} start runtime ../invalid'")
    machine.succeed(f"install -d -m 2770 -o receiver -g myparcelle-preview-work {stage} " + ' '.join(f"{stage}/{path}" for path in ("src", "build-home", "home", "var", "control")))
    machine.succeed("touch /home/receiver/host-control")
    machine.succeed(f"printf '%s\\n' 'exec ${python} ${probe} \"$@\"' > {stage}/control/launcher.sh; chmod 644 {stage}/control/launcher.sh")
    machine.succeed(f"su - receiver -c 'sudo -n {wrapper} start build ${instance}'")
    machine.wait_until_succeeds(f"test -f {stage}/src/built && systemctl is-active myparcelle-preview-build@${instance}.service | grep -Fx inactive")
    machine.succeed(f"su - receiver -c 'sudo -n {wrapper} start runtime ${instance}'")
    machine.wait_until_succeeds(f"test -s {stage}/var/ephemeral-port")
    counter = "nft -j list chain ip myparcelle_preview output | jq '[.nftables[].rule?.expr[]? | .counter?.packets // empty] | add'"
    before = int(machine.succeed(counter))
    machine.fail(f"nc -w 2 10.254.253.2 $(cat {stage}/var/ephemeral-port) </dev/null")
    assert int(machine.succeed(counter)) > before
    machine.succeed(f"su - receiver -c 'sudo -n {wrapper} start ingress ${instance}'")
    machine.succeed(f"su - receiver -c '${python} ${ingressClient} {ingress}'")
    machine.succeed(f"su - receiver -c 'sudo -n {wrapper} stop ingress ${instance}'")
    machine.succeed(f"su - receiver -c 'sudo -n {wrapper} stop runtime ${instance}'")
    machine.succeed(f"test ! -e {ingress}")
    machine.succeed("systemctl stop myparcelle-preview-fence.service; test $(sysctl -n net.ipv4.ip_forward) = 0; test ! -e /run/netns/myparcelle-preview")
    machine.fail("ip link show dev mpreview-host")
    machine.fail("nft list table ip myparcelle_preview")
  '';
}
