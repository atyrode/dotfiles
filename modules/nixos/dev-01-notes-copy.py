"""Copies the text of the agents' working notes into the state backup's stage.

    dev-01-notes-copy.py NOTES STAGE PLACE...

A PLACE is a folder below NOTES, "." for NOTES itself. Its own files are taken;
with "/**" at its end, those of every folder below it as well.

The backup's storage cannot delete, so what reaches it is decided here. Only
text is taken and no link is followed. Plot numbers and mail addresses are
masked, in names as in contents, because either can lead to a person.

What is gone from NOTES goes from STAGE too; earlier snapshots keep it. A PLACE
that does not exist is a fault: nothing is dropped then, and the run fails.
"""

import os
import re
import stat
import sys
from pathlib import Path

TEXT = {
    ".bash",
    ".csv",
    ".html",
    ".js",
    ".json",
    ".md",
    ".mjs",
    ".py",
    ".sh",
    ".ts",
    ".tsv",
    ".txt",
}
# Above this, text is data somebody collected. A note (.md) is taken at any size.
LARGEST = 4 * 1024 * 1024
MASKS = [
    # A plot as the land registry writes it, in 14 signs: department, town,
    # prefix, section, number. There is no department 20, so a date with its
    # time stays readable.
    (
        re.compile(
            rb"(?<![0-9A-Za-z])(?!20)[0-9][0-9ABab][0-9]{6}[0-9A-Za-z]{2}[0-9]{4}(?![0-9A-Za-z])"
        ),
        b"[plot]",
    ),
    (
        re.compile(rb"(?<![\w.%+-])[\w.%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"),
        b"[mail address]",
    ),
]


def masked(text):
    for pattern, word in MASKS:
        text = pattern.sub(word, text)
    return text


def unreadable(error):
    """The notes are in use while this runs: a folder may go, but not refuse to be read."""
    if not isinstance(error, FileNotFoundError):
        raise error


def listed(notes, places):
    """Each file to take under its masked name, what is too large, and the places that are missing."""
    taken, large, missing = {}, [], []
    for place in places:
        top = notes / place.removesuffix("/**")
        if not top.is_dir():
            missing.append(top)
        for folder, below, names in os.walk(top, onerror=unreadable):
            if not place.endswith("/**"):
                below.clear()
            for path in (Path(folder, name) for name in sorted(names)):
                if path.suffix not in TEXT:
                    continue
                try:
                    state = path.lstat()
                except FileNotFoundError:
                    continue
                if not stat.S_ISREG(state.st_mode):
                    continue
                name = Path(os.fsdecode(masked(os.fsencode(path.relative_to(notes)))))
                if path.suffix == ".md" or state.st_size <= LARGEST:
                    taken[name] = path
                else:
                    large.append(name)
    return taken, large, missing


def drop(stage, taken):
    """Removes from STAGE what is no longer TAKEN, and the folders this empties."""
    dropped = 0
    for folder, _, names in os.walk(stage, topdown=False):
        for path in (Path(folder, name) for name in names):
            if path.relative_to(stage) not in taken:
                path.unlink()
                dropped += 1
        if Path(folder) != stage and not os.listdir(folder):
            os.rmdir(folder)
    return dropped


def copy(source, target):
    """Writes SOURCE, masked and with its date, unless TARGET holds it already."""
    try:
        when, text = source.stat().st_mtime_ns, masked(source.read_bytes())
    except FileNotFoundError:  # gone since it was listed: the next run drops it
        return False
    # An unchanged file keeps its inode and date, so restic does not read it again.
    if target.is_file() and target.read_bytes() == text:
        return False
    target.parent.mkdir(parents=True, exist_ok=True)
    fresh = target.with_name(f"{target.name}.new")
    fresh.write_bytes(text)
    os.utime(fresh, ns=(when, when))
    fresh.replace(target)
    return True


def main(notes, stage, *places):
    notes, stage = Path(notes), Path(stage)
    taken, large, missing = listed(notes, places)
    dropped = 0 if missing else drop(stage, taken)
    written = sum(copy(path, stage / name) for name, path in taken.items())
    print(f"{len(taken)} files: {written} written, {dropped} dropped")
    for name in large:
        print(f"left out, over {LARGEST // 1024**2} MiB: {name}")
    for place in missing:
        print(f"no such folder: {place}", file=sys.stderr)
    return 1 if missing else 0


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:]))
