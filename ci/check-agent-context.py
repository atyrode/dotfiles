#!/usr/bin/env python3
"""Exercise real OMP instruction loading without submitting a model turn.

Only the three explicitly supplied instruction documents enter the fixtures.
Repository configuration, extensions, auth and the caller's home are never copied.
The RPC v2 transport is the upstream ready/negotiate_protocol/get_state contract.
"""

import argparse
import base64
import contextlib
import json
import os
from pathlib import Path
import re
import selectors
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time


TIMEOUT = 45
MAX_FRAME = 1024 * 1024
MAX_MESSAGE = 64 * 1024 * 1024
ADAPTERS = (".omp/agent/AGENTS.md", ".claude/CLAUDE.md", ".codex/AGENTS.md", ".gemini/AGENTS.md")
# ECMAScript trim whitespace, as used by OMP's prompt formatter. Python's
# default strip also removes control characters that OMP preserves.
PROMPT_WHITESPACE = "\t\n\v\f\r \u00a0\u1680\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007\u2008\u2009\u200a\u2028\u2029\u202f\u205f\u3000\ufeff"
NESTED = (
    "Context acceptance: nested cwd body 472dd6bb.\n\n"
    "Preserve this hard-break directive.  \n"
    "Preserve the directive after the break.\n\n\n"
    "Preserve the directive after repeated blank lines.\n\n"
    "| Scope | Directive |\n| :------ | -------: |\n"
    "| Nested | Preserve this entire cell. |\n\n"
    "```text\n| This is code | not a table to compact |\n"
    "    Indentation is meaningful.\n\n\n```\n\n"
    "<instruction>\n\nNever discard this instruction.\n\n</instruction>\n"
)
PROFILE = "Context acceptance: named profile body 3c985bf8.\n"
OVERRIDE = "Context acceptance: explicit agent directory body 5c9ca737.\n"
CLAUDE = "Context acceptance: foreign Claude user body a52f178a.\n"
CODEX = "Context acceptance: foreign Codex user body 716ca833.\n"
GEMINI = "Context acceptance: foreign Antigravity user body 9c4e2b1d.\n"
PROJECT_CLAUDE = "Context acceptance: project Claude body e772842d.\n"
CHANGED = "Context acceptance: new process revision 9e8107c5.\n"


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def document(path):
    value = Path(path).read_bytes().decode("utf-8")
    require(bool(value.strip()), f"empty instruction input: {path}")
    # Never let a candidate @-import escape the instruction-only fixture.
    # Conservatively include code examples in this guard rather than maintaining
    # a second Markdown parser beside OMP's. Ordinary task links are unaffected.
    for token in re.findall(r"(?:^|[ \t])@([./~A-Za-z0-9_-][^\s]*)", value, re.MULTILINE):
        token = token.rstrip(".,;:!?)\\]}\"'")
        require(not token.startswith("/") and ".." not in Path(token).parts,
                f"instruction input has an absolute or traversing @-import: {path}")
    return value


def put(path, content):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(content.encode("utf-8"))


def clean_environment(home, config_home=None):
    """Allowlist, not a list of today's known credential variable names."""
    home = Path(home)
    home.mkdir(parents=True, exist_ok=True)
    result = {
        "PATH": os.defpath,
        "HOME": str(home),
        "XDG_CONFIG_HOME": str(config_home if config_home is not None else home / ".config"),
        "XDG_CACHE_HOME": str(home / ".cache"),
        "XDG_DATA_HOME": str(home / ".local/share"),
        "XDG_STATE_HOME": str(home / ".local/state"),
        "XDG_RUNTIME_DIR": str(home / "run"),
        "TMPDIR": str(home / "tmp"),
        "SHELL": "/bin/sh",
        "TERM": "dumb",
        "LANG": "C.UTF-8",
        "CI": "1",
        "NO_COLOR": "1",
        "PI_NOTIFICATIONS": "off",
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": os.devnull,
        "AWS_EC2_METADATA_DISABLED": "true",
    }
    for key in ("XDG_RUNTIME_DIR", "TMPDIR"):
        Path(result[key]).mkdir(mode=0o700, parents=True, exist_ok=True)
    # Nix-native binaries need these tools, but no arbitrary caller PATH entries.
    for name in ("git", "bash", "env"):
        executable = shutil.which(name)
        if executable:
            result["PATH"] = str(Path(executable).parent) + os.pathsep + result["PATH"]
    return result


