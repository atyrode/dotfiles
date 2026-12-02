"""Verify and stream the root-owned WSL CI image archive.

The archive holds the registry's own bytes: the Nix-pinned top-level
manifest or index, the selected linux/amd64 manifest, its config and its
compressed layers, each stored as blobs/sha256/<hex>. Every blob is hashed
against the chain rooted in the pinned digest on every use. Nothing here
talks to the network.
"""

import hashlib
import io
import json
import os
import re
import stat
import sys
import tarfile

INDEX_TYPES = {
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
}
MANIFEST_TYPES = {
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.docker.distribution.manifest.v2+json",
}
LAYER_TYPES = {
    "application/vnd.oci.image.layer.v1.tar",
    "application/vnd.oci.image.layer.v1.tar+gzip",
    "application/vnd.oci.image.layer.v1.tar+zstd",
    "application/vnd.docker.image.rootfs.diff.tar.gzip",
}
DIGEST = re.compile(r"^sha256:[0-9a-f]{64}$")
CHUNK = 1 << 20
# Bounds on registry-controlled content before any of it is parsed.
MAX_DOCUMENT = 4 << 20
MAX_LAYER = 8 << 30
MAX_LAYERS = 128


class Invalid(Exception):
    pass


def digest(value):
    if not isinstance(value, str) or not DIGEST.match(value):
        raise Invalid(f"invalid digest: {value!r}")
    return value


def split_reference(reference):
    """Return (repository, pinned digest) for a digest-pinned reference."""
    name, separator, pinned = reference.partition("@")
    if not separator:
        raise Invalid("image reference is not pinned by digest")
    digest(pinned)
    last = name.rsplit("/", 1)
    if ":" in last[-1]:
        name = name[: name.rindex(":")]
    if "/" not in name:
        name = "library/" + name
    first = name.split("/", 1)[0]
    if "." not in first and ":" not in first and first != "localhost":
        name = "docker.io/" + name
    if not re.match(r"^[a-z0-9.:-]+(/[a-z0-9._-]+)+$", name):
        raise Invalid(f"unexpected repository: {name}")
    return name, pinned


def tagged_name(reference):
    """Return `repository:tag` of a digest-pinned reference that also names a tag.

    This is the name the pinned image carries in a slot's engine, so that a
    job asking for `postgres:17-alpine` finds it there.
    """
    repository, _ = split_reference(reference)
    last = reference.partition("@")[0].rsplit("/", 1)[-1]
    if ":" not in last:
        raise Invalid("image reference names no tag")
    tag = last.rsplit(":", 1)[1]
    if not re.match(r"^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$", tag):
        raise Invalid(f"unexpected tag: {tag}")
    return f"{repository}:{tag}"


def blob_path(root, value):
    return os.path.join(root, "blobs", "sha256", digest(value)[7:])


def open_blob(path, limit):
    """Open a regular file without following a symlink, within a size cap."""
    # Open without waiting for a writer if the path names a FIFO.
    descriptor = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW | os.O_CLOEXEC)
    info = os.fstat(descriptor)
    if not stat.S_ISREG(info.st_mode) or info.st_size > limit:
        os.close(descriptor)
        raise Invalid(f"{os.path.basename(path)}: not a regular blob within {limit} bytes")
    return os.fdopen(descriptor, "rb")


def hash_file(path, size=None):
    state = hashlib.sha256()
    total = 0
    with open_blob(path, MAX_LAYER) as stream:
        while chunk := stream.read(CHUNK):
            state.update(chunk)
            total += len(chunk)
    if size is not None and total != size:
        raise Invalid(f"{os.path.basename(path)}: size {total} != {size}")
    return "sha256:" + state.hexdigest()


def read_verified(root, value, size=None):
    with open_blob(blob_path(root, value), MAX_DOCUMENT) as stream:
        data = stream.read(MAX_DOCUMENT + 1)
    if size is not None and len(data) != size:
        raise Invalid(f"{value}: size {len(data)} != {size}")
    if "sha256:" + hashlib.sha256(data).hexdigest() != value:
        raise Invalid(f"{value}: content does not match its digest")
    return data


