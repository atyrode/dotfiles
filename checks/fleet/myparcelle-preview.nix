{ pkgs }:
let
  instance = "1-0123456789abcdef0123456789abcdef";
  address = import ./myparcelle-preview-address/address.nix;
  python = "${pkgs.python3}/bin/python3";
  target = pkgs.writeText "preview-network-target.py" ''
    import selectors
    import socket

    selector = selectors.DefaultSelector()
    for host, port in [("127.0.0.1", 9443), ("::1", 9443), ("${address.ipv4}", 9443), ("${address.ipv4}", 443)]:
        listener = socket.socket(socket.AF_INET6 if ":" in host else socket.AF_INET)
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        listener.bind((host, port))
        listener.listen()
        selector.register(listener, selectors.EVENT_READ)
    while True:
        for selected, _ in selector.select():
            with selected.fileobj.accept()[0] as client:
                client.sendall(b"owner-listener\n")
  '';
  probe = pkgs.writeText "preview-network-probe.py" ''
    import os
    import socket
    import sys

    assert os.getuid() != 0 and os.getuid() != 1000
    assert not os.path.exists("/home/receiver/host-control")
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
    try:
        socket.socket(socket.AF_UNIX)
    except OSError:
        pass
    else:
        raise AssertionError("candidate-created Unix socket admitted")
    if sys.argv[1] == "build":
        assert not os.environ["CREDENTIALS_DIRECTORY"]
        with open("/work/src/built", "w") as artifact:
            artifact.write("from build")
    else:
        assert open("/work/src/built").read() == "from build"
        assert not os.path.exists(os.environ["CREDENTIALS_DIRECTORY"] + "/runtime.env")
        assert os.environ["LISTEN_FDS"] == "1" and os.environ["LISTEN_FDNAMES"] == "preview-ingress"
        with socket.socket(fileno=3).accept()[0] as client:
            client.recv(1024)
            client.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nOK")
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
    services.resolved.enable = true;
    environment.systemPackages = [
      pkgs.curl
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
    machine.fail(f"su - receiver -c 'sudo -n {wrapper} start runtime ../invalid'")
    machine.succeed(f"install -d -m 2770 -o receiver -g myparcelle-preview-work {stage} " + ' '.join(f"{stage}/{path}" for path in ("src", "build-home", "home", "var", "control")))
    machine.succeed("touch /home/receiver/host-control")
    machine.succeed(f"printf '%s\\n' 'exec ${python} ${probe} \"$@\"' > {stage}/control/launcher.sh; chmod 644 {stage}/control/launcher.sh")
    machine.succeed(f"su - receiver -c 'sudo -n {wrapper} start build ${instance}'")
    machine.wait_until_succeeds(f"test -f {stage}/src/built && systemctl is-active myparcelle-preview-build@${instance}.service | grep -Fx inactive")
    machine.succeed(f"su - receiver -c 'sudo -n {wrapper} start runtime ${instance}'")
    machine.succeed(f"su - receiver -c 'curl --fail --max-time 10 --unix-socket {ingress} http://preview/api/v1/health' | grep -Fx OK")
    machine.succeed(f"su - receiver -c 'sudo -n {wrapper} stop ingress ${instance}'")
    machine.succeed(f"test ! -e {ingress}")
  '';
}