class Rpc:
    def __init__(self, executable, home, cwd, *, profile=None, agent_dir=None,
                 legacy_user_adapters=False, config_home=None, extensions=False, persist=False,
                 model="openai/gpt-4.1", tools=",", settings=None, mode="rpc"):
        self.executable = executable
        self.home = Path(home)
        self.cwd = Path(cwd)
        self.profile = profile
        self.agent_dir = agent_dir
        self.legacy_user_adapters = legacy_user_adapters
        self.config_home = config_home
        self.extensions = extensions
        self.persist = persist
        self.model = model
        self.tools = tools
        self.mode = mode
        self.settings = settings or {}
        self.process = None
        self.selector = selectors.DefaultSelector()
        self.buffer = bytearray()
        self.stderr = bytearray()
        self.counter = 0
        self.proxy = socket.socket()

    def __enter__(self):
        try:
            environment = clean_environment(self.home, self.config_home)
            environment["OMP_DAEMON_DIR"] = str(self.home / "daemon")
            # A reserved, non-listening loopback socket rejects catalog HTTP(S)
            # fetches without reaching a provider or a pre-existing local service.
            # The fixture also disables implicit localhost model discovery.
            self.proxy.bind(("127.0.0.1", 0))
            proxy = f"http://127.0.0.1:{self.proxy.getsockname()[1]}"
            environment.update({key: proxy for key in (
                "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy"
            )})
            environment.update({"NO_PROXY": "", "no_proxy": ""})
            if self.agent_dir:
                environment["PI_CODING_AGENT_DIR"] = str(self.agent_dir)
            config = self.home / "acceptance.yml"
            put(config, json.dumps({
                "disabledProviders": ["ollama", "llama.cpp", "lm-studio"],
                "startup": {"checkUpdate": False},
                "marketplace": {"autoUpdate": False},
                "mcp": {"enabled": False},
                # The default RPC agent mesh starts a detached per-user daemon.
                "task": {"crossInstance": False},
                **({"enabledProviders": ["claude", "codex"]} if self.legacy_user_adapters else {}),
                **self.settings,
            }))
            args = [str(self.executable), "--mode", self.mode,
                    "--no-lsp", "--no-title", "--no-skills", "--no-rules",
                    "--model", self.model, "--config", str(config), "--cwd", str(self.cwd)]
            if not self.persist:
                args.append("--no-session")
            # --no-tools also disables extensions. Request no optional tools by
            # default while retaining native extension discovery.
            args.extend([f"--tools={self.tools}"] if self.extensions else ["--no-tools", "--no-extensions"])
            if self.profile:
                args.extend(["--profile", self.profile])
            self.process = subprocess.Popen(args, cwd=self.cwd, env=environment,
                                            stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                            stderr=subprocess.PIPE, start_new_session=True)
            self.selector.register(self.process.stdout, selectors.EVENT_READ, "stdout")
            self.selector.register(self.process.stderr, selectors.EVENT_READ, "stderr")
            ready = self.receive(time.monotonic() + TIMEOUT)
            require(ready.get("type") == "ready", "OMP did not begin with RPC ready")
            require(2 in ready.get("supportedProtocolVersions", []), "OMP lacks lossless RPC v2")
            self.request("negotiate_protocol", protocolVersion=2)
            return self
        except BaseException:
            self.close()
            raise

    def line(self, deadline):
        while b"\n" not in self.buffer:
            remaining = deadline - time.monotonic()
            require(remaining > 0, "OMP RPC response timed out")
            events = self.selector.select(remaining)
            require(bool(events), "OMP RPC response timed out")
            for key, _ in events:
                data = os.read(key.fileobj.fileno(), 65536)
                if not data:
                    self.selector.unregister(key.fileobj)
                    if key.data == "stdout":
                        raise AssertionError("OMP closed stdout before the required RPC response; "
                                             + self.stderr.decode("utf-8", errors="replace")[-4000:])
                elif key.data == "stderr":
                    self.stderr.extend(data)
                    del self.stderr[:-8192]
                else:
                    self.buffer.extend(data)
            require(len(self.buffer) <= MAX_FRAME + 65536, "OMP exceeded physical RPC frame limit")
        line, _, remainder = self.buffer.partition(b"\n")
        self.buffer = bytearray(remainder)
        value = json.loads(line)
        require(isinstance(value, dict), "OMP emitted a non-object RPC frame")
        return value

    def receive(self, deadline):
        frame = self.line(deadline)
        if frame.get("type") != "rpc_chunk":
            return frame
        count, size, chunk_id = frame.get("count"), frame.get("byteLength"), frame.get("chunkId")
        require(isinstance(count, int) and 2 <= count <= 256, "invalid RPC chunk count")
        require(isinstance(size, int) and MAX_FRAME <= size <= MAX_MESSAGE, "invalid RPC chunk size")
        payload = bytearray()
        for index in range(count):
            if index:
                frame = self.line(deadline)
            require(frame.get("type") == "rpc_chunk" and frame.get("chunkId") == chunk_id
                    and frame.get("index") == index and frame.get("count") == count
                    and frame.get("byteLength") == size, "interrupted RPC chunk sequence")
            payload.extend(base64.b64decode(frame["data"], validate=True))
            require(len(payload) <= size, "RPC chunks exceeded declared size")
        require(len(payload) == size, "incomplete RPC chunk sequence")
        result = json.loads(payload)
        require(isinstance(result, dict), "invalid reassembled RPC frame")
        return result

    def request(self, command, *, allow_inference=False, **fields):
        self.counter += 1
        request_id = f"context-{self.counter}"
        self.process.stdin.write((json.dumps({"id": request_id, "type": command, **fields}) + "\n").encode())
        self.process.stdin.flush()
        deadline = time.monotonic() + TIMEOUT
        while True:
            frame = self.receive(deadline)
            kind = frame.get("type")
            message = frame.get("message")  # a notice carries its text here
            custom_start = self.extensions and isinstance(message, dict) and message.get("role") == "custom"
            require(kind != "rpc_frame_error" and (allow_inference or
                    (kind != "agent_start" and (kind != "message_start" or custom_start))),
                    f"unexpected inference or RPC transport error: {kind}")
            if frame.get("id") != request_id:
                continue
            require(frame.get("type") == "response" and frame.get("command") == command
                    and frame.get("success") is True, f"OMP {command} failed: {frame}")
            return frame.get("data")

    def prompt(self):
        state = self.request("get_state")
        require(isinstance(state, dict), "OMP get_state has no state")
        require(state.get("messageCount") == 0 and state.get("isStreaming") is False,
                "context inspection unexpectedly submitted a model turn")
        prompt = state.get("systemPrompt")
        if isinstance(prompt, list):
            require(all(isinstance(part, str) for part in prompt), "invalid systemPrompt parts")
            prompt = "\n".join(prompt)
        require(isinstance(prompt, str) and bool(prompt), "OMP returned no systemPrompt")
        return prompt

    def close(self):
        try:
            if self.process is not None:
                if self.process.stdin and not self.process.stdin.closed:
                    self.process.stdin.close()
                try:
                    self.process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    os.killpg(self.process.pid, signal.SIGTERM)
                    try:
                        self.process.wait(timeout=3)
                    except subprocess.TimeoutExpired:
                        os.killpg(self.process.pid, signal.SIGKILL)
                        self.process.wait(timeout=3)
                    raise AssertionError("OMP did not shut down after RPC EOF")
                require(self.process.returncode == 0,
                        f"OMP exited {self.process.returncode}: "
                        + self.stderr.decode("utf-8", errors="replace")[-4000:])
        finally:
            self.selector.close()
            self.proxy.close()
            if self.process:
                for stream in (self.process.stdin, self.process.stdout, self.process.stderr):
                    if stream:
                        stream.close()

    def __exit__(self, kind, value, traceback):
        if kind:
            # Preserve the assertion that caused failure; teardown still runs.
            with contextlib.suppress(AssertionError, BrokenPipeError):
                self.close()
        else:
            self.close()


