"""Once a day: save what only ovnfs checkouts hold, then remove the idle ones.

For each --source folder:

1. Save. Every commit that the folder or one of its checkouts holds under a name, a log or a *_HEAD file, and that
   neither a name of the folder nor GitHub keeps for good (a --keep-branch or a pull request head), is copied into the
   folder. Never saved: files that were not committed, and commits that no name and no log knows.
2. Name. refs/saved/last-copies in the folder moves, from the value read before step 1, to a commit that descends from
   that value and from every saved commit.
3. Prove. Every saved commit, and every file of every commit under the name, is in the folder.

Then the CLEAN command (`atyrode ovnfs clean --check-logs`) removes checkouts of those folders not written for 24
hours, reading the logs and names of each right before it goes.

Anything that goes wrong ends the run before anything is removed. Exit status 0: the run completed, or it will be
tried again at the next slot (too little memory, no answer from GitHub or ovnfs, the name moved by another run).
Exit status 1, which operator-alerts reports as a failed unit: something a person has to look at, or no run has
completed for --max-days days.

`git push --mirror` in a folder would send the name and everything under it: never push it.

Usage: daily-clean.py --source DIR ... --ovnfs PATH --state-dir DIR --cache-dir DIR [options] -- CLEAN ...
"""

import argparse
import fcntl
import glob
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import time

NAME = "refs/saved/last-copies"
ZERO = "0" * 40
HEX = re.compile(r"[0-9a-f]{40}")
MIN_AGE_HOURS = 24
FETCH_SECONDS = 1800
SUMMARY = re.compile(r"atyrode ovnfs clean: removed (\d+), skipped \d+")
ENV = dict(os.environ, GIT_OPTIONAL_LOCKS="0", GIT_TERMINAL_PROMPT="0", OVNFS_NO_AUTOSTART="1")


class Deferred(Exception):
    """Nothing is removed, and a later slot is expected to do better."""


class Failed(Exception):
    """Nothing is removed, and somebody has to look."""


def say(line):
    print(line, flush=True)


def git(git_dir, *args, stdin=None, stdout=subprocess.PIPE, timeout=None):
    """Output of one git command; every write is synced to disk and nothing is ever collected. `stdin` is text or a file."""
    # The commit graph is a list beside the objects, and git believes it: a proof has to read the objects themselves.
    command = ["git", f"--git-dir={git_dir}", "-c", "gc.auto=0", "-c", "maintenance.auto=false", "-c", "core.fsync=all",
               "-c", "core.commitGraph=false", *args]
    feed = {"input": stdin} if stdin is None or isinstance(stdin, str) else {"stdin": stdin}
    done = subprocess.run(command, **feed, stdout=stdout, stderr=subprocess.PIPE, text=True, errors="replace", env=ENV,
                          timeout=timeout)
    if done.returncode:
        raise Failed(f"git {args[0]} in {git_dir}: {done.stderr.strip()[-300:]}")
    return done.stdout


def lines(ids):
    """rev-list and update-ref stop reading at an empty line: never send one."""
    return "".join(f"{x}\n" for x in ids)


class Place:
    """The git directory of a source folder or of one checkout of it."""

    def __init__(self, label, path):
        self.label = label
        # Without its own .git, git would answer for a repository further up.
        if not os.path.exists(os.path.join(path, ".git")):
            raise Failed(f"{path} has no .git")
        done = subprocess.run(
            ["git", "-C", path, "rev-parse", "--path-format=absolute", "--git-dir", "--git-common-dir", "--git-path", "objects"],
            capture_output=True, text=True, env=ENV,
        )
        if done.returncode:
            raise Failed(f"{path} is no git repository that can be read: {done.stderr.strip()[-200:]}")
        self.git_dir, self.common_dir, self.objects = done.stdout.splitlines()

    def names(self):
        out = git(self.git_dir, "for-each-ref", "--format=%(objectname) %(refname)")
        return [line.split(" ", 1) for line in out.splitlines()]

    def held(self):
        """{id: where} for every id that a name, any log or a *_HEAD file holds. Raises when any of them cannot be read."""
        found = {}

        def add(value, where):
            if value != ZERO and HEX.fullmatch(value):
                found.setdefault(value, where)

        for value, ref in self.names():
            add(value, ref)

        directories = [self.git_dir, self.common_dir]
        try:
            directories += [entry.path for entry in os.scandir(os.path.join(self.common_dir, "worktrees"))]
        except FileNotFoundError:
            pass

        def unreadable(error):
            if not isinstance(error, FileNotFoundError):
                raise error

        for directory in dict.fromkeys(directories):
            logs = os.path.join(directory, "logs")
            for root, _, files in os.walk(logs, onerror=unreadable):
                for name in files:
                    where = f"log of {os.path.relpath(os.path.join(root, name), logs)}"
                    with open(os.path.join(root, name), errors="replace") as handle:
                        for line in handle:
                            add(line[:40], where)
                            add(line[41:81], where)
            for entry in os.scandir(directory):
                if entry.name.endswith("HEAD") and entry.is_file():
                    with open(entry.path, errors="replace") as handle:
                        for line in handle:
                            add(line[:40], entry.name)
        return found

    def kinds(self, ids):
        out = git(self.git_dir, "cat-file", "--batch-check=%(objectname) %(objecttype)", stdin=lines(ids))
        return dict(line.split(" ")[:2] for line in out.splitlines())


