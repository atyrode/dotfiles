"""The agents' GitHub broker, a proxy, against a fake GitHub: real RS256 JWTs,
installation lookup, one mint per token lifetime, the installation's token
added by the broker alone (the agent's placeholder never leaves it), only the
agents' routes and repositories (the token itself bound to them), the quota
floors from GitHub's own counts (monotone within a window, less what requests
in flight may spend),
downloads followed without the token, redirects of the App's own calls refused
(the JWT never follows one), no credential in an answer or the log, and the
reviewer App's socket: its own key, narrowed tokens and review routes alone.

    python3 github-agent-broker-test.py BROKER.py
"""

import base64
import importlib.util
import http.client
import json
import os
import pwd
import re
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
# Not an authority: the broker has no reserve exception a caller could claim.
OLD_MARKER = "token github-agent-broker:reserve"
key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
public = key.public_key()
CONFINED = {"id": 7, "name": "pc-pool", "default": False, "visibility": "selected", "allows_public_repositories": False,
            "restricted_to_workflows": False}
PC_LABELS = ["self-hosted", "linux", "x64", "ci-shared", "ci-compare", "wsl-pool"]
PC_NAME = "wsl-merge-2-0123abcd-0000-4000-8000-00000000beef"
# The reviewer App (`Reviewer`): its own key and issuer.
REVIEWER_APP = 424242
reviewer_key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
ISSUERS = {CLIENT_ID: public, REVIEWER_APP: reviewer_key.public_key()}
# Each App's installations, by its JWT issuer. The reviewer's holds Contents write (its approval counts only so); its
# tokens never carry it.
INSTALLATIONS = {
    CLIENT_ID: [
        {"id": 11, "account": {"login": "Tyrode-Dev"}, "permissions": {
            "metadata": "read", "pull_requests": "write", "organization_self_hosted_runners": "write"}},
        {"id": 22, "account": {"login": "atyrode"}, "permissions": {"metadata": "read", "contents": "write"}},
    ],
    REVIEWER_APP: [{"id": 33, "account": {"login": "tyrode-dev"}, "permissions": {
        "metadata": "read", "contents": "write", "pull_requests": "write"}}],
}
HEAD = "0123456789abcdef0123456789abcdef01234567"


def unb64(part: str) -> bytes:
    return base64.urlsafe_b64decode(part + "=" * (-len(part) % 4))


class GitHub:
    """What the broker sent, and what to answer."""

    def __init__(self):
        self.app: list[tuple[str, str, dict | None]] = []  # the App's own (JWT) calls, with their body
        self.api: list[tuple[str, str, str, bytes]] = []  # (method, path, Authorization, body) of proxied calls
        self.downloads: list[str] = []  # the Authorization a download was fetched with
        self.leaks: list[str] = []
        self.lifetime = 3600
        self.remaining = 5000
        self.reset = int(time.time()) + 3600
        self.fail_mint = False
        self.redirect_mint = False
        self.serial = 0
        self.minted: dict[str, dict] = {}  # each token minted, by the body of its mint
        # The PC registrar's group as GitHub shows it, its repositories and its runners (`Pool`).
        self.group = dict(CONFINED)
        self.group_repositories = {"total_count": 1, "repositories": [{"id": 1244832303, "name": "myParcelle"}]}
        self.pool_runners: list[dict] = []
        self.inventory_skew = 0


github = GitHub()


class Fake(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def _jwt_ok(self):
        """The App whose key signed the JWT (its issuer), or an AssertionError."""
        scheme, _, jwt = self.headers.get("Authorization", "").partition(" ")
        assert scheme == "Bearer", scheme
        header, claims, signature = jwt.split(".")
        decoded = json.loads(unb64(claims))
        ISSUERS[decoded["iss"]].verify(unb64(signature), f"{header}.{claims}".encode(), padding.PKCS1v15(), hashes.SHA256())
        now = time.time()
        assert json.loads(unb64(header)) == {"alg": "RS256", "typ": "JWT"}
        assert decoded["iat"] <= now and decoded["exp"] - decoded["iat"] <= 600 and decoded["exp"] > now, decoded
        return decoded["iss"]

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
            github.app.append((self.command, path, json.loads(body) if body else None))
            issuer = self._jwt_ok()
            if path == "/app/installations?per_page=100":
                self._answer(200, INSTALLATIONS[issuer])
                return
            # An App mints only for its own installations.
            assert int(path.split("/")[3]) in {entry["id"] for entry in INSTALLATIONS[issuer]}, (issuer, path)
            if github.redirect_mint:
                self._answer(302, b"", {"Location": f"http://127.0.0.1:{self.server.server_port}/elsewhere"})
            elif github.fail_mint:
                self._answer(403, {"message": "token secret-in-error"})
            else:
                github.serial += 1
                expires = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() + github.lifetime))
                ids = {"myparcelle": 4242, "dotfiles": 4343}
                listed = [{"id": ids.get(name, 1), "name": name} for name in (json.loads(body) if body else {}).get("repositories", [])]
                token = f"ghs_{path.split('/')[3]}_{github.serial}"
                github.minted[token] = json.loads(body) if body else {}
                self._answer(201, {"token": token, "expires_at": expires, "repositories": listed})
            return
        github.api.append((self.command, path, authorization, body))
        pooled = self._pool(path, body)
        if pooled is not None:
            self._answer(*pooled)
            return
        reset = str(github.reset)
        if path == "/rate_limit":
            limits = {"remaining": github.remaining, "reset": github.reset}
            self._answer(200, {"resources": {"core": limits, "graphql": limits}})
        elif path.endswith("/actions/runs/1/logs"):
            self._answer(302, b"", {"Location": f"http://127.0.0.1:{self.server.server_port}/download/log?sig=1"})
        elif path.endswith("/uncounted"):
            self._answer(200, {"ok": True})  # no x-ratelimit-* headers
        elif path.endswith("/away"):
            self._answer(302, b"", {"Location": "http://evil.example/x"})
        else:
            resource = "graphql" if path == "/graphql" else "core"
            self._answer(200, {"ok": True}, {"x-ratelimit-resource": resource, "x-ratelimit-remaining": str(github.remaining), "x-ratelimit-reset": reset})

    def _pool(self, path: str, body: bytes):
        """The PC registrar's GitHub routes (`Pool`), or None for any other."""
        group = "/orgs/tyrode-dev/actions/runner-groups/7"
        counted = {"x-ratelimit-resource": "core", "x-ratelimit-remaining": str(github.remaining), "x-ratelimit-reset": str(github.reset)}
        if path == group:
            return 200, github.group, counted
        if path == f"{group}/repositories?per_page=100":
            return 200, github.group_repositories, counted
        if path.startswith(f"{group}/runners?per_page=100&page="):
            page = int(path.rsplit("=", 1)[1])
            runners = github.pool_runners
            return 200, {"total_count": len(runners) + github.inventory_skew, "runners": runners[(page - 1) * 100:page * 100]}, counted
        if path == "/orgs/tyrode-dev/actions/runners/generate-jitconfig":
            request = json.loads(body)
            return 201, {"runner": {"id": 501, "name": request["name"], "labels": request["labels"]}, "encoded_jit_config": "SklUQ09ORklH", "extra": "dropped"}, counted
        if path.startswith("/orgs/tyrode-dev/actions/runners/"):
            return (204 if self.command == "DELETE" else 200), b"", counted
        return None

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


