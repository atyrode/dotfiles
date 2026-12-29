"""Apply declared leaves to a writable JSON or YAML settings file."""

import argparse
from decimal import Decimal
import errno
from functools import cache
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys
import tempfile


def is_link(info):
    return stat.S_ISLNK(info.st_mode) or bool(
        getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT
    )


def read_target(path):
    try:
        info = path.lstat()
    except FileNotFoundError:
        return None, None
    if not stat.S_ISREG(info.st_mode) or is_link(info):
        raise ValueError(f"{path}: expected a real regular file")
    if not info.st_mode & 0o444 or not os.access(path, os.R_OK):
        raise ValueError(f"{path}: unreadable")
    if not info.st_mode & 0o222 or not os.access(path, os.W_OK):
        raise ValueError(f"{path}: read-only")
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(path, flags)
    except OSError as error:
        if error.errno == errno.ELOOP:
            raise ValueError(f"{path}: expected a real regular file") from None
        if error.errno == errno.ENOENT:
            raise ValueError(f"{path}: changed while being read") from None
        raise
    with os.fdopen(fd, "rb") as stream:
        actual = os.fstat(stream.fileno())
        if not stat.S_ISREG(actual.st_mode) or is_link(actual):
            raise ValueError(f"{path}: expected a real regular file")
        if identity(info) != identity(actual):
            raise ValueError(f"{path}: changed while being read")
        data = stream.read()
    return data, info


def identity(info):
    return None if info is None else (
        info.st_dev, info.st_ino, info.st_mode, info.st_mtime_ns, info.st_size,
    )


def fingerprint(raw, info, *parts):
    digest = hashlib.sha256(repr((identity(info), parts)).encode())
    if raw is not None:
        digest.update(raw)
    return digest.hexdigest()


def reject_json_constant(value):
    raise ValueError(f"invalid JSON constant {value}")


@cache
def round_trip_yaml():
    from ruamel.yaml import YAML
    from ruamel.yaml.comments import TaggedScalar
    from ruamel.yaml.constructor import RoundTripConstructor

    class LiteralScalar(TaggedScalar):
        def __eq__(self, other):
            return isinstance(other, LiteralScalar) and self.tag == other.tag and self.value == other.value

        def __hash__(self):
            return hash((str(self.tag), self.value))

    class Constructor(RoundTripConstructor):
        pass

    def literal(loader, node):
        value = LiteralScalar(loader.construct_scalar(node), style=node.style, tag=node.ctag)
        if node.anchor:
            value.yaml_set_anchor(node.anchor, always_dump=True)
        return value

    # Ruamel's round-trip defaults still round floats and timestamps when it
    # constructs Python numbers and datetimes. Keep these scalars in YAML form.
    for tag in ("float", "timestamp"):
        Constructor.add_constructor(f"tag:yaml.org,2002:{tag}", literal)
    yaml = YAML(typ="rt")
    yaml.Constructor = Constructor
    yaml.Representer.add_representer(LiteralScalar, yaml.Representer.represent_tagged_scalar)
    yaml.preserve_quotes = True
    # Never fold a long value: ruamel drops the continuation mark when a fold lands after a backslash, and the
    # value reads back with a space in it.
    yaml.width = sys.maxsize
    yaml.indent(mapping=2, sequence=4, offset=2)  # Match the OMP emitter.
    return yaml


def document(path, raw):
    if raw is None:
        return {}
    format_name = "JSON" if path.suffix == ".json" else "YAML"
    try:
        text = raw.decode("utf-8-sig")
        if format_name == "JSON":
            value = json.loads(text, parse_float=Decimal, parse_constant=reject_json_constant)
        else:
            from ruamel.yaml import YAMLError

            try:
                value = round_trip_yaml().load(text)
            except YAMLError:
                raise ValueError from None
    except (ValueError, RecursionError):
        raise ValueError(f"{path}: malformed {format_name}") from None
    if format_name == "YAML" and value is None:
        return {}
    if not isinstance(value, dict):
        raise ValueError(f"{path}: expected a {format_name} object")
    return value


def json_value(value):
    # Never round a fractional value written by the tool or shown in a preview.
    if isinstance(value, Decimal):
        return str(value)
    if isinstance(value, list):
        return "[" + ", ".join(map(json_value, value)) + "]"
    if isinstance(value, dict):
        return "{" + ", ".join(f"{json.dumps(str(k))}: {json_value(v)}" for k, v in value.items()) + "}"
    return json.dumps(value, default=str, allow_nan=False)


def encode(path, value):
    if path.suffix == ".json":
        rows = (f"  {json.dumps(key)}: {json_value(item)}" for key, item in value.items())
        return ("{\n" + ",\n".join(rows) + "\n}\n").encode("ascii")
    from io import StringIO

    yaml = round_trip_yaml()
    output = StringIO()
    yaml.dump(value, output)
    return output.getvalue().encode("utf-8")


