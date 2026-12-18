"""Exercise the packaged release reader over a Unix socket, or serve its GitHub fixture for the SSH VM."""

import base64
import http.client
import json
import os
import pwd
import secrets
import socket
import subprocess
import sys
import tempfile
import threading
import time
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding, rsa

INSTALLATIONS = "/app/installations?per_page=100"
MINT = "/app/installations/1/access_tokens"
RATE = "/rate_limit"
RUNS = "/repos/tyrode-dev/myParcelle/actions/runs"
QUEUED = RUNS + "?event=workflow_dispatch&status=queued&per_page=100"
IN_PROGRESS = RUNS + "?event=workflow_dispatch&status=in_progress&per_page=100"
JOBS = RUNS + "/41/jobs?filter=latest&per_page=100"
READ = "/runs/queued?etag="
ETAG = 'W/"aa~"'  # Contains + when encoded; not form-encoded.
PERMISSIONS = {"actions": "read", "metadata": "read"}
INSTALLATION = {"id": 1, "account": {"login": "tyrode-dev"}, "permissions": PERMISSIONS, "repository_selection": "selected"}
SHA = "a" * 40
RUN = {"id": 41, "event": "workflow_dispatch", "path": ".github/workflows/check.yml", "head_branch": "release-check/" + SHA,
       "head_sha": SHA, "display_title": "check (suite shards: 2)"}
OTHER = {**RUN, "id": 42, "head_branch": "main"}
JOB = {"name": "suite-shard ordinary 1", "status": "queued", "labels": ["self-hosted", "linux", "x64", "ci-shared"]}


def encoded(tag: str) -> str:
    return base64.b64encode(tag.encode()).decode()


def unb64(part: str) -> bytes:
    return base64.urlsafe_b64decode(part + "=" * (-len(part) % 4))


class GitHub(ThreadingHTTPServer):
    def __init__(self, port, issuer, public_key):
        super().__init__(("127.0.0.1", port), Fake)
        self.base = f"http://127.0.0.1:{self.server_port}"
        self.issuer = int(issuer) if issuer.isdigit() else issuer
        self.public_key = public_key
        self.token = secrets.token_hex(24)
        self.private = secrets.token_hex(24)
        self.reset = int(time.time()) + 3600
        self.mint = {"token": self.token, "expires_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(self.reset)),
                     "permissions": PERMISSIONS, "repositories": [{"name": "myParcelle"}]}
        self.calls = []
        self.overrides = {}

    def headers(self, remaining=4999):
        return {"X-RateLimit-Remaining": remaining, "X-RateLimit-Reset": self.reset, "X-RateLimit-Resource": "core"}

    def rate(self, remaining=5000):
        return {"resources": {"core": {"remaining": remaining, "reset": self.reset}}}

    def clean(self, data: bytes):
        for forbidden in (self.token.encode(), self.private.encode(), b"eyJ", b"PRIVATE KEY", b"Traceback"):
            assert forbidden not in data, "credential, upstream-only data or traceback escaped the reader"


class Fake(BaseHTTPRequestHandler):
    server: GitHub

    def log_message(self, *_):
        pass

    def reply(self, status, value, headers=None):
        data = b"" if value is None else value if isinstance(value, bytes) else json.dumps(value).encode()
        self.send_response(status)
        for name, value in (headers or {}).items():
            self.send_header(name, str(value))
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def handle_api(self):
        gh = self.server
        auth = self.headers.get("Authorization", "")
        etag = self.headers.get("If-None-Match")
        gh.calls.append((self.command, self.path, etag))
        assert self.headers["Accept"] == "application/vnd.github+json"
        assert self.headers["X-GitHub-Api-Version"] == "2022-11-28"
        assert self.command == ("POST" if self.path == MINT else "GET")
        if self.path in (INSTALLATIONS, MINT):
            assert auth.startswith("Bearer ") and etag is None
            header, claims, signature = auth.split()[1].split(".")
            gh.public_key.verify(unb64(signature), f"{header}.{claims}".encode(), padding.PKCS1v15(), hashes.SHA256())
            assert json.loads(unb64(header))["alg"] == "RS256"
            payload = json.loads(unb64(claims))
            assert payload["iss"] == gh.issuer and payload["iat"] <= time.time() < payload["exp"] <= time.time() + 600
            if self.path == MINT:
                request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                assert request == {"repositories": ["myParcelle"], "permissions": PERMISSIONS}
        else:
            assert auth == f"token {gh.token}" and self.path in (RATE, QUEUED, IN_PROGRESS, JOBS)
        if self.path in gh.overrides:
            return self.reply(*gh.overrides[self.path])
        if self.path == INSTALLATIONS:
            return self.reply(200, [INSTALLATION])
        if self.path == MINT:
            return self.reply(201, gh.mint)
        if self.path == RATE:
            assert etag is None
            return self.reply(200, gh.rate())
        if etag == ETAG:
            return self.reply(304, None, {"ETag": ETAG})
        key, row = ("jobs", JOB) if self.path == JOBS else ("workflow_runs", RUN if self.path == QUEUED else OTHER)
        self.reply(200, {"total_count": 1, key: [{**row, "url": gh.private, "steps": [gh.private]}], "extra": gh.private},
                   {**gh.headers(), "ETag": ETAG, "X-Private": gh.private})

    do_GET = do_POST = do_DELETE = do_PUT = do_PATCH = handle_api