def raw(sock: str, request: bytes) -> tuple[int, str]:
    """A request written byte for byte (chunked framing), its status and body."""
    connection = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    connection.connect(sock)
    connection.sendall(request)
    connection.shutdown(socket.SHUT_WR)  # a cut-short request ends here, as a client that gives up would
    data = b""
    while chunk := connection.recv(65536):
        data += chunk
    connection.close()
    head, _, body = data.partition(b"\r\n\r\n")
    return int(head.split(b" ", 2)[1]), body.decode(errors="replace")


def chunked(path: str, chunks: list[bytes], extra: bytes = b"", host: str = "api.github.com") -> bytes:
    framed = b"".join(b"%x;ext=1\r\n%s\r\n" % (len(chunk), chunk) for chunk in chunks)
    return (f"POST {path} HTTP/1.1\r\nHost: {host}\r\nAuthorization: {PLACEHOLDER}\r\nContent-Type: application/json\r\n".encode()
            + extra + b"Transfer-Encoding: chunked\r\n\r\n" + framed + b"0\r\nX-Trailer: t\r\n\r\n")


CHUNK_HEAD = f"POST /repos/tyrode-dev/myparcelle/issues/1/comments HTTP/1.1\r\nHost: api.github.com\r\nAuthorization: {PLACEHOLDER}\r\n".encode()


def graphql(query: str) -> bytes:
    return json.dumps({"query": query}).encode()


def mints() -> list:
    return [entry for entry in github.app if entry[0] == "POST"]


def accounting() -> None:
    """The floors' arithmetic, with answers out of order and requests in flight."""
    spec = importlib.util.spec_from_file_location("broker", BROKER)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    now = 1_000_000
    broker = module.Broker({"api": "http://unused", "clientId": "1", "keyFile": "/nonexistent", "owners": {"o": ["r"]}, "floor": {"reserve": 500, "emergency": 100}, "graphqlWait": 0.2}, now=lambda: now)
    reset = now + 3600
    broker.observe("o", {"x-ratelimit-resource": "core", "x-ratelimit-remaining": "502", "x-ratelimit-reset": str(reset)})
    # A delayed answer from earlier in the window never raises the count.
    broker.observe("o", {"x-ratelimit-resource": "core", "x-ratelimit-remaining": "900", "x-ratelimit-reset": str(reset)})
    assert broker.quota[("o", "core")][0] == 502
    # Two reads in flight spend down to the floor exactly; a third would cross it.
    held = [broker.admit("o", "read", "core"), broker.admit("o", "read", "core")]
    assert held == [1, 1]
    try:
        broker.admit("o", "read", "core")
        raise AssertionError("a read below the reserve floor was admitted")
    except module.Refused as refused:
        assert refused.status == 429 and refused.reset == reset
    # Writes go on to the emergency floor, emergencies past it.
    assert broker.admit("o", "write", "core") == 1
    for _ in held + [1]:
        broker.release("o", "core", 1, True)
    assert broker.admit("o", "read", "core") == 1
    # A request whose answer is lost (or carries no count) may have spent: its debit stays.
    broker.release("o", "core", 1, False)
    assert broker.quota[("o", "core")][0] == 501 and broker.quota[("o", "core")][2] == 0
    assert broker.admit("o", "read", "core") == 1
    broker.release("o", "core", 1, False)
    try:
        broker.admit("o", "read", "core")
        raise AssertionError("a lost request's spend was restored")
    except module.Refused:
        pass
    # A GraphQL request holds GRAPHQL_RESERVE points until its answer reports the real cost.
    broker.observe("o", {"x-ratelimit-resource": "graphql", "x-ratelimit-remaining": str(500 + module.GRAPHQL_RESERVE), "x-ratelimit-reset": str(reset)})
    assert broker.admit("o", "read", "graphql") == module.GRAPHQL_RESERVE
    try:
        broker.admit("o", "read", "graphql")
        raise AssertionError("a GraphQL read below the reserve floor was admitted")
    except module.Refused:
        pass
    broker.observe("o", {"x-ratelimit-resource": "graphql", "x-ratelimit-remaining": str(500 + module.GRAPHQL_RESERVE - 1), "x-ratelimit-reset": str(reset)})
    broker.release("o", "graphql", module.GRAPHQL_RESERVE, True)
    # Its answer said it cost one point: the next request is checked against that count.
    try:
        broker.admit("o", "read", "graphql")
        raise AssertionError("a GraphQL read below the reserve floor was admitted")
    except module.Refused:
        pass
    assert broker.admit("o", "write", "graphql") == module.GRAPHQL_RESERVE
    # Within GRAPHQL_SERIAL_BAND of the floor GraphQL goes one at a time: a second request waits for the first's answer,
    # or is refused when it does not come in time; further from the floor they run side by side.
    band = 500 + module.GRAPHQL_SERIAL_BAND
    broker.graphql_wait = 2
    broker.observe("o", {"x-ratelimit-resource": "graphql", "x-ratelimit-remaining": "3000", "x-ratelimit-reset": str(reset + 3600)})
    broker.quota[("o", "graphql")][2] = 0
    assert [broker.admit("o", "read", "graphql") for _ in range(2)] == [module.GRAPHQL_RESERVE] * 2
    broker.release("o", "graphql", module.GRAPHQL_RESERVE, True)
    broker.release("o", "graphql", module.GRAPHQL_RESERVE, True)
    broker.quota[("o", "graphql")][0] = band + module.GRAPHQL_RESERVE + 5
    assert broker.admit("o", "read", "graphql") == module.GRAPHQL_RESERVE  # alone: goes
    started = time.monotonic()
    try:
        broker.admit("o", "read", "graphql")
        raise AssertionError("a second GraphQL request near the floor ran beside the first")
    except module.Refused as refused:
        assert refused.status == 429 and "one GraphQL request at a time" in refused.reason, refused.reason
    assert time.monotonic() - started >= 1.9
    second: list = []
    waiter = threading.Thread(target=lambda: second.append(broker.admit("o", "read", "graphql")))
    waiter.start()
    time.sleep(0.3)
    assert not second  # still waiting its turn
    broker.release("o", "graphql", module.GRAPHQL_RESERVE, True)
    waiter.join(timeout=5)
    assert second == [module.GRAPHQL_RESERVE], second
    broker.release("o", "graphql", module.GRAPHQL_RESERVE, True)
    # One decision for every kind: at 550, a read alone goes; a write (whose own floor is lower) still waits its turn.
    broker.quota[("o", "graphql")][0] = 550 + module.GRAPHQL_RESERVE
    assert broker.admit("o", "read", "graphql") == module.GRAPHQL_RESERVE
    for kind in ("write", "emergency"):
        try:
            broker.admit("o", kind, "graphql")
            raise AssertionError(f"a GraphQL {kind} ran beside a read near the floor")
        except module.Refused as refused:
            assert "one GraphQL request at a time" in refused.reason, refused.reason
    broker.release("o", "graphql", module.GRAPHQL_RESERVE, True)
    assert broker.admit("o", "write", "graphql") == module.GRAPHQL_RESERVE
    broker.release("o", "graphql", module.GRAPHQL_RESERVE, True)
    # The next window replaces the count, keeping what is still in flight.
    broker.observe("o", {"x-ratelimit-resource": "core", "x-ratelimit-remaining": "5000", "x-ratelimit-reset": str(reset + 3600)})
    assert broker.quota[("o", "core")][:2] == [5000, reset + 3600]


