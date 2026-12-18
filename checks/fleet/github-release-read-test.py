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
INVENTORY = "/installation/repositories?per_page=2"
PROOF_MINT = "metadata mint"
PROOF_RATE = "metadata quota"
RATE = "/rate_limit"
RUNS = "/repos/tyrode-dev/myParcelle/actions/runs"
QUEUED = RUNS + "?event=workflow_dispatch&status=queued&per_page=100"
IN_PROGRESS = RUNS + "?event=workflow_dispatch&status=in_progress&per_page=100"
JOBS = RUNS + "/41/jobs?filter=latest&per_page=100"
READ = "/runs/queued?etag="
ETAG = 'W/"aa~"'  # Contains + when encoded; not form-encoded.
PERMISSIONS = {"actions": "read", "metadata": "read"}
PROOF_REQUEST = {"permissions": {"metadata": "read"}}
SCOPED_REQUEST = {"permissions": PERMISSIONS, "repository_ids": [1244832303]}
ACCOUNT = {"id": 11, "login": "tyrode-dev", "type": "Organization"}
INSTALLATION = {"id": 1, "account": ACCOUNT, "target_type": "Organization", "target_id": 11,
                "permissions": PERMISSIONS, "repository_selection": "selected"}
REPO = {"id": 1244832303, "name": "myParcelle", "full_name": "tyrode-dev/myParcelle", "owner": ACCOUNT}
AUDIENCE = {"total_count": 1, "repositories": [REPO]}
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
        expires = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(self.reset))
        # Unlike the installation itself, a mint need not echo repository_selection.
        self.proof = {"token": secrets.token_hex(24), "expires_at": expires, "permissions": {"metadata": "read"}}
        self.mint = {"token": self.token, "expires_at": expires, "permissions": PERMISSIONS, "repositories": [REPO]}
        self.mints = []
        self.calls = []
        self.overrides = {}

    def headers(self, remaining=4999):
        return {"X-RateLimit-Remaining": remaining, "X-RateLimit-Reset": self.reset, "X-RateLimit-Resource": "core"}

    def rate(self, remaining=5000):
        return {"resources": {"core": {"remaining": remaining, "reset": self.reset}}}

    def clean(self, data: bytes):
        for forbidden in (self.token.encode(), self.proof["token"].encode(), self.private.encode(), b"eyJ", b"PRIVATE KEY", b"Traceback"):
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
        route = self.path
        if self.path in (INSTALLATIONS, MINT):
            assert auth.startswith("Bearer ") and etag is None
            header, claims, signature = auth.split()[1].split(".")
            gh.public_key.verify(unb64(signature), f"{header}.{claims}".encode(), padding.PKCS1v15(), hashes.SHA256())
            assert json.loads(unb64(header))["alg"] == "RS256"
            payload = json.loads(unb64(claims))
            assert payload["iss"] == gh.issuer and payload["iat"] <= time.time() < payload["exp"] <= time.time() + 600
            if self.path == MINT:
                request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                gh.mints.append(request)
                if request == PROOF_REQUEST:
                    route = PROOF_MINT
                else:
                    assert request == SCOPED_REQUEST
        elif auth == f"token {gh.proof['token']}":
            assert etag is None and self.path in (RATE, INVENTORY)
            if self.path == RATE:
                route = PROOF_RATE
        else:
            assert auth == f"token {gh.token}" and self.path in (RATE, QUEUED, IN_PROGRESS, JOBS)
        if route in gh.overrides:
            return self.reply(*gh.overrides[route])
        if route == PROOF_MINT:
            return self.reply(201, gh.proof)
        if route == PROOF_RATE:
            return self.reply(200, gh.rate(5001))
        if route == INVENTORY:
            return self.reply(200, AUDIENCE)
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
    gh.mints.clear()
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
        for target in ("/health", "/runners", "/mint", RATE, INVENTORY, "/graphql", QUEUED, "/runs/queued", "/runs/other?etag=-",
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
                            ("GET", INVENTORY, None), ("POST", MINT, None), ("GET", RATE, None),
                            ("GET", QUEUED, None), ("GET", IN_PROGRESS, None), ("GET", JOBS, None), ("GET", QUEUED, ETAG)]
        assert gh.mints == [PROOF_REQUEST, SCOPED_REQUEST]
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
        for path, code in ((INSTALLATIONS, 200), (PROOF_MINT, 201), (PROOF_RATE, 200), (INVENTORY, 200), (MINT, 201), (RATE, 200)):
            gh.overrides[path] = (302, {"message": gh.private}, {"Location": gh.base + "/" + gh.private})
            call(expected=502)
            gh.overrides[path] = (code, b"bad json")
            call(expected=502)
            del gh.overrides[path]
        assert not any(path.endswith(gh.private) for _, path, _ in gh.calls)


