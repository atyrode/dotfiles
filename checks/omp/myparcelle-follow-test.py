"""Exercise the fast-forward step of myparcelle-fetch.sh on real repositories, offline."""

import hashlib
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile


helper = Path(sys.argv[1]).resolve()


def require(condition, message):
    if not condition:
        raise AssertionError(message)


with tempfile.TemporaryDirectory(prefix="myparcelle-follow-") as temporary:
    root = Path(temporary).resolve()
    env = {
        "PATH": os.environ["PATH"], "HOME": str(root), "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": os.devnull, "GIT_AUTHOR_NAME": "Fixture", "GIT_COMMITTER_NAME": "Fixture",
        "GIT_AUTHOR_EMAIL": "fixture@example.invalid", "GIT_COMMITTER_EMAIL": "fixture@example.invalid",
    }

    def git(cwd, *args):
        # The fixture's own commands never clean up: what is found gone afterwards, the script lost.
        return subprocess.check_output(["git", "-C", str(cwd), "-c", "maintenance.auto=false", *args],
                                       env=env, text=True).strip()

    def put(path, text):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def commit(repository, files, *, remove=()):
        for name, text in files.items():
            put(repository / name, text)
        for name in remove:
            git(repository, "rm", "-q", name)
        git(repository, "add", "-f", *files) if files else None
        git(repository, "commit", "-qm", "Fixture change")
        return git(repository, "rev-parse", "HEAD")

    class Folder:
        """A launch checkout one commit old, holding work of every kind, and its upstream three commits ahead.

        Its own settings ask git to prune, clean up and stash on its own, and it has something to lose to each.
        """

        def __init__(self, name):
            base = root / name
            self.upstream, self.path = base / "upstream", base / "folder"
            self.state, self.cache = base / "run/freshness.json", base / "cache/observer.git"
            self.state.parent.mkdir(parents=True)
            self.upstream.mkdir()
            git(self.upstream, "init", "-q", "--initial-branch=main", "--template=")
            self.old = commit(self.upstream, {
                "AGENTS.md": "rules 1\n", ".gitignore": "ignored*\n", "changed": "1\n",
                "removed": "1\n", "kept": "1\n", "dir/kept": "1\n",
            })
            git(self.upstream, "branch", "gone")
            git(base, "clone", "-q", "--template=", str(self.upstream), str(self.path))
            git(self.upstream, "branch", "-q", "-D", "gone")
            git(self.path, "tag", "mine")
            git(self.path, "branch", "own")
            git(self.path, "switch", "-q", "own")
            commit(self.path, {"own-work": "1\n"})
            git(self.path, "switch", "-q", "main")
            put(self.path / "changed", "stashed\n")
            git(self.path, "stash", "push", "-q")
            git(self.path, "update-ref", "refs/omp/discarded", "own")
            put(self.path / "WATCHDOG.yml", "local\n")
            put(self.path / "ignored-cache/entry", "cached\n")
            # A hook that would run after a merge stands for anything that installs.
            hook = self.path / ".git/hooks/post-merge"
            put(hook, f"#!/bin/sh\ntouch '{base}/hook-ran'\n")
            hook.chmod(0o755)
            self.hook_ran = base / "hook-ran"
            commit(self.upstream, {"changed": "2\n", "added": "1\n"})
            commit(self.upstream, {"AGENTS.md": "rules 2\n", "dir/added": "1\n"}, remove=("removed",))
            self.tip = commit(self.upstream, {"changed": "3\n"})
            for key, value in {
                "fetch.prune": "true", "fetch.pruneTags": "true", "merge.autoStash": "true", "maintenance.auto": "true",
                "maintenance.strategy": "gc", "maintenance.autoDetach": "false", "gc.auto": "1",
                "gc.autoDetach": "false", "gc.pruneExpire": "now",
            }.items():
                git(self.path, "config", key, value)
            # Two unnamed objects in `objects/17`, the directory `gc.auto` counts in: what a clean-up removes.
            self.loose = []
            number = 0
            while len(self.loose) < 2:
                text = f"unnamed {number}\n"
                number += 1
                if hashlib.sha1(f"blob {len(text)}\0{text}".encode()).hexdigest().startswith("17"):
                    put(base / "blob", text)
                    self.loose.append(git(self.path, "hash-object", "-w", str(base / "blob")))

        def nothing_cleaned(self):
            objects = self.path / ".git/objects"
            require(all((objects / name[:2] / name[2:]).exists() for name in self.loose)
                    and not list(objects.glob("pack/*.pack")), "a clean-up ran in the launch checkout")

        def files(self):
            """Every file outside .git, with what shows a rewrite even of equal bytes."""
            seen = {}
            for path in self.path.rglob("*"):
                name = path.relative_to(self.path).as_posix()
                if name.split("/")[0] == ".git" or path.is_dir():
                    continue
                info = path.lstat()
                seen[name] = (hashlib.sha256(path.read_bytes()).hexdigest(), stat.S_IMODE(info.st_mode),
                              info.st_mtime_ns, info.st_ino)
            return seen

        def refs(self):
            listed = git(self.path, "for-each-ref", "--format=%(refname) %(objectname)")
            refs = dict(line.split(" ") for line in listed.splitlines())
            return refs | {"HEAD": git(self.path, "rev-parse", "HEAD"), "stash list": git(self.path, "stash", "list")}

        def run(self, commands=None):
            """One run of the helper, with `commands` searched before the usual PATH."""
            path = env["PATH"] if commands is None else f"{commands}{os.pathsep}{env['PATH']}"
            result = subprocess.run(
                ["bash", str(helper), str(self.path), str(self.state), str(self.cache), str(self.upstream)],
                env=env | {"PATH": path}, capture_output=True, text=True, timeout=60,
            )
            status = json.loads(self.state.read_text())
            return result, status

        def moves(self):
            files, refs = self.files(), self.refs()
            result, status = self.run()
            require(result.returncode == 0 and status["held"] is None and status["movedFrom"] == self.old
                    and status["head"] == status["revision"] == self.tip and status["behind"] == 0
                    and status["rulesDiffer"] is False, f"did not move: {result.stderr} {status}")
            require(self.refs() == refs | {"HEAD": self.tip, "refs/heads/main": self.tip,
                                           "refs/remotes/origin/main": self.tip,
                                           "refs/remotes/origin/HEAD": self.tip},
                    f"refs other than main and origin/main changed: {self.refs()}")
            after = self.files()
            jump = {"changed", "added", "removed", "AGENTS.md", "dir/added"}
            require({k: v for k, v in after.items() if k not in jump} == {k: v for k, v in files.items() if k not in jump},
                    "a file outside the jump was touched")
            require((self.path / "changed").read_text() == "3\n" and not (self.path / "removed").exists()
                    and {after[name][1] for name in ("changed", "added", "dir/added", "AGENTS.md")} == {0o644},
                    f"the moved files are wrong or lost their usual mode: {after}")
            require(not self.hook_ran.exists(), "the move ran a hook")
            self.nothing_cleaned()

        def stays(self, why):
            """The run succeeds as an observation, says why, and leaves HEAD, local refs and files alone."""
            files, refs = self.files(), self.refs()
            result, status = self.run()
            require(result.returncode == 0 and status["reason"] is None and status["movedFrom"] is None
                    and why in (status["held"] or "") and why in result.stdout
                    and status["head"] == refs["HEAD"], f"expected to stay for {why!r}: {result.stdout} {status}")
            now = self.refs()
            require(set(refs) <= set(now) and all(now[k] == v for k, v in refs.items() if "remotes/origin" not in k),
                    f"a ref was lost or moved: {refs} {now}")
            require(self.files() == files, "a file was touched")
            require(not self.hook_ran.exists(), "a hook ran")
            self.nothing_cleaned()
            return status

        def held_record(self):
            return self.state.with_name(self.state.name + ".held")

        def age(self):
            """Date the hold years back, so that a kept time cannot be mistaken for a new one."""
            record = json.loads(self.held_record().read_text())
            put(self.held_record(), json.dumps(record | {"since": "2001-01-01T00:00:00Z"}))

    folder = Folder("clean")
    folder.moves()
    files, refs = folder.files(), folder.refs()
    result, status = folder.run()
    require(result.returncode == 0 and status["held"] is None and status["movedFrom"] is None
            and folder.files() == files and folder.refs() == refs, f"an up-to-date folder changed: {status}")

    folder = Folder("own-commit")
    commit(folder.path, {"own-on-main": "1\n"})
    folder.stays("main has commits that origin/main does not")

    folder = Folder("moved-back")
    folder.moves()
    git(folder.upstream, "reset", "-q", "--hard", folder.old)
    folder.stays("main has commits that origin/main does not")
    require(git(folder.path, "rev-parse", "origin/main") == folder.tip, "origin/main was taken backwards")

    folder = Folder("other-branch")
    git(folder.path, "switch", "-q", "own")
    folder.stays("not on main")
    git(folder.path, "switch", "-q", "--detach", "main")
    folder.stays("not on main")

    folder = Folder("changed")
    put(folder.path / "kept", "local edit\n")
    folder.stays("tracked files are changed")
    git(folder.path, "add", "kept")
    folder.stays("tracked files are changed")

    # status does not show this edit; git's own check must still hold.
    folder = Folder("assumed-unchanged")
    git(folder.path, "update-index", "--assume-unchanged", "changed")
    put(folder.path / "changed", "hidden local edit\n")
    folder.stays("git refused the fast-forward")

    for name, mine in (("untracked", "added"), ("ignored", "ignored-output"), ("untracked-directory", "added/mine")):
        folder = Folder(name)
        if name == "ignored":
            folder.tip = commit(folder.upstream, {"ignored-output": "upstream\n"})
        put(folder.path / mine, "mine\n")
        folder.stays("git refused the fast-forward")
        require((folder.path / mine).read_text() == "mine\n", f"{mine} was overwritten")

    folder = Folder("held-repository")
    for mark, why in (("index.lock", "locked"), ("HEAD.lock", "locked"), ("refs/heads/main.lock", "locked"),
                      ("packed-refs.lock", "locked"), ("MERGE_HEAD", "in progress"), ("CHERRY_PICK_HEAD", "in progress"),
                      ("REVERT_HEAD", "in progress"), ("BISECT_LOG", "in progress"),
                      ("rebase-merge/head-name", "in progress"), ("rebase-apply/head-name", "in progress"),
                      ("sequencer/todo", "in progress")):
        path = folder.path / ".git" / mark
        put(path, folder.old + "\n")
        folder.stays(why)
        require(path.exists(), f"{mark} was removed")
        shutil.rmtree(path.parent) if path.parent.name in ("rebase-merge", "rebase-apply", "sequencer") else path.unlink()
    folder.moves()

    # A file that changes between the script's look and git's: the move stops, it does not stash the change.
    folder = Folder("changed-late")
    commands = root / "changed-late/commands"
    put(commands / "git", "#!/bin/sh\n"
        f"case \"$*\" in *refs/heads/main:refs/remotes/origin/main*) echo 'late edit' > '{folder.path}/changed';; esac\n"
        f"exec '{shutil.which('git', path=env['PATH'])}' \"$@\"\n")
    (commands / "git").chmod(0o755)
    refs = folder.refs()
    result, status = folder.run(commands)
    require(result.returncode == 0 and status["movedFrom"] is None
            and "git refused the fast-forward" in (status["held"] or "") and folder.refs()["HEAD"] == folder.old
            and folder.refs()["stash list"] == refs["stash list"]
            and (folder.path / "changed").read_text() == "late edit\n",
            f"a late change did not stop the move: {result.stderr} {status}")
    folder.nothing_cleaned()

    # `heldSince` lasts as long as its cause, whatever main does meanwhile.
    folder = Folder("since")
    put(folder.path / "added", "mine\n")
    first = folder.stays("git refused the fast-forward")
    require(first["heldSince"] == first["checked"], f"a new hold is dated by its first run: {first}")
    folder.age()
    commit(folder.upstream, {"later": "1\n"})
    require(folder.stays("git refused the fast-forward")["heldSince"] == "2001-01-01T00:00:00Z",
            "a commit on main restarted the clock of the same cause")
    folder.upstream.rename(folder.upstream.with_name("gone"))
    require(folder.run()[1]["reason"] == "fetch-failed", "expected a run that cannot observe")
    folder.upstream.with_name("gone").rename(folder.upstream)
    require(folder.stays("git refused the fast-forward")["heldSince"] == "2001-01-01T00:00:00Z",
            "a failed run restarted the clock")
    put(folder.path / "kept", "local edit\n")
    changed = folder.stays("tracked files are changed")
    require(changed["heldSince"] == changed["checked"], f"another cause kept the old time: {changed}")
    folder.age()
    put(folder.path / ".git/index.lock", "")
    require(folder.stays("tracked files are changed")["heldSince"] == "2001-01-01T00:00:00Z",
            "a lock that passes by hid the cause that stays")
    (folder.path / ".git/index.lock").unlink()
    git(folder.path, "restore", "kept")
    (folder.path / "added").unlink()
    result, status = folder.run()
    require(status["held"] is None and status["heldSince"] is None and status["movedFrom"] == folder.old
            and not folder.held_record().exists(), f"a free folder kept its hold: {result.stdout} {status}")

    folder = Folder("offline")
    folder.upstream.rename(folder.upstream.with_name("gone"))
    files, refs = folder.files(), folder.refs()
    result, status = folder.run()
    require(result.returncode == 1 and status["reason"] == "fetch-failed", f"offline run: {status}")
    require(folder.files() == files and folder.refs() == refs, "an offline run changed the folder")

    # `.ok` dates the last run that observed the folder, or the first of them all: rules-sync counts from it.
    observed = folder.state.with_name(folder.state.name + ".ok")
    require(observed.read_text() == status["checked"] + "\n", "the first run of all did not start the clock")
    observed.write_text("2001-01-01T00:00:00Z\n")
    folder.run()
    require(observed.read_text() == "2001-01-01T00:00:00Z\n", "a failing run restarted the clock")
    folder.upstream.with_name("gone").rename(folder.upstream)
    result, status = folder.run()
    require(observed.read_text() == status["checked"] + "\n", f"an observing run left the clock: {status}")

    print("ok: myparcelle-fetch moves only a folder with no tracked change", flush=True)
