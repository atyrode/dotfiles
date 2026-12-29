"""An ovnfs daemon that only answers `status`, for the real client to talk to.

Usage: ovnfs-daemon-fixture.py STATE PID [die]

It listens on STATE/admin.sock, speaking the admin protocol (a 4-byte
little-endian length, then one JSON object), and reports PID as its own. With
`die` it goes away right after its first status reply, as a daemon that exits
between a probe and the request that follows.
"""

import json
import os
import socket
import struct
import sys

state, pid = sys.argv[1], int(sys.argv[2])
die = sys.argv[3:] == ["die"]
path = os.path.join(state, "admin.sock")

listener = socket.socket(socket.AF_UNIX)
listener.bind(path + ".new")
listener.listen()
# The socket appears only once it accepts.
os.rename(path + ".new", path)


def read(stream):
    header = stream.read(4)
    if len(header) < 4:
        return None
    return json.loads(stream.read(struct.unpack("<I", header)[0]))


def write(stream, value):
    data = json.dumps(value).encode()
    stream.write(struct.pack("<I", len(data)) + data)
    stream.flush()


while True:
    connection, _ = listener.accept()
    with connection, connection.makefile("rwb") as stream:
        # The client's liveness probe connects and hangs up without a hello.
        if read(stream) is None:
            continue
        write(stream, {"welcome": {"version": 5, "ops": ["status"]}})
        while request := read(stream):
            if die:
                os.unlink(path)
                listener.close()
            status = {"version": 5, "pid": pid, "socket": path}
            write(stream, {"id": request["id"], "ok": status})
            if die:
                sys.exit()
