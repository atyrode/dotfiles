"""github-reviewer-review, the one command the operator's account runs as the
reviewer account, against a fake broker socket: what it refuses before any
request, that it sends one review bound to the head examined and never to a
head the pull request has left, and what it does with the broker's refusals.

    python3 github-reviewer-review-test.py WRAPPER SOCKET
"""

import json
import os
import subprocess
import sys
import threading
from http.server import BaseHTTPRequestHandler
from socketserver import ThreadingMixIn, UnixStreamServer

WRAPPER, SOCKET = sys.argv[1], sys.argv[2]
HEAD = "9a2623384cbe5709ffbe59bd996a963ab6ad5660"
OTHER = "0123456789abcdef0123456789abcdef01234567"
PATH = "/repos/tyrode-dev/myParcelle/pulls/5853"

# What the fake GitHub answers, and what reached it.
pull = {"state": "open", "head": {"sha": HEAD}}
answers = {}
requests = []


class Server(ThreadingMixIn, UnixStreamServer):
    daemon_threads = True


class Handler(BaseHTTPRequestHandler):
    def respond(self, status, payload):
        body = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def handle_any(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length)
        requests.append((self.command, self.path, self.headers.get("Host"), json.loads(body) if body else None))
        if self.command == "GET" and self.path == PATH:
            self.respond(*answers.get("GET", (200, pull)))
        elif self.command == "POST" and self.path == PATH + "/reviews":
            self.respond(*answers.get("POST", (200, {
                "id": 6349311832, "state": "COMMENTED", "commit_id": json.loads(body)["commit_id"],
                "html_url": "https://github.com/tyrode-dev/myParcelle/pull/5853#pullrequestreview-6349311832"})))
        else:
            self.respond(403, {"message": f"{self.command} {self.path} is not a reviewer route"})

    do_GET = do_POST = do_PUT = do_DELETE = handle_any

    def log_message(self, *_):
        pass


if os.path.exists(SOCKET):
    os.unlink(SOCKET)
server = Server(SOCKET, Handler)
threading.Thread(target=server.serve_forever, daemon=True).start()


def run(*args, body="Outcome review: area, no defect found."):
    del requests[:]
    answers.clear()
    pull.update({"state": "open", "head": {"sha": HEAD}})
    return lambda **overrides: invoke(args, body, overrides)


def invoke(args, body, overrides):
    if "pull" in overrides:
        pull.update(overrides["pull"])
    answers.update(overrides.get("answers", {}))
    done = subprocess.run([WRAPPER, *args], input=body.encode(), capture_output=True, env={"SUDO_USER": "alex", "PATH": os.environ["PATH"]})
    return done.returncode, done.stdout.decode(), done.stderr.decode()


def refused(args, body="Outcome review: area, no defect found.", **overrides):
    code, out, err = run(*args, body=body)(**overrides)
    assert code != 0 and not out, (args, code, out, err)
    return err


# A review: one read of the pull request, then one review naming the event and the exact head.
code, out, err = run("5853", HEAD, "COMMENT", body='Trial: "quotes", \\ and\nnew lines — é \u0001')()
assert code == 0 and err == "", (code, out, err)
assert out == f"review 6349311832 COMMENTED on {HEAD}: https://github.com/tyrode-dev/myParcelle/pull/5853#pullrequestreview-6349311832\n", out
assert [(c, p, h) for c, p, h, _ in requests] == [("GET", PATH, "api.github.com"), ("POST", PATH + "/reviews", "api.github.com")], requests
assert requests[1][3] == {"event": "COMMENT", "commit_id": HEAD, "body": 'Trial: "quotes", \\ and\nnew lines — é \u0001'}, requests[1][3]
for event in ("APPROVE", "REQUEST_CHANGES"):
    assert run("5853", HEAD, event)()[0] == 0 and requests[1][3]["event"] == event
# A body is what stdin says, whitespace at its ends included, up to the limit.
assert run("5853", HEAD, "COMMENT", body="x" * 60000)()[0] == 0 and len(requests[1][3]["body"]) == 60000

# Refused before any request: arguments and body.
for args in (
    (), ("5853",), ("5853", HEAD), ("5853", HEAD, "COMMENT", "extra"),
    ("0", HEAD, "COMMENT"), ("-1", HEAD, "COMMENT"), ("5853/merge", HEAD, "COMMENT"), ("../5853", HEAD, "COMMENT"),
    ("1234567890", HEAD, "COMMENT"),
    ("5853", HEAD[:12], "COMMENT"), ("5853", HEAD + "0", "COMMENT"), ("5853", HEAD.upper(), "COMMENT"),
    ("5853", "main", "COMMENT"), ("5853", HEAD, "approve"), ("5853", HEAD, "DISMISS"), ("5853", HEAD, "PENDING"), ("5853", HEAD, ""),
):
    refused(args)
    assert requests == [], (args, requests)
refused(("5853", HEAD, "APPROVE"), body="")
refused(("5853", HEAD, "APPROVE"), body=" \n\t\n")
assert "empty" in refused(("5853", HEAD, "APPROVE"), body="")
assert "over 60000" in refused(("5853", HEAD, "APPROVE"), body="x" * 60001)
assert requests == [], requests

# A head the pull request has left, or a pull request that is not open: read, then refused, nothing submitted.
assert "not 9a2623384cbe" in refused(("5853", HEAD, "APPROVE"), pull={"head": {"sha": OTHER}})
assert [c for c, *_ in requests] == ["GET"], requests
assert "is closed" in refused(("5853", HEAD, "APPROVE"), pull={"state": "closed"})
assert [c for c, *_ in requests] == ["GET"], requests

# The broker's or GitHub's refusals reach the caller, and nothing is reported submitted.
err = refused(("5853", HEAD, "APPROVE"), answers={"GET": (404, {"message": "Not Found"})})
assert "reading pull request #5853 answered 404: Not Found" in err, err
err = refused(("5853", HEAD, "APPROVE"), answers={"POST": (422, {"message": "Unprocessable Entity"})})
assert "submitting the review of #5853 answered 422: Unprocessable Entity" in err, err
assert [c for c, *_ in requests] == ["GET", "POST"], requests
err = refused(("5853", HEAD, "APPROVE"), answers={"POST": (502, "not an object")})
assert "answered 502" in err, err

# No broker, no review.
server.shutdown()
server.server_close()
os.unlink(SOCKET)
err = refused(("5853", HEAD, "APPROVE"))
assert "did not answer" in err, err
print("github-reviewer-review: ok")