def rendered_document(content):
    """Apply OMP's presentation rules to an expected file body, never the prompt.

    Mirrors the unconditional formatting in upstream packages/utils/src/prompt.ts:
    trailing whitespace, table padding, blank runs and blanks before XML closers.
    File boundaries matter because OMP formats the entire assembled prompt.
    Directive text, interior spacing and code indentation remain significant.
    """
    source = content.split("\n") + ["</file>"]
    lines = ["<file>"]
    fenced = False
    index = 0
    while index < len(source):
        line = source[index].rstrip(PROMPT_WHITESPACE)
        index += 1
        stripped = line.lstrip(" \t")
        if stripped and ord(stripped[0]) >= 128:
            stripped = stripped.lstrip(PROMPT_WHITESPACE)
        if stripped.startswith(("```", "~~~")):
            fenced = not fenced
        elif not fenced:
            if len(stripped) >= 2 and stripped.startswith("|") and stripped.endswith("|"):
                separator = len(stripped) > 2 and all(char in "-:|" or char in PROMPT_WHITESPACE
                                                      for char in stripped)
                if separator or not any(char in stripped for char in ("\r", "\u2028", "\u2029")):
                    indent = line[:len(line) - len(stripped)]
                    cells = [cell.strip(PROMPT_WHITESPACE) for cell in stripped.split("|")[1:-1]]
                    if separator:
                        cells = [(":" if cell.startswith(":") else "") + "---"
                                 + (":" if cell.endswith(":") else "") for cell in cells if cell]
                    line = indent + "|" + "|".join(cells) + "|"
            if not line:
                if index < len(source) and not source[index].strip(PROMPT_WHITESPACE):
                    while lines and not lines[-1]:
                        lines.pop()
                    while index < len(source) and not source[index].strip(PROMPT_WHITESPACE):
                        index += 1
                    continue
            elif re.fullmatch(r"</[a-z_-]+>", stripped):
                while lines and not lines[-1]:
                    lines.pop()
        lines.append(line)
    return "\n".join(lines[1:-1]) + "\n"


