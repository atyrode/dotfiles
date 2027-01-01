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

    def test_masks_plots_and_mail_addresses_and_nothing_else(self):
        kept = "20261231235959 48f41693dc0a5327845a1eea1fd47409b74fb9e8 restic@0.20.0 unit@.service"
        self.note(
            "found.md",
            f"?plot=01001000AA0001&x 2A004000ab0012, <jean.dupont+x@mail.example.org>\n{kept}\n",
        )
        self.note("report-01001000AA0001.json", "{}")
        self.copy(".")
        self.assertEqual(self.staged(), {"found.md", "report-[plot].json"})
        self.assertEqual(
            (self.stage / "found.md").read_text(),
            f"?plot=[plot]&x [plot], <[mail address]>\n{kept}\n",
        )

    def test_one_endless_word_does_not_slow_it_down(self):
        self.note("blob.json", "x" * (4 * 1024 * 1024))
        self.copy(".")  # the time limit of the run is the check
        self.assertEqual(self.staged(), {"blob.json"})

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

    def test_leaves_out_large_data_by_name_but_never_a_note(self):
        self.note("data.json", " " * (4 * 1024 * 1024 + 1))
        self.note("long.md", " " * (4 * 1024 * 1024 + 1))
        self.assertIn("data.json", self.copy("."))
        self.assertEqual(self.staged(), {"long.md"})

    def test_a_missing_folder_is_a_fault_that_drops_nothing(self):
        self.note("top.md")
        self.note("forms/page.html")
        self.copy(".", "forms/**")
        (self.notes / "forms").rename(self.notes / "pages")
        self.note("new.md")
        self.assertIn("forms", self.copy(".", "forms/**", code=1))
        self.assertEqual(self.staged(), {"top.md", "forms/page.html", "new.md"})


if __name__ == "__main__":
    unittest.main()
