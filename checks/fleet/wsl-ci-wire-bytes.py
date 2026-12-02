"""Bytes on the wire per destination, from a tcpdump capture of a CI slot's uplink.

TEST-ONLY. Reads a classic pcap (Ethernet, Linux cooked v1/v2 or raw IP),
counts IPv4 bytes per remote address in both directions, and names each remote
by the TLS server name of its first ClientHello, else by the DNS answer that
resolved it, else by the address. Local-to-local traffic (RFC 1918, loopback,
link-local) is not a download and is ignored.

  wsl-ci-wire-bytes.py CAPTURE.pcap [--json OUT] [--budget BYTES]

--budget: exit 1 when the total received from remote hosts exceeds BYTES.
"""

import collections
import ipaddress
import json
import struct
import sys

PRIVATE = [ipaddress.ip_network(n) for n in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "127.0.0.0/8", "169.254.0.0/16", "100.64.0.0/10")]

# First match wins: server-name suffix -> destination class.
CLASSES = (
    ("docker.io", ("registry-1.docker.io", "auth.docker.io", "production.cloudflare.docker.com", "docker-images-prod", "index.docker.io")),
    ("mirror.gcr.io", ("mirror.gcr.io", "gcr.io", "storage.googleapis.com", "googleapis.com")),
    ("ghcr.io", ("ghcr.io", "pkg-containers.githubusercontent.com")),
    ("quay.io", ("quay.io",)),
    ("npm registry", ("registry.npmjs.org", "registry.yarnpkg.com", "npmjs.org")),
    ("git (github.com)", ("github.com", "codeload.github.com")),
    ("github other", ("githubusercontent.com", "githubassets.com", "actions.githubusercontent.com", "blob.core.windows.net")),
    ("bun.sh / releases", ("bun.sh",)),
    ("apt / debian", ("deb.debian.org", "debian.org", "ubuntu.com", "cdn-fastly.deb.debian.org")),
    ("maven", ("maven.org", "repo1.maven.org", "repo.maven.apache.org")),
)


def private(address):
    value = ipaddress.ip_address(address)
    return any(value in network for network in PRIVATE)


def classify(name):
    for label, suffixes in CLASSES:
        if any(name == s or name.endswith("." + s) or name.endswith(s) or s in name for s in suffixes):
            return label
    return "other"


def sni(payload):
    """Server name of a TLS ClientHello, or None."""
    try:
        if len(payload) < 48 or payload[0] != 0x16 or payload[5] != 0x01:
            return None
        pos = 43
        pos += 1 + payload[pos]
        pos += 2 + struct.unpack_from(">H", payload, pos)[0]
        pos += 1 + payload[pos]
        end = pos + 2 + struct.unpack_from(">H", payload, pos)[0]
        pos += 2
        while pos + 4 <= end:
            kind, length = struct.unpack_from(">HH", payload, pos)
            pos += 4
            if kind == 0:
                name_length = struct.unpack_from(">H", payload, pos + 3)[0]
                return payload[pos + 5 : pos + 5 + name_length].decode("ascii", "replace")
            pos += length
    except (IndexError, struct.error):
        return None
    return None


def dns_answers(payload):
    """(name, [IPv4]) from a DNS response, best effort."""
    try:
        ident, flags, qd, an = struct.unpack_from(">HHHH", payload, 0)
        if not flags & 0x8000:
            return None

        def name_at(pos):
            labels, jumped, end = [], False, None
            for _ in range(64):
                length = payload[pos]
                if length & 0xC0 == 0xC0:
                    if not jumped:
                        end = pos + 2
                    pos = ((length & 0x3F) << 8) | payload[pos + 1]
                    jumped = True
                elif length == 0:
                    return ".".join(labels), (end if jumped else pos + 1)
                else:
                    labels.append(payload[pos + 1 : pos + 1 + length].decode("ascii", "replace"))
                    pos += 1 + length
            raise ValueError

        pos = 12
        qname = None
        for _ in range(qd):
            qname, pos = name_at(pos)
            pos += 4
        addresses = []
        for _ in range(an):
            _, pos = name_at(pos)
            kind, _, _, length = struct.unpack_from(">HHIH", payload, pos)
            pos += 10
            if kind == 1 and length == 4:
                addresses.append(".".join(map(str, payload[pos : pos + 4])))
            pos += length
        return qname, addresses
    except (IndexError, struct.error, ValueError):
        return None


