"""GitHub tokens for omp's agent shells, from the agents' GitHub App.

Runs as its own user (`gh-broker`), the only one that can read the
App's private key. systemd hands it one listening Unix socket per account the
App is installed on (the socket's name is the account), owned by the operator
and mode 0600, so only the operator's processes (his agents) reach it.

On each socket, GET /token answers an installation token for that account (the
repositories the installation was given, every permission the App has): the
body is the token alone (text/plain); a header says when it expires.

A token lasts an hour; it is minted once and served from memory while more than
ten minutes remain. Minting signs a ten-minute JWT with the key; neither the
key, the JWT nor a token is ever logged.

    github-agent-broker CONFIG.json            sockets from systemd (LISTEN_FDS)
    github-agent-broker CONFIG.json OWNER=PATH ...   binds the sockets itself (tests)
"""

import base64
import calendar
import json
import os
import socket
import sys
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler
from socketserver import ThreadingMixIn, UnixStreamServer

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding

# A cached token is served only while it has more than this left, so a caller
# never receives one that expires during its command.
REFRESH_BEFORE = 600
USER_AGENT = "github-agent-broker"


class _Refuse(urllib.request.HTTPRedirectHandler):
    """A redirect is an error: urllib would replay the JWT to its target."""

    def redirect_request(self, *_):
        return None


NO_REDIRECTS = urllib.request.build_opener(_Refuse)


class BrokerError(Exception):
    """A failure the caller is told about (never containing a credential)."""


def _b64(data: bytes) -> bytes:
    return base64.urlsafe_b64encode(data).rstrip(b"=")


class Broker:
    def __init__(self, config: dict, now=time.time):
        self.api = config["api"].rstrip("/")
        # An App ID is a number in the JWT, a Client ID a string.
        self.issuer = int(config["clientId"]) if config["clientId"].isdigit() else config["clientId"]
        self.key_file = config["keyFile"]
        self.now = now
        self.lock = threading.Lock()
        self.installations: dict[str, int] = {}
        self.tokens: dict[str, tuple[str, int]] = {}

    def jwt(self) -> str:
        # Read at each mint: a rotated key is used without a restart.
        try:
            with open(self.key_file, "rb") as handle:
                key = serialization.load_pem_private_key(handle.read(), password=None)
        except (OSError, ValueError, TypeError) as error:
            raise BrokerError(f"the App key cannot be used: {type(error).__name__}") from None
        issued = int(self.now())
        header = _b64(json.dumps({"alg": "RS256", "typ": "JWT"}).encode())
        # Backdated a minute against clock drift; GitHub refuses more than ten.
        claims = _b64(json.dumps({"iat": issued - 60, "exp": issued + 540, "iss": self.issuer}).encode())
        signature = key.sign(header + b"." + claims, padding.PKCS1v15(), hashes.SHA256())
        return (header + b"." + claims + b"." + _b64(signature)).decode()

    def _app_call(self, method: str, path: str, body: dict | None = None):
        request = urllib.request.Request(
            self.api + path,
            method=method,
            data=None if body is None else json.dumps(body).encode(),
            headers={
                "Accept": "application/vnd.github+json",
                "Authorization": f"Bearer {self.jwt()}",
                "User-Agent": USER_AGENT,
                "X-GitHub-Api-Version": "2022-11-28",
            },
        )
        try:
            with NO_REDIRECTS.open(request, timeout=30) as response:
                return json.load(response)
        except urllib.error.HTTPError as error:
            raise BrokerError(f"GitHub answered {error.code} to {method} {path}") from None
        except (urllib.error.URLError, OSError) as error:
            raise BrokerError(f"GitHub unreachable for {method} {path}: {type(error).__name__}") from None

    def _installation(self, owner: str) -> int:
        if owner not in self.installations:
            # The App's own requests (JWT) do not spend an installation's quota.
            for installation in self._app_call("GET", "/app/installations?per_page=100"):
                # Account names are case-insensitive; the sockets use lower case.
                self.installations[installation["account"]["login"].lower()] = int(installation["id"])
            if owner not in self.installations:
                raise BrokerError(f"the App is not installed on {owner}")
        return self.installations[owner]

    def token(self, owner: str) -> tuple[str, int]:
        """(token, expiry as epoch seconds) for `owner`."""
        with self.lock:
            cached = self.tokens.get(owner)
            if cached and cached[1] - self.now() > REFRESH_BEFORE:
                return cached
            minted = self._app_call("POST", f"/app/installations/{self._installation(owner)}/access_tokens")
            expires = calendar.timegm(time.strptime(minted["expires_at"], "%Y-%m-%dT%H:%M:%SZ"))
            self.tokens[owner] = (minted["token"], expires)
            print(f"minted a token for {owner}, expiring {minted['expires_at']}", flush=True)
            return minted["token"], expires


class Server(ThreadingMixIn, UnixStreamServer):
    daemon_threads = True

    def __init__(self, listener: socket.socket, broker: Broker, owner: str):
        super().__init__("", Handler, bind_and_activate=False)
        self.socket.close()
        self.socket = listener
        self.broker = broker
        self.owner = owner


class Handler(BaseHTTPRequestHandler):
    server: Server
    protocol_version = "HTTP/1.1"

    def _send(self, status: int, body: str, headers: dict[str, str] | None = None) -> None:
        data = body.encode()
        self.send_response(status)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        for name, value in (headers or {}).items():
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self) -> None:  # noqa: N802 (http.server's name)
        if self.path != "/token":
            self._send(404, "github-agent-broker: unknown path; GET /token\n")
            return
        try:
            token, expires = self.server.broker.token(self.server.owner)
        except BrokerError as error:
            print(f"{self.server.owner}: {error}", file=sys.stderr, flush=True)
            self._send(502, f"github-agent-broker: {error}\n")
            return
        self._send(200, token, {"X-Token-Expires": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(expires))})

    def log_message(self, format: str, *args) -> None:  # noqa: A002 (http.server's name)
        pass  # one line per mint is logged by the broker; requests are not


def listeners(arguments: list[str]) -> dict[str, socket.socket]:
    if arguments:
        bound = {}
        for argument in arguments:
            owner, path = argument.split("=", 1)
            listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            listener.bind(path)
            listener.listen()
            bound[owner] = listener
        return bound
    if os.environ.get("LISTEN_PID") != str(os.getpid()):
        raise SystemExit("github-agent-broker: no sockets from systemd (LISTEN_PID) and none named")
    names = os.environ["LISTEN_FDNAMES"].split(":")
    return {name: socket.socket(fileno=3 + index) for index, name in enumerate(names)}


def main() -> None:
    with open(sys.argv[1]) as handle:
        config = json.load(handle)
    broker = Broker(config)
    sockets = listeners(sys.argv[2:])
    unknown = set(sockets) - set(config["owners"])
    if unknown:
        raise SystemExit(f"github-agent-broker: sockets for unconfigured accounts: {sorted(unknown)}")
    servers = [Server(listener, broker, owner) for owner, listener in sockets.items()]
    for server in servers[1:]:
        threading.Thread(target=server.serve_forever, daemon=True).start()
    servers[0].serve_forever()


if __name__ == "__main__":
    main()
