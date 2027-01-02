"""Copies the text of the agents' working notes into the state backup's stage.

    dev-01-notes-copy.py NOTES STAGE PLACE...

A PLACE is a folder below NOTES, "." for NOTES itself. Its own files are taken;
with "/**" at its end, those of every folder below it as well.

The backup's storage cannot delete, so what reaches it is decided here. Only
text is taken and no link is followed. Plot numbers and mail addresses in their
usual spellings, and files embedded in text, are masked, in names as in
contents, because each can lead to a person.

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
# What lists and sentences put between the parts of a plot number.
GAP = rb"(?:[-_/ .,;:|\t]|\xc2\xa0|\xe2\x80[\x90-\x94\xaf]|%20)?"
# A line break inside an embedded file: the next line goes on with it.
WRAP = rb"(?:\\[nr]|\s)++(?=[A-Za-z0-9+/]{40})"
MASKS = [
    # A picture or another file written into text.
    (
        re.compile(
            rb"data:[^\s,\"'()<>]{0,99};base64,\s?"
            rb"(?:[A-Za-z0-9+/=_-]|\\/|\\u00[0-9A-Fa-f]{2}|" + WRAP + rb")++",
            re.IGNORECASE,
        ),
        b"[embedded file]",
    ),
    # The same without « data: »: PNG, JPEG, GIF, WebP and PDF by their first signs.
    (
        re.compile(
            rb"(?<![A-Za-z0-9+/])(?:iVBORw0KGgo|/9j/|R0lGOD|UklGR|JVBERi0)"
            rb"(?:[A-Za-z0-9+/=]|\\/|" + WRAP + rb"){40,}+"
        ),
        b"[embedded file]",
    ),
    # A plot as the land registry writes it, in 14 signs: department, town,
    # prefix, section, number. A sign may stand between them; where it is one
    # that rows of numbers use too, the section has to hold a letter. The plot
    # may follow an encoded sign, such as %20. What stays readable: a long
    # hexadecimal number, such as a commit's, the digits after a decimal point,
    # and a date with its time, because there is no department 20.
    (
        re.compile(
            rb"(?P<hex>(?<![0-9A-Za-z])[0-9a-f]{20,}+(?![0-9A-Za-z]))|"
            rb"(?:(?<![0-9])(?<![0-9]\.)|(?<=%[0-9A-Fa-f]{2})"
            rb"|(?<=\\x[0-9A-Fa-f]{2})|(?<=\\u[0-9A-Fa-f]{4}))"
            rb"(?!20)[0-9][0-9ABab]"
            rb"(?:[0-9]{3}[-_/ ]?[0-9]{3}[-_/ ]?[0-9A-Za-z]{2}[-_/ ]?"
            rb"|[- ]?[0-9]{3}" + GAP + rb"[0-9]{3}" + GAP
            + rb"(?:0[A-Za-z]|[A-Za-z]{2})" + GAP + rb")"
            rb"[0-9]{4}(?![0-9])"
        ),
        lambda found: found["hex"] or b"[plot]",
    ),
    (
        re.compile(
            rb"(?<![\w.%+\x80-\xff-])[\w.%+\x80-\xff-]+"
            rb"(?:@|%(?:25)?40|&#0*(?:64|[xX]40);|&commat;|\\u0040|\\x40)"
            rb"[A-Za-z0-9.\x80-\xff-]+\.[A-Za-z]{2,}"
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
    """Each file to take under its masked name, what is too large, and the faults."""
    taken, large, faults = {}, [], []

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
                    large.append(name)
    return taken, large, faults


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
    taken, large, faults = listed(notes, places)
    incomplete = bool(faults)
    dropped = 0 if incomplete else drop(stage, taken)
    written = 0
    for name, path in taken.items():
        # With a folder missing, a masked name may be another file's until now.
        if incomplete and name != path.relative_to(notes) and (stage / name).exists():
            continue
        try:
            when, text = path.stat().st_mtime_ns, path.read_bytes()
            if b"\0" in text:  # UTF-16, for example, which the masks cannot read
                faults.append(f"no plain text: {name}")
            else:
                written += store(stage / name, masked(text), when)
        except FileNotFoundError:  # gone since it was listed: the next run drops it
            continue
        except OSError as error:
            faults.append(f"{error.strerror}: {name}")
    print(f"{len(taken)} files: {written} written, {dropped} dropped")
    for name in large:
        print(f"left out, over {LARGEST // 1024**2} MiB: {name}")
    for line in faults:
        print(line, file=sys.stderr)
    return 1 if faults else 0


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:]))