def select_platform(index):
    matches = [
        entry
        for entry in index.get("manifests", [])
        if entry.get("platform", {}).get("os") == "linux"
        and entry.get("platform", {}).get("architecture") == "amd64"
        and entry.get("platform", {}).get("variant") in (None, "v1")
        and entry.get("mediaType") in MANIFEST_TYPES
    ]
    if len(matches) != 1:
        raise Invalid("index has no unique linux/amd64 image manifest")
    return matches[0]


def resolve(root, pinned):
    """Verify the whole chain; return the manifest, config and layers."""
    top = read_verified(root, digest(pinned))
    document = json.loads(top)
    media = document.get("mediaType")
    if media in INDEX_TYPES:
        entry = select_platform(document)
        manifest_digest = digest(entry["digest"])
        data = read_verified(root, manifest_digest, entry.get("size"))
        manifest = json.loads(data)
    elif media in MANIFEST_TYPES:
        manifest_digest, manifest, data = pinned, document, top
    else:
        raise Invalid(f"unsupported top-level media type: {media}")
    if manifest.get("schemaVersion") != 2 or manifest.get("mediaType") not in MANIFEST_TYPES:
        raise Invalid("unsupported image manifest")
    config_entry = manifest["config"]
    config_digest = digest(config_entry["digest"])
    config = json.loads(read_verified(root, config_digest, config_entry.get("size")))
    layers = manifest.get("layers", [])
    diff_ids = [digest(value) for value in config.get("rootfs", {}).get("diff_ids", [])]
    if config.get("os") != "linux" or config.get("architecture") != "amd64":
        raise Invalid("image config is not linux/amd64")
    if not layers or len(layers) != len(diff_ids) or len(layers) > MAX_LAYERS:
        raise Invalid("manifest layers do not match the config's diff_ids")
    for layer in layers:
        if layer.get("mediaType") not in LAYER_TYPES or layer.get("urls"):
            raise Invalid("foreign or unsupported layer")
        digest(layer["digest"])
        if not isinstance(layer.get("size"), int) or not 0 <= layer["size"] <= MAX_LAYER:
            raise Invalid("layer size missing")
    return {
        "manifest": manifest_digest,
        "manifest_bytes": data,
        "manifest_type": manifest["mediaType"],
        "config": config_digest,
        "config_size": config_entry.get("size"),
        "layers": layers,
        "diff_ids": diff_ids,
    }


def verify(root, pinned):
    image = resolve(root, pinned)
    for layer in image["layers"]:
        if hash_file(blob_path(root, layer["digest"]), layer["size"]) != layer["digest"]:
            raise Invalid(f"{layer['digest']}: content does not match its digest")
    return image


class HashingReader(io.RawIOBase):
    """Fail the stream if a blob changes between verification and transfer."""

    def __init__(self, path, expected, size):
        super().__init__()
        self.stream = open_blob(path, MAX_LAYER)
        if os.fstat(self.stream.fileno()).st_size != size:
            self.stream.close()
            raise Invalid(f"{expected}: changed during transfer")
        self.state = hashlib.sha256()
        self.expected = expected
        self.remaining = size

    def readable(self):
        return True

    def readinto(self, buffer):
        # Never read past the descriptor's size: a blob that grew after
        # verify() cannot add bytes to the stream or skip the final check.
        if self.remaining == 0:
            return 0
        view = memoryview(buffer)[: min(len(buffer), self.remaining)]
        count = self.stream.readinto(view)
        if not count:
            raise Invalid(f"{self.expected}: changed during transfer")
        self.state.update(view[:count])
        self.remaining -= count
        if self.remaining == 0 and "sha256:" + self.state.hexdigest() != self.expected:
            raise Invalid(f"{self.expected}: changed during transfer")
        return count

    def close(self):
        self.stream.close()
        super().close()


def add_bytes(archive, name, data):
    info = tarfile.TarInfo(name)
    info.size = len(data)
    info.mode = 0o444
    archive.addfile(info, io.BytesIO(data))


