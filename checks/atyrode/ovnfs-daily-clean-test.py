"""The daily run over throwaway repositories: whatever happens, no commit that is saved nowhere disappears.

Usage: ovnfs-daily-clean-test.py DAILY_CLEAN_PY. The removal is the real `atyrode ovnfs clean` on PATH, against a
stand-in for ovnfs whose checkouts are copies of the source folder.
"""

import fcntl
import json
import os
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

SCRIPT = os.path.abspath(sys.argv.pop(1))
NAME = "refs/saved/last-copies"
OLD = "2020-01-01T00:00:00.000000000Z"
CLEAN = "exec atyrode ovnfs clean --check-logs \"$@\""

# A git for the run alone that goes wrong in one step.
FAULTY_GIT = """
import os, subprocess, sys
args = sys.argv[1:]
if FAULT == "files do not arrive" and "pack-objects" in args:
    args.insert(args.index("pack-objects") + 1, "--filter=blob:none")
if FAULT == "a parent is left out" and "hash-object" in args and "commit" in args:
    lines = sys.stdin.read().split("\\n")
    del lines[max(i for i, line in enumerate(lines) if line.startswith("parent "))]
    sys.exit(subprocess.run([REAL, *args], input="\\n".join(lines), text=True).returncode)
os.execv(REAL, [REAL, *args])
"""

FAKE_OVNFS = """
import json, os, shutil, subprocess, sys
registry = os.environ["FAKE_OVNFS"]
command = sys.argv[1]
if command == "status":
    sys.exit(1 if os.path.exists(registry + ".down") else 0)
if command == "ls" and os.path.exists(registry + ".hook"):
    with open(registry + ".hook") as handle:
        hook = handle.read()
    os.remove(registry + ".hook")
    subprocess.run(hook, shell=True, check=True)
with open(registry) as handle:
    checkouts = json.load(handle)
if command == "ls":
    print(json.dumps({"checkouts": checkouts, "snapshots": []}))
elif command == "rm":
    name = sys.argv[-1]
    row = next(c for c in checkouts if c["name"] == name)
    assert sys.argv[2:6] == ["--if-id", row["id"], "--if-touched", row["touched"]], sys.argv
    if os.path.exists(registry + ".refuse"):
        with open(registry + ".refuse") as handle:
            if name in handle.read().split():
                sys.exit(1)
    shutil.rmtree(row["path"])
    if os.path.exists(registry + ".vanish"):
        # The daemon goes away after this removal, and its folders with it.
        open(registry + ".down", "w").close()
        for other in checkouts:
            if other["name"] != name:
                os.rename(other["path"], other["path"] + ".gone")
    with open(registry, "w") as handle:
        json.dump([c for c in checkouts if c["name"] != name], handle)
else:
    sys.exit(f"unexpected: {sys.argv[1:]}")
"""