def packets(path):
    with open(path, "rb") as f:
        header = f.read(24)
        magic = header[:4]
        if magic in (b"\xd4\xc3\xb2\xa1", b"\x4d\x3c\xb2\xa1"):
            endian = "<"
        elif magic in (b"\xa1\xb2\xc3\xd4", b"\xa1\xb2\x3c\x4d"):
            endian = ">"
        else:
            raise SystemExit("not a classic pcap file (capture with tcpdump -w, not pcapng)")
        link = struct.unpack(endian + "I", header[20:24])[0]
        while True:
            record = f.read(16)
            if len(record) < 16:
                return
            _, _, captured, _ = struct.unpack(endian + "IIII", record)
            data = f.read(captured)
            offset = {1: 14, 113: 16, 276: 20, 101: 0, 12: 0}.get(link)
            if offset is None:
                raise SystemExit(f"unsupported link type {link}")
            if link == 1:
                ethertype = struct.unpack_from(">H", data, 12)[0]
                if ethertype == 0x8100:
                    offset, ethertype = 18, struct.unpack_from(">H", data, 16)[0]
                if ethertype != 0x0800:
                    continue
            ip = data[offset:]
            if len(ip) < 20 or ip[0] >> 4 != 4:
                continue
            yield ip


def analyse(path):
    names, dns_names = {}, {}
    received = collections.Counter()
    sent = collections.Counter()
    for ip in packets(path):
        header = (ip[0] & 15) * 4
        total = struct.unpack_from(">H", ip, 2)[0]
        proto = ip[9]
        source = ".".join(map(str, ip[12:16]))
        destination = ".".join(map(str, ip[16:20]))
        source_private, destination_private = private(source), private(destination)
        if source_private and destination_private:
            continue
        if destination_private:
            received[source] += total
        else:
            sent[destination] += total
        payload = ip[header:total]
        if proto == 6 and len(payload) > 20:
            data = payload[(payload[12] >> 4) * 4 :]
            if not destination_private and struct.unpack_from(">H", payload, 2)[0] == 443:
                name = sni(data)
                if name:
                    names.setdefault(destination, name)
        elif proto == 17 and len(payload) > 8 and struct.unpack_from(">H", payload, 0)[0] == 53:
            answer = dns_answers(payload[8:])
            if answer and answer[0]:
                for address in answer[1]:
                    dns_names.setdefault(address, answer[0])
    rows = collections.defaultdict(lambda: [0, 0])
    for table, column in ((received, 0), (sent, 1)):
        for address, count in table.items():
            name = names.get(address) or dns_names.get(address) or address
            rows[name][column] += count
    return rows


def main(argv):
    if not argv or argv[0].startswith("-"):
        raise SystemExit(__doc__)
    path, json_out, budget = argv[0], None, None
    rest = iter(argv[1:])
    for flag in rest:
        if flag == "--json":
            json_out = next(rest)
        elif flag == "--budget":
            budget = int(next(rest))
        else:
            raise SystemExit(__doc__)
    rows = analyse(path)
    classes = collections.defaultdict(lambda: [0, 0])
    for name, (down, up) in rows.items():
        label = classify(name)
        classes[label][0] += down
        classes[label][1] += up
    total_down = sum(row[0] for row in rows.values())
    total_up = sum(row[1] for row in rows.values())
    print(f"{'destination class':<22}{'received':>14}{'sent':>14}")
    for label, (down, up) in sorted(classes.items(), key=lambda item: -item[1][0]):
        print(f"{label:<22}{down:>14,}{up:>14,}")
    print(f"{'TOTAL':<22}{total_down:>14,}{total_up:>14,}")
    print()
    print(f"{'server name':<56}{'received':>14}{'sent':>12}")
    for name, (down, up) in sorted(rows.items(), key=lambda item: -item[1][0])[:25]:
        print(f"{name:<56}{down:>14,}{up:>12,}")
    if json_out:
        with open(json_out, "w") as f:
            json.dump(
                {
                    "total_received": total_down,
                    "total_sent": total_up,
                    "classes": {k: {"received": v[0], "sent": v[1]} for k, v in classes.items()},
                    "names": {k: {"received": v[0], "sent": v[1]} for k, v in rows.items()},
                },
                f,
                indent=1,
            )
    if budget is not None and total_down > budget:
        print(f"FAIL: received {total_down:,} bytes from remote hosts; the budget is {budget:,}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
