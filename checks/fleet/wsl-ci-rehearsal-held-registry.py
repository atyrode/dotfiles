"""Read-only TLS front end of the win VM's loopback Distribution registry.

Only the private repository challenges for Basic auth. Control and metrics are
local root-only files, not HTTP endpoints. Never forward or log Authorization.
"""

import base64
import binascii
import hashlib
import hmac
import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import shutil
import ssl
import sys
import tempfile
import threading
import time

address, public_port, private_port, backend_port, runtime, shared = sys.argv[1:]
state = Path(runtime)
shared = Path(shared)


def count(name):
    with (state / name).open("ab", buffering=0) as stream:
        stream.write(b".")


def authenticated(header):
    scheme, _, payload = header.partition(" ")
    if scheme.lower() != "basic":
        return False
    try:
        user, _, password = base64.b64decode(payload, validate=True).partition(b":")
        verifier = (shared / "verifier").read_text().strip()
    except (ValueError, binascii.Error, FileNotFoundError):
        return False
    return user == b"token" and hmac.compare_digest(hashlib.sha256(password).hexdigest(), verifier)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass  # The request target and headers do not belong in logs.

    def unauthorized(self):
        body = b'{"errors":[{"code":"UNAUTHORIZED","message":"authentication required"}]}'
        self.send_response(401)
        self.send_header("WWW-Authenticate", 'Basic realm="held-warm"')
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Docker-Distribution-Api-Version", "registry/2.0")
        self.end_headers()
        if self.command == "GET":
            self.wfile.write(body)

    def serve(self):
        count("count")
        repository = self.server.repository
        if repository == "private":
            count("private")  # Includes the unauthenticated /v2/ challenge.
        prefix = f"/v2/fixture/{repository}/"
        if self.path != "/v2/" and not self.path.startswith((prefix + "blobs/", prefix + "manifests/")):
            self.send_error(404)
            return
        authorization = self.headers.get("Authorization", "")
        if repository == "private":
            if not authenticated(authorization):
                self.unauthorized()
                return
            count("authenticated")
            if self.path.startswith(prefix + "manifests/"):
                mode = state / "mode"
                if mode.read_text().strip() == "reject":
                    count("denied")
                    self.unauthorized()
                    return
                if mode.read_text().strip() == "pause":
                    # Visible only once skopeo has actually presented the right
                    # credential for the private manifest. No sleeps in the driver.
                    with tempfile.NamedTemporaryFile(dir=state / "waiting"):
                        while mode.read_text().strip() == "pause":
                            time.sleep(0.1)
        elif authorization:
            self.send_error(403)
            return
        backend = http.client.HTTPConnection("127.0.0.1", int(backend_port), timeout=30)
        try:
            headers = {key: self.headers[key] for key in ("Accept", "Range") if key in self.headers}
            backend.request(self.command, self.path, headers=headers)
            response = backend.getresponse()
            self.send_response(response.status)
            for key in ("Content-Type", "Content-Length", "Content-Range", "Docker-Content-Digest", "Docker-Distribution-Api-Version"):
                if value := response.getheader(key):
                    self.send_header(key, value)
            self.end_headers()
            if self.command == "GET":
                shutil.copyfileobj(response, self.wfile)
        except (BrokenPipeError, ConnectionResetError):
            pass  # The explicit pool cut can terminate a transfer.
        finally:
            backend.close()

    do_HEAD = do_GET = serve


tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
tls.load_cert_chain(state / "cert.pem", state / "key.pem")
servers = []
for repository, port in (("public", public_port), ("private", private_port)):
    server = ThreadingHTTPServer((address, int(port)), Handler)
    server.repository = repository
    server.socket = tls.wrap_socket(server.socket, server_side=True)
    servers.append(server)
threading.Thread(target=servers[0].serve_forever, daemon=True).start()
servers[1].serve_forever()
