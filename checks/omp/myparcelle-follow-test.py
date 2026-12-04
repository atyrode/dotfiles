"""Exercise the checkout follower and the real OMP startup message offline."""

import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


sys.dont_write_bytecode = True
rpc_fixture, omp, helper, extension = map(Path, sys.argv[1:])
spec = importlib.util.spec_from_file_location("context_check", rpc_fixture)
context = importlib.util.module_from_spec(spec)
spec.loader.exec_module(context)
require = context.require
put = context.put

with tempfile.TemporaryDirectory(prefix="myparcelle-follow-") as temporary:
    fixture = Path(temporary).resolve()
    home = fixture / "home"
    repository = home / "myParcelle"
    upstream = fixture / "upstream"
    state = home / ".local/state/atyrode/myparcelle-follow.json"
    installed = home / ".omp/agent/extensions/myparcelle-rules.js"
    put(installed, extension.read_text(encoding="utf-8"))
    env = context.clean_environment(home)
    for program in ("jq", "timeout"):
        env["PATH"] = str(Path(shutil.which(program)).parent) + os.pathsep + env["PATH"]

    def git(cwd, *args):
        return subprocess.check_output(
            ["git", "-c", "user.name=Context Fixture", "-c",
             "user.email=context@example.invalid", "-C", str(cwd), *args],
            env=env, text=True, timeout=context.TIMEOUT,
        ).strip()

    def follow(expected=None):
        result = subprocess.run(
            ["bash", str(helper.resolve()), str(repository), str(state)],
            env=env, capture_output=True, text=True, timeout=context.TIMEOUT,
        )
        status = json.loads(state.read_text())
        if expected:
            require(result.returncode == 1 and status["reason"] == expected
                    and expected in result.stderr, f"wrong follow refusal: {result.stderr} {status}")
            require(status["behind"] == 1 and status["since"] in status["message"],
                    f"missing incident state: {status}")
        else:
            require(result.returncode == 0 and status["behind"] == 0 and status["message"] is None,
                    f"follow failed: {result.stderr} {status}")

    def warning(expected=None):
        with context.Rpc(omp, home, repository, extensions=True) as rpc:
            messages = rpc.request("get_messages")["messages"]
        warnings = [item for item in messages if item.get("customType") == "myparcelle-stale-rules"]
        if expected:
            require(len(warnings) == 1 and expected in warnings[0]["content"]
                    and "Stop and report" in warnings[0]["content"]
                    and not warnings[0].get("excludeFromContext", False),
                    f"missing model-visible freshness warning: {warnings}")
        else:
            require(not warnings, f"current folder received a freshness warning: {warnings}")

    previous = "# Instructions\n\nPrevious rules.\n"
    current = "# Instructions\n\nCurrent rules.\n\n| Part | Rule |\n| --- | :---- |\n| Git | Keep local work. |\n"
    put(upstream / "AGENTS.md", previous)
    git(upstream, "init", "-q", "--initial-branch=main", "--template=")
    git(upstream, "add", "AGENTS.md")
    git(upstream, "commit", "-qm", "Initial instructions")
    git(upstream, "clone", "-q", ".", str(repository))
    old = git(repository, "rev-parse", "HEAD")
    put(upstream / "AGENTS.md", current)
    git(upstream, "commit", "-qam", "Update instructions")

    git(repository, "switch", "-q", "--detach")
    follow("HEAD is detached")
    require(git(repository, "rev-parse", "HEAD") == old
            and git(repository, "rev-parse", "--abbrev-ref", "HEAD") == "HEAD"
            and (repository / "AGENTS.md").read_text() == previous, "detached checkout moved")
    warning("HEAD is detached")

    git(repository, "switch", "-q", "main")
    put(repository / "AGENTS.md", "Local edit\n")
    follow("tracked files have local changes")
    require(git(repository, "rev-parse", "HEAD") == old
            and (repository / "AGENTS.md").read_text() == "Local edit\n", "dirty checkout changed")
    put(repository / "AGENTS.md", previous)
    watchdog = repository / "WATCHDOG.yml"
    put(watchdog, "local untracked file\n")
    follow()
    require(git(repository, "rev-parse", "HEAD") == git(upstream, "rev-parse", "HEAD")
            and (repository / "AGENTS.md").read_text() == current
            and watchdog.read_text() == "local untracked file\n", "safe fast-forward did not land intact")
    warning()

    put(repository / "AGENTS.md", current.replace("Keep local work.", "Drop local work."))
    warning("the loaded repository rules")
    put(repository / "AGENTS.md", current)
    put(repository / ".git/info/exclude", "WATCHDOG.yml\n")
    put(upstream / "WATCHDOG.yml", "upstream tracked file\n")
    git(upstream, "add", "WATCHDOG.yml")
    git(upstream, "commit", "-qm", "Add file that collides with local untracked file")
    before_collision = git(repository, "rev-parse", "HEAD")
    follow("Git refused the fast-forward (local changes or a file in the way)")
    require(git(repository, "rev-parse", "HEAD") == before_collision
            and watchdog.read_text() == "local untracked file\n", "untracked collision was overwritten")

    git(repository, "switch", "-qc", "feature")
    follow("HEAD is not on main")
    require(git(repository, "symbolic-ref", "--short", "HEAD") == "feature"
            and git(repository, "rev-parse", "HEAD") == before_collision, "feature branch moved")
    git(repository, "switch", "-q", "main")
    put(repository / "local.txt", "Local commit\n")
    git(repository, "add", "local.txt")
    git(repository, "commit", "-qm", "Make main diverge")
    diverged = git(repository, "rev-parse", "HEAD")
    follow("local main and origin/main have diverged")
    require(git(repository, "rev-parse", "HEAD") == diverged
            and watchdog.read_text() == "local untracked file\n", "diverged main changed")
    print("ok: safe checkout follow, refusal states and model-visible startup warning", flush=True)