def equal(left, right):
    if isinstance(left, dict) and isinstance(right, dict):
        return left.keys() == right.keys() and all(equal(left[k], v) for k, v in right.items())
    if isinstance(left, list) and isinstance(right, list):
        return len(left) == len(right) and all(equal(a, b) for a, b in zip(left, right))
    return isinstance(left, bool) == isinstance(right, bool) and left == right


def display_key(path):
    return ".".join(json.dumps(k) if any(c in k for c in './"') else k for k in path)


def display_value(value, key=""):
    sensitive = re.search(r"password|credential|secret|api.?key|token|private.?key", key, re.I)
    if isinstance(value, str) and (sensitive or re.search(r"://[^/ ]+:[^/ ]+@|\b(?:sk-|ghp_|gho_|github_pat_)", value)):
        return '"[redacted]"'
    if isinstance(value, dict):
        return "{" + ", ".join(f"{json.dumps(str(k))}: {display_value(v, str(k))}" for k, v in value.items()) + "}"
    if isinstance(value, list):
        return "[" + ", ".join(display_value(v, key) for v in value) + "]"
    if str(getattr(value, "tag", "")) == "tag:yaml.org,2002:float":
        return str(value)
    return json_value(value)


MISSING = object()


def merge(live, declared, changes, path=()):
    # Do not mutate input mappings, which may be shared through YAML anchors.
    merged = live.copy() if isinstance(live, dict) else {}
    for key, value in declared.items():
        parts = (*path, key)
        current = merged.get(key, MISSING)
        if isinstance(value, dict) and value and (current is MISSING or isinstance(current, dict)):
            previous_count = len(changes)
            updated = merge(current, value, changes, parts)
            if len(changes) != previous_count:
                merged[key] = updated
        elif not equal(current, value):
            changes.append({
                "key": display_key(parts),
                "live": None if current is MISSING else display_value(current, key),
                "declared": display_value(value, key),
            })
            merged[key] = value
    return merged


def write(path, data, raw, info):
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    fd, tmp = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
        if info is not None:
            os.chmod(tmp, stat.S_IMODE(info.st_mode))
        current, current_info = read_target(path)
        if current != raw or identity(current_info) != identity(info):
            raise ValueError(f"{path}: changed since inspection; run apply again")
        os.replace(tmp, path)
    finally:
        Path(tmp).unlink(missing_ok=True)


class Settings:
    def __init__(self, path, declared):
        self.path = path
        self.raw, self.info = read_target(path)
        self.changes = []
        self.merged = merge(document(path, self.raw), document(declared, declared.read_bytes()), self.changes)

    def fingerprint(self, *parts):
        return fingerprint(self.raw, self.info, *parts)

    def apply(self):
        if self.changes:
            write(self.path, encode(self.path, self.merged), self.raw, self.info)


def require_expected(path, actual, expected):
    if expected is not None and actual != expected:
        raise ValueError(f"{path}: changed since inspection; run apply again")


def report(path, changes, token, apply, machine):
    if machine:
        print(json.dumps({"settings": str(path), "changes": changes, "fingerprint": token}))
    elif not changes:
        print(f"{path}: declared settings are in place")
    else:
        print(f"{path}: {len(changes)} changes {'applied' if apply else 'pending'}")
        for change in changes:
            live = change["live"] if change["live"] is not None else "(absent)"
            print(f"  {change['key']}: {live} -> {change['declared']}")


def arguments(parser):
    parser.add_argument("command", choices=("apply", "plan"))
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--expect", help=argparse.SUPPRESS)
    return parser.parse_args()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    # Repeatable in pairs: one helper reconciles every file a tool reads its
    # declarations from under one plan, fingerprint and confirmation.
    parser.add_argument("--target", type=Path, action="append", required=True)
    parser.add_argument("--settings", type=Path, action="append", required=True)
    args = arguments(parser)
    if len(args.target) != len(args.settings):
        parser.error("--target and --settings must be given in pairs")
    current = args.target[0]
    try:
        targets = []
        for current, declared in zip(args.target, args.settings):
            targets.append(Settings(current, declared))
        current = args.target[0]
        tokens = [settings.fingerprint() for settings in targets]
        token = tokens[0] if len(tokens) == 1 else hashlib.sha256("\n".join(tokens).encode()).hexdigest()
        # Later files' keys are named by file so one report stays unambiguous.
        changes = targets[0].changes + [
            {**change, "key": f"{settings.path.name}:{change['key']}"}
            for settings in targets[1:]
            for change in settings.changes
        ]
        apply = args.command == "apply"
        if apply:
            require_expected(current, token, args.expect)
            for settings in targets:
                current = settings.path
                settings.apply()
            current = args.target[0]
        report(current, changes, token, apply, args.json)
    except (OSError, ValueError) as error:
        message = str(error)
        prefix = f"{current}: "
        if message.startswith(prefix):
            parser.exit(1, f"warning: {message}\n")
        parser.exit(1, f"warning: {current}: {message}\n")


if __name__ == "__main__":
    main()
