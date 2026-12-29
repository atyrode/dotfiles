#!/usr/bin/env python3
"""Which omp a restored Tern chat runs.

Runs the plugin's spawn filter on the two command forms Tern builds to bring a
chat back and executes the result, and reads the restore command the real omp
reports to the terminal (OSC 7577). No model turn and no Tern daemon.
"""

import argparse
import base64
import importlib.util
import json
import os
from pathlib import Path
import pty
import re
import selectors
import shlex
import shutil
import signal
import subprocess
import tempfile
import time


spec = importlib.util.spec_from_file_location(
    "agent_context", Path(__file__).with_name("check-agent-context.py")
)
context = importlib.util.module_from_spec(spec)
spec.loader.exec_module(context)

# What Tern 1.0.7 runs to bring back a chat that reported its command.
RESOLVER = (
    'if [[ $1 == /* ]]; then r=$1; else r=$(builtin whence -p -- "$1" 2>/dev/null); fi; '
    '[[ -n $r ]] && builtin exec -a "$1" -- "$r" "${@:2}"'
)
FLAGS = ["--append-system-prompt", "it's two words", "--append-system-prompt=/rules.md"]
SESSION = "/sessions/a b's.jsonl"


def filtered(plugin, args):
    """The arguments the pane starts with after the plugin's spawn filter."""
    literal = ", ".join(json.dumps(arg) for arg in args)
    script = (
        "local handlers = {}\n"
        "local tern = { on = function(event, handler) handlers[event] = handler end }\n"
        f"{plugin.read_text()}\n"
        f'local spec = {{ program = "zsh", args = {{ {literal} }}, env = {{}} }}\n'
        "for _, arg in (handlers.spawn(spec) or spec).args do print(arg) end\n"
    )
    with tempfile.NamedTemporaryFile("w", suffix=".luau") as source:
        source.write(script)
        source.flush()
        output = subprocess.run(
            ["luau", source.name], check=True, capture_output=True, text=True
        ).stdout
    return output.splitlines()


def check_plugin(plugin, bare, root):
    def stub(path, label):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(f"#!{shutil.which('bash')}\nprintf '%s\\n' {label} \"$@\"\n")
        path.chmod(0o755)
        return str(path)

    stub(root / "path/omp", "installed")
    chosen = stub(root / "chosen/bin/omp", "chosen")
    profile = stub(root / "profile/bin/omp", "profile")
    # A kept build: a link of any name to the bare package.
    kept = root / "kept/omp-0.0.0"
    kept.parent.mkdir()
    kept.symlink_to(bare)
    # A user with no profile, so that only the PATH below can offer an omp.
    environment = dict(os.environ, USER="omp-restore-nobody")
    with_omp = f"{root / 'path'}:{os.environ['PATH']}"
    zsh = shutil.which("zsh")

    def ran(args, path):
        # `-c SCRIPT tern ...`: what the pane's shell is given.
        return subprocess.run(
            [zsh, "-f", *args], check=True, capture_output=True, text=True,
            env=dict(environment, PATH=path),
        ).stdout.splitlines()

    def expect(args, label, arguments, name, path=with_omp):
        after = filtered(plugin, args)
        result = ran(after, path)
        assert result == [label, *arguments], f"{name}: {result}"
        again = filtered(plugin, after)
        assert again == after, f"{name}: wrapped twice: {again}"
        print(f"PASS {name}")

    restore = ["--restore", SESSION, *FLAGS]
    for program, label, name in [
        (f"{bare}/libexec/omp", "installed", "bare binary"),
        (f"{bare}/bin/omp", "installed", "bare package"),
        (f"{kept}/bin/omp", "installed", "kept link to the bare package"),
        (
            "/nix/store/00000000000000000000000000000000-omp-0.0.1/libexec/omp",
            "installed",
            "collected bare binary",
        ),
        (chosen, "chosen", "another chosen omp"),
        (profile, "profile", "launcher path"),
    ]:
        expect(["-c", RESOLVER, "tern", program, *restore], label, restore, name)
    for program in [f"{bare}/libexec/omp", f"{kept}/bin/omp"]:
        expect(
            ["-c", RESOLVER, "tern", program, *restore], "bare", restore,
            f"no installed omp: {program} runs as asked", os.environ["PATH"],
        )

    # A fork, and any chat that reported nothing, comes as the pane's own command.
    forked = ["--append-system-prompt", "it's two words", "--fork", SESSION]

    def command(program):
        return f"{program} --append-system-prompt {shlex.quote(forked[1])} --fork \"$1\""

    for program, label, name, path in [
        (f"{kept}/bin/omp", "installed", "fork of a bare chat", with_omp),
        (f"{kept}/bin/omp", "bare", "no installed omp: fork runs as asked", os.environ["PATH"]),
        (chosen, "chosen", "fork of another chosen omp", with_omp),
    ]:
        expect(["-c", command(program), "tern", SESSION], label, forked, name, path)

    for args, name in [
        (["-c", f"{bare}/bin/omp --append-system-prompt=/rules.md"], "new bare chat"),
        (["-c", 'omp --fork "$1"', "tern", SESSION], "fork of an ordinary chat"),
        (["-c", RESOLVER, "tern", "/bin/claude", "--resume", "id"], "another program"),
        (["-l"], "shell"),
    ]:
        assert filtered(plugin, args) == args, f"{name}: changed"
        print(f"PASS {name} untouched")