def listing(ovnfs, source):
    """{id: checkout} of the git checkouts of one source folder."""
    done = subprocess.run([ovnfs, "ls", "--json"], capture_output=True, text=True, env=ENV, timeout=300)
    if done.returncode:
        raise Deferred(f"ovnfs could not list its checkouts: {done.stderr.strip()[-200:]}")
    checkouts = json.loads(done.stdout)["checkouts"]
    return {c["id"]: c for c in checkouts if c["source"] == source and c["git"]}


def bare(path, objects):
    """A private bare repository that borrows the folder's objects."""
    subprocess.run(["git", "init", "-q", "--bare", path], check=True, env=ENV)
    # Only one run at a time uses the cache, so any lock in it is left over.
    for lock in glob.glob(f"{path}/**/*.lock", recursive=True):
        os.remove(lock)
    with open(f"{path}/objects/info/alternates", "w") as handle:
        handle.write(objects + "\n")


def on_github(copy, source, url, keep):
    """Tips of what GitHub keeps for good: the kept branches and every pull request head."""
    specs = ["+refs/heads/*:refs/remotes/gh/*", "+refs/pull/*/head:refs/pull/*"]
    for attempt in (1, 2):
        bare(copy, source.objects)
        try:
            git(copy, "fetch", "-q", "--prune", "--no-tags", "--no-auto-gc", url, *specs, timeout=FETCH_SECONDS)
            break
        except subprocess.TimeoutExpired as error:
            raise Deferred(f"GitHub did not answer in time: {error}") from None
        except Failed as error:
            if subprocess.run(["git", "ls-remote", "--exit-code", url, "HEAD"], capture_output=True, env=ENV, timeout=300).returncode:
                raise Deferred(f"GitHub did not answer: {error}") from None
            # The remote answers, so the trouble is here: the copy is built again once, and then it is a full disk or worse.
            if attempt == 2:
                raise
            shutil.rmtree(copy)
    out = git(copy, "for-each-ref", "--format=%(objectname) %(refname)", "refs/pull/", *(f"refs/remotes/gh/{b}" for b in keep))
    tips = [line.split(" ", 1) for line in out.splitlines()]
    if not any(ref.startswith("refs/remotes/gh/") for _, ref in tips):
        raise Failed(f"GitHub has none of the branches {', '.join(keep)}")
    return [value for value, _ in tips]


def unsaved(held, reached):
    """{commit: [places]} for the commits among the ids of `held` that are not reached."""
    wanted, gone = {}, set()
    for place, ids in held.items():
        kinds = place.kinds(ids)
        # A tag keeps what it points at; one of a tree or a file keeps no commit.
        kinds.update(place.kinds([f"{value}^{{}}" for value, kind in kinds.items() if kind == "tag"]))
        for value, kind in kinds.items():
            if kind == "missing":
                gone.add(value)
            elif kind == "commit" and value not in reached:
                wanted.setdefault(value, []).append(place)
    gone -= wanted.keys()
    if gone:
        say(f"note: {len(gone)} ids in logs name objects that exist no more")
    return wanted