def unreadable() -> None:
    """Without a readable count, only an emergency goes on."""
    spec = importlib.util.spec_from_file_location("broker", BROKER)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    broker = module.Broker({"api": "http://unused", "clientId": "1", "keyFile": "/nonexistent", "owners": {"o": ["r"]}, "floor": {"reserve": 500, "emergency": 100}})
    broker._rate = lambda owner, resource: None
    for kind in ("read", "write"):
        try:
            broker.admit("o", kind, "core")
            raise AssertionError(f"a {kind} went on without a readable count")
        except module.Refused as refused:
            assert refused.status == 503, refused.status
    assert broker.admit("o", "emergency", "core") == 0


def pool_registrar(base: str, work: str) -> None:
    """The PC registrar's socket: its four operations only, each from the registrar's UID, against the group's own
    inventory and settings as GitHub shows them; a token holding the runner write alone; no JIT configuration logged."""
    key_file = os.path.join(work, "pool-key.pem")
    with open(key_file, "wb") as handle:
        handle.write(key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.TraditionalOpenSSL, serialization.NoEncryption()))

    def start(caller: str, per_hour: int):
        config = os.path.join(work, f"pool-{caller}-{per_hour}.json")
        with open(config, "w") as handle:
            json.dump({
                "api": base, "clientId": CLIENT_ID, "keyFile": key_file, "owners": {"tyrode-dev": ["myparcelle"]},
                "floor": {"reserve": 500, "emergency": 100}, "upstreams": {"api.github.com": base, "uploads.github.com": base},
                "pcPool": {"owner": "tyrode-dev", "group": 7, "repositoryId": 1244832303,
                           "labels": PC_LABELS, "callerUser": caller, "requestsPerHour": per_hour},
            }, handle)
        sock = os.path.join(work, f"pool-{caller}-{per_hour}.sock")
        log = open(os.path.join(work, f"pool-{caller}-{per_hour}.log"), "w+")
        process = subprocess.Popen([sys.executable, BROKER, config, f"pc-pool={sock}"], stdout=log, stderr=subprocess.STDOUT)
        for _ in range(100):
            if os.path.exists(sock):
                break
            time.sleep(0.05)
        return process, sock, log

    def mint(sock: str, request) -> tuple[int, dict]:
        status, body, _ = call(sock, "POST", "/mint", json.dumps(request).encode(), host="github-agent-broker", authorization="")
        return status, json.loads(body)

    def upstream(since: int) -> list[tuple[str, str]]:
        return [(method, path) for method, path, _, _ in github.api[since:] if path != "/rate_limit"]

    github.app.clear()
    github.api.clear()
    github.remaining, github.reset, github.lifetime = 5000, int(time.time()) + 3600, 3600
    process, sock, log = start(pwd.getpwuid(os.getuid()).pw_name, 200)
    group = "/orgs/tyrode-dev/actions/runner-groups/7"
    try:
        # A mint: the group read back first, then a registration whose group, labels and folder are the broker's own; the
        # answer is the runner's ID and its configuration alone.
        status, answer = mint(sock, {"name": PC_NAME})
        assert (status, answer) == (201, {"runner": {"id": 501}, "encoded_jit_config": "SklUQ09ORklH"}), (status, answer)
        assert upstream(0) == [("GET", group), ("GET", f"{group}/repositories?per_page=100"),
                               ("POST", "/orgs/tyrode-dev/actions/runners/generate-jitconfig")], github.api
        assert json.loads(github.api[-1][3]) == {"name": PC_NAME, "runner_group_id": 7, "labels": PC_LABELS, "work_folder": "_work"}
        # Its token holds the organisation's runner write alone; an agents' token never carries it.
        assert github.minted[github.api[-1][2].removeprefix("token ")] == {
            "repositories": ["myparcelle"], "permissions": {"organization_self_hosted_runners": "write"}}, github.minted
        assert all(body["permissions"].get("organization_self_hosted_runners") != "write"
                   for token, body in github.minted.items() if token != github.api[-1][2].removeprefix("token "))
        # Anything but one PC name, or a group GitHub no longer shows confined, mints nothing.
        sent = len(github.api)
        for request in ({"name": "wsl-merge-9-x"}, {"name": "ci-01-1-1"}, {"name": PC_NAME, "labels": ["self-hosted"]},
                        {"name": PC_NAME, "runner_group_id": 1}, [PC_NAME]):
            assert mint(sock, request)[0] == 400, request
        assert len(github.api) == sent, github.api[sent:]
        for change in ({"allows_public_repositories": True}, {"visibility": "all"}, {"default": True}, {"id": 8}):
            github.group = {**CONFINED, **change}
            sent = len(github.api)
            assert mint(sock, {"name": PC_NAME})[0] == 409, change
            assert "generate-jitconfig" not in json.dumps(upstream(sent)), change
        github.group = dict(CONFINED)
        github.group_repositories = {"total_count": 2, "repositories": [{"id": 1244832303}, {"id": 1}]}
        assert mint(sock, {"name": PC_NAME})[0] == 409
        github.group_repositories = {"total_count": 1, "repositories": [{"id": 1244832303}]}

        # The group's inventory, every page of it; one name's entry; an inventory that moves while read is refused.
        github.pool_runners = [{"id": 1000 + n, "name": f"wsl-merge-1-0123abcd-0000-4000-8000-{n:012x}", "status": "online", "busy": False,
                                "labels": [], "runner_group_id": 7} for n in range(150)] + [{"id": 77, "name": "stray", "status": "online", "busy": False}]
        status, body, _ = call(sock, "GET", "/runners", host="github-agent-broker", authorization="")
        assert status == 200 and json.loads(body)["total_count"] == 151, (status, body[:200])
        name = github.pool_runners[120]["name"]
        status, body, _ = call(sock, "GET", f"/runners?name={name}", host="github-agent-broker", authorization="")
        assert status == 200 and [entry["id"] for entry in json.loads(body)["runners"]] == [1120], body
        for query in ("/runners?name=stray", "/runners?name=a&name=b", "/runners?per_page=1"):
            assert call(sock, "GET", query, host="github-agent-broker", authorization="")[0] == 400, query
        github.inventory_skew = 1
        assert call(sock, "GET", "/runners", host="github-agent-broker", authorization="")[0] == 502
        github.inventory_skew = 0

        # Deleting or draining: only an ID the group's inventory lists under a PC name; any other is 404, untouched.
        sent = len(github.api)
        assert call(sock, "DELETE", "/runners/1120", host="github-agent-broker", authorization="")[0] == 204
        assert call(sock, "PUT", "/runners/1003/drain", host="github-agent-broker", authorization="")[0] == 200
        assert [entry for entry in upstream(sent) if not entry[1].startswith(f"{group}/runners")] == [
            ("DELETE", "/orgs/tyrode-dev/actions/runners/1120"), ("PUT", "/orgs/tyrode-dev/actions/runners/1003/labels")], github.api[sent:]
        assert json.loads(github.api[-1][3]) == {"labels": ["wsl-ci-draining"]}
        sent = len(github.api)
        for method, path in (("DELETE", "/runners/77"), ("DELETE", "/runners/999"), ("PUT", "/runners/999/drain")):
            assert call(sock, method, path, host="github-agent-broker", authorization="")[0] == 404, path
        assert all(entry[1].startswith(f"{group}/runners") for entry in upstream(sent)), github.api[sent:]
        # No other operation, whatever its path.
        for method, path in (("GET", f"/orgs/tyrode-dev/actions/runner-groups/7"), ("PATCH", "/runners/1003"), ("POST", "/runners"),
                             ("DELETE", "/runners/abc"), ("PUT", "/runners/1003/labels"), ("POST", "/mint?x=1"), ("GET", "/health")):
            assert call(sock, method, path, b"{}" if method in ("POST", "PATCH") else b"", host="github-agent-broker", authorization="")[0] in (400, 403), path

        # Near the quota's floors the registrar is still served: a release's proof needs the PC's shards.
        github.remaining = 50
        assert mint(sock, {"name": PC_NAME})[0] == 201
        github.remaining = 5000
    finally:
        process.terminate()
        process.wait(timeout=10)
    log.seek(0)
    logged = log.read()
    assert f"registered {PC_NAME} as runner 501" in logged and "deleted runner 1120" in logged, logged
    for secret in ("SklUQ09ORklH", "ghs_", "BEGIN", "Bearer"):
        assert secret not in logged, f"{secret!r} logged: {logged}"

    # Another UID, even one that reaches the socket, is refused before GitHub; and the hourly cap holds.
    process, sock, log = start("nobody", 200)
    try:
        sent = len(github.api)
        assert mint(sock, {"name": PC_NAME})[0] == 403 and len(github.api) == sent
    finally:
        process.terminate()
        process.wait(timeout=10)
    process, sock, log = start(pwd.getpwuid(os.getuid()).pw_name, 3)
    try:
        assert [call(sock, "GET", "/runners", host="github-agent-broker", authorization="")[0] for _ in range(4)] == [200, 200, 200, 429]
    finally:
        process.terminate()
        process.wait(timeout=10)