def restore_report(executable, root):
    """The command the running omp tells the terminal to restore it with."""
    home = root / "home"
    cwd = root / "project"
    cwd.mkdir(parents=True)
    environment = context.clean_environment(home)
    environment.pop("CI", None)
    environment.update({"TERM": "xterm-256color", "OSC7577_TOKEN": "t" * 32})
    context.put(home / ".omp/agent/config.yml", json.dumps({
        "startup": {"checkUpdate": False, "setupWizard": False},
        "marketplace": {"autoUpdate": False},
        "mcp": {"enabled": False},
    }))
    master, slave = pty.openpty()
    process = subprocess.Popen(
        [executable], cwd=cwd, env=environment, stdin=slave, stdout=slave, stderr=slave,
        start_new_session=True,
    )
    os.close(slave)
    output = bytearray()
    try:
        with selectors.DefaultSelector() as selector:
            selector.register(master, selectors.EVENT_READ)
            deadline = time.monotonic() + 45
            while not (found := re.search(rb"\x1b\]7577;[^\x1b]*?:argv=([^:\x1b]*):", output)):
                assert time.monotonic() < deadline and process.poll() is None, (
                    f"no restore report; terminal tail={bytes(output[-2000:])!r}"
                )
                if selector.select(0.1):
                    try:
                        output.extend(os.read(master, 65536))
                    except OSError:
                        pass
    finally:
        os.close(master)
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        process.wait(timeout=5)
    return [base64.b64decode(word).decode() for word in found[1].split(b",")]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--plugin", required=True, type=Path)
    parser.add_argument("--bare", required=True)
    parser.add_argument("--raw", required=True)
    parser.add_argument("--configured", required=True)
    options = parser.parse_args()
    # OMP's worker daemon runs in a session of its own, so it can outlive the kill
    # in restore_report and still write while the directory is removed.
    with tempfile.TemporaryDirectory(prefix="omp-restore-", ignore_cleanup_errors=True) as temporary:
        root = Path(temporary)
        check_plugin(options.plugin, options.bare, root)

        # The launcher as a profile links it: that path stays across updates.
        launcher = root / "bin/omp"
        launcher.parent.mkdir()
        launcher.symlink_to(options.configured)
        reported = restore_report(str(launcher), root / "launched")
        assert reported[0] == str(launcher), f"launcher chat restores with {reported}"
        print("PASS a chat from the launcher restores through it")

        # The plugin must know the real bare package by what omp reports of it.
        reported = restore_report(options.raw, root / "raw")
        after = filtered(options.plugin, ["-c", RESOLVER, "tern", reported[0], "--restore", SESSION])
        assert after[3] == "/bin/sh", f"bare chat restores with {reported}: {after}"
        print("PASS a bare chat's report is recognised")


if __name__ == "__main__":
    main()
