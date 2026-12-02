"""What Bun verifies, and what it does not, with a registry on loopback.

The warm set hands every job a Bun package cache (checks/fleet/wsl-ci-warm-test.sh
covers how it is carried). Its safety rests on two facts about Bun itself, which
this test pins with the real binary:

  1. a DOWNLOADED tarball must match the sha512 the lockfile records: a registry
     serving other bytes fails the install and puts nothing in node_modules;
  2. an entry already in the EXTRACTED cache is used as is, never re-hashed: a
     poisoned entry would reach node_modules, so the cache itself must be kept
     read-only and verified outside Bun (a pinned image digest).

If Bun ever starts verifying its cache, fact 2 flips, this test fails, and the
warm set's documentation is to be updated. A third case checks that a warm cache
needs no request at all.

Usage: wsl-ci-bun-integrity-test.py BUN
"""

import base64
import hashlib
import http.server
import io
import json
import os
import subprocess
import sys
import tarfile
import tempfile
import threading

BUN = sys.argv[1]
requests = []


def tarball(body):
    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode="w:gz") as archive:
        for name, data in (("package/package.json", json.dumps({"name": "warmtest", "version": "1.0.0"}).encode()), ("package/index.js", body)):
            info = tarfile.TarInfo(name)
            info.size = len(data)
            info.mtime = 0
            archive.addfile(info, io.BytesIO(data))
    return raw.getvalue()


GENUINE = tarball(b"module.exports = 'genuine';\n")
POISONED = tarball(b"module.exports = 'poisoned';\n")
served = {"tarball": GENUINE}


class Registry(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        requests.append(self.path)
        if self.path == "/warmtest":
            integrity = "sha512-" + base64.b64encode(hashlib.sha512(GENUINE).digest()).decode()
            body = json.dumps(
                {
                    "name": "warmtest",
                    "dist-tags": {"latest": "1.0.0"},
                    "versions": {
                        "1.0.0": {
                            "name": "warmtest",
                            "version": "1.0.0",
                            "dist": {
                                "tarball": f"http://127.0.0.1:{self.server.server_port}/warmtest/-/warmtest-1.0.0.tgz",
                                "integrity": integrity,
                            },
                        }
                    },
                }
            ).encode()
        elif self.path == "/warmtest/-/warmtest-1.0.0.tgz":
            body = served["tarball"]
        else:
            self.send_response(404)
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


server = http.server.HTTPServer(("127.0.0.1", 0), Registry)
threading.Thread(target=server.serve_forever, daemon=True).start()
registry = f"http://127.0.0.1:{server.server_port}/"
root = tempfile.mkdtemp()


def install(project, cache, *flags, registry_url=registry):
    os.makedirs(project, exist_ok=True)
    environment = {
        "PATH": os.environ["PATH"],
        "HOME": root,
        "BUN_INSTALL_CACHE_DIR": cache,
        "BUN_CONFIG_REGISTRY": registry_url,
        "NO_COLOR": "1",
    }
    return subprocess.run([BUN, "install", "--cwd", project, *flags], env=environment, capture_output=True, text=True)


def installed(project):
    path = os.path.join(project, "node_modules", "warmtest", "index.js")
    return open(path).read() if os.path.exists(path) else None


def die(message, *results):
    for result in results:
        print(result.stdout, result.stderr)
    print(f"FAILED: {message}")
    sys.exit(1)


project = os.path.join(root, "project")
os.makedirs(project)
with open(os.path.join(project, "package.json"), "w") as f:
    json.dump({"name": "t", "dependencies": {"warmtest": "1.0.0"}}, f)

# The lockfile comes from the genuine registry, as the project's does.
result = install(project, os.path.join(root, "cache-first"))
if result.returncode != 0 or "genuine" not in (installed(project) or ""):
    die("the genuine package did not install", result)
lock = open(os.path.join(project, "bun.lock")).read()
if "sha512-" not in lock:
    die("the lockfile records no integrity", result)

# 1. A poisoned download is refused, and nothing reaches node_modules.
served["tarball"] = POISONED
subprocess.run(["rm", "-rf", os.path.join(project, "node_modules")], check=True)
result = install(project, os.path.join(root, "cache-poisoned-download"), "--frozen-lockfile")
if result.returncode == 0 or installed(project) is not None or "ntegrity" not in result.stderr + result.stdout:
    die("Bun accepted a tarball that does not match the lockfile", result)
print("PASS: a poisoned download is refused against the lockfile's sha512")

# 2. A poisoned EXTRACTED cache entry is used as is: the limit the warm set works around.
served["tarball"] = GENUINE
cache = os.path.join(root, "cache-extracted")
result = install(project, cache, "--frozen-lockfile")
if result.returncode != 0:
    die("the genuine frozen install failed", result)
entries = [name for name in os.listdir(cache) if name.startswith("warmtest@")]
if len(entries) != 1:
    die(f"unexpected cache layout: {os.listdir(cache)}")
with open(os.path.join(cache, entries[0], "index.js"), "w") as f:
    f.write("module.exports = 'poisoned-cache';\n")
subprocess.run(["rm", "-rf", os.path.join(project, "node_modules")], check=True)
result = install(project, cache, "--frozen-lockfile")
if result.returncode != 0 or installed(project) != "module.exports = 'poisoned-cache';\n":
    die(
        "Bun now rejects (or ignores) a modified cache entry: the warm set's note that its cache is trusted "
        "as is, and kept read-only and verified outside Bun, is out of date",
        result,
    )
print("PASS: a poisoned extracted cache entry is used as is (so the cache is verified outside Bun)")

# 3. A warm cache makes no request. (Bun keys the cache by registry: a cache built from the
# default registry serves the default registry, which is what a job uses.)
subprocess.run(["rm", "-rf", os.path.join(project, "node_modules"), cache], check=True)
result = install(project, cache, "--frozen-lockfile")
if result.returncode != 0:
    die("could not fill a cache", result)
subprocess.run(["rm", "-rf", os.path.join(project, "node_modules")], check=True)
requests.clear()
result = install(project, cache, "--frozen-lockfile")
if result.returncode != 0 or installed(project) != "module.exports = 'genuine';\n" or requests:
    die(f"a warm cache still asked the registry: {requests}", result)
print("PASS: a warm cache is served without a single registry request")