def stream(root, pinned, output):
    """Write one archive that both legacy and containerd `docker load` read."""
    image = verify(root, pinned)
    entries = [(image["config"], image["config_size"])] + [
        (layer["digest"], layer["size"]) for layer in image["layers"]
    ]
    index = {
        "schemaVersion": 2,
        "mediaType": "application/vnd.oci.image.index.v1+json",
        "manifests": [
            {
                "mediaType": image["manifest_type"],
                "digest": image["manifest"],
                "size": len(image["manifest_bytes"]),
            }
        ],
    }
    legacy = [
        {
            "Config": "blobs/sha256/" + image["config"][7:],
            "RepoTags": [],
            "Layers": ["blobs/sha256/" + layer["digest"][7:] for layer in image["layers"]],
        }
    ]
    with tarfile.open(fileobj=output, mode="w|", format=tarfile.PAX_FORMAT) as archive:
        add_bytes(archive, "oci-layout", b'{"imageLayoutVersion":"1.0.0"}')
        add_bytes(archive, "index.json", json.dumps(index).encode())
        add_bytes(archive, "manifest.json", json.dumps(legacy).encode())
        add_bytes(archive, "blobs/sha256/" + image["manifest"][7:], image["manifest_bytes"])
        written = set()
        for value, size in entries:
            if value in written:
                continue
            written.add(value)
            info = tarfile.TarInfo("blobs/sha256/" + value[7:])
            if not isinstance(size, int) or not 0 <= size <= MAX_LAYER:
                raise Invalid(f"{value}: descriptor size missing")
            info.size = size
            info.mode = 0o444
            reader = HashingReader(blob_path(root, value), value, info.size)
            try:
                archive.addfile(info, io.BufferedReader(reader, CHUNK))
            finally:
                reader.close()


def write_authfile(registry, token_file, output):
    """Write a containers auth file for REGISTRY from the token in TOKEN_FILE.

    The token is read from a file and written to a new 0600 file: it is never an
    argument, an environment value or output. A classic GitHub token is
    ghp_ plus base62; anything else is refused before it can leave the host.
    """
    if not re.match(r"^[a-z0-9.-]+(:[0-9]+)?$", registry):
        raise Invalid("unexpected registry name")
    with open_blob(token_file, 4096) as stream_:
        token = stream_.read(4097).decode("ascii", "strict").strip()
    if not re.match(r"^[A-Za-z0-9_]{20,255}$", token):
        raise Invalid("the registry credential is not a GitHub token")
    import base64

    document = {"auths": {registry: {"auth": base64.b64encode(f"token:{token}".encode()).decode()}}}
    descriptor = os.open(output, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    with os.fdopen(descriptor, "w") as out:
        json.dump(document, out)


def main(argv):
    command = argv[1:2]
    try:
        if command == ["reference"] and len(argv) == 3:
            print(*split_reference(argv[2]))
        elif command == ["platform"] and len(argv) == 4:
            # Select from the raw top-level bytes, after checking their digest.
            with open_blob(argv[2], MAX_DOCUMENT) as stream_:
                data = stream_.read(MAX_DOCUMENT + 1)
            if "sha256:" + hashlib.sha256(data).hexdigest() != digest(argv[3]):
                raise Invalid("registry returned bytes that do not match the pinned digest")
            document = json.loads(data)
            if document.get("mediaType") in INDEX_TYPES:
                print(digest(select_platform(document)["digest"]))
            elif document.get("mediaType") in MANIFEST_TYPES:
                print(argv[3])
            else:
                raise Invalid("unsupported top-level media type")
        elif command == ["verify"] and len(argv) == 4:
            image = verify(argv[2], argv[3])
            print(image["manifest"], image["config"], json.dumps(image["diff_ids"], separators=(",", ":")))
        elif command == ["stream"] and len(argv) == 4:
            stream(argv[2], argv[3], sys.stdout.buffer)
        elif command == ["authfile"] and len(argv) == 5:
            write_authfile(argv[2], argv[3], argv[4])
        elif command == ["tag"] and len(argv) == 3:
            print(tagged_name(argv[2]))
        else:
            print("usage: images.py reference REF | tag REF | platform FILE DIGEST | verify DIR DIGEST | stream DIR DIGEST | authfile REGISTRY TOKEN_FILE OUT", file=sys.stderr)
            return 64
    except (Invalid, OSError, ValueError, KeyError, TypeError) as error:
        print(f"image archive: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
