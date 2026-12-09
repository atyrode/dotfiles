"""The agents' GitHub broker, a proxy, against a fake GitHub: real RS256 JWTs,
installation lookup, one mint per token lifetime, the installation's token
added by the broker alone (the agent's placeholder never leaves it), only the
agents' routes and repositories, the quota floors from GitHub's own counts,
downloads followed without the token, redirects of the App's own calls refused
(the JWT never follows one), and no credential in an answer or the log.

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
PLACEHOLDER = "token github-agent-broker"
RESERVED = "token github-agent-broker:reserve"
key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
public = key.public_key()


def unb64(part: str) -> bytes:
    return base64.urlsafe_b64decode(part + "=" * (-len(part) % 4))


class GitHub:
    """What the broker sent, and what to answer."""

    def __init__(self):
        self.app: list[tuple[str, str]] = []  # the App's own (JWT) calls
        self.api: list[tuple[str, str, str, bytes]] = []  # (method, path, Authorization, body) of proxied calls
        self.downloads: list[str] = []  # the Authorization a download was fetched with
        self.leaks: list[str] = []
        self.lifetime = 3600
        self.remaining = 5000
        self.fail_mint = False
        self.redirect_mint = False
        self.serial = 0


github = GitHub()


class Fake(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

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

    def _answer(self, status: int, value, headers: dict | None = None) -> None:
        data = value if isinstance(value, bytes) else json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        for name, header in (headers or {}).items():
            self.send_header(name, header)
        self.end_headers()
        self.wfile.write(data)

    def _handle(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        path = self.path
        authorization = self.headers.get("Authorization", "")
        if path.startswith("/elsewhere"):
            # A redirect's target for the App's calls: never reached, let alone with the JWT.
            github.leaks.append(authorization)
            self._answer(201, {"token": "leaked", "expires_at": "2099-01-01T00:00:00Z"})
            return
        if path.startswith("/download/"):
            github.downloads.append(authorization)
            self._answer(200, b"log-bytes")
            return
        if path.startswith("/app/"):
            github.app.append((self.command, path))
            assert self._jwt_ok()
            if path == "/app/installations?per_page=100":
                self._answer(200, [{"id": 11, "account": {"login": "Tyrode-Dev"}}, {"id": 22, "account": {"login": "atyrode"}}])
            elif github.redirect_mint:
                self._answer(302, b"", {"Location": f"http://127.0.0.1:{self.server.server_port}/elsewhere"})
            elif github.fail_mint:
                self._answer(403, {"message": "token secret-in-error"})
            else:
                github.serial += 1
                expires = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() + github.lifetime))
                self._answer(201, {"token": f"ghs_{path.split('/')[3]}_{github.serial}", "expires_at": expires})
            return
        github.api.append((self.command, path, authorization, body))
        reset = str(int(time.time()) + 3600)
        if path == "/rate_limit":
            limits = {"remaining": github.remaining, "reset": int(reset)}
            self._answer(200, {"resources": {"core": limits, "graphql": limits}})
        elif path.endswith("/actions/runs/1/logs"):
            self._answer(302, b"", {"Location": f"http://127.0.0.1:{self.server.server_port}/download/log?sig=1"})
        elif path.endswith("/away"):
            self._answer(302, b"", {"Location": "http://evil.example/x"})
        else:
            resource = "graphql" if path == "/graphql" else "core"
            self._answer(200, {"ok": True}, {"x-ratelimit-resource": resource, "x-ratelimit-remaining": str(github.remaining), "x-ratelimit-reset": reset})

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = _handle

    def log_message(self, *_):
        pass


def call(sock: str, method: str, path: str, body: bytes = b"", host: str = "api.github.com", authorization: str = PLACEHOLDER) -> tuple[int, str, dict]:
    """A request as gh sends it with `http_unix_socket`: plain HTTP, GitHub's Host, the placeholder."""
    connection = http.client.HTTPConnection("broker", timeout=30)
    connection.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    connection.sock.connect(sock)
    headers = {"Host": host, "Authorization": authorization}
    if body:
        headers["Content-Type"] = "application/json"
    connection.request(method, path, body=body or None, headers=headers)
    response = connection.getresponse()
    result = response.status, response.read().decode(), dict(response.getheaders())
    connection.close()
    return result


def graphql(query: str) -> bytes:
    return json.dumps({"query": query}).encode()


def mints() -> list:
    return [entry for entry in github.app if entry[0] == "POST"]


