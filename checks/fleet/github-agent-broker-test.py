"""The agents' GitHub token broker against a fake GitHub: real RS256 JWTs,
installation lookup, one mint per token lifetime, redirects refused (the JWT
never follows one), and no credential in a refusal or the log.

    python3 github-agent-broker-test.py BROKER.py
"""

import base64
import http.client
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding, rsa

BROKER = sys.argv[1]
CLIENT_ID = "Iv23liTestClientId"
key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
public = key.public_key()


def unb64(part: str) -> bytes:
    return base64.urlsafe_b64decode(part + "=" * (-len(part) % 4))


class GitHub:
    """What the broker asked for, and what to answer."""

    def __init__(self):
        self.calls: list[tuple[str, str, dict | None]] = []
        self.lifetime = 3600
        self.fail_mint = False
        self.redirect = False
        self.serial = 0


github = GitHub()


class Fake(BaseHTTPRequestHandler):
    def _jwt_ok(self) -> bool:
        scheme, _, jwt = self.headers.get("Authorization", "").partition(" ")
        if scheme != "Bearer":
            return False
        header, claims, signature = jwt.split(".")
        public.verify(unb64(signature), f"{header}.{claims}".encode(), padding.PKCS1v15(), hashes.SHA256())
        decoded = json.loads(unb64(claims))
        now = time.time()
        assert json.loads(unb64(header)) == {"alg": "RS256", "typ": "JWT"}
        assert decoded["iss"] == CLIENT_ID, decoded
        assert decoded["iat"] <= now and decoded["exp"] - decoded["iat"] <= 600 and decoded["exp"] > now, decoded
        return True

    def _json(self, status: int, value) -> None:
        data = json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):  # noqa: N802
        if self.path == "/elsewhere":
            github.calls.append(("LEAK", self.headers.get("Authorization", ""), None))
            self._json(200, {"token": "leaked", "expires_at": "2099-01-01T00:00:00Z"})
            return
        github.calls.append(("GET", self.path, None))
        assert self._jwt_ok()
        if self.path == "/app/installations?per_page=100":
            self._json(200, [{"id": 11, "account": {"login": "Tyrode-Dev"}}, {"id": 22, "account": {"login": "atyrode"}}])
        else:
            self._json(404, {"message": "Not Found"})

    def do_POST(self):  # noqa: N802
        length = int(self.headers.get("Content-Length") or 0)
        body = json.loads(self.rfile.read(length)) if length else None
        github.calls.append(("POST", self.path, body))
        if self.path == "/elsewhere":
            # The redirect's target: it must never be reached, let alone with the JWT.
            github.calls.append(("LEAK", self.headers.get("Authorization", ""), None))
            self._json(201, {"token": "leaked", "expires_at": "2099-01-01T00:00:00Z"})
            return
        assert self._jwt_ok()
        if github.redirect:
            self.send_response(302)
            self.send_header("Location", f"http://127.0.0.1:{self.server.server_port}/elsewhere")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if github.fail_mint:
            self._json(403, {"message": "token secret-in-error"})
            return
        github.serial += 1
        expires = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() + github.lifetime))
        self._json(201, {"token": f"ghs_{self.path.split('/')[3]}_{github.serial}", "expires_at": expires})

    def log_message(self, *_):
        pass


def get(path_to_socket: str, path: str) -> tuple[int, str, dict]:
    connection = http.client.HTTPConnection("broker")
    connection.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    connection.sock.connect(path_to_socket)
    connection.request("GET", path)
    response = connection.getresponse()
    return response.status, response.read().decode(), dict(response.getheaders())


def mints() -> list:
    return [call for call in github.calls if call[0] == "POST"]


def main() -> None:
    fake = ThreadingHTTPServer(("127.0.0.1", 0), Fake)
    threading.Thread(target=fake.serve_forever, daemon=True).start()
    with tempfile.TemporaryDirectory() as work:
        key_file = os.path.join(work, "key.pem")
        with open(key_file, "wb") as handle:
            handle.write(key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.TraditionalOpenSSL, serialization.NoEncryption()))
        config = os.path.join(work, "config.json")
        with open(config, "w") as handle:
            json.dump({"api": f"http://127.0.0.1:{fake.server_port}", "clientId": CLIENT_ID, "keyFile": key_file, "owners": ["tyrode-dev", "atyrode"]}, handle)
        org, user = os.path.join(work, "tyrode-dev.sock"), os.path.join(work, "atyrode.sock")
        log = open(os.path.join(work, "log"), "w+")
        broker = subprocess.Popen([sys.executable, BROKER, config, f"tyrode-dev={org}", f"atyrode={user}"], stdout=log, stderr=subprocess.STDOUT)
        try:
            for _ in range(100):
                if os.path.exists(org) and os.path.exists(user):
                    break
                time.sleep(0.05)

            # Each socket is its account's installation, asked for a token with the App's permissions.
            status, token, headers = get(org, "/token")
            assert (status, token) == (200, "ghs_11_1"), (status, token)
            assert headers["Cache-Control"] == "no-store" and headers["X-Token-Expires"].endswith("Z")
            assert mints() == [("POST", "/app/installations/11/access_tokens", None)], mints()
            # Served from memory for its hour: no second mint.
            assert get(org, "/token")[1] == "ghs_11_1"
            assert len(mints()) == 1

            # A token with ten minutes or less left is never handed out: a new one is minted.
            github.lifetime = 300
            assert get(user, "/token")[1] == "ghs_22_2"
            assert get(user, "/token")[1] == "ghs_22_3"
            # The installations are listed once.
            assert [call for call in github.calls if call[0] == "GET"] == [("GET", "/app/installations?per_page=100", None)]

            # A refusal names the failure, never GitHub's body.
            github.fail_mint = True
            status, body, _ = get(user, "/token")
            assert status == 502 and "403" in body and "secret" not in body, (status, body)
            github.fail_mint = False

            # A redirect is refused: the JWT never reaches its target.
            github.redirect = True
            status, body, _ = get(user, "/token")
            assert status == 502 and "302" in body and "leaked" not in body, (status, body)
            assert not [call for call in github.calls if call[0] == "LEAK"], github.calls
            github.redirect = False

            # A key that cannot be read is a refusal, not a hung request; unknown paths are refused.
            os.rename(key_file, key_file + ".gone")
            status, body, _ = get(user, "/token")
            assert status == 502 and "App key" in body, (status, body)
            assert get(org, "/repos/x/y")[0] == 404
        finally:
            broker.terminate()
            broker.wait(timeout=10)
        log.seek(0)
        logged = log.read()
        assert "minted a token for tyrode-dev" in logged, logged
        for secret in ("ghs_", "BEGIN", "Bearer", "secret-in-error"):
            assert secret not in logged, f"{secret!r} logged: {logged}"

        # An account the configuration does not name gets no socket served.
        stray = subprocess.run([sys.executable, BROKER, config, f"stranger={os.path.join(work, 'x.sock')}"], capture_output=True, text=True, timeout=30)
        assert stray.returncode != 0 and "unconfigured" in stray.stderr, stray
    print("github-agent-broker: ok")


if __name__ == "__main__":
    main()