@contextmanager
def running(gh, work, cfg, *, caller=None, cap=None, **changes):
    gh.calls.clear()
    gh.overrides.clear()
    read = dict(cfg["releaseRead"])
    if caller is not None:
        read["callerUser"] = caller
    if cap is not None:
        read["requestsPerHour"] = cap
    with tempfile.TemporaryDirectory(dir=work) as folder, tempfile.TemporaryFile(dir=work) as log:
        path = Path(folder) / "sock"
        config = Path(folder) / "config"
        config.write_text(json.dumps({**cfg, "releaseRead": read, **changes}))
        process = subprocess.Popen([sys.argv[1], config, f"read-ci-01={path}"], stdout=log, stderr=subprocess.STDOUT)
        try:
            deadline = time.monotonic() + 5
            while not path.exists():
                assert process.poll() is None and time.monotonic() < deadline, "release reader did not start"
                time.sleep(0.01)

            def call(target=READ + "-", expected=200, method="GET", **headers):
                connection = http.client.HTTPConnection("broker")
                connection.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                connection.sock.settimeout(5)
                try:
                    connection.sock.connect(str(path))
                    connection.request(method, target, headers={"Host": "github-agent-broker", **headers})
                    response = connection.getresponse()
                    data = response.read()
                    gh.clean(data + response.headers.as_bytes())
                    assert response.status == expected, (method, target.split("?")[0], expected, response.status)
                    answer = json.loads(data)
                    if expected != 200:
                        assert set(answer) == {"message"} and "Location" not in response.headers
                    return answer
                finally:
                    connection.close()

            yield call
        finally:
            process.terminate()
            process.wait(timeout=5)
            log.seek(0)
            gh.clean(log.read())


def isolation(gh, work, cfg):
    config = work / "bad-config"
    for index, (changes, listener) in enumerate([
        ({"agentSockets": True}, "read-ci-01"), ({"clientId": ""}, "read-ci-01"),
        ({"owners": {"tyrode-dev": ["myParcelle", "another"]}}, "read-ci-01"),
        ({"reviewer": {"appId": "12"}}, "read-ci-01"), ({"registrars": [{}]}, "read-ci-01"),
        ({"pcPool": {"owner": "tyrode-dev"}}, "read-ci-01"), ({}, "tyrode-dev"), ({}, "read-ci-02"),
        ({}, "reviewer"), ({}, "registrar-ci-01"), ({}, "pc-pool"),
    ]):
        config.write_text(json.dumps({**cfg, **changes}))
        result = subprocess.run([sys.argv[1], config, f"{listener}={work}/{index}.sock"], capture_output=True, timeout=5)
        gh.clean(result.stdout + result.stderr)
        assert result.returncode != 0, "unexpected listener enabled"
    other = "nobody" if os.getuid() != pwd.getpwnam("nobody").pw_uid else "root"
    with running(gh, work, cfg, caller=other) as call:
        call(expected=403)
        assert not gh.calls
    with running(gh, work, cfg) as call:
        for method in ("POST", "PUT", "DELETE", "PATCH", "TRACE"):
            call(method=method, expected=501)
        for headers in ({"Host": "api.github.com"}, {"Authorization": gh.private}, {"Content-Length": "1"},
                        {"Transfer-Encoding": "chunked"}, {"If-None-Match": ETAG}, {"X-Forwarded-Host": "api.github.com"}):
            call(expected=403, **headers)
        for target in ("/health", "/runners", "/mint", "/rate_limit", "/graphql", QUEUED, "/runs/queued", "/runs/other?etag=-",
                       "//runs/queued?etag=-", "/jobs/0?etag=-", "/jobs/01?etag=-", "/jobs/12345678901234567?etag=-",
                       "/jobs/41/logs?etag=-", "/jobs/41/artifacts?etag=-", "/jobs/41%2Flogs?etag=-", READ + "-&page=2",
                       READ + "-&etag=-", READ + "x" * 513, READ + "%22", "/" + gh.private):
            call(target, 403)
        for tag in ("garbage", "*=", '"a"\r\nX:1', '"x\t"', '"a""b"', '"x y"', '"é"'):
            call(READ + encoded(tag), 400)
        for invalid in ("Z", "====", "IiJ=", encoded(ETAG).rstrip("=")):
            call(READ + invalid, 400)
        assert not gh.calls, "a rejected request reached GitHub"