class World:
    """A stand-in for GitHub, the source folder and its checkouts."""

    def __init__(self, root):
        self.root = root
        self.github = f"{root}/github.git"
        self.source = f"{root}/myParcelle"
        self.registry = f"{root}/ovnfs.json"
        self.state = f"{root}/state"
        os.makedirs(f"{root}/bin")
        os.makedirs(f"{root}/checkouts")
        with open(f"{root}/bin/ovnfs", "w") as handle:
            handle.write(f"#!{sys.executable}\n{FAKE_OVNFS}")
        os.chmod(f"{root}/bin/ovnfs", 0o755)
        self.env = dict(
            os.environ,
            HOME=root,
            XDG_CACHE_HOME=f"{root}/xdg-cache",
            XDG_STATE_HOME=f"{root}/xdg-state",
            GIT_CONFIG_GLOBAL=f"{root}/gitconfig",
            GIT_CONFIG_NOSYSTEM="1",
            FAKE_OVNFS=self.registry,
            PATH=f"{root}/bin:{os.environ['PATH']}",
        )
        with open(f"{root}/gitconfig", "w") as handle:
            handle.write("[user]\n\tname = Test\n\temail = test@example.invalid\n[init]\n\tdefaultBranch = main\n")
        self.sh(root, "git", "init", "-q", "--bare", self.github)
        seed = f"{root}/seed"
        self.sh(root, "git", "clone", "-q", self.github, seed)
        self.commit(seed, "README", "hello")
        self.git(seed, "push", "-q", "origin", "main")
        self.sh(root, "git", "clone", "-q", self.github, self.source)
        self.register([])

    def sh(self, cwd, *command):
        done = subprocess.run(command, cwd=cwd, env=self.env, capture_output=True, text=True)
        if done.returncode:
            raise AssertionError(f"{command} in {cwd}: {done.stderr}")
        return done.stdout.strip()

    def git(self, repo, *args):
        return self.sh(repo, "git", *args)

    def commit(self, repo, file, content):
        with open(f"{repo}/{file}", "w") as handle:
            handle.write(content + "\n")
        self.git(repo, "add", file)
        self.git(repo, "commit", "-qm", f"add {file}")
        return self.git(repo, "rev-parse", "HEAD")

    def rows(self):
        with open(self.registry) as handle:
            return json.load(handle)

    def register(self, rows):
        with open(self.registry, "w") as handle:
            json.dump(rows, handle)

    def path(self, name):
        return f"{self.root}/checkouts/{name}"

    def checkout(self, name, touched=OLD, source=None):
        shutil.copytree(self.source, self.path(name), symlinks=True)
        row = {"name": name, "id": f"ID-{name}", "path": self.path(name), "source": source or self.source,
               "git": True, "touched": touched}
        self.register(self.rows() + [row])
        return self.path(name)

    def branch_commit(self, name, touched=OLD):
        """A checkout holding one commit on a branch of its own, pushed nowhere."""
        path = self.checkout(name, touched)
        self.git(path, "switch", "-qc", "work")
        commit = self.commit(path, f"{name}.txt", name)
        self.git(path, "switch", "-q", "main")
        return commit

    def left(self):
        return {row["name"] for row in self.rows()}

    def refuse(self, *names):
        with open(f"{self.registry}.refuse", "w") as handle:
            handle.write(" ".join(names))

    def faulty_git(self, fault):
        path = f"{self.root}/bin/git"
        with open(path, "w") as handle:
            handle.write(f"#!{sys.executable}\nFAULT, REAL = {fault!r}, {shutil.which('git')!r}\n{FAULTY_GIT}")
        os.chmod(path, 0o755)

    def run(self, clean=CLEAN, memory_gib=64):
        with open(f"{self.root}/meminfo", "w") as handle:
            handle.write(f"MemTotal: 1 kB\nMemAvailable: {memory_gib * 1024 * 1024} kB\n")
        command = [
            sys.executable, SCRIPT, "--source", self.source, "--ovnfs", f"{self.root}/bin/ovnfs",
            "--state-dir", self.state, "--cache-dir", f"{self.root}/cache", "--meminfo", f"{self.root}/meminfo",
            "--", "sh", "-c", clean, "clean",
        ]
        return subprocess.run(command, env=self.env, capture_output=True, text=True)

    def new_day(self, **state):
        path = f"{self.state}/state.json"
        with open(path) as handle:
            stored = json.load(handle)
        stored.update(state or {"success": time.time() - 2 * 86400})
        with open(path, "w") as handle:
            json.dump(stored, handle)

    def name(self):
        done = subprocess.run(["git", "rev-parse", "-q", "--verify", NAME], cwd=self.source, env=self.env,
                              capture_output=True, text=True)
        return done.stdout.strip() or None

    def commits(self):
        """Every commit the source folder or a checkout still holds under a name or a log."""
        found = set()
        for repo in [self.source, *(row["path"] for row in self.rows())]:
            found |= set(self.git(repo, "rev-list", "--all", "--reflog").split())
        return found

    def reached(self, repo, *args):
        return set(self.git(repo, "rev-list", *args).split())


