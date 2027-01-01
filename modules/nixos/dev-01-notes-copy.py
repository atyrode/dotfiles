"""Copies the text of the agents' working notes into the state backup's stage.

    dev-01-notes-copy.py NOTES STAGE PLACE...

A PLACE is a folder below NOTES, "." for NOTES itself. Its own files are taken;
with "/**" at its end, those of every folder below it as well.

The backup's storage cannot delete, so what reaches it is decided here. Only
text is taken and no link is followed. Plot numbers, mail addresses and files
embedded in text are masked, in names as in contents, because each can lead to
a person.

What is gone from NOTES goes from STAGE too; earlier snapshots keep it. After a
fault the run goes on and fails at its end: a folder that is missing or cannot
be listed means that nothing is dropped, and a file that cannot be read keeps
its last copy.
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
    # A picture or another file written into text, up to the quote, bracket or
    # blank that ends it.
    (
        re.compile(rb"data:[^\s,\"'()<>]{0,99};base64,(?:[^\s\"'()<>\\]++|\\/)++"),
        b"[embedded file]",
    ),
    # A plot as the land registry writes it, in 14 signs: department, town,
    # prefix, section, number, also with a sign between two of them. It may
    # follow a letter or an encoded sign (\n, %3D, \u003d), but no other
    # hexadecimal digit: the end of a commit's number can look like a plot.
    # There is no department 20, so a date with its time stays readable.
    (
        re.compile(
            rb"(?:(?<![0-9A-Fa-f])|(?<=%[0-9A-Fa-f]{2})|(?<=\\u[0-9A-Fa-f]{4}))"
            rb"(?!20)[0-9][0-9ABab][0-9]{3}[-_/ ]?[0-9]{3}[-_/ ]?"
            rb"[0-9A-Za-z]{2}[-_/ ]?[0-9]{4}(?![0-9A-Za-z])"
        ),
        b"[plot]",
    ),
    (
        re.compile(
            rb"(?<![\w.%+-])[\w.%+-]+(?:@|%40|&#(?:64|x40);|\\u0040)"
            rb"[A-Za-z0-9.-]+\.[A-Za-z]{2,}"
        ),
        b"[mail address]",
    ),
]


def masked(text):
    for pattern, word in MASKS:
        text = pattern.sub(word, text)
    return text


def name_for(path, notes, taken):
    """The masked name of a file. Two that become the same get a number."""
    name = Path(os.fsdecode(masked(os.fsencode(path.relative_to(notes)))))
    free, number = name, 1
    while taken.get(free, path) != path:
        number += 1
        free = name.with_name(f"{name.stem} ({number}){name.suffix}")
    return free


def listed(notes, places):
    """Each file to take under its masked name, what is left out, and the faults."""
    taken, left_out, faults = {}, [], []

    def unreadable(error):
        # The notes are in use while this runs: something may go meanwhile.
        if not isinstance(error, FileNotFoundError):
            faults.append(f"{error.strerror}: {error.filename}")

    for place in places:
        top = notes / place.removesuffix("/**")
        if os.path.realpath(top) != str(top) or not top.is_dir():
            faults.append(f"missing, or a link: {top}")
            continue
        for folder, below, names in os.walk(top, onerror=unreadable):
            below.sort()
            if not place.endswith("/**"):
                below.clear()
            for path in (Path(folder, name) for name in sorted(names)):
                if path.suffix not in TEXT:
                    continue
                try:
                    state = path.lstat()
                except OSError as error:
                    unreadable(error)
                    continue
                if not stat.S_ISREG(state.st_mode):
                    continue
                name = name_for(path, notes, taken)
                if path.suffix == ".md" or state.st_size <= LARGEST:
                    taken[name] = path
                else:
                    left_out.append(f"over {LARGEST // 1024**2} MiB: {name}")
    return taken, left_out, faults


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


def store(target, text, when):
    """Writes TEXT with its note's date, unless TARGET holds it already."""
    # An unchanged file keeps its inode and date, so restic does not read it again.
    if target.is_file() and target.read_bytes() == text:
        return False
    target.parent.mkdir(parents=True, exist_ok=True)
    fresh = target.with_name(".new")
    fresh.write_bytes(text)
    os.utime(fresh, ns=(when, when))
    fresh.replace(target)
    return True


def main(notes, stage, *places):
    notes, stage = Path(notes), Path(stage)
    taken, left_out, faults = listed(notes, places)
    dropped = 0 if faults else drop(stage, taken)
    written = 0
    for name, path in taken.items():
        try:
            when, text = path.stat().st_mtime_ns, path.read_bytes()
        except FileNotFoundError:  # gone since it was listed: the next run drops it
            continue
        except OSError as error:
            faults.append(f"{error.strerror}: {name}")
            continue
        if b"\0" in text:  # UTF-16, for example, which the masks cannot read
            (stage / name).unlink(missing_ok=True)
            left_out.append(f"no plain text: {name}")
            continue
        written += store(stage / name, masked(text), when)
    print(f"{len(taken)} files: {written} written, {dropped} dropped")
    for line in left_out:
        print(f"left out, {line}")
    for line in faults:
        print(line, file=sys.stderr)
    return 1 if faults else 0


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:]))
