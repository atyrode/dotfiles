"""Look for a runtime credential in regular files of the rehearsal guest.

Exit 0 for a match, 3 for a clean, complete scan; all other statuses are fatal.
Never print file contents, the pattern, or a descendant's name.
"""

from contextlib import ExitStack
import errno
import os
import stat
import sys


class ScanError(Exception):
    pass


def checked(phase, operation, *args, enumerated=False, **kwargs):
    try:
        return operation(*args, **kwargs)
    except OSError as exc:
        # A journal stream or unit directory can vanish after readdir. Only
        # ENOENT for that enumerated child is benign; not for a required root,
        # and never for a read from a descriptor we have already opened.
        if enumerated and exc.errno == errno.ENOENT:
            return None
        raise ScanError(phase, exc.errno) from None


def contains(fd, pattern):
    tail = b""
    while chunk := checked("read", os.read, fd, 1024 * 1024):
        if pattern in chunk or pattern in tail + chunk[: len(pattern) - 1]:
            return True
        if len(pattern) > 1:
            tail = (tail + chunk)[1 - len(pattern) :] if len(chunk) < len(pattern) else chunk[1 - len(pattern) :]
    return False


def walk(fd, directory, pattern_path, pattern):
    found = False
    with checked("enumerate", os.scandir, fd) as entries:
        while entry := checked("enumerate", next, entries, None):
            path = os.path.join(directory, entry.name)
            if path == pattern_path:
                continue
            info = checked("stat", os.stat, entry.name, dir_fd=fd, follow_symlinks=False, enumerated=True)
            if info is None:
                continue
            is_dir = stat.S_ISDIR(info.st_mode)
            if not is_dir and not stat.S_ISREG(info.st_mode):
                continue
            flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
            child = checked("open", os.open, entry.name, flags | (os.O_DIRECTORY if is_dir else 0), dir_fd=fd, enumerated=True)
            if child is None:
                continue
            try:
                if is_dir:
                    found |= walk(child, path, pattern_path, pattern)
                elif stat.S_ISREG(checked("stat", os.fstat, child).st_mode):
                    found |= contains(child, pattern)
                else:
                    raise ScanError("file type changed", errno.EINVAL)
            finally:
                os.close(child)
    return found


def scan(pattern_path, roots):
    label = "pattern"
    try:
        with checked("open", open, pattern_path, "rb") as source:
            pattern = checked("read", source.read, 4097).removesuffix(b"\n")
        if not pattern or len(pattern) > 4096 or b"\n" in pattern:
            raise ScanError("invalid pattern", errno.EINVAL)
        found = False
        with ExitStack() as opened:
            inputs = []
            for number, root in enumerate(roots, 1):
                # Index in the caller's fixed root list, not a path controlled by a job.
                label = f"root {number}"
                fd = checked("open root", os.open, root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
                opened.callback(os.close, fd)
                inputs.append((label, root, fd))
            for label, root, fd in inputs:
                found |= walk(fd, root, pattern_path, pattern)
        return 0 if found else 3
    except ScanError as exc:
        phase, code = exc.args
        print(f"Credential scan incomplete: {label}, {phase}, errno {code}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    try:
        status = scan(sys.argv[1], sys.argv[2:])
    except Exception:
        # An interpreter/descriptor cleanup failure is not a clean verdict.
        # Exception messages and tracebacks may contain sensitive filenames.
        print("Credential scan incomplete: unexpected scanner failure", file=sys.stderr)
        status = 2
    sys.exit(status)
