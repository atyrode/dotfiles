#!/usr/bin/env python3
"""Stand-ins behind and beside the development gate: dev, its Keycloak, the preview
router, the webhook receiver, and Google. The first four record what reached them."""

import base64
import json
import socket
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, quote, urlsplit

CLIENT = "321535103600-fixture.apps.googleusercontent.com"
EXPECTED = "GOCSPX-" + "fixture_" * 4
RETURN = "https://myparcelle.tyrode.dev/oauth2/callback"
SEEN = Path("/tmp/seen")


class Site(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def answer(self, status, body="", **headers):
        self.send_response(status)
        for name, value in headers.items():
            self.send_header(name, value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body.encode())

    def do_POST(self):
        self.do_GET()

    def do_DELETE(self):
        self.do_GET()

    def do_GET(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0)).decode()
        self.serve(self.server.server_port, urlsplit(self.path), body)

    def serve(self, port, url, _body):
        with SEEN.open("a") as seen:
            seen.write(json.dumps({"port": port, "path": self.path, "headers": self.headers.items()}) + "\n")
        if self.headers.get("X-Test-Down"):
            self.connection.shutdown(socket.SHUT_RDWR)
        elif port == 4310:
            self.answer(401, "bad signature")
        elif port == 8082 and Path("/tmp/keycloak-down").exists():
            self.answer(503)
        elif url.path.endswith("/openid-connect/token"):
            self.answer(400, '{"error":"unsupported_grant_type"}')
        elif port == 4173 and url.path == "/api/v1/auth/guard":
            # As the application: the raw address decides, and a user is enough outside /admin/.
            allowed = ("role=admin",) if self.headers.get("X-Forwarded-Uri", "").startswith("/admin/") else ("role=admin", "role=user")
            self.answer(204 if any(role in self.headers.get("Cookie", "") for role in allowed) else 401)
        else:
            self.answer(200, f"site {port}")


class Google(Site):
    """Signs in whoever the test names in X-Test-Person; Google's own pages otherwise."""

    def serve(self, _port, url, body):
        if url.path.endswith("/tokeninfo"):
            return self.answer(200, "{}")
        if url.path.endswith("/token"):
            form = {name: values[0] for name, values in parse_qs(body).items()}
            if (form["client_id"], form["client_secret"]) != (CLIENT, EXPECTED):
                return self.answer(401, '{"error":"invalid_client"}')
            if "@" not in form["code"]:
                return self.answer(400, '{"error":"invalid_grant"}')
            claims = {"iss": "https://accounts.google.com", "aud": CLIENT, "sub": "1", "email": form["code"], "email_verified": True}
            part = lambda value: base64.urlsafe_b64encode(json.dumps(value).encode()).rstrip(b"=").decode()
            token = {
                "access_token": "google-token-fixture",
                "token_type": "Bearer",
                "expires_in": 1,
                "id_token": f"{part({'alg': 'none'})}.{part(claims)}.x",
            }
            return self.answer(200, json.dumps(token), **{"Content-Type": "application/json"})
        query = {name: values[0] for name, values in parse_qs(url.query).items()}
        if (query.get("client_id"), query.get("redirect_uri")) != (CLIENT, RETURN):
            return self.answer(302, Location="https://accounts.google.com/signin/oauth/error?authError=x")
        person = self.headers.get("X-Test-Person")
        if not person:
            return self.answer(302, Location="https://accounts.google.com/v3/signin/identifier")
        self.answer(302, Location=f"{RETURN}?code={person}&state={quote(query['state'], safe=':')}")


for port, handler in ((4173, Site), (4300, Site), (4310, Site), (8026, Site), (8082, Site), (5000, Google)):
    server = ThreadingHTTPServer(("127.0.0.1", port), handler)
    threading.Thread(target=server.serve_forever).start()
