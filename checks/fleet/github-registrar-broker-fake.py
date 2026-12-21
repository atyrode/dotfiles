"""A fake GitHub for the registrar broker: the App's JWT calls, installation tokens, and one organisation's runner
groups with their runners, stateful (a registration appears in the group, a deletion removes it). It records every
request it gets. Used by github-registrar-broker-test.py in-process and, run as a script, by the VM check:

    python3 github-registrar-broker-fake.py PORT [APP_PUBLIC_KEY.pem]

Its control routes, under /_fake/, are for tests only: GET /_fake/state (the requests, the runners), POST
/_fake/runners (seed runners), POST /_fake/group (change the `ci-hosts` group's settings), POST /_fake/reset.
"""

import base64
import json
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MYPARCELLE = 1244832303
APP_ID = "4711"
INSTALLATION = 11
ORG = "tyrode-dev"
CONFINED = {"id": 12, "name": "ci-hosts", "default": False, "visibility": "selected",
            "allows_public_repositories": False, "restricted_to_workflows": False}
GROUPS = [{"id": 1, "name": "Default", "default": True, "visibility": "all", "allows_public_repositories": True},
          {"id": 9, "name": "pc-pool", "default": False, "visibility": "selected", "allows_public_repositories": False},
          CONFINED]


class State:
    def __init__(self):
        self.lock = threading.Lock()
        self.public_key = None
        self.reset()

    def reset(self):
        self.requests: list[dict] = []  # {"method", "path", "authorization", "body"} of each non-control request
        self.group = dict(CONFINED)
        self.group_repositories = {"total_count": 1, "repositories": [{"id": MYPARCELLE, "name": "myParcelle"}]}
        self.runners: list[dict] = []  # {"id", "name", "status", "busy", "labels", "group"}
        self.minted: dict[str, dict] = {}
        self.next_runner = 500
        self.serial = 0


state = State()


def unb64(part: str) -> bytes:
    return base64.urlsafe_b64decode(part + "=" * (-len(part) % 4))


class Fake(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def _answer(self, status: int, value) -> None:
        data = value if isinstance(value, bytes) else json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _jwt(self) -> None:
        scheme, _, jwt = self.headers.get("Authorization", "").partition(" ")
        assert scheme == "Bearer", scheme
        header, claims, signature = jwt.split(".")
        assert json.loads(unb64(claims))["iss"] == int(APP_ID), claims
        if state.public_key is not None:
            from cryptography.hazmat.primitives import hashes
            from cryptography.hazmat.primitives.asymmetric import padding

            state.public_key.verify(unb64(signature), f"{header}.{claims}".encode(), padding.PKCS1v15(), hashes.SHA256())

    def _handle(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        path = self.path
        data = json.loads(body) if body else None
        with state.lock:
            if path.startswith("/_fake/"):
                self._control(path, data)
                return
            state.requests.append({"method": self.command, "path": path, "authorization": self.headers.get("Authorization", ""),
                                   "body": data})
            if path.startswith("/app/"):
                self._app(path, data)
            else:
                self._api(path, data)

    def _control(self, path: str, data) -> None:
        if path == "/_fake/state":
            self._answer(200, {"requests": state.requests, "runners": state.runners, "minted": state.minted})
        elif path == "/_fake/runners":
            state.runners += data
            self._answer(200, {})
        elif path == "/_fake/group":
            state.group = {**state.group, **data.get("group", {})}
            if "repositories" in data:
                state.group_repositories = data["repositories"]
            self._answer(200, {})
        elif path == "/_fake/reset":
            state.reset()
            self._answer(200, {})
        else:
            self._answer(404, {})

    def _app(self, path: str, data) -> None:
        self._jwt()
        if path == "/app/installations?per_page=100":
            self._answer(200, [{"id": INSTALLATION, "account": {"login": "Tyrode-Dev"},
                                "permissions": {"organization_self_hosted_runners": "write"}}])
        elif path == f"/app/installations/{INSTALLATION}/access_tokens" and self.command == "POST":
            if isinstance(data, dict) and ("repositories" in data or "repository_ids" in data):
                self._answer(422, {"message": "The repositories listed in the request are not accessible by the app"})
                return
            state.serial += 1
            token = f"ghs_{state.serial}"
            state.minted[token] = data
            expires = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() + 3600))
            self._answer(201, {"token": token, "expires_at": expires})
        else:
            self._answer(404, {})

    def _api(self, path: str, data) -> None:
        authorization = self.headers.get("Authorization", "")
        if authorization.removeprefix("token ") not in state.minted:
            self._answer(401, {"message": "Bad credentials"})
            return
        org = f"/orgs/{ORG}/actions"
        group = state.group["id"]
        if path == "/rate_limit":
            limits = {"remaining": 5000, "reset": int(time.time()) + 3600}
            self._answer(200, {"resources": {"core": limits, "graphql": limits}})
        elif path.startswith(f"{org}/runner-groups?per_page=100&page="):
            self._answer(200, {"total_count": len(GROUPS), "runner_groups": [state.group if g["name"] == "ci-hosts" else g for g in GROUPS]})
        elif path == f"{org}/runner-groups/{group}":
            self._answer(200, state.group)
        elif path == f"{org}/runner-groups/{group}/repositories?per_page=100":
            self._answer(200, state.group_repositories)
        elif path.startswith(f"{org}/runner-groups/{group}/runners?per_page=100&page="):
            page = int(path.rsplit("=", 1)[1])
            members = [runner for runner in state.runners if runner["group"] == group]
            listed = [{key: value for key, value in runner.items() if key != "group"} for runner in members[(page - 1) * 100:page * 100]]
            self._answer(200, {"total_count": len(members), "runners": listed})
        elif path == f"{org}/runners/generate-jitconfig" and self.command == "POST":
            state.next_runner += 1
            runner = {"id": state.next_runner, "name": data["name"], "status": "offline", "busy": False,
                      "labels": [{"name": label} for label in data["labels"]], "group": data["runner_group_id"]}
            state.runners.append(runner)
            self._answer(201, {"runner": {"id": runner["id"], "name": runner["name"]}, "encoded_jit_config": "SklUQ09ORklH",
                               "extra": "dropped"})
        elif path.startswith(f"{org}/runners/"):
            runner_id, _, rest = path.removeprefix(f"{org}/runners/").partition("/")
            found = next((runner for runner in state.runners if str(runner["id"]) == runner_id), None)
            if found is None:
                self._answer(404, {"message": "Not Found"})
            elif self.command == "DELETE" and not rest:
                state.runners.remove(found)
                self._answer(204, b"")
            elif self.command == "PUT" and rest == "labels":
                found["labels"] = [{"name": label} for label in data["labels"]]
                self._answer(200, {"labels": found["labels"]})
            else:
                self._answer(404, {})
        else:
            self._answer(404, {"message": f"fake: no route {self.command} {path}"})

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = _handle

    def log_message(self, *_):
        pass


def serve(port: int = 0) -> ThreadingHTTPServer:
    server = ThreadingHTTPServer(("127.0.0.1", port), Fake)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


if __name__ == "__main__":
    if len(sys.argv) > 2:
        from cryptography.hazmat.primitives import serialization

        with open(sys.argv[2], "rb") as handle:
            state.public_key = serialization.load_pem_public_key(handle.read())
    server = ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Fake)
    server.serve_forever()