def check_prompt(prompt, ordered, absent=(), common=None):
    previous = -1
    for label, body in ordered:
        body = rendered_document(body)
        require(prompt.count(body) == 1, f"{label}: expected exactly one complete rendered document")
        position = prompt.index(body)
        require(position > previous, f"{label}: wrong instruction order")
        previous = position
    for label, body in absent:
        require(rendered_document(body) not in prompt, f"{label}: unexpectedly loaded")
    if common is not None:
        require(prompt.count(rendered_document(common)) == 1,
                "common policy: expected exactly one complete rendered document")


def personal_home(home, personal):
    source = home / ".config/agents/AGENTS.md"
    put(source, personal)
    for adapter in ADAPTERS:
        link = home / adapter
        link.parent.mkdir(parents=True, exist_ok=True)
        link.symlink_to(source)


def exercise(executable, root, personal, common):
    with tempfile.TemporaryDirectory(prefix="agent-context-") as temporary:
        fixture = Path(temporary)
        home = fixture / "home"
        personal_home(home, personal)
        repository = home / "repository"
        put(repository / "AGENTS.md", root)
        env = clean_environment(home)

        def git(cwd, *args):
            return subprocess.check_output(
                ["git", "-c", "user.name=Context Fixture", "-c",
                 "user.email=context@example.invalid", "-C", str(cwd), *args],
                env=env, text=True, timeout=TIMEOUT,
            )

        git(repository, "init", "-q", "--initial-branch=main", "--template=")
        git(repository, "add", "AGENTS.md")
        git(repository, "commit", "-qm", "Initial instructions")
        upstream = fixture / "upstream"
        git(repository, "clone", "-q", ".", str(upstream))
        git(repository, "remote", "add", "origin", str(upstream))
        git(repository, "fetch", "-q", "origin", "main")
        put(upstream / "AGENTS.md", root + "\n" + CHANGED)
        git(upstream, "commit", "-qam", "Update instructions")
        (repository / "CLAUDE.md").symlink_to("AGENTS.md")
        nested = repository / "nested"
        put(nested / "AGENTS.md", NESTED)
        base = [("personal", personal), ("repository root", root)]

        def inspect(label, cwd=repository, ordered=base, absent=(), **options):
            with Rpc(executable, home, cwd, **options) as rpc:
                prompt = rpc.prompt()
                check_prompt(prompt, ordered, absent, common if any(body == root for _, body in ordered) else None)
            print(f"ok: {label}", flush=True)
            return prompt

        inspect("default root and identical adapters", absent=[("nested body", NESTED)])
        nested_order = base + [("nested", NESTED)]
        nested_prompt = inspect("nested cwd ancestor order", nested, nested_order)
        for label, before, after in (
            ("changed directive", "Never discard this instruction.", "Discard this instruction."),
            ("changed code indentation", "    Indentation is meaningful.", "Indentation is meaningful."),
        ):
            changed_prompt = nested_prompt.replace(before, after, 1)
            require(changed_prompt != nested_prompt, f"{label}: runtime fixture text is absent")
            try:
                check_prompt(changed_prompt, nested_order, common=common)
            except AssertionError:
                continue
            raise AssertionError(f"{label}: normalization hid a changed instruction body")
        profile_dir = home / ".omp/profiles/context-check/agent"
        put(profile_dir / "AGENTS.md", PROFILE)
        inspect("named profile", ordered=[("profile", PROFILE), ("root", root)],
                absent=[("default personal", personal)], profile="context-check")
        inspect("empty profile boundary", ordered=[("root", root)],
                absent=[("default personal", personal), ("other profile", PROFILE)], profile="context-empty")
        override_dir = home / "custom-agent"
        put(override_dir / "AGENTS.md", OVERRIDE)
        inspect("explicit agent directory", ordered=[("override", OVERRIDE), ("root", root)],
                absent=[("default personal", personal), ("other profile", PROFILE)], agent_dir=override_dir)
        outside = home / "outside"
        outside.mkdir()
        inspect("outside repository", outside, [("personal", personal)],
                [("repository", root), ("common", common), ("nested", NESTED)])

        # Distinct adapter bodies cannot be hidden by whole-file deduplication.
        # The legacy opt-in no longer enables foreign user guidance, even when
        # OMP has no native user document.
        for adapter, body in ((ADAPTERS[1], CLAUDE), (ADAPTERS[2], CODEX), (ADAPTERS[3], GEMINI)):
            (home / adapter).unlink()
            put(home / adapter, body)
        foreign_user = [
            ("Claude user adapter", CLAUDE),
            ("Codex user adapter", CODEX),
            ("Antigravity user adapter", GEMINI),
        ]
        inspect("native user guidance with foreign adapters present",
                absent=foreign_user, legacy_user_adapters=True)
        (home / ADAPTERS[0]).unlink()
        inspect("legacy opt-in does not load foreign user guidance",
                ordered=[("root", root)], absent=[("personal", personal), *foreign_user],
                legacy_user_adapters=True)
        (home / ADAPTERS[0]).symlink_to(home / ".config/agents/AGENTS.md")

        claude_project = repository / "claude-project"
        put(claude_project / ".claude/CLAUDE.md", PROJECT_CLAUDE)
        inspect("project Claude guidance still loads", cwd=claude_project,
                ordered=base + [("project Claude guidance", PROJECT_CLAUDE)], absent=foreign_user)

        with Rpc(executable, home, repository) as rpc:
            check_prompt(rpc.prompt(), base, common=common)
            advertised = git(repository, "ls-remote", "--exit-code", "origin",
                             "refs/heads/main").split()[0]
            require(git(repository, "rev-parse", "origin/main").strip() != advertised,
                    "fixture remote moved while the local tracking ref stayed behind")
            git(repository, "fetch", "-q", "origin", "main")
            require(git(repository, "rev-parse", "origin/main").strip() == advertised,
                    "fixture fetched the advertised main revision")
            current = git(repository, "show", f"{advertised}:AGENTS.md")
            check_prompt(rpc.prompt(), base, [("unloaded upstream rules", current)], common)
            worktree = home / "fresh-worktree"
            git(repository, "worktree", "add", "-q", "--detach", str(worktree), "origin/main")
            inspect("new session in a current linked worktree", cwd=worktree,
                    ordered=[("personal", personal), ("current revision", current)])
            git(repository, "merge", "-q", "--ff-only", "origin/main")
            check_prompt(rpc.prompt(), base, [("unloaded fast-forward", CHANGED)], common)
        inspect("new session after fast-forward", ordered=[("personal", personal),
                                                            ("current revision", current)])

        portable_home = fixture / "portable-home"
        with Rpc(executable, portable_home, repository) as rpc:
            check_prompt(rpc.prompt(), [("root", root), ("new revision", CHANGED)],
                         [("personal", personal), ("nested", NESTED)], common)
        print("ok: portable repository without personal policy", flush=True)
        with Rpc(executable, portable_home, outside) as rpc:
            check_prompt(rpc.prompt(), [], [("personal", personal), ("repository", root),
                                           ("common", common), ("nested", NESTED)])
        print("ok: outside repository without personal policy", flush=True)

        # A daemon client creates its runtime directory before spawning the
        # detached worker, even if RPC exits before the worker is ready.
        for rpc_home in (home, portable_home):
            require(not (rpc_home / "daemon").exists(),
                    f"OMP RPC started a daemon in {rpc_home.name}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--omp", required=True, type=Path)
    parser.add_argument("--repository", required=True, type=Path)
    parser.add_argument("--personal-context", required=True, type=Path)
    parser.add_argument("--common-policy", required=True, type=Path)
    args = parser.parse_args()
    root = document(args.repository / "AGENTS.md")
    personal = document(args.personal_context)
    common = document(args.common_policy)
    require(root.count(common) == 1, "candidate root must contain the exact common source once")
    require(common not in personal, "personal context must not duplicate common repository policy")
    require(personal not in root, "candidate root must not embed the personal document")
    executable = args.omp.absolute()
    require(executable.is_file() and os.access(executable, os.X_OK), f"not executable: {executable}")
    exercise(executable, root, personal, common)


if __name__ == "__main__":
    try:
        main()
    except (AssertionError, OSError, ValueError, subprocess.SubprocessError) as error:
        print(f"agent context check failed: {error}", file=sys.stderr)
        sys.exit(1)
