"""The notes' copy for the state backup, whose storage cannot delete: what it takes, masks and keeps.

Usage: dev-01-notes-copy-test.py DEV_01_NOTES_COPY_PY
"""

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = os.path.abspath(sys.argv.pop(1))
TOO_LARGE = " " * (4 * 1024 * 1024 + 1)


class NotesCopy(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.notes = Path(folder.name, "notes")
        self.stage = Path(folder.name, "stage")
        self.stage.mkdir()

    def note(self, path, text="a note"):
        file = self.notes / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text)
        return file

    def close(self, path):
        path.chmod(0)
        self.addCleanup(path.chmod, 0o700)

    def copy(self, *places, code=0):
        command = [sys.executable, SCRIPT, self.notes, self.stage, *places]
        run = subprocess.run(command, capture_output=True, text=True, timeout=60)
        self.assertEqual(run.returncode, code, run.stderr)
        return run.stdout + run.stderr

    def staged(self):
        files = (path for path in self.stage.rglob("*") if path.is_file())
        return {str(path.relative_to(self.stage)) for path in files}

    def test_takes_only_text_and_only_from_the_places_named(self):
        for path in (
            "top.md",
            "people.sqlite",
            "picture.png",
            "state/rules.txt",
            "state/deeper/other.md",
            "forms/a/b/page.html",
            "elsewhere/private.md",
        ):
            self.note(path)
        (self.notes / "link.md").symlink_to(self.notes / "elsewhere/private.md")
        (self.notes / "forms/link").symlink_to(self.notes / "elsewhere")
        self.copy(".", "state", "forms/**")
        self.assertEqual(
            self.staged(), {"top.md", "state/rules.txt", "forms/a/b/page.html"}
        )

    def test_masks_what_can_lead_to_a_person_in_every_spelling(self):
        masked = {
            "?plot=01001000AA0001&x": "?plot=[plot]&x",
            r"\n2A004000ab0012": r"\n[plot]",
            "%3D01001000AA0001": "%3D[plot]",
            r"\u003d01001000AA0001": r"\u003d[plot]",
            "plot01001000AA0001.": "plot[plot].",
            "01001-000-AA-0001": "[plot]",
            "(01001 000 12 0034)": "([plot])",
            "01001000_AA_0001": "[plot]",
            "<jean.dupont+x@mail.example.org>": "<[mail address]>",
            "jean%40example.org": "[mail address]",
            "jean&#64;example.org": "[mail address]",
            r"jean\u0040example.org": "[mail address]",
            'src="data:image/png;base64,iVBORw0KGgo="': 'src="[embedded file]"',
            r"\"data:image/png;base64,iVB\/w0K\"": r"\"[embedded file]\"",
        }
        kept = [
            "20261231235959",
            "01001000AA00012",
            "48f41693dc0a5327845a1eea1fd47409b74fb9e8",
            "48f41693dc0a5327845a1eea1f01001000120001",
            "restic@0.20.0",
            "unit@.service",
        ]
        self.note("found.md", "\n".join([*masked, *kept]))
        self.copy(".")
        self.assertEqual(
            (self.stage / "found.md").read_text().split("\n"),
            [*masked.values(), *kept],
        )

    def test_masks_names_and_keeps_two_files_apart(self):
        self.note("report-01001000AA0001.json", "1")
        self.note("report-01001000AA0002.json", "2")
        self.copy(".")
        self.assertEqual(
            {name: (self.stage / name).read_text() for name in self.staged()},
            {"report-[plot].json": "1", "report-[plot] (2).json": "2"},
        )

    def test_one_endless_word_does_not_slow_it_down(self):
        word = "x" * (4 * 1024 * 1024)
        self.note("blob.json", word)
        self.note("picture.md", f"(data:image/png;base64,{word})")
        self.copy(".")  # the time limit of the run is the check
        self.assertEqual(self.staged(), {"blob.json", "picture.md"})
        self.assertEqual((self.stage / "picture.md").read_text(), "([embedded file])")

    def test_follows_the_notes_and_leaves_what_did_not_change(self):
        same, changed = self.note("same.md"), self.note("changed.md")
        self.note("gone/for/good.md")
        os.utime(same, (1_000_000_000, 1_000_000_000))
        self.copy(".", "gone/**")
        before = (self.stage / "same.md").stat()
        self.assertEqual(before.st_mtime, 1_000_000_000)

        changed.write_text("another note")
        os.utime(same)
        (self.notes / "gone/for/good.md").unlink()
        self.copy(".", "gone/**")
        after = (self.stage / "same.md").stat()
        self.assertEqual(
            (after.st_ino, after.st_mtime_ns), (before.st_ino, before.st_mtime_ns)
        )
        self.assertEqual((self.stage / "changed.md").read_text(), "another note")
        self.assertEqual(
            sorted(path.name for path in self.stage.iterdir()),
            ["changed.md", "same.md"],
        )

    def test_leaves_out_large_data_and_what_the_masks_cannot_read(self):
        self.note("data.json", TOO_LARGE)
        self.note("long.md", TOO_LARGE)
        wide = self.note("wide.txt")
        self.copy(".")
        self.assertEqual(self.staged(), {"long.md", "wide.txt"})
        wide.write_text("01001000AA0001", encoding="utf-16")
        said = self.copy(".")
        self.assertIn("data.json", said)
        self.assertIn("wide.txt", said)
        self.assertEqual(self.staged(), {"long.md"})

    def test_a_folder_it_cannot_list_is_a_fault_that_drops_nothing(self):
        for path in ("gone.md", "moved/a.md", "linked/b.md", "closed/in/c.md"):
            self.note(path)
        places = (".", "moved/**", "linked/**", "closed/**")
        self.copy(*places)
        before = self.staged()

        (self.notes / "gone.md").unlink()
        self.note("new.md")
        self.note("elsewhere/private.md")
        (self.notes / "moved").rename(self.notes / "away")
        (self.notes / "linked").rename(self.notes / "aside")
        (self.notes / "linked").symlink_to(self.notes / "elsewhere")
        self.close(self.notes / "closed/in")
        said = self.copy(*places, code=1)
        for name in ("moved", "linked", "closed/in"):
            self.assertIn(str(self.notes / name), said)
        self.assertEqual(self.staged(), before | {"new.md"})

    def test_a_file_it_cannot_read_keeps_its_last_copy_and_stops_nothing(self):
        first = self.note("a.md", "before")
        self.copy(".")
        first.write_text("after")
        self.close(first)
        self.note("b.md")
        self.assertIn("a.md", self.copy(".", code=1))
        self.assertEqual(self.staged(), {"a.md", "b.md"})
        self.assertEqual((self.stage / "a.md").read_text(), "before")


if __name__ == "__main__":
    unittest.main()