def copy_into(source, transfer, held_tips, wanted, held):
    """Copy the objects of the wanted commits into the folder, as one pack. Returns the commits that are there now."""
    shutil.rmtree(transfer, ignore_errors=True)
    bare(transfer, source.objects)
    by_place = {}
    for commit, places in wanted.items():
        by_place.setdefault(places[0], []).append(commit)

    def fetch(place, commits):
        git(transfer, "fetch", "-q", "--no-tags", "--no-auto-gc", "--no-write-fetch-head", place.git_dir,
            *(f"+{x}:refs/last/{x}" for x in commits), timeout=FETCH_SECONDS)

    lost = set()
    for place, commits in by_place.items():
        for start in range(0, len(commits), 200):
            batch = commits[start:start + 200]
            try:
                fetch(place, batch)
                continue
            except Failed:
                if os.path.isdir(place.git_dir):
                    raise
            # Somebody else removed this checkout while the run was going: another one may hold the same commits.
            for commit in batch:
                for other in wanted[commit]:
                    if os.path.isdir(other.git_dir):
                        fetch(other, [commit])
                        break
                else:
                    lost.add(commit)
                    say(f"note: {commit} went with {place.label}, removed by somebody else before it was saved")
    found = [x for x in wanted if x not in lost]
    # A commit only a log of the folder holds is in the folder already.
    absent = [x for x, kind in source.kinds(found).items() if kind == "missing"]
    if absent:
        # --local: only what the folder lacks. index-pack checks every object it writes.
        with open(f"{transfer}/new.pack", "w+b") as pack:
            revs = lines([*absent, *(f"^{tip}" for tip in held_tips)])
            git(transfer, "pack-objects", "-q", "--revs", "--local", "--stdout", stdin=revs, stdout=pack)
            pack.seek(0)
            git(source.git_dir, "index-pack", "--stdin", stdin=pack)
    shutil.rmtree(transfer)
    for commit in found:
        place = wanted[commit][0]
        say(f"saved {commit} from {place.label} ({held[place].get(commit, 'tagged')})")
    return found


def move_name(source, old, commits, label):
    """Put the name on a new commit above its old value and every saved commit, once all of it is proven there."""
    # The ids no other saved commit descends from are enough to reach them all. The old value stays the first parent.
    tips = git(source.git_dir, "rev-list", "--stdin", stdin=lines([*commits, *(f"^{x}^@" for x in commits)])).split()
    tree = git(source.git_dir, "hash-object", "-w", "-t", "tree", "--stdin", stdin="").strip()
    who = f"saved last copies <saved@localhost> {int(time.time())} +0000"
    parents = "".join(f"parent {x}\n" for x in ([old] if old != ZERO else []) + tips)
    message = f"Saved last copies ({label}). Never push."
    commit = git(source.git_dir, "hash-object", "-w", "-t", "commit", "--stdin",
                 stdin=f"tree {tree}\n{parents}author {who}\ncommitter {who}\n\n{message}\n").strip()
    unreached = set(commits) - set(git(source.git_dir, "rev-list", commit).split())
    if unreached:
        raise Failed(f"{len(unreached)} saved commits are not reachable from the new name")
    # rev-list fails on a missing tree or file. What origin/main has is not walked.
    main = [f"^{value}" for value, ref in source.names() if ref == "refs/remotes/origin/main"]
    git(source.git_dir, "rev-list", "--objects", "--quiet", "--stdin", stdin=lines([commit, *main]))
    try:
        git(source.git_dir, "update-ref", NAME, commit, old)
    except Failed as error:
        if current(source) != old:
            raise Deferred(f"{NAME} of {label} was moved by another run meanwhile") from None
        raise error
    say(f"{NAME} of {label}: {commit} ({len(commits)} commits newly under it)")


def current(source):
    return next((value for value, ref in source.names() if ref == NAME), ZERO)


def save(source_path, args):
    """Put every commit only this folder's checkouts or logs hold under the folder's name. Returns how many."""
    source = Place(source_path, source_path)
    locks = glob.glob(f"{source.common_dir}/refs/saved/**/*.lock", recursive=True)
    if locks:
        raise Failed(f"left-over lock {locks[0]}: remove it by hand once no git runs in the folder")
    old = current(source)
    url = git(source.git_dir, "remote", "get-url", "origin").strip()
    key = hashlib.sha256(source_path.encode()).hexdigest()[:16]
    copy = os.path.join(args.cache_dir, f"{key}.git")
    served = on_github(copy, source, url, args.keep_branch)
    # Names of the folder keep their commits; its remote-tracking copies do not, a fetch drops them.
    held_tips = [value for value, ref in source.names() if not ref.startswith("refs/remotes/")]
    reached = set(git(copy, "rev-list", "--ignore-missing", "--stdin", stdin=lines([*held_tips, *served])).split())

    # {place: {id: where}} of what is not reached; a thousand checkouts hold almost only reached ids.
    held = {}

    def read(place):
        ids = {value: where for value, where in place.held().items() if value not in reached}
        if ids:
            held[place] = ids

    checkouts = listing(args.ovnfs, source_path)
    read(source)
    for checkout_id, checkout in checkouts.items():
        try:
            read(Place(checkout["name"], checkout["path"]))
        except (Failed, OSError) as error:
            # Somebody may have removed it since it was listed; one that is still there has to be read.
            if checkout_id in listing(args.ovnfs, source_path):
                raise Failed(f"checkout {checkout['name']} cannot be read: {error}") from None

    wanted = unsaved(held, reached)
    say(f"{source_path}: {len(checkouts)} checkouts read, {len(wanted)} commits to save")
    if not wanted:
        return 0
    transfer = os.path.join(args.cache_dir, f"{key}-transfer.git")
    found = copy_into(source, transfer, held_tips, wanted, held)
    if found:
        move_name(source, old, found, source_path)
    return len(found)


