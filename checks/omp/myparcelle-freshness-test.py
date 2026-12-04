"""Exercise the fetch-only observer and real OMP lifecycle events offline."""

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

with tempfile.TemporaryDirectory(prefix="myparcelle-freshness-") as temporary:
    fixture = Path(temporary).resolve()
    home = fixture / "home"
    repository = home / "myParcelle"
    primary = home / "primary"
    upstream = fixture / "upstream"
    state = home / ".local/state/atyrode/myparcelle-freshness.json"
    installed = home / ".omp/agent/extensions/myparcelle-rules.js"
    put(installed, extension.read_text(encoding="utf-8")
        .replace("@canonicalUrl@", str(upstream)).replace("@maxAgeSeconds@", "1020"))
    env = context.clean_environment(home)
    for program in ("jq", "timeout"):
        env["PATH"] = str(Path(shutil.which(program)).parent) + os.pathsep + env["PATH"]

    def git(cwd, *args):
        return subprocess.check_output(
            ["git", "-c", "user.name=Context Fixture", "-c",
             "user.email=context@example.invalid", "-C", str(cwd), *args],
            env=env, text=True, timeout=context.TIMEOUT,
        ).strip()

    def fetch(expected_behind=None, *, differs=None, reason=None, checkout=repository):
        result = subprocess.run(
            ["bash", str(helper.resolve()), str(checkout), str(state), str(upstream)],
            env=env, capture_output=True, text=True, timeout=context.TIMEOUT,
        )
        status = json.loads(state.read_text())
        require(bool(status["checked"]), f"missing check timestamp: {status}")
        if reason:
            require(result.returncode == 1 and status["reason"] == reason
                    and status["revision"] is None and status["behind"] is None
                    and status["rulesDiffer"] is None and "unknown" in result.stderr,
                    f"failed check did not publish unknown: {result.stderr} {status}")
        else:
            require(result.returncode == 0 and status["behind"] == expected_behind
                    and status["rulesDiffer"] is differs and status["reason"] is None
                    and status["revision"] == git(upstream, "rev-parse", "HEAD"),
                    f"wrong freshness result: {result.stderr} {status}")
        return status

    def check_message(rpc, *expected):
        messages = rpc.request("get_messages")["messages"]
        warnings = [item for item in messages if item.get("customType") == "myparcelle-freshness"]
        if expected:
            require(len(warnings) == 1
                    and all(part in warnings[0]["content"] for part in expected)
                    and not warnings[0].get("excludeFromContext", False),
                    f"expected one model-visible message containing {expected}: {warnings}")
            require("untrusted payload" not in warnings[0]["content"], "state text entered OMP")
        else:
            require(not warnings, f"current folder received a freshness warning: {warnings}")

    def warning(*expected, cwd=repository):
        with context.Rpc(omp, home, cwd, extensions=True) as rpc:
            check_message(rpc, *expected)

    original = "# Instructions\n\nKeep local work.\n\n| Part | Rule |\n| --- | :---- |\n| Git | Keep local work. |\n"
    put(upstream / "AGENTS.md", original)
    git(upstream, "init", "-q", "--initial-branch=main", "--template=")
    git(upstream, "add", "AGENTS.md")
    git(upstream, "commit", "-qm", "Initial instructions")
    git(upstream, "clone", "-q", str(upstream), str(primary))
    git(primary, "worktree", "add", "-q", "--detach", str(repository), "origin/main")
    old = git(repository, "rev-parse", "HEAD")

    warning("freshness is unknown", "state is missing")
    fetch(0, differs=False)
    with context.Rpc(omp, home, repository, extensions=True) as rpc:
        check_message(rpc)
        put(upstream / "app.txt", "Upstream application changed\n")
        git(upstream, "add", "app.txt")
        git(upstream, "commit", "-qm", "Advance without changing rules")
        fetch(1, differs=False)
        rpc.request("new_session")
        check_message(rpc, "1 commit behind main; the rules match", "work in a fresh worktree")

    # A change in significant paragraph structure is not swallowed by comparison.
    changed = original.replace("Keep local work.\n\n|", "Keep local work.\n|", 1)
    put(upstream / "AGENTS.md", changed)
    git(upstream, "commit", "-qam", "Update the instructions")
    watchdog = repository / "app.txt"
    put(watchdog, "local untracked file\n")
    put(repository / "staged.txt", "local staged file\n")
    git(repository, "add", "staged.txt")
    index = Path(git(repository, "rev-parse", "--path-format=absolute", "--git-path", "index"))
    old_index = index.read_bytes()
    status = fetch(2, differs=True)
    require(git(repository, "rev-parse", "HEAD") == old
            and index.read_bytes() == old_index
            and (repository / "AGENTS.md").read_text() == original
            and watchdog.read_text() == "local untracked file\n",
            "the observer changed HEAD, the index or a working file")
    stale = ("loaded myParcelle repository rules are outdated", "git show origin/main:AGENTS.md",
             "Tell the operator in your first reply", 'git -C "$HOME/myParcelle" pull --ff-only origin main')
    warning(*stale)

    healthy = home / "healthy-worktree"
    git(primary, "worktree", "add", "-q", "--detach", str(healthy), "origin/main")
    older = home / "older-worktree"
    git(primary, "worktree", "add", "-q", "--detach", str(older), old)
    status["checked"] = "2001-01-01T00:00:00Z"
    put(state, json.dumps(status))
    warning(*stale, "timer result is overdue")
    warning(cwd=healthy)
    warning(*stale, cwd=older)
    state.unlink()
    warning(*stale, "state is missing")

    status = fetch(2, differs=True)
    status["reason"] = "untrusted payload"
    put(state, json.dumps(status))
    warning(*stale, "timer state is malformed")

    tracking = git(repository, "rev-parse", "origin/main")
    git(repository, "remote", "set-url", "origin", str(fixture / "different-origin"))
    fetch(reason="origin-mismatch")
    require(git(repository, "rev-parse", "origin/main") == tracking, "trusted ref changed with a repointed origin")
    warning("freshness is unknown", "origin is not the canonical repository")
    git(repository, "remote", "set-url", "origin", str(upstream))
    upstream.rename(fixture / "hidden-upstream")
    fetch(reason="fetch-failed")
    fetch(reason="checkout-missing", checkout=fixture / "missing-checkout")
    print("ok: fetch-only checkout probe and OMP startup, linked worktree and new-session warnings", flush=True)