def main() -> None:
    fake = ThreadingHTTPServer(("127.0.0.1", 0), Fake)
    threading.Thread(target=fake.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{fake.server_port}"
    with tempfile.TemporaryDirectory() as work:
        key_file = os.path.join(work, "key.pem")
        with open(key_file, "wb") as handle:
            handle.write(key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.TraditionalOpenSSL, serialization.NoEncryption()))
        config = os.path.join(work, "config.json")
        with open(config, "w") as handle:
            json.dump(
                {
                    "api": base,
                    "clientId": CLIENT_ID,
                    "keyFile": key_file,
                    "owners": {"tyrode-dev": ["myparcelle"], "atyrode": ["dotfiles"]},
                    "floor": {"reserve": 500, "emergency": 100},
                    "upstreams": {"api.github.com": base, "uploads.github.com": base},
                    "downloadHosts": ["127.0.0.1"],
                    "downloadSchemes": ["http"],
                },
                handle,
            )
        org, user = os.path.join(work, "tyrode-dev.sock"), os.path.join(work, "atyrode.sock")
        log = open(os.path.join(work, "log"), "w+")
        broker = subprocess.Popen([sys.executable, BROKER, config, f"tyrode-dev={org}", f"atyrode={user}"], stdout=log, stderr=subprocess.STDOUT)
        try:
            for _ in range(100):
                if os.path.exists(org) and os.path.exists(user):
                    break
                time.sleep(0.05)

            # The resolver's check is answered by the broker, without GitHub.
            status, body, _ = call(org, "GET", "/health", host="github-agent-broker")
            assert status == 200 and json.loads(body) == {"ok": True}, (status, body)
            assert not github.app and not github.api

            # A read of an allowed repository (names are case-insensitive) goes to GitHub with the
            # installation's token in place of the placeholder; the token never comes back.
            status, body, headers = call(org, "GET", "/repos/Tyrode-Dev/myParcelle/pulls?state=open")
            assert status == 200 and json.loads(body) == {"ok": True}, (status, body)
            assert "ghs_" not in body + json.dumps(headers)
            assert mints() == [("POST", "/app/installations/11/access_tokens")], mints()
            # The floor's first look at the quota is GitHub's free /rate_limit, then the read itself.
            assert [(m, p, a) for m, p, a, _ in github.api] == [
                ("GET", "/rate_limit", "token ghs_11_1"),
                ("GET", "/repos/Tyrode-Dev/myParcelle/pulls?state=open", "token ghs_11_1"),
            ], github.api
            # Served from memory for its hour: no second mint, no second /rate_limit.
            assert call(org, "GET", "/repos/tyrode-dev/myparcelle/issues/1")[0] == 200
            assert len(mints()) == 1 and len(github.api) == 3
            assert all(entry[2] == "token ghs_11_1" for entry in github.api)

            # A token with ten minutes or less left is never used: a new one is minted.
            github.lifetime = 300
            assert call(user, "GET", "/repos/atyrode/dotfiles")[0] == 200
            assert call(user, "GET", "/repos/atyrode/dotfiles")[0] == 200
            assert [entry[1] for entry in mints()][-2:] == ["/app/installations/22/access_tokens"] * 2, mints()
            assert github.api[-1][2] == f"token ghs_22_{github.serial}"
            github.lifetime = 3600
            # The installations are listed once.
            assert [entry for entry in github.app if entry[0] == "GET"] == [("GET", "/app/installations?per_page=100")]

            # Writes agents make go on; GraphQL queries are reads, even naming a mutation in a string.
            assert call(org, "POST", "/repos/tyrode-dev/myparcelle/issues/1/comments", b'{"body":"x"}')[0] == 200
            assert github.api[-1][3] == b'{"body":"x"}'
            assert call(org, "POST", "/graphql", graphql('query { search(query: "mutation { deleteRepository }") { issueCount } }'))[0] == 200
            assert call(org, "POST", "/graphql", graphql("mutation($id: ID!) { addComment(input: {subjectId: $id, body: \"x\"}) { clientMutationId } }"))[0] == 200
            assert call(org, "POST", "/repos/tyrode-dev/myparcelle/releases/1/assets?name=a.zip", b"zip", host="uploads.github.com")[0] == 200

            # Anything else is refused by the broker and never reaches GitHub.
            sent = len(github.api)
            refused = [
                (org, "GET", "/repos/atyrode/dotfiles", b"", "api.github.com"),  # another account's socket
                (org, "GET", "/repos/tyrode-dev/secrets", b"", "api.github.com"),  # not an agents' repository
                (org, "DELETE", "/repos/tyrode-dev/myparcelle", b"", "api.github.com"),
                (org, "PATCH", "/repos/tyrode-dev/myparcelle/git/refs/heads/main", b"{}", "api.github.com"),
                (org, "PUT", "/repos/tyrode-dev/myparcelle/collaborators/x", b"{}", "api.github.com"),
                (org, "POST", "/repos/tyrode-dev/myparcelle/hooks", b"{}", "api.github.com"),
                (org, "GET", "/orgs/atyrode", b"", "api.github.com"),
                (org, "GET", "/user", b"", "api.github.com"),
                (org, "GET", "/repos/tyrode-dev/myparcelle", b"", "evil.example"),
                (org, "GET", "/repos/tyrode-dev/myparcelle/releases", b"", "uploads.github.com"),
                (org, "POST", "/graphql", graphql("mutation { deleteRepository(input: {}) { clientMutationId } }"), "api.github.com"),
                (org, "POST", "/graphql", graphql("mutation { ...F } fragment F on Mutation { addComment { clientMutationId } }"), "api.github.com"),
                (org, "POST", "/graphql", b"not json", "api.github.com"),
            ]
            for sock, method, path, body, host in refused:
                status, answer, _ = call(sock, method, path, body, host)
                assert status in (400, 403) and "refused" in answer, (method, path, host, status, answer)
            assert len(github.api) == sent, github.api[sent:]

            # Floors, from GitHub's own count: below the reserve only writes and the guard's reserved reads go on.
            github.remaining = 400
            assert call(org, "GET", "/repos/tyrode-dev/myparcelle/pulls")[0] == 200  # GitHub now says 400
            status, answer, headers = call(org, "GET", "/repos/tyrode-dev/myparcelle/pulls")
            assert status == 429 and "below 500" in answer and headers.get("X-RateLimit-Reset", "").isdigit(), (status, answer, headers)
            assert call(org, "GET", "/repos/tyrode-dev/myparcelle/pulls", authorization=RESERVED)[0] == 200
            assert github.api[-1][2] == "token ghs_11_1"  # the marker is the broker's, never GitHub's
            assert call(org, "POST", "/repos/tyrode-dev/myparcelle/issues/1/comments", b'{"body":"x"}')[0] == 200
            # Below the emergency floor, only a merge, a release or a production deploy.
            github.remaining = 50
            assert call(org, "POST", "/repos/tyrode-dev/myparcelle/issues/1/comments", b'{"body":"x"}')[0] == 200  # GitHub now says 50
            for path, body, auth in (
                ("/repos/tyrode-dev/myparcelle/issues/1/comments", b'{"body":"x"}', PLACEHOLDER),
                ("/repos/tyrode-dev/myparcelle/pulls", b"", RESERVED),
            ):
                status, answer, _ = call(org, "POST" if body else "GET", path, body, authorization=auth)
                assert status == 429 and "kept for merge" in answer, (path, status, answer)
            assert call(org, "PUT", "/repos/tyrode-dev/myparcelle/pulls/1/merge", b"{}")[0] == 200
            assert call(org, "POST", "/repos/tyrode-dev/myparcelle/actions/workflows/deploy.yml/dispatches", b'{"ref":"main"}')[0] == 200
            github.remaining = 5000
            assert call(org, "POST", "/repos/tyrode-dev/myparcelle/actions/workflows/deploy.yml/dispatches", b'{"ref":"main"}')[0] == 200
            assert call(org, "GET", "/repos/tyrode-dev/myparcelle/pulls")[0] == 200

            # A download GitHub redirects to is fetched by the broker, without the token; a redirect elsewhere is not followed.
            status, body, _ = call(org, "GET", "/repos/tyrode-dev/myparcelle/actions/runs/1/logs")
            assert (status, body) == (200, "log-bytes") and github.downloads == [""], (status, body, github.downloads)
            status, _, headers = call(org, "GET", "/repos/tyrode-dev/myparcelle/away")
            assert status == 302 and headers["Location"] == "http://evil.example/x"

            # A failed mint is refused with GitHub's status, never its body; an unreadable quota refuses reads.
            github.fail_mint = True
            github.lifetime = 300
            status, body, _ = call(user, "POST", "/repos/atyrode/dotfiles/issues/1/comments", b'{"body":"x"}')
            assert status == 502 and "403" in body and "secret" not in body, (status, body)
            github.fail_mint = False

            # A redirect of the App's own call is refused: the JWT never reaches its target.
            github.redirect_mint = True
            status, body, _ = call(user, "POST", "/repos/atyrode/dotfiles/issues/1/comments", b'{"body":"x"}')
            assert status == 502 and "302" in body and "leaked" not in body, (status, body)
            assert not github.leaks, github.leaks
            github.redirect_mint = False

            # A key that cannot be read: the health check says so, and calls are refused rather than hung.
            os.rename(key_file, key_file + ".gone")
            assert call(user, "GET", "/health", host="github-agent-broker")[0] == 503
            status, body, _ = call(user, "POST", "/repos/atyrode/dotfiles/issues/1/comments", b'{"body":"x"}')
            assert status == 502 and "App key" in body, (status, body)
        finally:
            broker.terminate()
            broker.wait(timeout=10)
        log.seek(0)
        logged = log.read()
        assert "minted a token for tyrode-dev" in logged and "refused DELETE" in logged, logged
        for secret in ("ghs_", "BEGIN", "Bearer", "secret-in-error"):
            assert secret not in logged, f"{secret!r} logged: {logged}"

        # An account the configuration does not name gets no socket served.
        stray = subprocess.run([sys.executable, BROKER, config, f"stranger={os.path.join(work, 'x.sock')}"], capture_output=True, text=True, timeout=30)
        assert stray.returncode != 0 and "unconfigured" in stray.stderr, stray
    print("github-agent-broker: ok")


if __name__ == "__main__":
    main()
