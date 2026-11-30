"""TEST-ONLY: the warm image the project will publish, built locally as an OCI layout.

The real image is published by myParcelle's main workflow and pinned by digest
in modules/nixos/myparcelle-ci-images.nix; until it exists (and for a test
that must not depend on it) the rehearsal builds the same shape from a
fixture lockfile: /cache holds a Bun package cache, /home/runner/.bun/bin/bun
the Bun binary, every entry owned by uid/gid 1001. The result is laid out as
the host's archive keeps an image (blobs/sha256/*), so the verifier, the loader
and the slot see exactly what a fetched image would give them.

Usage: wsl-ci-make-warm-image.py OUT_ROOT CACHE_DIR BUN_BINARY
Prints sha256:<manifest digest> (the pin) and leaves OUT_ROOT/<hex> sealed.
"""

import gzip
import hashlib
import io
import json
import os
import shutil
import stat
import sys
import tarfile

out_root, cache, bun = sys.argv[1:4]
UID = 1001


def directory(archive, name):
    info = tarfile.TarInfo(name)
    info.type = tarfile.DIRTYPE
    info.mode = 0o755
    info.uid = info.gid = UID
    archive.addfile(info)


raw = io.BytesIO()
with tarfile.open(fileobj=raw, mode="w", format=tarfile.PAX_FORMAT) as archive:
    for name in ("home", "home/runner", "home/runner/.bun", "home/runner/.bun/bin", "cache"):
        directory(archive, name)
    info = tarfile.TarInfo("home/runner/.bun/bin/bun")
    info.size = os.stat(bun).st_size
    info.mode = 0o755
    info.uid = info.gid = UID
    with open(bun, "rb") as source:
        archive.addfile(info, source)
    root = os.path.realpath(cache)
    for current, directories, files in os.walk(root, followlinks=False):
        directories.sort()
        for name in sorted(files) + directories:
            path = os.path.join(current, name)
            status = os.lstat(path)
            member = tarfile.TarInfo("cache/" + os.path.relpath(path, root))
            member.uid = member.gid = UID
            if stat.S_ISDIR(status.st_mode):
                member.type = tarfile.DIRTYPE
                member.mode = 0o755
                archive.addfile(member)
            elif stat.S_ISREG(status.st_mode):
                member.size = status.st_size
                member.mode = 0o755 if status.st_mode & 0o111 else 0o644
                with open(path, "rb") as source:
                    archive.addfile(member, source)
            elif stat.S_ISLNK(status.st_mode):
                # Bun links each version of a scoped package to its directory by
                # absolute path. Only a link into the cache itself is kept, made
                # relative so that it holds wherever the cache is extracted.
                target = os.path.normpath(os.path.join(os.path.dirname(path), os.readlink(path)))
                if os.path.commonpath([root, target]) != root:
                    raise SystemExit(f"{path}: a link leaving the cache does not belong in a cache image")
                member.type = tarfile.SYMTYPE
                member.linkname = os.path.relpath(target, os.path.dirname(path))
                member.mode = 0o777
                archive.addfile(member)
            else:
                raise SystemExit(f"{path}: only plain files, directories and links inside the cache belong in a cache image")

layer = gzip.compress(raw.getvalue(), compresslevel=6, mtime=0)
diff_id = "sha256:" + hashlib.sha256(raw.getvalue()).hexdigest()
staging = os.path.join(out_root, ".staging")
shutil.rmtree(staging, ignore_errors=True)
blobs = os.path.join(staging, "blobs", "sha256")
os.makedirs(blobs)


def put(data):
    digest = "sha256:" + hashlib.sha256(data).hexdigest()
    with open(os.path.join(blobs, digest[7:]), "wb") as f:
        f.write(data)
    return digest, len(data)


layer_digest, layer_size = put(layer)
config_digest, config_size = put(
    json.dumps({"architecture": "amd64", "os": "linux", "config": {}, "rootfs": {"type": "layers", "diff_ids": [diff_id]}}).encode()
)
manifest = {
    "schemaVersion": 2,
    "mediaType": "application/vnd.oci.image.manifest.v1+json",
    "config": {"mediaType": "application/vnd.oci.image.config.v1+json", "digest": config_digest, "size": config_size},
    "layers": [{"mediaType": "application/vnd.oci.image.layer.v1.tar+gzip", "digest": layer_digest, "size": layer_size}],
}
manifest_digest, manifest_size = put(json.dumps(manifest).encode())
with open(os.path.join(staging, "oci-layout"), "w") as f:
    f.write('{"imageLayoutVersion":"1.0.0"}')
for current, directories, files in os.walk(staging):
    for name in files:
        os.chmod(os.path.join(current, name), 0o444)
    for name in directories:
        os.chmod(os.path.join(current, name), 0o555)
os.chmod(staging, 0o555)
final = os.path.join(out_root, manifest_digest[7:])
shutil.rmtree(final, ignore_errors=True)
os.rename(staging, final)
print(manifest_digest)
print(f"warm image: layer {layer_size} bytes (cache {os.path.getsize(bun)} bun), manifest {manifest_digest}", file=sys.stderr)