def available_gib(meminfo):
    with open(meminfo) as handle:
        for line in handle:
            if line.startswith("MemAvailable:"):
                return int(line.split()[1]) / 1024 / 1024
    raise Failed(f"{meminfo} does not say how much memory is available")


def run(args):
    try:
        available = available_gib(args.meminfo)
        if available < args.min_memory_gib:
            raise Deferred(f"{available:.1f} GiB of memory available, {args.min_memory_gib:g} needed")
        if not answers(args.ovnfs):
            raise Deferred("the ovnfs daemon does not answer")
        saved = sum(save(source, args) for source in args.source)
    except Deferred as reason:
        raise Deferred(f"nothing removed: {reason}") from None
    except Exception as error:
        raise Failed(f"nothing removed: {error}") from error
    say(f"saved {saved} commits; removing")
    remove(args)
    say("run completed")


def answers(ovnfs):
    return not subprocess.run([ovnfs, "status"], capture_output=True, env=ENV, timeout=300).returncode


def remove(args):
    """Run the removal, passing on what it says. Returns only when what it set out to remove could be removed."""
    command = [*args.clean, "--min-age-hours", str(MIN_AGE_HOURS), *(f"--source={s}" for s in args.source)]
    removed, refused = None, 0
    with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace", env=ENV) as process:
        for line in process.stdout:
            line = line.rstrip("\n")
            say(line)
            if summary := SUMMARY.fullmatch(line):
                removed = int(summary[1])
            elif line.startswith("skip ") and line.endswith(": rm-refused"):
                refused += 1
    if process.returncode:
        raise Failed(f"the removal stopped with status {process.returncode}; what it removed is listed above")
    # Without a daemon `clean` ends well all the same: with no summary, or with what was left skipped.
    if removed is None:
        raise Deferred("nothing removed: the ovnfs daemon stopped before the removal")
    # A daemon that goes takes its folders with it, so what it left is not even refused: ask every time.
    if not answers(args.ovnfs):
        raise Deferred(f"the ovnfs daemon stopped during the removal, after {removed} folders")
    if refused and not removed:
        raise Failed(f"ovnfs refused every removal ({refused} tried); nothing removed")


def main(argv):
    parser = argparse.ArgumentParser(description="Save what only ovnfs checkouts hold, then remove the idle ones.")
    parser.add_argument("--source", action="append", required=True, help="source folder whose checkouts are cleaned")
    parser.add_argument("--keep-branch", action="append", help="branch GitHub never drops (default: main)")
    parser.add_argument("--ovnfs", required=True)
    parser.add_argument("--state-dir", required=True)
    parser.add_argument("--cache-dir", required=True)
    parser.add_argument("--meminfo", default="/proc/meminfo")
    parser.add_argument("--min-memory-gib", type=float, default=16)
    parser.add_argument("--max-days", type=float, default=3)
    parser.add_argument("clean", nargs="+", help="the removal command, after --")
    args = parser.parse_args(argv)
    args.keep_branch = args.keep_branch or ["main"]
    os.umask(0o077)
    os.makedirs(args.state_dir, exist_ok=True)
    os.makedirs(args.cache_dir, exist_ok=True)

    lock = open(os.path.join(args.state_dir, "lock"), "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        say("another run is going; this one does nothing")
        return 0

    path = os.path.join(args.state_dir, "state.json")
    now = time.time()
    try:
        with open(path) as handle:
            state = json.load(handle)
    except FileNotFoundError:
        state = {"first": now, "success": None, "error": None}

    def remember():
        with open(path + ".new", "w") as handle:
            json.dump(state, handle)
        os.replace(path + ".new", path)

    remember()
    if not state["error"] and state["success"] and time.gmtime(state["success"])[:3] == time.gmtime(now)[:3]:
        say("a run already completed today")
        return 0
    try:
        run(args)
    except Deferred as reason:
        if state["error"]:
            say(f"FAILED, nothing removed: still unsolved: {state['error']} (this time: {reason})")
            return 1
        days = (now - (state["success"] or state["first"])) / 86400
        if days >= args.max_days:
            say(f"FAILED: no run has completed for {days:.0f} days: {reason}")
            return 1
        say(f"tried again at the next slot: {reason}")
        return 0
    except Exception as error:
        state["error"] = str(error)
        remember()
        say(f"FAILED: {error}")
        return 1
    state.update(success=now, error=None)
    remember()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
