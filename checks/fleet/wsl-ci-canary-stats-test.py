import re
import socket
import subprocess
import sys
import threading
import time

counts, listener = sys.argv[1:]
with socket.socket() as port, socket.socket() as stalled:
    port.bind(('127.0.0.1', 0))
    live_endpoint = f'127.0.0.1:{port.getsockname()[1]}'
    port.close()
    live = f'host4={live_endpoint}'
    stalled.bind(('127.0.0.1', 0))
    stalled.listen()
    tag = f'windows4=127.0.0.1:{stalled.getsockname()[1]}'
    accepted = []

    def stall():
        conn, _ = stalled.accept()
        accepted.append(conn)
        conn.recv(1024)

    threading.Thread(target=stall, daemon=True).start()
    with subprocess.Popen([sys.executable, listener, live], stdout=subprocess.PIPE, text=True) as server:
        try:
            assert server.stdout.readline().startswith('READY:')
            script = '''
source "$1"
base=$(canary_stats "$2")
check_canary_stats runner "$base" "$2"
if check_canary_stats runner "$base" "$2" "$3"; then exit 8; fi
curl -q --noproxy '*' -fsS "http://${2#*=}/" >/dev/null
if check_canary_stats runner "$base" "$2"; then exit 9; fi
'''
            start = time.monotonic()
            result = subprocess.run(['bash', '-euo', 'pipefail', '-c', script, '_', counts, live, tag],
                                    check=True, capture_output=True, text=True, timeout=9)
            assert time.monotonic() - start >= 4.9
            lines = result.stderr.splitlines()
            message = re.escape(f'canary unreachable: {tag.replace("=", " ")} after ')
            assert any(re.fullmatch(message + r'\d+s \(5s budget\)', line) for line in lines)
            hits = [line for line in lines if 'probes reached a listener' in line]
            assert len(hits) == 1
            assert hits[0].startswith(f'runner: probes reached a listener: host4 {live_endpoint} TCP 0->1 UDP 0->0; listener event: host4 TCP from ')
            assert hits[0].endswith(server.stdout.readline().strip())
            print('PASS: incomplete snapshot is a tagged transport failure; only a real increment is a breach')
        finally:
            server.terminate()
            for conn in accepted:
                conn.close()
