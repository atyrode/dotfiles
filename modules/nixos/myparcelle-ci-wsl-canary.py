"""Synthetic HTTP and UDP echo listeners; run on controlled verification peers."""

import ipaddress
import json
import os
import selectors
import socket
import sys


def listen(arguments):
    counts = {}
    with selectors.DefaultSelector() as events:
        for argument in arguments:
            name, endpoint = argument.split("=", 1)
            address, port = endpoint.rsplit(":", 1)
            address = ipaddress.ip_address(address.strip("[]"))
            counts[name] = {"tcp": 0, "udp": 0, "event": ""}
            family = socket.AF_INET if address.version == 4 else socket.AF_INET6
            for transport in (socket.SOCK_STREAM, socket.SOCK_DGRAM):
                listener = socket.socket(family, transport)
                if family == socket.AF_INET6:
                    listener.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
                if transport == socket.SOCK_STREAM:
                    # The previous run's probe connections linger in TIME_WAIT
                    # for a minute; without this an attestation re-run within
                    # that minute cannot bind. It never shares a live listener.
                    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                listener.bind((str(address), int(port)))
                if transport == socket.SOCK_STREAM:
                    listener.listen(8)
                events.register(listener, selectors.EVENT_READ, (transport, name))
        print("READY: synthetic TCP and UDP canaries", flush=True)
        while True:
            for key, _ in events.select():
                listener = key.fileobj
                transport, name = key.data
                if transport == socket.SOCK_DGRAM:
                    request, peer = listener.recvfrom(64)
                    if request == name.encode("ascii") + b"\n":
                        counts[name]["udp"] += 1
                        counts[name]["event"] = f"{name} UDP from {peer[0]}:{peer[1]}"
                        print(counts[name]["event"], flush=True)
                        listener.sendto(request, peer)
                else:
                    peer, source = listener.accept()
                    with peer:
                        peer.settimeout(1)
                        try:
                            request = peer.recv(1024)
                        except OSError:
                            request = b""
                        status_query = request.startswith(b"GET /counts ")
                        if not status_query:
                            counts[name]["tcp"] += 1
                            counts[name]["event"] = f"{name} TCP from {source[0]}:{source[1]}"
                            print(counts[name]["event"], flush=True)
                        if request.startswith(b"GET "):
                            body = (
                                json.dumps({"name": name, **counts[name]}).encode("ascii")
                                if status_query
                                else name.encode("ascii")
                            )
                            try:
                                peer.sendall(b"HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n" + body)
                            except OSError:
                                pass



def windows_disk():
    state = json.load(sys.stdin)
    permitted = [
        ipaddress.ip_network(prefix)
        for prefix in json.loads(os.environ["WSL_CI_WINDOWS_ONLINK_IPV4"])
    ]
    if not state["onLink"]:
        sys.exit("could not inspect Windows connected IPv4 networks")
    for prefix in state["onLink"]:
        if not any(ipaddress.ip_network(prefix).subnet_of(blocked) for blocked in permitted):
            sys.exit("Windows has a directly connected public IPv4 route; WSL CI refused")
    if not all(isinstance(state[key], int) and state[key] >= 0 for key in ("available", "vhdxBytes")):
        sys.exit("could not inspect Windows VHD length or backing-drive free space")
    print(state["available"] // 1024, state["vhdxBytes"])


if __name__ == "__main__":
    if sys.argv[1:] == ["--windows-disk"]:
        windows_disk()
        sys.exit(0)
    if sys.argv[1:2] == ["--check-ip"]:
        address = ipaddress.ip_address(sys.argv[2])
        if address.version != int(sys.argv[3]) or address.is_unspecified or address.is_multicast:
            sys.exit("bad canary address")
        print(address.compressed)
        sys.exit(0)
    if len(sys.argv) < 2:
        sys.exit("usage: python3 myparcelle-ci-wsl-canary.py NAME=IP:PORT ...")
    listen(sys.argv[1:])