def reviewer_route(base: str, work: str) -> None:
    """The reviewer App's socket: its own key, issuer and installation; tokens minted with pull request write and
    metadata read alone, for myParcelle alone; a pull request and its reviews read and a review bound to a head
    submitted, every other route refused before GitHub; nothing without its configuration, its caller or its key."""
    spec = importlib.util.spec_from_file_location("broker", BROKER)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    agents_key, review_key = os.path.join(work, "reviewer-agents-key.pem"), os.path.join(work, "reviewer-key.pem")
    for path, private in ((agents_key, key), (review_key, reviewer_key)):
        with open(path, "wb") as handle:
            handle.write(private.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.TraditionalOpenSSL, serialization.NoEncryption()))
    me = pwd.getpwuid(os.getuid()).pw_name

    def configure(name: str, reviewer) -> str:
        config = os.path.join(work, f"reviewer-{name}.json")
        with open(config, "w") as handle:
            json.dump({
                "api": base, "clientId": CLIENT_ID, "keyFile": agents_key, "owners": {"tyrode-dev": ["myparcelle"]},
                "floor": {"reserve": 500, "emergency": 100}, "upstreams": {"api.github.com": base, "uploads.github.com": base},
                **({} if reviewer is None else {"reviewer": reviewer}),
            }, handle)
        return config

    def reviewer(**change) -> dict:
        return {"appId": str(REVIEWER_APP), "keyFile": review_key, "callerUser": me, "owner": "tyrode-dev", "repository": "myparcelle", **change}

    def start(name: str, settings: dict):
        org, rev = os.path.join(work, f"reviewer-{name}-org.sock"), os.path.join(work, f"reviewer-{name}.sock")
        log = open(os.path.join(work, f"reviewer-{name}.log"), "w+")
        process = subprocess.Popen([sys.executable, BROKER, configure(name, settings), f"tyrode-dev={org}", f"reviewer={rev}"],
                                   stdout=log, stderr=subprocess.STDOUT)
        for _ in range(100):
            if os.path.exists(org) and os.path.exists(rev):
                break
            time.sleep(0.05)
        return process, org, rev, log

    def stop(process) -> None:
        process.terminate()
        process.wait(timeout=10)

    # Without its configuration, or with its App ID still unset, the broker serves no reviewer socket at all.
    for name, settings, reason in (("none", None, "unconfigured"), ("unset", reviewer(appId=None), "reviewer App's ID is not set"),
                                   ("empty", reviewer(appId=""), "reviewer App's ID is not set")):
        stray = subprocess.run([sys.executable, BROKER, configure(name, settings), f"reviewer={os.path.join(work, f'{name}.sock')}"],
                               capture_output=True, text=True, timeout=30)
        assert stray.returncode != 0 and reason in stray.stderr, (name, stray)

    reviews = "/repos/tyrode-dev/myParcelle/pulls/5/reviews"
    review = json.dumps({"event": "APPROVE", "commit_id": HEAD, "body": "Reviewed at this head."}).encode()
    github.app.clear()
    github.api.clear()
    github.remaining, github.reset, github.lifetime = 5000, int(time.time()) + 3600, 3600
    process, org, rev, log = start("on", reviewer())
    try:
        # A review bound to the head examined goes on, with a token the reviewer App minted for myParcelle alone with
        # pull request write and metadata read, and nothing else (its installation's Contents write included).
        assert call(rev, "POST", reviews, review)[0] == 200
        assert mints() == [("POST", "/app/installations/33/access_tokens", {
            "repositories": ["myparcelle"], "permissions": {"metadata": "read", "pull_requests": "write"}})], mints()
        token = f"token ghs_33_{github.serial}"
        assert github.api[-1] == ("POST", reviews, token, review), github.api[-1]
        # Its reads: the pull request (its head) and its reviews.
        for path in ("/repos/tyrode-dev/myparcelle/pulls/5", f"{reviews}?per_page=100", f"{reviews}/9", f"{reviews}/9/comments"):
            assert call(rev, "GET", path)[0] == 200, path
            assert github.api[-1][1:3] == (path, token), github.api[-1]
        for event in ("REQUEST_CHANGES", "COMMENT"):
            assert call(rev, "POST", reviews, json.dumps({"event": event, "commit_id": HEAD}).encode())[0] == 200, event
        assert len(mints()) == 1
        # The agents' socket of the same broker keeps the agents' App and its own token; the reviewer's calls (its
        # quota look included) carry the reviewer's token alone.
        reviewed = len(github.api)
        assert call(org, "GET", "/repos/tyrode-dev/myparcelle/pulls/5")[0] == 200
        assert github.api[-1][2].startswith("token ghs_11_"), github.api[-1]
        assert all(entry[2] == token for entry in github.api[:reviewed]), github.api[:reviewed]

        # Every other write, each one an agents' write (all of REPO_WRITES and tyrode-dev's ACCOUNT_WRITES) or one on a
        # review, is refused, with a well-formed review as its body, and never reaches GitHub.
        writes = [
            ("POST", rest) for rest in (
                "pulls", "pulls/5/comments", "pulls/5/requested_reviewers", "pulls/5/reviews/9/events",
                "pulls/5/comments/1/replies", "issues", "issues/5/comments", "issues/5/labels", "issues/5/assignees",
                "issues/5/reactions", "issues/comments/1/reactions", "actions/workflows/deploy.yml/dispatches",
                "actions/runs/1/rerun", "actions/runs/1/rerun-failed-jobs", "actions/runs/1/cancel", "actions/jobs/1/rerun",
                "releases", "releases/1/assets", "git/refs", "git/blobs", "git/trees", "git/commits", "git/tags",
                "dispatches", "labels", "pulls/5/reviews/9/comments", "pulls/5/merge")
        ] + [
            ("PATCH", rest) for rest in (
                "pulls/5", "pulls/comments/1", "issues/5", "issues/comments/1", "releases/1", "git/refs/heads/feature",
                "git/refs/heads/main", "labels/bug", "pulls/5/reviews")
        ] + [
            ("PUT", rest) for rest in (
                "pulls/5/merge", "pulls/5/update-branch", "issues/5/labels", "contents/README.md", "pulls/5/reviews/9",
                "pulls/5/reviews/9/dismissals", "pulls/5/reviews")
        ] + [
            ("DELETE", rest) for rest in (
                "pulls/comments/1", "issues/comments/1", "issues/5/labels", "issues/5/labels/bug", "issues/5/assignees",
                "pulls/5/requested_reviewers", "git/refs/heads/feature", "actions/caches", "actions/caches/1",
                "actions/artifacts/1", "pulls/5/reviews/9", "pulls/5/reviews")
        ]
        agents = {method: patterns + module.ACCOUNT_WRITES["tyrode-dev"].get(method, []) for method, patterns in module.REPO_WRITES.items()}
        for method, patterns in agents.items():
            for pattern in patterns:
                assert any(wanted == method and re.fullmatch(pattern, rest) for wanted, rest in writes), (method, pattern)
        sent = len(github.api)
        for method, rest in writes:
            status, answer, _ = call(rev, method, f"/repos/tyrode-dev/myParcelle/{rest}", review)
            assert status == 403 and "not a reviewer route" in answer, (method, rest, status, answer)
        # Nor any other read, repository, account, host or GraphQL (whose mutations include a review's).
        for method, path, body, host in (
            ("GET", "/repos/tyrode-dev/myparcelle", b"", "api.github.com"),
            ("GET", "/repos/tyrode-dev/myparcelle/contents/README.md", b"", "api.github.com"),
            ("GET", "/repos/tyrode-dev/myparcelle/pulls/5/files", b"", "api.github.com"),
            ("GET", "/repos/tyrode-dev/myparcelle/actions/secrets", b"", "api.github.com"),
            ("GET", "/orgs/tyrode-dev", b"", "api.github.com"),
            ("GET", "/user", b"", "api.github.com"),
            ("GET", "/search/issues?q=x", b"", "api.github.com"),
            ("GET", "/repositories/4242/pulls/5/reviews", b"", "api.github.com"),
            ("POST", "/repositories/4242/pulls/5/reviews", review, "api.github.com"),
            ("POST", "/repos/tyrode-dev/website/pulls/5/reviews", review, "api.github.com"),
            ("POST", "/repos/atyrode/dotfiles/pulls/5/reviews", review, "api.github.com"),
            ("POST", reviews, review, "uploads.github.com"),
            ("POST", "/graphql", graphql('mutation { addPullRequestReview(input: {pullRequestId: "x", event: APPROVE}) { clientMutationId } }'), "api.github.com"),
            ("POST", "/graphql", graphql("query { viewer { login } }"), "api.github.com"),
        ):
            status, answer, _ = call(rev, method, path, body, host)
            assert status == 403 and "refused" in answer, (method, path, host, status, answer)
        # A review not bound to a full head SHA, or left pending, or not one review object, is refused too.
        for body in (b"", b"not json", b"[]", json.dumps({"event": "APPROVE"}).encode(),
                     json.dumps({"event": "APPROVE", "commit_id": HEAD[:7]}).encode(),
                     json.dumps({"event": "APPROVE", "commit_id": HEAD.upper()}).encode(),
                     json.dumps({"event": "APPROVE", "commit_id": [HEAD]}).encode(),
                     json.dumps({"commit_id": HEAD}).encode(), json.dumps({"event": "PENDING", "commit_id": HEAD}).encode(),
                     json.dumps({"event": ["APPROVE"], "commit_id": HEAD}).encode()):
            status, answer, _ = call(rev, "POST", reviews, body)
            assert status == 400 and "commit_id" in answer, (body, status, answer)
        assert len(github.api) == sent and len(mints()) == 2, (github.api[sent:], mints())
    finally:
        stop(process)
    log.seek(0)
    logged = log.read()
    assert "minted a reviewer token for tyrode-dev" in logged and "reviewer: refused PUT" in logged, logged
    for secret in ("ghs_", "BEGIN", "Bearer"):
        assert secret not in logged, f"{secret!r} logged: {logged}"

    # Another caller, even one that reaches the socket, is refused before GitHub.
    process, _, rev, log = start("other", reviewer(callerUser="nobody"))
    try:
        sent, minted = len(github.api), len(mints())
        status, answer, _ = call(rev, "POST", reviews, review)
        assert status == 403 and "reviewer's caller" in answer, (status, answer)
        assert (len(github.api), len(mints())) == (sent, minted)
    finally:
        stop(process)

    # Without its own key, the socket's health fails and a review is refused: never sent with the agents' App.
    process, _, rev, log = start("keyless", reviewer(keyFile=os.path.join(work, "no-reviewer-key.pem")))
    try:
        sent, calls = len(github.api), len(github.app)
        assert call(rev, "GET", "/health", host="github-agent-broker")[0] == 503
        status, answer, _ = call(rev, "POST", reviews, review)
        # No token without its key: its quota cannot be read, so the floor refuses the review.
        assert status == 503 and "refused" in answer, (status, answer)
        assert (len(github.api), len(github.app)) == (sent, calls), (github.api[sent:], github.app[calls:])
    finally:
        stop(process)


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
            # Minted for the allowed repositories only (GraphQL and search reach no other private repository), with the
            # installation's permissions but the organisation's self-hosted runner write, which an agents' token reads at most.
            assert mints() == [("POST", "/app/installations/11/access_tokens", {"repositories": ["myparcelle"], "permissions": {
                "metadata": "read", "pull_requests": "write", "organization_self_hosted_runners": "read"}})], mints()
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
            assert [entry[1:] for entry in mints()][-2:] == [("/app/installations/22/access_tokens", {"repositories": ["dotfiles"], "permissions": {"metadata": "read", "contents": "write"}})] * 2, mints()
            assert github.api[-1][2] == f"token ghs_22_{github.serial}"
            github.lifetime = 3600
            # The installations are listed once.
            assert [entry for entry in github.app if entry[0] == "GET"] == [("GET", "/app/installations?per_page=100", None)]

            # Writes agents make go on; GraphQL queries are reads, even naming a mutation in a string.
            assert call(org, "POST", "/repos/tyrode-dev/myparcelle/issues/1/comments", b'{"body":"x"}')[0] == 200
            assert github.api[-1][3] == b'{"body":"x"}'
            assert call(org, "POST", "/graphql", graphql('query { search(query: "mutation { deleteRepository }") { issueCount } }'))[0] == 200
            # A chunked body (gh's piped `--input -`) is decoded and sent on with its Content-Length, extensions and
            # trailers dropped; a malformed, ambiguous or oversized one is refused before GitHub.
            assert raw(org, chunked("/repos/tyrode-dev/myparcelle/issues/1/comments", [b'{"bo', b'dy":"piped"}']))[0] == 200
            assert github.api[-1][3] == b'{"body":"piped"}', github.api[-1]
            assert raw(org, chunked("/graphql", [graphql("query { viewer { login } }")]))[0] == 200
            sent = len(github.api)
            for request, status in (
                (chunked("/repos/tyrode-dev/myparcelle/issues/1/comments", [b"{}"], b"Content-Length: 2\r\n"), 400),
                (b"POST /repos/tyrode-dev/myparcelle/issues/1/comments HTTP/1.1\r\nHost: api.github.com\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n{}\r\n0\r\n\r\n", 400),
                (b"POST /repos/tyrode-dev/myparcelle/issues/1/comments HTTP/1.1\r\nHost: api.github.com\r\nTransfer-Encoding: gzip, chunked\r\n\r\n0\r\n\r\n", 501),
                (b"POST /repos/tyrode-dev/myparcelle/issues/1/comments HTTP/1.1\r\nHost: api.github.com\r\nTransfer-Encoding: chunked\r\n\r\n%x\r\n" % (8 * 1024 * 1024 + 1), 413),
                (CHUNK_HEAD + b"Transfer-Encoding: chunked\r\nTransfer-Encoding: identity\r\n\r\n2\r\n{}\r\n0\r\n\r\n", 501),  # duplicate TE
                (CHUNK_HEAD + b"Transfer-Encoding: gzip\r\nContent-Length: 2\r\n\r\n{}", 400),  # CL with any TE
                (CHUNK_HEAD + b"Transfer-Encoding: chunked\r\n\r\n2\n{}\r\n0\r\n\r\n", 400),  # LF size line
                (CHUNK_HEAD + b"Transfer-Encoding: chunked\r\n\r\n2\r\n{}\n0\r\n\r\n", 400),  # LF after data
                (CHUNK_HEAD + b"Transfer-Encoding: chunked\r\n\r\n2\r\n{}\r\n0\r\n", 400),  # EOF before the blank line
                (CHUNK_HEAD + b"Transfer-Encoding: chunked\r\n\r\n2\r\n{}\r\n0\r\nX: " + b"a" * 9000 + b"\r\n\r\n", 400),  # overlong trailer
                (CHUNK_HEAD + b"Transfer-Encoding: chunked\r\n\r\n2\r\n{}\r\n0\r\nnot a header\r\n\r\n", 400),
                (CHUNK_HEAD + b"Transfer-Encoding: chunked\r\n\r\n2\r\n{}\r\n0\r\n: empty name\r\n\r\n", 400),
                (CHUNK_HEAD + b"Transfer-Encoding: chunked\r\n\r\n2\r\n{}\r\n0\r\nBad Name: x\r\n\r\n", 400),
                (CHUNK_HEAD + b"Transfer-Encoding: chunked\r\n\r\n2\r\n{}\r\n0\r\nX: a\x01b\r\n\r\n", 400),
                (CHUNK_HEAD + b"Transfer-Encoding: chunked\r\n\r\n2\r\n{}\r\n0\r\n" + b"X: y\r\n" * 65 + b"\r\n", 400),
                (CHUNK_HEAD + b"Transfer-Encoding: chunked\r\n\r\n9\r\n{}", 400),  # chunk cut short
                (CHUNK_HEAD + b"Content-Length: -1\r\n\r\n{}", 400),
                (CHUNK_HEAD + b"Content-Length: 2\r\nContent-Length: 2\r\n\r\n{}", 400),
                (CHUNK_HEAD + b"Content-Length: 9\r\n\r\n{}", 400),  # body shorter than its length
            ):
                got, answer = raw(org, request)
                assert got == status and "refused" in answer, (request[:80], got, answer)
            assert len(github.api) == sent, github.api[sent:]
            assert call(org, "POST", "/graphql", graphql("mutation($id: ID!) { addComment(input: {subjectId: $id, body: \"x\"}) { clientMutationId } }"))[0] == 200
            assert call(org, "POST", "/repos/tyrode-dev/myparcelle/releases/1/assets?name=a.zip", b"zip", host="uploads.github.com")[0] == 200
            # tyrode-dev's socket alone may delete one Actions artifact (a review capture's, once downloaded).
            assert call(org, "DELETE", "/repos/tyrode-dev/myparcelle/actions/artifacts/123")[0] == 200
            assert github.api[-1][:2] == ("DELETE", "/repos/tyrode-dev/myparcelle/actions/artifacts/123"), github.api[-1]

            # GitHub's pagination links by repository ID read the same allowed repository.
            assert call(org, "GET", "/repositories/4242/pulls/1/files?per_page=100&page=2")[0] == 200
            assert github.api[-1][1] == "/repositories/4242/pulls/1/files?per_page=100&page=2", github.api[-1]
            assert call(org, "GET", "/repositories/4242/pulls/2/files?page=3")[0] == 200
            # The IDs come with the minted token: no lookup spends the installation's quota.
            assert not [entry for entry in github.api if entry[1].lower() == "/repos/tyrode-dev/myparcelle"], github.api
            # A repository of an account the App is not installed on is read with the installation's token, which reaches
            # public ones alone; nothing is written there.
            assert call(org, "GET", "/repos/stencil-hq/ovnfs/releases")[0] == 200
            assert github.api[-1][:2] == ("GET", "/repos/stencil-hq/ovnfs/releases") and github.api[-1][2].startswith("token ghs_11_"), github.api[-1]
            # So is its next page, which GitHub links by ID.
            assert call(org, "GET", "/repositories/9999/releases?page=2")[0] == 200
            # Anything else is refused by the broker and never reaches GitHub.
            sent = len(github.api)
            refused = [
                (org, "POST", "/repos/stencil-hq/ovnfs/issues/1/comments", b'{"body":"x"}', "api.github.com"),
                (org, "PATCH", "/repos/stencil-hq/ovnfs/issues/1", b"{}", "api.github.com"),
                (org, "GET", "/repos/stencil-hq/ovnfs/hooks", b"", "api.github.com"),
                (org, "GET", "/repos/atyrode/dotfiles", b"", "api.github.com"),  # another account's socket
                (org, "GET", "/repos/tyrode-dev/secrets", b"", "api.github.com"),  # not an agents' repository
                (org, "DELETE", "/repos/tyrode-dev/myparcelle", b"", "api.github.com"),
                (user, "DELETE", "/repos/atyrode/dotfiles/actions/artifacts/123", b"", "api.github.com"),  # tyrode-dev's only
                (org, "DELETE", "/repos/tyrode-dev/myparcelle/actions/artifacts", b"", "api.github.com"),
                (org, "DELETE", "/repos/tyrode-dev/myparcelle/actions/artifacts/123/zip", b"", "api.github.com"),
                (org, "DELETE", "/repos/tyrode-dev/myparcelle/actions/runs/1/artifacts", b"", "api.github.com"),
                (org, "DELETE", "/repos/tyrode-dev/myparcelle/actions/runs/1", b"", "api.github.com"),
                (org, "DELETE", "/repositories/4242/actions/artifacts/123", b"", "api.github.com"),
                (org, "PATCH", "/repos/tyrode-dev/myparcelle/git/refs/heads/main", b"{}", "api.github.com"),
                (org, "PUT", "/repos/tyrode-dev/myparcelle/collaborators/x", b"{}", "api.github.com"),
                (org, "POST", "/repos/tyrode-dev/myparcelle/hooks", b"{}", "api.github.com"),
                (org, "GET", "/repos/tyrode-dev/myparcelle/hooks", b"", "api.github.com"),  # administration, even as a read
                (org, "GET", "/repos/tyrode-dev/myparcelle/collaborators/x/permission", b"", "api.github.com"),
                (org, "GET", "/repos/tyrode-dev/myparcelle/actions/secrets", b"", "api.github.com"),
                (org, "GET", "/orgs/atyrode", b"", "api.github.com"),
                # Runner and runner-group administration never goes through an agents' socket.
                (org, "POST", "/orgs/tyrode-dev/actions/runners/generate-jitconfig", b"{}", "api.github.com"),
                (org, "PATCH", "/orgs/tyrode-dev/actions/runner-groups/7", b"{}", "api.github.com"),
                (org, "DELETE", "/orgs/tyrode-dev/actions/runners/1", b"", "api.github.com"),
                (org, "POST", "/repos/tyrode-dev/myparcelle/actions/runners/registration-token", b"", "api.github.com"),
                (org, "GET", "/user", b"", "api.github.com"),
                (org, "PATCH", "/repositories/9999/issues/1", b"{}", "api.github.com"),
                (org, "GET", "/repositories/9999/hooks", b"", "api.github.com"),
                (org, "GET", "/repositories/9999/%68ooks", b"", "api.github.com"),
                (org, "GET", "/repos/tyrode-dev/myparcelle/%68ooks", b"", "api.github.com"),
                (org, "GET", "/repositories/4242/hooks", b"", "api.github.com"),  # administration, by ID too
                (org, "POST", "/repositories/4242/issues/1/comments", b"{}", "api.github.com"),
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

            # Floors, from GitHub's own count: below the reserve only writes go on, and no caller's marker changes that.
            github.remaining = 400
            assert call(org, "POST", "/repos/tyrode-dev/myparcelle/issues/1/comments", b'{"body":"x"}')[0] == 200  # GitHub now says 400
            for auth in (PLACEHOLDER, OLD_MARKER):
                status, answer, headers = call(org, "GET", "/repos/tyrode-dev/myparcelle/pulls", authorization=auth)
                assert status == 429 and "below 500" in answer and headers.get("X-RateLimit-Reset") == str(github.reset), (status, answer, headers)
            assert call(org, "POST", "/repos/tyrode-dev/myparcelle/issues/1/comments", b'{"body":"x"}')[0] == 200
            # Below the emergency floor, only a merge, a release or a production deploy.
            github.remaining = 50
            assert call(org, "POST", "/repos/tyrode-dev/myparcelle/issues/1/comments", b'{"body":"x"}')[0] == 200  # GitHub now says 50
            status, answer, _ = call(org, "POST", "/repos/tyrode-dev/myparcelle/issues/1/comments", b'{"body":"x"}')
            assert status == 429 and "kept for merge" in answer, (status, answer)
            assert call(org, "PUT", "/repos/tyrode-dev/myparcelle/pulls/1/merge", b"{}")[0] == 200
            assert call(org, "POST", "/repos/tyrode-dev/myparcelle/actions/workflows/deploy.yml/dispatches", b'{"ref":"main"}')[0] == 200
            # A higher count in the same window is an older answer: still refused.
            github.remaining = 5000
            assert call(org, "POST", "/repos/tyrode-dev/myparcelle/issues/1/comments", b'{"body":"x"}')[0] == 429
            assert call(org, "PUT", "/repos/tyrode-dev/myparcelle/pulls/1/merge", b"{}")[0] == 200  # GitHub says 5000, same window
            assert call(org, "GET", "/repos/tyrode-dev/myparcelle/pulls")[0] == 429
            # A new window's count replaces it.
            github.reset += 3600
            assert call(org, "PUT", "/repos/tyrode-dev/myparcelle/pulls/1/merge", b"{}")[0] == 200
            assert call(org, "GET", "/repos/tyrode-dev/myparcelle/pulls")[0] == 200
            # An answer without GitHub's count leaves its debit: the request may have spent.
            github.reset += 3600
            github.remaining = 502
            assert call(org, "PUT", "/repos/tyrode-dev/myparcelle/pulls/1/merge", b"{}")[0] == 200  # GitHub says 502
            assert call(org, "GET", "/repos/tyrode-dev/myparcelle/uncounted")[0] == 200
            assert call(org, "GET", "/repos/tyrode-dev/myparcelle/uncounted")[0] == 200
            assert call(org, "GET", "/repos/tyrode-dev/myparcelle/pulls")[0] == 429
            github.reset += 3600
            github.remaining = 5000
            assert call(org, "PUT", "/repos/tyrode-dev/myparcelle/pulls/1/merge", b"{}")[0] == 200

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
        # Nor does the PC registrar without a pool configuration.
        stray = subprocess.run([sys.executable, BROKER, config, f"pc-pool={os.path.join(work, 'y.sock')}"], capture_output=True, text=True, timeout=30)
        assert stray.returncode != 0 and "unconfigured" in stray.stderr, stray
        pool_registrar(base, work)
        reviewer_route(base, work)
    accounting()
    unreadable()
    print("github-agent-broker: ok")


if __name__ == "__main__":
    main()
