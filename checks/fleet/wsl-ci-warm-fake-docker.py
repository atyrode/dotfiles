"""A fake docker for the warm-set test (wsl-ci-warm-test.sh).

Usage: warm-fake-docker.py DOCKER_ARGS...   (state in $FAKE_STATE)

Models just what the warm functions ask: `load` reads the archive the
verifier streams and registers the image it carries (by manifest digest) in
the engine it was addressed to, `image inspect` answers from the layer map the
test wrote, and every other call is appended to $FAKE_STATE/calls so the test
can assert on the exact sequence.
"""

import json
import os
import sys
import tarfile

state = os.environ["FAKE_STATE"]
args = sys.argv[1:]
if args[0] == "--host":
    args = args[2:]
with open(os.path.join(state, "calls"), "a") as log:
    log.write(" ".join(args) + "\n")
scope = "outer"
if args[0] == "exec":
    args = args[1:]
    if args[0] == "-i":
        args = args[1:]
    if args[0] == "dind" and args[1] == "docker":
        scope = "nested"
        args = args[2:]
        if args[0] == "--host":
            args = args[2:]
command = args[0]


def loaded(name):
    path = os.path.join(state, f"{name}.loaded")
    return open(path).read().split() if os.path.exists(path) else []


def layers():
    return dict(line.split(" ", 1) for line in open(os.path.join(state, "layers")).read().splitlines())


if command == "load":
    manifest = None
    # Read the whole stream: a producer that fails must see its failure.
    with tarfile.open(fileobj=sys.stdin.buffer, mode="r|") as archive:
        for member in archive:
            if member.name == "index.json":
                manifest = json.load(archive.extractfile(member))["manifests"][0]["digest"]
            elif member.isfile():
                stream = archive.extractfile(member)
                while stream.read(1 << 20):
                    pass
    with open(os.path.join(state, f"{scope}.loaded"), "a") as out:
        out.write(manifest + "\n")
elif command == "image" and args[1] == "inspect":
    target = args[-1]
    if target not in loaded(scope):
        sys.exit(1)
    print(target, layers()[target])
elif command == "tag":
    with open(os.path.join(state, "tags"), "a") as out:
        out.write(f"{scope} {args[1]} {args[2]}\n")
    if args[1] not in loaded(scope):
        sys.exit(1)
elif command == "create":
    with open(os.path.join(state, "created"), "a") as out:
        out.write(" ".join(args[1:]) + "\n")
elif command == "cp" and args[1].startswith("warm:"):
    import io

    data = b"cache entry"
    info = tarfile.TarInfo("ms@2.1.3@@@1/index.js")
    info.size = len(data)
    with tarfile.open(fileobj=sys.stdout.buffer, mode="w|") as archive:
        archive.addfile(info, io.BytesIO(data))
elif command == "cp" and args[1] == "-":
    with open(os.path.join(state, "copied"), "ab") as out:
        out.write(args[2].encode() + b" " + sys.stdin.buffer.read() + b"\n")
elif command == "run":
    with open(os.path.join(state, "extracted"), "ab") as out:
        out.write(sys.stdin.buffer.read())
elif command in ("rm", "start"):
    pass
else:
    print(f"fake docker: unexpected {args}", file=sys.stderr)
    sys.exit(2)
