"""Deterministic filesystem-race and error cases for the jobs rehearsal."""

import errno
import io
import os
import runpy
import sys
import tempfile
from contextlib import redirect_stderr
from pathlib import Path
from unittest.mock import patch

scan = runpy.run_path(sys.argv[1])["scan"]
with tempfile.TemporaryDirectory() as temp:
    root = Path(temp)
    pattern = root / "pattern"
    marker = b"synthetic-private-marker"
    pattern.write_bytes(marker + b"\n")
    tree = root / "tree"
    tree.mkdir()
    (tree / "first").mkdir()
    (tree / "second").mkdir()
    # Use this filesystem's readdir order, not creation or alphabetical order.
    vanishing, surviving = list(tree.iterdir())
    record = vanishing / "record"
    record.write_bytes(b"not a match")
    sibling = surviving / "sibling"
    sibling.write_bytes(b"x" * (1024 * 1024 - 1) + marker)
    real_open = os.open

    def vanish_before_open(name, *args, **kwargs):
        if name == "record":
            record.unlink()
            vanishing.rmdir()
        return real_open(name, *args, **kwargs)

    def result(*roots):
        diagnostic = io.StringIO()
        with redirect_stderr(diagnostic):
            status = scan(str(pattern), list(map(str, roots)))
        return status, diagnostic.getvalue()

    with patch.object(os, "open", side_effect=vanish_before_open):
        assert result(tree) == (0, ""), "parent vanished; scan missed a later sibling's cross-chunk match"
    assert not vanishing.exists()
    sibling.write_bytes(b"clean")
    assert result(tree) == (1, "")

    def deny_open(name, *args, **kwargs):
        if name == "sibling":
            raise PermissionError(errno.EACCES, "sensitive pathname must not be reported", name)
        return real_open(name, *args, **kwargs)

    with patch.object(os, "open", side_effect=deny_open):
        assert result(tree) == (2, f"Credential scan incomplete: root 1, open, errno {errno.EACCES}\n")
    with patch.object(os, "read", side_effect=OSError(errno.EIO, "private detail")):
        assert result(tree) == (2, f"Credential scan incomplete: root 1, read, errno {errno.EIO}\n")
    assert result(tree, root / "missing") == (2, f"Credential scan incomplete: root 2, open root, errno {errno.ENOENT}\n")
    pattern.write_bytes(b"\n")
    assert result(tree) == (2, f"Credential scan incomplete: pattern, invalid pattern, errno {errno.EINVAL}\n")

print("PASS: a vanished descendant does not mask a sibling leak; clean, permission, read, root and pattern outcomes are distinct")