def audience(gh, work, cfg):
    # A narrowed Actions mint would hide an installation that also reaches another repository.
    # Check every refusal at its own boundary, including the absence of any later mint or data request.
    with running(gh, work, cfg) as call:
        def reject(route, value, headers=None, status=502):
            gh.calls.clear()
            gh.mints.clear()
            gh.overrides[route] = (201 if route in (PROOF_MINT, MINT) else 200, value, headers)
            call(expected=status)
            del gh.overrides[route]
            steps = [INSTALLATIONS, PROOF_MINT, PROOF_RATE, INVENTORY, MINT]
            expected = steps[:steps.index(route) + 1]
            paths = [MINT if step == PROOF_MINT else RATE if step == PROOF_RATE else step for step in expected]
            assert [path for _, path, _ in gh.calls] == paths, "read continued past invalid proof"
            assert gh.mints == [PROOF_REQUEST, SCOPED_REQUEST][:paths.count(MINT)]

        def missing(record, *keys):
            for key in keys:
                yield {name: value for name, value in record.items() if name != key}

        reject(INSTALLATIONS, [])
        reject(INSTALLATIONS, [INSTALLATION, INSTALLATION])
        for installation in missing(INSTALLATION, "account", "target_id", "target_type", "repository_selection", "permissions"):
            reject(INSTALLATIONS, [installation])
        for change in ({"account": {**ACCOUNT, "login": "other"}}, {"account": {**ACCOUNT, "type": "User"}},
                       {"account": {"login": "tyrode-dev", "id": 11}}, {"target_type": "User"}, {"target_id": 12},
                       {"permissions": {"metadata": "read"}}, {"permissions": {**PERMISSIONS, "actions": "write"}},
                       {"permissions": {**PERMISSIONS, "contents": "read"}}, {"repository_selection": "all"}):
            reject(INSTALLATIONS, [{**INSTALLATION, **change}])
        for minted in missing(gh.proof, "permissions", "token"):
            reject(PROOF_MINT, minted)
        for change in ({"permissions": PERMISSIONS}, {"permissions": {"metadata": "write"}}, {"repository_selection": "all"},
                       {"permissions": {}}, {"repository_selection": None},
                       {"repositories": [REPO, REPO]}, {"token": ""}, {"expires_at": "2000-01-01T00:00:00Z"}):
            reject(PROOF_MINT, {**gh.proof, **change})
        reject(PROOF_RATE, {})
        reject(INVENTORY, AUDIENCE, {"Link": '<' + gh.private + '>; rel="next"'})
        for inventory in missing(AUDIENCE, "total_count", "repositories"):
            reject(INVENTORY, inventory)
        extra = {**REPO, "id": 42, "name": "another", "full_name": "tyrode-dev/another"}
        for change in ({"total_count": 2, "repositories": [REPO, extra]}, {"total_count": 2}, {"total_count": True},
                       {"repositories": [REPO, extra]}, {"repositories": []}, {"repository_selection": "all"}):
            reject(INVENTORY, {**AUDIENCE, **change})
        wrong = [{**REPO, **change} for change in (
            {"id": 42}, {"id": float(REPO["id"])}, {"name": "renamed"}, {"full_name": "other/myParcelle"},
            {"owner": {**ACCOUNT, "id": 42}}, {"owner": {**ACCOUNT, "login": "other"}}, {"owner": {**ACCOUNT, "type": "User"}},
            {"owner": None}, {"owner": {"login": "tyrode-dev", "type": None}},
        )]
        for repo in (*missing(REPO, "id", "name", "full_name"), *wrong):
            reject(INVENTORY, {**AUDIENCE, "repositories": [repo]})
            reject(MINT, {**gh.mint, "repositories": [repo]})
        for minted in missing(gh.mint, "permissions", "repositories", "token"):
            reject(MINT, minted)
        for change in ({"repositories": []}, {"repositories": [REPO, extra]}, {"token": ""}, {"token": "x\r\ny"},
                       {"token": gh.proof["token"]}, {"repository_selection": "all"}, {"repository_selection": None},
                       {"permissions": {"metadata": "read"}}, {"permissions": {**PERMISSIONS, "metadata": "write"}},
                       {"expires_at": "2000-01-01T00:00:00Z"}, {"permissions": {**PERMISSIONS, "contents": "read"}}):
            reject(MINT, {**gh.mint, **change})
        reject(PROOF_RATE, gh.rate(1000), status=429)

    with running(gh, work, cfg) as call:
        # The installation target and the repo's ID and full name are positive evidence even if the
        # response omits the redundant owner object. Metadata read can be implicit alongside Actions.
        implicit = {"actions": "read"}
        repositories = [{key: value for key, value in REPO.items() if key != "owner"}]
        gh.overrides[INSTALLATIONS] = (200, [{**INSTALLATION, "permissions": implicit}])
        gh.overrides[PROOF_MINT] = (201, {**gh.proof, "repository_selection": "selected"})
        gh.overrides[INVENTORY] = (200, {**AUDIENCE, "repositories": repositories})
        gh.overrides[MINT] = (201, {**gh.mint, "repository_selection": "selected", "repositories": repositories,
                                   "permissions": implicit})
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
        assert all(path in (INSTALLATIONS, MINT, INVENTORY, RATE) for _, path, _ in gh.calls)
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
            for exercise in (isolation, success, credentials, audience, malformed, budgets):
                exercise(gh, work, cfg)
        finally:
            gh.shutdown()
    print("github-release-read: ok")


if __name__ == "__main__":
    main()
