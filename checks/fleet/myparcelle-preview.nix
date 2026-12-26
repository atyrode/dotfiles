{ pkgs }:
let
  instance = "1-0123456789abcdef0123456789abcdef";
  address = import ./myparcelle-preview-address/address.nix;
  python = "${pkgs.python3}/bin/python3";
  hidden = builtins.toJSON [
    "/run/user/1001/preview-owner-canary.sock"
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

    with socket.create_server(("${address.publicPeer}", 9444)) as listener:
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
    import errno
    import os
    import signal
    import socket
    import stat
    import sys

    assert os.getuid() != 0 and os.getuid() != 1001
    assert not os.path.exists("/home/receiver/host-control")
    # systemd 262 binds the journal sockets under /run/systemd unless told not to.
    assert not any(os.path.exists(path) for path in ("/run/systemd", "/run/user", "/run/docker.sock", "/tmp/.X11-unix"))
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
    with socket.create_connection(("${address.publicPeer}", 9444), timeout=2) as routed:
        assert routed.recv(32) == b"${address.publicGateway}", "host did not masquerade preview traffic"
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
    assert "CREDENTIALS_DIRECTORY" not in os.environ
    assert not os.path.exists("/control/runtime.env")
    # Denied system calls fail with EPERM rather than killing the caller. Unfiltered,
    # fanotify_init(FAN_REPORT_FID) would succeed and io_uring_setup would be EFAULT.
    # Imported here: libffi keeps a descriptor open, which the check above refuses.
    import ctypes
    libc = ctypes.CDLL(None, use_errno=True)
    for number, arguments in ((300, (0x200, 0)), (425, (1, None))):
        assert libc.syscall(number, *arguments) == -1, f"system call {number} admitted"
        assert ctypes.get_errno() == errno.EPERM, f"system call {number}: {ctypes.get_errno()}"
    if sys.argv[1] == "build":
        with open("/work/src/built", "w") as artifact:
            artifact.write("from build")
        os.chmod("/work/src/built", 0o644)
        with socket.socket() as listener:
            try:
                listener.listen()
            except PermissionError:
                pass
            else:
                raise AssertionError("a build may listen")
    else:
        assert open("/work/src/built").read() == "from build"
        os.mkdir("/work/var/nontraversable", 0o700)
        with open("/work/var/nontraversable/item", "w") as item:
            item.write("candidate-owned")
        os.chmod("/work/var/nontraversable", 0)
        os.symlink("/home/receiver/host-control", "/work/var/owner-link")
        with socket.socket() as ephemeral, socket.socket(socket.AF_UNIX) as private:
            signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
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
      machineDirectory = ./myparcelle-preview-address;
    };
    atyrode.myparcellePreview.owner = "receiver";
    # Not uid 1000: the real owner is an unprivileged account that is not the
    # operator, so nothing may assume the first normal user.
    users.users.receiver = {
      isNormalUser = true;
      uid = 1001;
    };
    networking.firewall.allowedTCPPorts = [ 443 ];
    services.resolved.enable = true;
    environment.systemPackages = [
      pkgs.iproute2
      pkgs.nftables
      pkgs.jq
      pkgs.netcat
    ];
    systemd.services.fixture-preview-target = {
      serviceConfig.ExecStart = "${python} ${target}";
    };
  };
  testScript = ''
    machine.start()
    stage = "/var/lib/myparcelle-preview/${instance}"
    wrapper = "/run/current-system/sw/bin/myparcelle-preview-unit"
    ingress = "/run/myparcelle-preview-ingress/${instance}.sock"
    machine.succeed("ip -4 addr add ${address.ipv4}/32 dev lo; systemctl start fixture-preview-target.service")
    machine.wait_for_unit("fixture-preview-target.service")
    for host in ("127.0.0.1", "::1", "${address.ipv4}"):
        machine.wait_until_succeeds(f"nc -w 2 {host} 9443 | grep -x owner-listener")
    for path in ${hidden}:
        machine.succeed(f"test -S {path}")
    machine.succeed("ip netns add preview-public; ip link add vm-public type veth peer name remote netns preview-public; ip addr add ${address.publicGateway}/30 dev vm-public; ip link set vm-public up; ip -n preview-public addr add ${address.publicPeer}/30 dev remote; ip -n preview-public link set remote up")
    machine.succeed("systemd-run --unit=preview-public -- ip netns exec preview-public ${python} ${public}")
    machine.wait_until_succeeds("nc -w 2 ${address.publicPeer} 9444 | grep -Fx ${address.publicGateway}")
    machine.fail(f"su - receiver -c 'sudo -n {wrapper} start runtime ../invalid'")
    machine.fail(f"su - receiver -c 'sudo -n {wrapper} retire stage ../invalid'")
    machine.succeed(f"su - receiver -c 'sudo -n {wrapper} prepare stage ${instance}'")
    machine.fail(f"su - receiver -c 'sudo -n {wrapper} prepare stage ${instance}'")
    # The receiver's account cannot plant a symlink where root will mkdir/chown
    # a stage or where systemd will chown an ingress socket.
    planted = "2-0123456789abcdef0123456789abcdef"
    machine.fail(f"su - receiver -c 'ln -s /home/receiver/host-control /var/lib/myparcelle-preview/{planted}'")
    machine.fail(f"su - receiver -c 'mv {stage} /var/lib/myparcelle-preview/{planted}'")
    machine.fail(f"su - receiver -c 'ln -s /home/receiver/host-control /run/myparcelle-preview-ingress/{planted}.sock'")
    machine.succeed("test $(stat -c %u /var/lib/myparcelle-preview /run/myparcelle-preview-ingress | sort -u) = 0")
    machine.succeed("touch /home/receiver/host-control")
    machine.succeed(f"printf '%s\\n' 'exec ${python} ${probe} \"$@\"' | su - receiver -c 'umask 027; cat > {stage}/control/launcher.sh'")
    machine.succeed(f"su - receiver -c 'sudo -n {wrapper} start build ${instance}'")
    machine.wait_until_succeeds(f"test -f {stage}/src/built && test \"$(systemctl show -p ActiveState --value myparcelle-preview-build@${instance}.service)\" = inactive", timeout=60)
    machine.succeed(f"su - receiver -c 'cat {stage}/src/built' | grep -Fx 'from build'")
    machine.succeed(f"su - receiver -c 'sudo -n {wrapper} start runtime ${instance}'")
    machine.wait_until_succeeds(f"test -s {stage}/var/ephemeral-port", timeout=60)
    machine.fail(f"su - receiver -c 'sudo -n {wrapper} retire stage ${instance}'")
    counter = "nft -j list chain ip myparcelle_preview output | jq '[.nftables[].rule?.expr[]? | .counter?.packets // empty] | add'"
    before = int(machine.succeed(counter))
    machine.fail(f"nc -w 2 ${address.previewIPv4.guest} $(cat {stage}/var/ephemeral-port) </dev/null")
    assert int(machine.succeed(counter)) > before
    machine.succeed(f"su - receiver -c 'sudo -n {wrapper} start ingress ${instance}'")
    machine.succeed(f"su - receiver -c '${python} ${ingressClient} {ingress}'")
    # Verify the proxy relay runs unprivileged with zero capabilities (no root / CAP_DAC_OVERRIDE).
    proxy_unit = "myparcelle-preview-proxy@${instance}.service"
    proxy_pid = machine.succeed(f"systemctl show -p MainPID --value {proxy_unit}").strip()
    assert proxy_pid.isdigit() and int(proxy_pid) > 0, proxy_pid
    machine.succeed(f"test \"$(awk '/^Uid:/ {{print $2}}' /proc/{proxy_pid}/status)\" != 0")
    machine.succeed(f"test \"$(awk '/^CapEff:/ {{print $2}}' /proc/{proxy_pid}/status)\" = 0000000000000000")
    machine.succeed(f"test \"$(awk '/^CapBnd:/ {{print $2}}' /proc/{proxy_pid}/status)\" = 0000000000000000")
    machine.succeed(f"su - receiver -c 'sudo -n {wrapper} stop ingress ${instance}'")
    machine.succeed(f"su - receiver -c 'sudo -n {wrapper} stop runtime ${instance}'")
    machine.succeed(f"su - receiver -c 'sudo -n {wrapper} start ingress ${instance}'")
    # Connecting while /backend/app.sock is absent triggers systemd-socket-proxyd's
    # error logger; with SYSTEMD_LOG_TARGET=console and BindLogSockets=false it must
    # log over stderr instead of hitting SIGSYS in write_to_journal -> sendmsg.
    machine.succeed(f"su - receiver -c '${python} -c \"import socket, sys; s = socket.socket(socket.AF_UNIX); s.settimeout(5); s.connect(sys.argv[1]); s.sendall(b\\\"GET / HTTP/1.1\\\\r\\\\nHost: preview\\\\r\\\\n\\\\r\\\\n\\\"); s.recv(16)\" {ingress}' || true")
    machine.wait_until_succeeds("journalctl -u myparcelle-preview-proxy@${instance}.service --no-pager | grep -q 'Failed to connect to remote host'", timeout=15)
    machine.succeed("test \"$(systemctl show -p Result --value myparcelle-preview-proxy@${instance}.service)\" != core-dump")
    machine.succeed("test \"$(systemctl show -p ExecMainStatus --value myparcelle-preview-proxy@${instance}.service)\" != 31")
    machine.fail(f"su - receiver -c 'sudo -n {wrapper} retire stage ${instance}'")
    machine.succeed(f"su - receiver -c 'sudo -n {wrapper} stop ingress ${instance}'")
    machine.succeed(f"su - receiver -c 'sudo -n {wrapper} stop runtime ${instance}'")
    machine.fail(f"su - receiver -c 'ls {stage}/var/nontraversable'")
    machine.succeed(f"su - receiver -c 'sudo -n {wrapper} retire stage ${instance}'")
    machine.succeed(f"test ! -e {stage}; test -f /home/receiver/host-control")
    machine.succeed(f"ln -s /home/receiver/host-control {stage}")
    machine.fail(f"su - receiver -c 'sudo -n {wrapper} prepare stage ${instance}'")
    machine.fail(f"su - receiver -c 'sudo -n {wrapper} retire stage ${instance}'")
    machine.succeed(f"test -L {stage}; test -f /home/receiver/host-control; unlink {stage}")
    machine.succeed(f"mkdir {stage}; mount --bind /home/receiver {stage}")
    machine.fail(f"su - receiver -c 'sudo -n {wrapper} retire stage ${instance}'")
    machine.succeed(f"test -f /home/receiver/host-control; umount {stage}; rmdir {stage}")
    machine.succeed(f"mkdir -p {stage}/nested; mount --bind /home/receiver {stage}/nested")
    machine.fail(f"su - receiver -c 'sudo -n {wrapper} retire stage ${instance}'")
    machine.succeed(f"test -f /home/receiver/host-control; umount {stage}/nested; rmdir {stage}/nested {stage}")
    machine.succeed(f"test ! -e {ingress}")
    # A candidate that exits non-zero leaves a "failed" unit: retire must clear
    # exactly that unit and the stage, while invalid names stay refused.
    failed = "2-fedcba9876543210fedcba9876543210"
    failed_stage = f"/var/lib/myparcelle-preview/{failed}"
    failed_unit = f"myparcelle-preview-build@{failed}.service"
    machine.succeed(f"su - receiver -c 'sudo -n {wrapper} prepare stage {failed}'")
    machine.succeed(f"printf '%s\\n' 'exit 1' | su - receiver -c 'umask 027; cat > {failed_stage}/control/launcher.sh'")
    machine.succeed(f"su - receiver -c 'sudo -n {wrapper} start build {failed}'")
    machine.wait_until_succeeds(f"test \"$(systemctl show -p ActiveState --value {failed_unit})\" = failed", timeout=60)
    for invalid in ("../invalid", "2-FEDCBA9876543210FEDCBA9876543210", "2-fedcba9876543210fedcba987654321", "02-fedcba9876543210fedcba9876543210"):
        machine.fail(f"su - receiver -c 'sudo -n {wrapper} retire stage {invalid}'")
    machine.succeed(f"test -d {failed_stage}; systemctl is-failed {failed_unit}")
    machine.succeed(f"su - receiver -c 'sudo -n {wrapper} retire stage {failed}'")
    machine.succeed(f"test ! -e {failed_stage}")
    machine.fail(f"systemctl is-failed {failed_unit}")
    machine.succeed(f"test \"$(systemctl show -p ActiveState --value {failed_unit})\" = inactive")
    machine.succeed(f"su - receiver -c 'sudo -n {wrapper} retire stage {failed}'")
    # Confirm the preview forward chain uses policy accept so unrelated forwarding is unaffected.
    machine.succeed("nft -j list chain ip myparcelle_preview forward | jq -e '.nftables[] | select(.chain?) | .chain.policy == \"accept\"'")
    # Stopping the fence removes the veth and namespace while keeping the declarative table and sysctl intact.
    machine.succeed("systemctl stop myparcelle-preview-fence.service; test $(sysctl -n net.ipv4.ip_forward) = 1; test ! -e /run/netns/myparcelle-preview")
    machine.fail("ip link show dev mpreview-host")
    machine.succeed("nft list table ip myparcelle_preview")
  '';
}