def success(gh, work, cfg):
    expected = {"status": 200, "remaining": 4999, "reset": gh.reset, "etag": ETAG}
    with running(gh, work, cfg) as call:
        assert call() == {**expected, "body": {"workflow_runs": [RUN]}}
        assert call("/runs/in_progress?etag=-") == {**expected, "body": {"workflow_runs": [OTHER]}}
        assert call("/jobs/41?etag=-") == {**expected, "body": {"jobs": [{**JOB, "conclusion": None}]}}
        assert call(READ + encoded(ETAG)) == {**expected, "status": 304, "body": None}
        assert gh.calls == [("GET", INSTALLATIONS, None), ("POST", MINT, None), ("GET", RATE, None),
                            ("GET", QUEUED, None), ("GET", IN_PROGRESS, None), ("GET", JOBS, None), ("GET", QUEUED, ETAG)]
        gh.overrides[JOBS] = (304, None, gh.headers(4200))
        assert call('/jobs/41?etag=' + encoded('"strong"')) == {**expected, "etag": "", "remaining": 4200, "status": 304, "body": None}
        assert call(READ + encoded(ETAG))["remaining"] == 4200
        completed = {**JOB, "status": "completed", "conclusion": "success"}
        gh.overrides[JOBS] = (200, {"total_count": 1, "jobs": [completed]}, gh.headers(4199))
        assert call("/jobs/41?etag=-") == {**expected, "remaining": 4199, "etag": "", "body": {"jobs": [completed]}}


def credentials(gh, work, cfg):
    bad = work / "bad-pem"
    with running(gh, work, cfg, keyFile=str(bad)) as call:
        call(expected=502)
        bad.write_text(gh.private)
        call(expected=502)
        assert not gh.calls
    with running(gh, work, cfg) as call:
        for path, code in ((INSTALLATIONS, 200), (MINT, 201), (RATE, 200)):
            gh.overrides[path] = (302, {"message": gh.private}, {"Location": gh.base + "/" + gh.private})
            call(expected=502)
            gh.overrides[path] = (code, b"bad json")
            call(expected=502)
            del gh.overrides[path]
        assert not any(path.endswith(gh.private) for _, path, _ in gh.calls)
    with running(gh, work, cfg) as call:
        for answer in ([], [INSTALLATION, INSTALLATION], [{**INSTALLATION, "account": {"login": "other"}}],
                       [{**INSTALLATION, "permissions": {"actions": "write"}}], [{**INSTALLATION, "repository_selection": "all"}]):
            gh.overrides[INSTALLATIONS] = (200, answer)
            call(expected=502)
        assert all(path == INSTALLATIONS for _, path, _ in gh.calls)
        gh.overrides[INSTALLATIONS] = (200, [{**INSTALLATION, "permissions": {"actions": "read"}}])
        for change in ({"repositories": []}, {"repositories": [{"name": "another"}]}, {"token": ""}, {"token": "x\r\ny"},
                       {"repositories": [{"name": "myParcelle", "full_name": "other/myParcelle"}]}, {"repository_selection": "all"},
                       {"expires_at": "2000-01-01T00:00:00Z"}, {"permissions": {**PERMISSIONS, "contents": "read"}}):
            gh.overrides[MINT] = (201, {**gh.mint, **change})
            call(expected=502)
        assert all(path in (INSTALLATIONS, MINT) for _, path, _ in gh.calls)
        gh.overrides[MINT] = (201, {**gh.mint, "permissions": {"actions": "read"}})
        assert call()["body"] == {"workflow_runs": [RUN]}