class DailyClean(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.writable, temporary)
        self.world = World(temporary.name)

    def writable(self, temporary):
        subprocess.run(["chmod", "-R", "u+rwx", temporary.name], check=True)
        temporary.cleanup()

    def assertNothingLost(self, before):
        """Each of `before` is on GitHub's main, under a name of the source folder, or still in a checkout."""
        world = self.world
        safe = world.reached(world.github, "main")
        safe |= world.reached(world.source, "--exclude=refs/remotes/*", "--all")
        for row in world.rows():
            safe |= world.reached(row["path"], "--all", "--reflog")
        self.assertEqual(before - safe, set())
        if world.name():
            # Every file under the name is in the folder itself.
            world.git(world.source, "rev-list", "--objects", "--quiet", NAME)

    def assertUnderName(self, *commits):
        self.assertLessEqual(set(commits), self.world.reached(self.world.source, NAME))

    def assertRun(self, done, status=0, says=()):
        output = done.stdout + done.stderr
        self.assertEqual(done.returncode, status, output)
        for text in says:
            self.assertIn(text, output)
        return output

    def test_nothing_to_save(self):
        world = self.world
        world.checkout("idle")
        self.assertRun(world.run(), says=["0 commits to save", "removed idle"])
        self.assertEqual(world.left(), set())
        self.assertIsNone(world.name())

    def test_saves_every_kind_of_own_commit_and_removes_only_what_is_idle(self):
        world = self.world
        branch = world.branch_commit("branch")

        stashed = world.checkout("stashed")
        with open(f"{stashed}/README", "a") as handle:
            handle.write("work\n")
        world.git(stashed, "stash", "push", "-q")
        stash = world.git(stashed, "rev-parse", "refs/stash")

        discarded = world.checkout("discarded")
        discard = world.git(discarded, "commit-tree", "-p", "HEAD", "-m", "discard", "HEAD^{tree}")
        world.git(discarded, "update-ref", "--create-reflog", "-m", "discard", "refs/omp/discarded", discard)

        logged = world.checkout("logged")
        in_log = world.commit(logged, "amended.txt", "only the log knows it")
        world.git(logged, "reset", "-q", "--keep", "origin/main")

        young = world.branch_commit("young", touched=time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()))
        world.checkout("elsewhere", source="/another/folder")
        before = world.commits()

        output = self.assertRun(world.run(), says=[f"saved {in_log} from logged", "skip young: recent",
                                                   "skip stashed: stash", "skip discarded: discarded-saves"])
        self.assertNotIn("elsewhere", output)
        self.assertEqual(world.left(), {"stashed", "discarded", "young", "elsewhere"})
        self.assertUnderName(branch, stash, discard, in_log, young)
        self.assertEqual(world.git(world.source, "show", f"{branch}:branch.txt"), "branch")
        self.assertNothingLost(before)

        name = world.name()
        self.assertRun(world.run(), says=["already completed today"])
        world.new_day()
        self.assertRun(world.run(), says=["0 commits to save"])
        self.assertEqual(world.name(), name)

        world.branch_commit("later")
        world.new_day()
        self.assertRun(world.run(), says=["removed later"])
        self.assertUnderName(branch, stash, discard, in_log, young)
        world.git(world.source, "merge-base", "--is-ancestor", name, NAME)

    def test_keeps_what_appears_between_saving_and_removal(self):
        world = self.world
        world.checkout("late-branch")
        world.checkout("late-log")
        # A ref moved without a file change leaves `touched` alone, and so does everything here in the stand-in.
        branch = f"git -C {world.path('late-branch')}"
        log = f"git -C {world.path('late-log')}"
        clean = (
            f"{branch} update-ref refs/heads/late \"$({branch} commit-tree -p HEAD -m late 'HEAD^{{tree}}')\" && "
            f"{log} commit -q --allow-empty -m late && {log} reset -q --keep HEAD~1 && "
            "exec atyrode ovnfs clean --check-logs \"$@\""
        )
        self.assertRun(world.run(clean), says=["skip late-branch: unpushed-branch", "skip late-log: last copies"])
        self.assertEqual(world.left(), {"late-branch", "late-log"})
        before = world.commits()

        world.new_day()
        self.assertRun(world.run(), says=["removed late-branch", "removed late-log"])
        self.assertNothingLost(before)

    def test_name_moved_by_another_run(self):
        world = self.world
        commit = world.branch_commit("branch")
        other = world.git(world.source, "commit-tree", "-m", "another run", "HEAD^{tree}")
        with open(f"{world.registry}.hook", "w") as handle:
            handle.write(f"git -C {shlex.quote(world.source)} update-ref {NAME} {other}")
        before = world.commits()
        self.assertRun(world.run(), says=["moved by another run"])
        self.assertEqual(world.name(), other)
        self.assertEqual(world.left(), {"branch"})
        self.assertNothingLost(before)

        self.assertRun(world.run(), says=["removed branch"])
        self.assertUnderName(commit, other)

    def test_left_over_lock(self):
        world = self.world
        world.branch_commit("branch")
        lock = f"{world.source}/.git/{NAME}.lock"
        os.makedirs(os.path.dirname(lock))
        open(lock, "w").close()
        before = world.commits()
        self.assertRun(world.run(), status=1, says=["nothing removed", "left-over lock", lock])
        self.assertTrue(os.path.exists(lock))
        self.assertEqual(world.left(), {"branch"})
        self.assertNothingLost(before)

    def test_interrupted_after_saving(self):
        world = self.world
        commit = world.branch_commit("branch")
        world.checkout("idle")
        before = world.commits()
        done = world.run("kill -KILL \"$PPID\"")
        self.assertEqual(done.returncode, -9, done.stdout + done.stderr)
        self.assertEqual(world.left(), {"branch", "idle"})
        self.assertUnderName(commit)

        self.assertRun(world.run(), says=["0 commits to save", "removed branch", "removed idle"])
        self.assertNothingLost(before)

    def test_too_little_memory(self):
        world = self.world
        world.branch_commit("branch")
        before = world.commits()
        self.assertRun(world.run(memory_gib=15), says=["nothing removed", "15.0 GiB"])
        self.assertIsNone(world.name())
        world.new_day(first=time.time() - 4 * 86400)
        self.assertRun(world.run(memory_gib=15), status=1, says=["no run has completed for 4 days"])
        self.assertEqual(world.left(), {"branch"})
        self.assertNothingLost(before)

    def test_github_does_not_answer(self):
        world = self.world
        world.branch_commit("branch")
        world.checkout("idle")
        world.git(world.source, "remote", "set-url", "origin", f"{world.root}/nowhere.git")
        before = world.commits()
        self.assertRun(world.run(), says=["nothing removed", "GitHub did not answer"])
        self.assertEqual(world.left(), {"branch", "idle"})
        self.assertNothingLost(before)

    def test_a_folder_that_cannot_be_read_stops_every_removal(self):
        world = self.world
        world.branch_commit("branch")
        world.checkout("idle")
        before = world.commits()
        logs = f"{world.path('branch')}/.git/logs"
        os.chmod(logs, 0)
        self.assertRun(world.run(), status=1, says=["nothing removed", "checkout branch cannot be read"])
        os.chmod(logs, 0o755)
        self.assertEqual(world.left(), {"branch", "idle"})
        self.assertNothingLost(before)

    def test_folder_that_cannot_be_written(self):
        world = self.world
        world.branch_commit("branch")
        world.checkout("idle")
        before = world.commits()
        packs = f"{world.source}/.git/objects/pack"
        os.chmod(packs, 0o555)
        self.assertRun(world.run(), status=1, says=["nothing removed"])
        # The failure stays one until a run completes, so a slot that only waits does not look like a recovery.
        self.assertRun(world.run(memory_gib=1), status=1, says=["still unsolved"])
        os.chmod(packs, 0o755)
        self.assertEqual(world.left(), {"branch", "idle"})
        self.assertIsNone(world.name())
        self.assertNothingLost(before)

        self.assertRun(world.run(), says=["removed branch"])
        self.assertNothingLost(before)

    def test_never_twice_at_once(self):
        world = self.world
        world.checkout("idle")
        os.makedirs(world.state)
        with open(f"{world.state}/lock", "w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            self.assertRun(world.run(), says=["another run is going"])
        self.assertEqual(world.left(), {"idle"})

    def test_a_commit_only_a_head_file_names(self):
        world = self.world
        fetched = world.checkout("fetched")
        commit = world.git(fetched, "commit-tree", "-p", "HEAD", "-m", "fetched once", "HEAD^{tree}")
        with open(f"{fetched}/.git/FETCH_HEAD", "w") as handle:
            handle.write(f"{commit}\t\tbranch 'gone' of elsewhere\n")
        world.checkout("late")
        # After the saving, so only the check before the removal can see it.
        late = shlex.quote(world.path("late"))
        clean = f"git -C {late} commit-tree -p HEAD -m late 'HEAD^{{tree}}' >{late}/.git/ORIG_HEAD && {CLEAN}"
        self.assertRun(world.run(clean), says=[f"saved {commit} from fetched (FETCH_HEAD)", "removed fetched",
                                               "skip late: last copies"])
        self.assertEqual(world.left(), {"late"})
        self.assertUnderName(commit)

    def test_the_name_stays_when_a_file_did_not_arrive(self):
        world = self.world
        world.branch_commit("branch")
        before = world.commits()
        world.faulty_git("files do not arrive")
        self.assertRun(world.run(), status=1, says=["nothing removed", "missing blob"])
        self.assertIsNone(world.name())
        self.assertEqual(world.left(), {"branch"})
        self.assertNothingLost(before)

    def test_the_name_stays_when_it_would_not_reach_every_saved_commit(self):
        world = self.world
        world.branch_commit("one")
        world.branch_commit("two")
        before = world.commits()
        world.faulty_git("a parent is left out")
        self.assertRun(world.run(), status=1, says=["nothing removed", "not reachable"])
        self.assertIsNone(world.name())
        self.assertEqual(world.left(), {"one", "two"})
        self.assertNothingLost(before)

    def test_keeps_a_folder_whose_change_git_status_hides(self):
        world = self.world
        for name, mark in (("skipped", "--skip-worktree"), ("assumed", "--assume-unchanged")):
            path = world.checkout(name)
            world.git(path, "update-index", mark, "README")
            with open(f"{path}/README", "a") as handle:
                handle.write("an edit git was told not to look at\n")
            self.assertEqual(world.git(path, "status", "--porcelain"), "")
        self.assertRun(world.run(), says=["skip skipped: hidden-changes", "skip assumed: hidden-changes"])
        self.assertEqual(world.left(), {"skipped", "assumed"})

    def test_keeps_work_an_unfinished_rebase_or_merge_has_put_aside(self):
        world = self.world
        places = {"rebasing": "rebase-merge/autostash", "applying": "rebase-apply/autostash", "merging": "MERGE_AUTOSTASH"}
        for name, place in places.items():
            path = world.checkout(name)
            with open(f"{path}/README", "a") as handle:
                handle.write("put aside\n")
            aside = world.git(path, "stash", "create")
            with open(f"{path}/README", "w") as handle:
                handle.write("hello\n")
            os.makedirs(os.path.dirname(f"{path}/.git/{place}"), exist_ok=True)
            with open(f"{path}/.git/{place}", "w") as handle:
                handle.write(aside + "\n")
            self.assertEqual(world.git(path, "status", "--porcelain"), "")
        self.assertRun(world.run(), says=[f"skip {name}: autostash" for name in places])
        self.assertEqual(world.left(), set(places))

    def test_a_day_is_not_done_when_ovnfs_stops_before_the_removal(self):
        world = self.world
        world.checkout("idle")
        down = f"{world.registry}.down"
        self.assertRun(world.run(f"touch {shlex.quote(down)} && {CLEAN}"),
                       says=["nothing removed: the ovnfs daemon stopped"])
        self.assertEqual(world.left(), {"idle"})
        os.remove(down)
        self.assertRun(world.run(), says=["removed idle"])

    def test_a_day_is_not_done_when_ovnfs_stops_during_the_removal(self):
        world = self.world
        world.checkout("one")
        world.checkout("two")
        vanish = f"{world.registry}.vanish"
        open(vanish, "w").close()
        self.assertRun(world.run(), says=["removed one", "skip two: missing-path", "daemon stopped during the removal"])
        # It comes back, with its folders.
        os.remove(vanish)
        os.remove(f"{world.registry}.down")
        os.rename(world.path("two") + ".gone", world.path("two"))
        self.assertRun(world.run(), says=["removed two"])

    def test_keeps_a_checkout_with_a_linked_worktree(self):
        world = self.world
        path = world.checkout("linked")
        side = f"{world.root}/side"
        world.git(path, "worktree", "add", "-q", "--detach", side)
        with open(f"{side}/README", "a") as handle:
            handle.write("staged\n")
        world.git(side, "add", "README")
        with open(f"{side}/README", "a") as handle:
            handle.write("changed again\n")
        self.assertRun(world.run(), says=["skip linked: linked-worktree"])
        self.assertEqual(world.left(), {"linked"})
        self.assertEqual(world.git(side, "show", ":README"), "hello\nstaged")

    def test_the_name_stays_when_only_the_commit_graph_still_lists_a_parent(self):
        world = self.world
        parent = world.git(world.source, "commit-tree", "-p", "HEAD", "-m", "parent", "HEAD^{tree}")
        tip = world.git(world.source, "commit-tree", "-p", parent, "-m", "tip", "HEAD^{tree}")
        world.git(world.source, "update-ref", "refs/heads/kept", tip)
        world.git(world.source, "commit-graph", "write", "--reachable")
        holder = world.checkout("holder")
        child = world.git(holder, "commit-tree", "-p", tip, "-m", "child", "HEAD^{tree}")
        world.git(holder, "update-ref", "refs/heads/work", child)
        # The folder loses the parent's object; its commit graph still lists it, and the checkout still holds it.
        os.remove(f"{world.source}/.git/objects/{parent[:2]}/{parent[2:]}")
        self.assertRun(world.run(), status=1, says=["nothing removed", "traverse parents"])
        self.assertIsNone(world.name())
        self.assertEqual(world.left(), {"holder"})
        world.git(holder, "cat-file", "-e", parent)

    def test_fails_when_ovnfs_refuses_every_removal(self):
        world = self.world
        world.checkout("one")
        world.checkout("two")
        world.refuse("one")
        # One refusal among removals that work is a kept folder, nothing more.
        self.assertRun(world.run(), says=["skip one: rm-refused", "removed two", "run completed"])
        world.new_day()
        self.assertRun(world.run(), status=1, says=["refused every removal"])
        self.assertEqual(world.left(), {"one"})
        world.refuse()
        self.assertRun(world.run(), says=["removed one"])


if __name__ == "__main__":
    unittest.main()
