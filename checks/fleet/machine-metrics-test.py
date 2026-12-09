"""machine-metrics: the per-minute measures and the signature the admin verifies (website admin, socle.ingest/v1)."""

import base64
import importlib.util
import json
from pathlib import Path
import sys
import tempfile
import urllib.request

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from cryptography.hazmat.primitives.serialization import Encoding, NoEncryption, PrivateFormat, PublicFormat

spec = importlib.util.spec_from_file_location("metrics", sys.argv[1])
metrics = importlib.util.module_from_spec(spec)
spec.loader.exec_module(metrics)
TICKS = metrics.TICKS

# CPU over the interval: a process's ticks since the previous run; a reused pid (another start time) counts from its
# start; the first run knows no share at all.
now = {"10": ["5", 3 * TICKS, 100, "bun"], "11": ["6", TICKS, 50, "bun"], "12": ["9", 0, 900, "postgres"]}
before = {"10": ["5", TICKS], "11": ["1", 40 * TICKS]}
top = metrics.group_processes(now, before, 10.0)
assert top["cpu"][0] == {"name": "bun", "count": 2, "cpuPct": 30.0, "rssBytes": 150}, top
assert [group["name"] for group in top["memory"]] == ["postgres", "bun"], top
first = metrics.group_processes(now, {}, None)
assert first["cpu"] == [] and first["memory"][1]["cpuPct"] is None, first

assert metrics.label("Web Content<x>\x01") == "Web Content?x??", metrics.label("Web Content<x>\x01")

with tempfile.TemporaryDirectory() as directory:
    relay = Path(directory) / "status.json"
    relay.write_text(json.dumps({
        "generatedAt": "2031-02-01T00:00:00Z",
        "pullRequests": [
            {"isDraft": False, "verdict": "passing", "queue": {"position": 1, "state": "QUEUED"}},
            {"isDraft": False, "verdict": "failing", "queue": None},
            {"isDraft": True, "verdict": "passing", "queue": None},
        ],
        "runs": [{"status": "queued"}, {"status": "in_progress"}, {"status": "completed"}],
    }))
    assert metrics.read_relay(str(relay)) == {
        "generatedAt": "2031-02-01T00:00:00Z", "open": 3, "draft": 1, "ready": 1, "failing": 1, "pending": 0,
        "mergeQueue": 1, "runsQueued": 1, "runsInProgress": 1,
    }, metrics.read_relay(str(relay))
    relay.write_text("{")
    assert metrics.read_relay(str(relay)) is None

    # The signed bytes are the admin's: format, audience, key id and timestamp, each with a line feed, then the body;
    # the timestamp never repeats.
    key = Ed25519PrivateKey.generate()
    key_file = Path(directory) / "key"
    key_file.write_bytes(key.private_bytes(Encoding.PEM, PrivateFormat.PKCS8, NoEncryption()))
    sent = []

    class Answer:
        def __enter__(self):
            return self

        def __exit__(self, *_):
            return False

    def urlopen(request, timeout):
        sent.append(request)
        return Answer()

    urllib.request.urlopen = urlopen
    config = {"endpoint": "https://admin.example.test/api/machines/ingest", "keyId": "ci-01-metrics", "signingKeyFile": str(key_file)}
    stamp = metrics.post(config, {"schema": 1}, 4_000_000_000)
    assert stamp == 4_000_000_001, stamp
    request = sent[0]
    headers = {name.lower(): value for name, value in request.header_items()}
    assert headers["x-socle-key"] == "ci-01-metrics" and headers["x-socle-timestamp"] == str(stamp), headers
    assert headers["content-length"] == str(len(request.data)), headers
    signed = f"socle.ingest/v1\n{config['endpoint']}\nci-01-metrics\n{stamp}\n".encode() + request.data
    key.public_key().verify(base64.b64decode(headers["x-socle-signature"]), signed)
    raw = key.public_key().public_bytes(Encoding.Raw, PublicFormat.Raw)
    assert len(raw) == 32

print("machine-metrics: ok")
