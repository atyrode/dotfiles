"""Build the disposable registry's two immutable linux/amd64 OCI layouts."""

import gzip
import hashlib
import io
import json
from pathlib import Path
import sys
import tarfile


def encoded(document):
    return json.dumps(document, sort_keys=True, separators=(",", ":")).encode()


def image(root, name):
    blobs = root / "blobs/sha256"
    blobs.mkdir(parents=True)

    def put(data, media_type):
        digest = hashlib.sha256(data).hexdigest()
        (blobs / digest).write_bytes(data)
        return {"mediaType": media_type, "digest": "sha256:" + digest, "size": len(data)}

    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode="w", format=tarfile.USTAR_FORMAT) as archive:
        for directory in ("cache", "home", "home/runner", "home/runner/.bun", "home/runner/.bun/bin"):
            entry = tarfile.TarInfo(directory)
            entry.type = tarfile.DIRTYPE
            entry.uid = entry.gid = 1001
            entry.mode = 0o755
            archive.addfile(entry)
        # The private payload exceeds the production download bucket's burst.
        length = 2 << 20 if name == "private" else 1024
        payload = hashlib.shake_256(name.encode()).digest(length)
        entry = tarfile.TarInfo("cache/rehearsal-content")
        entry.uid = entry.gid = 1001
        entry.size = len(payload)
        archive.addfile(entry, io.BytesIO(payload))
    layer = raw.getvalue()
    prefix = "application/vnd.oci.image."
    config = put(
        encoded({
            "architecture": "amd64",
            "os": "linux",
            "rootfs": {"type": "layers", "diff_ids": ["sha256:" + hashlib.sha256(layer).hexdigest()]},
        }),
        prefix + "config.v1+json",
    )
    manifest_type = prefix + "manifest.v1+json"
    manifest = put(
        encoded({
            "schemaVersion": 2,
            "mediaType": manifest_type,
            "config": config,
            "layers": [put(gzip.compress(layer, mtime=0), prefix + "layer.v1.tar+gzip")],
        }),
        manifest_type,
    )
    (root / "oci-layout").write_bytes(encoded({"imageLayoutVersion": "1.0.0"}))
    (root / "index.json").write_bytes(encoded({"schemaVersion": 2, "manifests": [manifest]}))
    return manifest["digest"]


root = Path(sys.argv[1])
(root / "pins.json").write_bytes(encoded({name: image(root / name, name) for name in ("public", "private")}))