def malformed(gh, work, cfg):
    with running(gh, work, cfg) as call:
        runs = {"workflow_runs": [RUN], "total_count": 1}
        headers = gh.headers()
        for status, body, extra in (
            (302, {"message": gh.token}, {"Location": gh.base + "/" + gh.private}), (403, {"message": gh.private}, {}),
            (304, None, {}), (200, b"not json", {}), (200, [], {}), (200, {"workflow_runs": []}, {}),
            (200, {**runs, "total_count": 2}, {}), (200, {**runs, "total_count": True}, {}),
            (200, runs, {"Link": '<' + gh.private + '>; rel="next"'}), (200, runs, {"ETag": "unquoted"}),
            (200, runs, {"ETag": f'"{gh.token}"'}), (200, {**runs, "workflow_runs": [{**RUN, "display_title": gh.token}]}, {}),
            (200, runs, {"ETag": '"' + 'x' * 383 + '"'}), (200, runs, {"X-RateLimit-Resource": "graphql"}),
            (200, runs, {"X-RateLimit-Reset": "bad"}), (200, runs, {"X-RateLimit-Remaining": "-1"}),
        ):
            gh.overrides[QUEUED] = (status, body, {**headers, **extra})
            call(expected=502)
        for extra in ({"ETag": '"other"'}, {"X-RateLimit-Reset": gh.reset}):
            gh.overrides[QUEUED] = (304, None, extra)
            call(READ + encoded(ETAG), 502)
        for change in ({"id": True}, {"id": 10**16}, {"head_sha": "bad"}, {"event": 12}, {"path": None}, {"display_title": []}):
            gh.overrides[QUEUED] = (200, {**runs, "workflow_runs": [{**RUN, **change}]}, headers)
            call(expected=502)
        for jobs in ([{**JOB, "labels": "ci-shared"}], [{**JOB, "labels": [{}]}], [{**JOB, "conclusion": []}],
                     [{**JOB, "status": "bogus"}], [{**JOB, "name": "x\ny"}], [JOB] * 101):
            gh.overrides[JOBS] = (200, {"total_count": len(jobs), "jobs": jobs}, headers)
            call("/jobs/41?etag=-", 502)
        gh.overrides[JOBS] = (200, {"total_count": 2, "jobs": [JOB]}, headers)
        call("/jobs/41?etag=-", 502)
        assert not any(path.endswith(gh.private) for _, path, _ in gh.calls)


def budgets(gh, work, cfg):
    with running(gh, work, cfg, cap=2) as call:
        assert call()["status"] == 200
        assert call(READ + encoded(ETAG))["status"] == 304
        before = len(gh.calls)
        call(expected=429)
        assert len(gh.calls) == before
    with running(gh, work, cfg, floor={"reserve": 500, "emergency": 100}) as call:
        for answer in ({}, gh.rate(True), {"resources": {"core": {"remaining": 5000, "reset": 0}}}):
            gh.overrides[RATE] = (200, answer)
            call(expected=502)
        gh.overrides[RATE] = (200, gh.rate(1000))
        call(expected=429)
        assert all(path in (INSTALLATIONS, MINT, RATE) for _, path, _ in gh.calls)
    with running(gh, work, cfg) as call:
        gh.overrides[RATE] = (200, gh.rate(1001))
        for _ in range(2):
            assert call(READ + encoded(ETAG))["remaining"] == 1001
        gh.overrides[QUEUED] = (200, {"workflow_runs": [], "total_count": 0}, gh.headers(1000))
        assert call()["remaining"] == 1000
        before = len(gh.calls)
        call(expected=429)
        assert len(gh.calls) == before
    with running(gh, work, cfg) as call:
        gh.overrides[RATE] = (200, gh.rate(1001))
        gh.overrides[QUEUED] = (200, {"workflow_runs": [], "total_count": 0})
        call(expected=502)
        before = len(gh.calls)
        call(expected=429)
        assert len(gh.calls) == before, "a response without usable quota headers lost its debit"


def main():
    if sys.argv[1] == "--serve":
        _, _, port, issuer, public = sys.argv
        with GitHub(int(port), issuer, serialization.load_pem_public_key(Path(public).read_bytes())) as gh:
            gh.serve_forever()
        return
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    issuer = "Iv1.release-reader"
    with GitHub(0, issuer, key.public_key()) as gh, tempfile.TemporaryDirectory() as folder:
        work = Path(folder).resolve()
        pem = work / "key.pem"
        with open(os.open(pem, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), "wb") as handle:
            handle.write(key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()))
        cfg = {"api": gh.base, "clientId": issuer, "keyFile": str(pem), "owners": {"tyrode-dev": ["myParcelle"]},
               "floor": {"reserve": 1000, "emergency": 100}, "upstreams": {"api.github.com": gh.base}, "agentSockets": False,
               "releaseRead": {"callerUser": pwd.getpwuid(os.getuid()).pw_name}}
        threading.Thread(target=gh.serve_forever, daemon=True).start()
        try:
            for exercise in (isolation, success, credentials, malformed, budgets):
                exercise(gh, work, cfg)
        finally:
            gh.shutdown()
    print("github-release-read: ok")


if __name__ == "__main__":
    main()
