"""Exercise myparcelle-fetch.sh safety and real-OMP rules-sync.js behavior offline."""

from datetime import datetime, timezone
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import uuid


sys.dont_write_bytecode = True
rpc_fixture, omp, helper, extension, ovnfs = map(Path, sys.argv[1:])
spec = importlib.util.spec_from_file_location("context_check", rpc_fixture)
context = importlib.util.module_from_spec(spec)
spec.loader.exec_module(context)
require = context.require
put = context.put

source_text = extension.read_text(encoding="utf-8")
for forbidden_api in ("AgentRegistry", "getSystemPrompt", "systemPromptSources"):
    require(forbidden_api not in source_text, f"rules-sync.js must not reference {forbidden_api}")

with tempfile.TemporaryDirectory(prefix="rules-sync-") as temporary:
    fixture = Path(temporary).resolve()
    home = fixture / "home"
    launch = home / "myParcelle"
    repository = home / "launch-parent" / "launch-checkout"
    primary = home / "primary"
    upstream = fixture / "upstream"
    state = home / "run/atyrode-myparcelle/freshness.json"
    state.parent.mkdir(parents=True, mode=0o700)
    cache = home / ".local/state/atyrode/myparcelle-freshness.git"
    receipt = home / "provider.json"
    service_receipt = home / "service-result"
    installed = home / ".omp/agent/extensions/rules-sync.js"
    module_enabled = installed.parent.parent / "rules-sync-module-enabled.js"
    module_disabled = installed.parent.parent / "rules-sync-module-disabled.js"
    mode_flag = home / "rules-sync-mode"

    def render_module(enabled):
        return (
            source_text
            .replace("@myParcelleEnabled@", "true" if enabled else "false")
            .replace("@canonicalUrl@", str(upstream))
            .replace("@maxAgeSeconds@", "1020")
            .replace("@observerGit@", str(cache))
            .replace("@observationDir@", "atyrode-myparcelle")
            .replace("@ovnfs@", str(ovnfs))
        )

    put(module_enabled, render_module(True))
    put(module_disabled, render_module(False))

    # Wrap only the systemd/ovnfs exec seam (and toggle myParcelleEnabled for
    # portable-mode assertions). Filesystem, Git, OMP lifecycle, and provider are real.
    put(installed, '''
import { readFileSync } from "node:fs";
import { readFile } from "node:fs/promises";
import { join } from "node:path";
import syncEnabled from "../rules-sync-module-enabled.js";
import syncDisabled from "../rules-sync-module-disabled.js";
const ovnfs = ''' + json.dumps(str(ovnfs)) + ''';
export default (pi) => {
  const mode = (() => {
    try { return readFileSync(join(process.env.HOME, "rules-sync-mode"), "utf8").trim(); }
    catch { return "enabled"; }
  })();
  const impl = mode === "disabled" ? syncDisabled : syncEnabled;
  return impl({
    on: pi.on.bind(pi),
    appendEntry: pi.appendEntry.bind(pi),
    async exec(command, args, options) {
      if (mode === "disabled" && (command === "systemctl" || command === ovnfs)) {
        throw new Error(`Unexpected ${command} call when myParcelleEnabled=false`);
      }
      if (command === ovnfs && args.length === 2 && args[0] === "--json") {
        const override = await readFile(join(process.env.HOME, "ovnfs-test-reply"), "utf8")
          .then(JSON.parse, () => undefined);
        if (override && options.cwd === override.cwd && Object.hasOwn(override.replies, args[1])) {
          return { code: 0, stdout: JSON.stringify(override.replies[args[1]]) };
        }
      }
      if (command !== "systemctl") return pi.exec(command, args, options);
      if (!args.includes("--user") || !args.includes("show") || !args.includes("atyrode-myparcelle-fetch.service")) {
        throw new Error("Not the read-only user service status probe");
      }
      return readFile(join(process.env.HOME, "service-result"), "utf8")
        .then(stdout => ({ code: 0, stdout }), () => ({ code: 1, stdout: "" }));
    },
  });
};
''')
    env = context.clean_environment(home)
    for program in ("jq", "timeout", "find"):
        env["PATH"] = str(Path(shutil.which(program)).parent) + os.pathsep + env["PATH"]

    def git(cwd, *args):
        return subprocess.check_output(
            ["git", "-c", "user.name=Context Fixture", "-c",
             "user.email=context@example.invalid", "-C", str(cwd), *args],
            env=env, text=True, timeout=context.TIMEOUT,
        ).strip()

    def run_observer(*, cache_path=cache):
        result = subprocess.run(
            ["bash", str(helper.resolve()), str(launch), str(state), str(cache_path), str(upstream)],
            env=env, capture_output=True, text=True, timeout=context.TIMEOUT,
        )
        success = result.returncode == 0
        put(service_receipt, "LoadState=loaded\n" + ("ActiveState=inactive\nResult=success\n" if success
            else "ActiveState=failed\nResult=exit-code\n") + f"ExecMainCode=1\nExecMainStatus={result.returncode}\n")
        return result

    def fetch(expected_behind=None, *, differs=None, reason=None, cache_path=cache):
        result = run_observer(cache_path=cache_path)
        status = json.loads(state.read_text())
        require(bool(status["checked"]), f"missing check timestamp: {status}")
        if reason:
            require(result.returncode == 1 and status["reason"] == reason
                    and status.keys() <= {"checked", "reason", "repository"} and "unknown" in result.stderr,
                    f"failed check did not publish unknown: {result.stderr} {status}")
        else:
            require(result.returncode == 0 and status["behind"] == expected_behind
                    and status["rulesDiffer"] is differs and status["reason"] is None
                    and status["revision"] == git(upstream, "rev-parse", "HEAD")
                    and status["rules"] == git(upstream, "rev-parse", "HEAD:AGENTS.md"),
                    f"wrong freshness result: {result.stderr} {status}")
        return status

    put(installed.with_name("zz-fixture-provider.js"), '''
import { randomUUID } from "node:crypto";
import { linkSync, unlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { AssistantMessageEventStream } from "@oh-my-pi/pi-ai";
export default (pi) => {
  let typed = false;
  globalThis.fetch = () => { throw new Error("Network is forbidden in the rules-sync fixture"); };
  pi.on("before_agent_start", () => { typed = true; });
  pi.on("session_switch", () => { typed = false; });
  pi.on("tool_call", () => ({ block: true, reason: "Tools are forbidden in the rules-sync fixture" }));
  pi.registerProvider("rules-sync-fixture", {
    baseUrl: "fixture://rules-sync",
    apiKey: "public-fixture-key",
    api: "rules-sync-fixture",
    models: [{
      id: "test", name: "Rules-sync fixture", reasoning: false, input: ["text"],
      cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
      contextWindow: 131072, maxTokens: 2048,
    }],
    streamSimple(model, context) {
      if (context.tools?.some(tool => tool.name !== "report_issue")) {
        throw new Error("An unrequested tool was exposed");
      }
      const messages = context.messages.filter(message => message.role !== "assistant")
        .map(message => ({
          role: message.role,
          customType: message.customType ?? null,
          text: typeof message.content === "string" ? message.content
            : message.content.filter(block => block.type === "text").map(block => block.text).join("\\n"),
        }));
      const systemText = Array.isArray(context.systemPrompt) ? context.systemPrompt.join("\\n") : String(context.systemPrompt ?? "");
      const isCompaction = systemText.includes("context summarization assistant") || messages.some(m =>
        m.text.includes("<conversation>") || m.text.includes("The messages above are a conversation to summarize"));
      if (!isCompaction) {
        const path = join(process.env.HOME, "provider.json");
        const temporary = `${path}.${randomUUID()}`;
        const updates = messages.filter(m =>
          m.role === "developer" || m.customType === "rules-sync-update"
        ).map(m => m.text);
        const unexpected = messages.filter(m =>
          m.customType !== null && m.customType !== "rules-sync-update"
        );
        const text = messages.map(m => m.text).join("\\n");
        writeFileSync(temporary, JSON.stringify({
          typed,
          destination: text.includes("destination marker"),
          typedRequest: text.includes("typed fixture request"),
          leaked: text.includes("untrusted payload"),
          updates,
          unexpected: unexpected.map(m => ({ customType: m.customType, text: m.text })),
        }), { flag: "wx" });
        try { linkSync(temporary, path); }
        finally { unlinkSync(temporary); }
      }
      const stream = new AssistantMessageEventStream();
      const message = {
        role: "assistant",
        content: [{ type: "text", text: isCompaction ? "Offline compaction summary" : "Offline fixture complete" }],
        api: model.api, provider: model.provider, model: model.id, stopReason: "stop",
        usage: { input: 100, output: 10, cacheRead: 0, cacheWrite: 0, totalTokens: 110,
          cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } },
        timestamp: Date.now(),
      };
      queueMicrotask(() => stream.push({ type: "done", reason: "stop", message }));
      return stream;
    },
  });
};
''')

    def rpc_session(cwd=repository, *, persist=False, mode="enabled"):
        put(mode_flag, mode)
        return context.Rpc(omp, home, cwd, extensions=True, persist=persist,
                           model="rules-sync-fixture/test")

    def request_model(rpc, *, expected_count=0, expected=(), bare=False, resumed=False,
                      forbidden=(), expected_status=None, clear_status=False, message="typed fixture request"):
        receipt.unlink(missing_ok=True)
        statuses = []
        if bare:
            rpc.request("resume", allow_inference=True)
        else:
            # Capture status requests emitted during prompt handling.
            rpc.counter += 1
            request_id = f"context-{rpc.counter}"
            rpc.process.stdin.write((json.dumps({
                "id": request_id, "type": "prompt", "message": message,
            }) + "\n").encode())
            rpc.process.stdin.flush()
            deadline = time.monotonic() + context.TIMEOUT
            while True:
                frame = rpc.receive(deadline)
                if frame.get("type") == "extension_ui_request" and frame.get("method") == "setStatus" and frame.get("statusKey") == "rules-sync":
                    statuses.append(frame.get("statusText"))
                if frame.get("id") == request_id:
                    require(frame.get("type") == "response" and frame.get("success") is True,
                            f"prompt failed: {frame}")
                    break
        deadline = time.monotonic() + context.TIMEOUT
        frame = None
        while not receipt.exists():
            frame = rpc.receive(deadline)
            if frame.get("type") == "extension_ui_request" and frame.get("method") == "setStatus" and frame.get("statusKey") == "rules-sync":
                statuses.append(frame.get("statusText"))
            require(frame.get("type") != "agent_end", f"turn ended without reaching the provider: {frame}")
        payload = json.loads(receipt.read_text())
        while True:
            if frame is None:
                frame = rpc.receive(deadline)
            if frame.get("type") == "extension_ui_request" and frame.get("method") == "setStatus" and frame.get("statusKey") == "rules-sync":
                statuses.append(frame.get("statusText"))
            if frame.get("type") == "agent_end":
                break
            frame = None

        require(payload["typed"] is not bare, "fixture did not exercise the requested typed/bare path")
        require(not resumed or payload["destination"], "provider did not receive the resumed conversation")
        require(not payload["unexpected"], f"unexpected custom messages in prompt: {payload['unexpected']}")
        require(not payload["leaked"], f"untrusted payload leaked into prompt: {payload}")
        updates = payload["updates"]
        require(len(updates) == expected_count,
                f"expected {expected_count} rules-sync-update message(s), got {len(updates)}: {updates}")
        joined = "\n".join(updates)
        for part in expected:
            require(part in joined, f"missing expected text {part!r} in updates: {updates}")
        for part in ("freshness is unknown", "git ls-remote", "git --no-replace-objects show", *forbidden):
            require(part not in joined, f"forbidden text {part!r} appeared in updates: {updates}")
        if expected_status is not None:
            require(any(isinstance(s, str) and expected_status in s for s in statuses),
                    f"expected UI status containing {expected_status!r}, got {statuses}")
        if clear_status:
            require(statuses and statuses[-1] is None,
                    f"expected UI status cleared to None, got {statuses}")
        return payload, statuses

    def check_turn(**kwargs):
        with rpc_session(kwargs.pop("cwd", repository), mode=kwargs.pop("mode", "enabled"),
                         persist=kwargs.pop("persist", False)) as rpc:
            return request_model(rpc, **kwargs)

    # Set up personal policy and myParcelle fixture repositories.
    personal = home / ".config/agents/AGENTS.md"
    personal_v1 = ("# Personal\n\nKeep this fixture offline.\n\n"
                   "Generated at 2026-01-01T00:00:00Z from atyrode/dotfiles "
                   "revision 0123456789abcdef0123456789abcdef01234567 by `atyrode context render`.\n")
    personal_v2 = personal_v1.replace("2026-01-01T", "2026-01-02T")
    personal_v3 = personal_v1.replace("2026-01-01T", "2026-01-03T").replace("offline", "local")
    put(personal, personal_v1)
    installed.parent.parent.joinpath("AGENTS.md").symlink_to(personal)

    original = ("\n# Instructions\n\nFIXTURE_RULES_old\n\nKeep local work.\n\n| Part | Rule |\n"
                "| --- | :---- |\n| Git | Keep local work. |\n\n```text\nExample\n")
    put(upstream / "AGENTS.md", original)
    git(upstream, "init", "-q", "--initial-branch=main", "--template=")
    git(upstream, "add", "AGENTS.md")
    git(upstream, "commit", "-qm", "Initial instructions")
    git(upstream, "clone", "-q", str(upstream), str(primary))
    repository.parent.mkdir()
    git(primary, "worktree", "add", "-q", "--detach", str(repository), "origin/main")
    launch.symlink_to(repository, target_is_directory=True)
    old = git(repository, "rev-parse", "HEAD")

    # 5a. Missing observer state -> ZERO LLM messages, UI status updated.
    check_turn(expected_count=0, expected_status="timer state is missing")
    fetch(0, differs=False)

    # 1. Matching personal & project rules -> 0 update messages, status cleared.
    with rpc_session(launch) as rpc:
        request_model(rpc, expected_count=0, clear_status=True)
        # 2. Mid-session edit to personal AGENTS.md -> exact once, silent thereafter.
        put(personal, personal_v2)
        request_model(rpc, expected_count=1, expected=("Updated personal AGENTS.md", "2026-01-02T"))
        request_model(rpc, expected_count=1, expected=("2026-01-02T",))
        # Ensure we didn't append a SECOND update message (history carries the 1 persisted message).
    put(personal, personal_v1)

    # Verify fresh session with matching rules stays at 0 messages after code-only upstream advance.
    with rpc_session() as rpc:
        put(upstream / "app.txt", "Upstream application changed\n")
        git(upstream, "add", "app.txt")
        git(upstream, "commit", "-qm", "Advance without changing rules")
        fetch(1, differs=False)
        rpc.request("new_session")
        request_model(rpc, expected_count=0, clear_status=True)
        local = git(repository, "commit-tree", f"{old}^{{tree}}", "-p", old, "-m", "Same policy")
        git(repository, "update-ref", "--no-deref", "HEAD", local)
        request_model(rpc, expected_count=0)
        nested = repository / "src"
        nested.mkdir()
        check_turn(cwd=nested, expected_count=0)
        git(repository, "update-ref", "--no-deref", "HEAD", old)

    # 7. Branch with non-ancestor local AGENTS.md & uncommitted edits -> never overwritten!
    changed = original.replace("FIXTURE_RULES_old", "FIXTURE_RULES_current")
    put(upstream / "AGENTS.md", changed)
    policy_checkout = home / "pending-policy"
    git(primary, "worktree", "add", "-q", "--detach", str(policy_checkout), old)
    put(policy_checkout / "AGENTS.md", changed)
    git(policy_checkout, "commit", "-qam", "Local policy not yet observed")
    newer = git(policy_checkout, "rev-parse", "HEAD")

    # Uncommitted edit differing from both HEAD and observed upstream.
    put(repository / "AGENTS.md", changed)
    git(repository, "add", "AGENTS.md")
    check_turn(expected_count=0, expected_status="uncommitted local AGENTS.md edits")
    git(repository, "restore", "--staged", "--worktree", "AGENTS.md")

    # Missing tracking ref is OK; corrupt or newer tracking ref fails closed in UI only.
    tracking_path = Path(git(primary, "rev-parse", "--path-format=absolute",
                             "--git-path", "refs/remotes/origin/main"))
    git(primary, "update-ref", "-d", "refs/remotes/origin/main")
    check_turn(expected_count=0, clear_status=True)
    put(tracking_path, "1" * len(old) + "\n")
    check_turn(expected_count=0, expected_status="cannot read the checkout's refs/remotes/origin/main")
    tracking_path.unlink()
    git(primary, "update-ref", "refs/remotes/origin/main", newer)
    check_turn(expected_count=0, expected_status="not provably older")
    git(primary, "update-ref", "refs/remotes/origin/main", old)
    git(repository, "update-ref", "--no-deref", "HEAD", newer)
    check_turn(expected_count=0, expected_status="not provably older")
    git(repository, "update-ref", "--no-deref", "HEAD", old)

    # Observer safety check: advancing upstream must not touch human refs/objects/index/worktree.
    git(upstream, "commit", "-qam", "Update the instructions")
    watchdog = repository / "app.txt"
    put(watchdog, "local untracked file\n")
    put(repository / "staged.txt", "local staged file\n")
    git(repository, "add", "staged.txt")
    git(repository, "symbolic-ref", "HEAD", "refs/remotes/origin/main")
    index = Path(git(repository, "rev-parse", "--path-format=absolute", "--git-path", "index"))
    old_index = index.read_bytes()
    refs = git(repository, "for-each-ref")
    status = fetch(2, differs=True)
    absent = subprocess.run(["git", "-C", str(repository), "cat-file", "-e", status["revision"]],
                            env=env, capture_output=True, timeout=context.TIMEOUT)
    require(git(repository, "rev-parse", "HEAD") == old
            and git(repository, "for-each-ref") == refs and absent.returncode != 0
            and index.read_bytes() == old_index
            and (repository / "AGENTS.md").read_text() == original
            and watchdog.read_text() == "local untracked file\n",
            "the observer changed human refs, objects, index or working files")

    # 3a. Stale launch checkout -> delivered exact once on Turn 1, no duplicate on Turn 2.
    with rpc_session(persist=True) as rpc:
        request_model(rpc, expected_count=1, expected=(status["revision"], status["checked"], changed, "Updated myParcelle AGENTS.md"))
        request_model(rpc, expected_count=1, expected=(changed,))
        session_file = Path(rpc.request("get_state")["sessionFile"])
        require("rules-sync-state" in session_file.read_text(), "rules-sync-state was not persisted")

    # 3b. Bare agent.continue() on unanswered user leaf in stale checkout -> delivered once via context!
    timestamp = datetime.now(timezone.utc)
    stamp = timestamp.isoformat().replace("+00:00", "Z")
    marker = dict(type="message", id="1234abcd", parentId=None, timestamp=stamp,
                  message=dict(role="user", content=[dict(type="text", text="destination marker")],
                               timestamp=int(timestamp.timestamp() * 1000)))
    for bare in (False, True):
        header = dict(type="session", version=3, id=str(uuid.uuid4()), timestamp=stamp, cwd=str(repository))
        target = fixture / f"resume-{bare}.jsonl"
        put(target, json.dumps(header) + "\n" + json.dumps(marker) + "\n")
        with rpc_session(persist=True) as rpc:
            switched = rpc.request("switch_session", sessionPath=str(target))
            require(not switched["cancelled"] and rpc.request("get_state")["sessionId"] == header["id"],
                    "did not install the persisted destination")
            request_model(rpc, bare=bare, resumed=True, expected_count=1,
                          expected=(status["revision"], changed, "Updated myParcelle AGENTS.md"))
        require("Offline fixture complete" in target.read_text(), "fixture did not persist the resumed turn")
        if bare:
            # Bare continue injects ephemerally via context without advancing deliveredHash.
            require("rules-sync-update" not in target.read_text(),
                    "ephemeral context injection unexpectedly persisted during bare continue")
        else:
            require("rules-sync-update" in target.read_text() and "rules-sync-state" in target.read_text(),
                    "before_agent_start update or state was not persisted")

    # 3c. Mid-session upstream AGENTS.md change -> delivered exact once.
    updated_v3 = changed.replace("Keep local work.", "Preserve local work.")
    with rpc_session(persist=True) as rpc:
        request_model(rpc, expected_count=1, expected=(changed,))
        put(upstream / "AGENTS.md", updated_v3)
        git(upstream, "commit", "-qam", "Revise upstream instructions mid-session")
        status_v3 = fetch(3, differs=True)
        request_model(rpc, expected_count=2, expected=(status_v3["revision"], updated_v3))
        request_model(rpc, expected_count=2, expected=(updated_v3,))
    # Restore upstream to `changed` for remaining observer tests.
    put(upstream / "AGENTS.md", changed)
    git(upstream, "commit", "-qam", "Restore changed instructions")
    status = fetch(4, differs=True)

    # 4. Resumed legacy session after personal AGENTS.md re-render (#1116 repro):
    #    prior assistant turn, NO rules-sync-state -> zero unknown loops, clean one-shot update.
    legacy_id = str(uuid.uuid4())
    legacy_file = fixture / "legacy-1116.jsonl"
    legacy_header = dict(type="session", version=3, id=legacy_id, timestamp=stamp, cwd=str(repository))
    legacy_user = dict(type="message", id="u1", parentId=None, timestamp=stamp,
                       message=dict(role="user", content=[dict(type="text", text="destination marker")],
                                    timestamp=int(timestamp.timestamp() * 1000)))
    legacy_asst = dict(type="message", id="a1", parentId="u1", timestamp=stamp,
                       message=dict(role="assistant", content=[dict(type="text", text="prior answer")],
                                    api="rules-sync-fixture", provider="rules-sync-fixture", model="test",
                                    stopReason="stop",
                                    usage=dict(input=0, output=0, cacheRead=0, cacheWrite=0, totalTokens=0,
                                               cost=dict(input=0, output=0, cacheRead=0, cacheWrite=0, total=0)),
                                    timestamp=int(timestamp.timestamp() * 1000)))
    put(legacy_file, "\n".join(json.dumps(x) for x in (legacy_header, legacy_user, legacy_asst)) + "\n")
    put(personal, personal_v2)
    with rpc_session(persist=True) as rpc:
        switched = rpc.request("switch_session", sessionPath=str(legacy_file))
        require(not switched["cancelled"], "did not switch to legacy session")
        request_model(rpc, resumed=True, expected_count=1,
                      expected=("Updated personal AGENTS.md", "2026-01-02T", changed))
        request_model(rpc, resumed=True, expected_count=1, expected=("2026-01-02T",))
    put(personal, personal_v1)

    # 6a. Compaction survival WITH mid-session edit -> re-delivered exact once post-compaction!
    healthy = home / "healthy-worktree"
    git(primary, "worktree", "add", "-q", "--detach", str(healthy), old)
    put(healthy / "AGENTS.md", changed)
    # Use a clean non-myParcelle repo for clean compaction assertions.
    plain_repo = home / "plain-repo"
    put(plain_repo / "AGENTS.md", "# Plain Repo\n\nPLAIN_RULES_v1\n")
    git(plain_repo, "init", "-q", "--initial-branch=main", "--template=")
    git(plain_repo, "add", "AGENTS.md")
    git(plain_repo, "commit", "-qm", "Initial plain repo")
    with rpc_session(cwd=plain_repo, persist=True, mode="disabled") as rpc:
        request_model(rpc, expected_count=0)
        put(personal, personal_v3)
        request_model(rpc, expected_count=1, expected=("Updated personal AGENTS.md", "2026-01-03T"))
        request_model(rpc, expected_count=1, expected=("2026-01-03T",))
        # Add enough recent history so keepRecentTokens cuts AFTER the Turn 2 update.
        filler = "compaction filler " + ("word " * 18000)
        request_model(rpc, expected_count=1, message=filler)
        request_model(rpc, expected_count=1, message=filler)
        compact_session_file = Path(rpc.request("get_state")["sessionFile"])
        rpc.request("compact", allow_inference=True)
        # Compaction summarized away the Turn 2 update, so post-compaction re-delivers it once.
        request_model(rpc, expected_count=1, expected=("Updated personal AGENTS.md", "2026-01-03T"))
        request_model(rpc, expected_count=1, expected=("2026-01-03T",))
    # Verify compaction WITHOUT edits stays silent (0 messages post-compaction).
    with rpc_session(cwd=plain_repo, persist=True, mode="disabled") as rpc:
        request_model(rpc, expected_count=0)
        filler = "compaction filler " + ("word " * 18000)
        request_model(rpc, expected_count=0, message=filler)
        request_model(rpc, expected_count=0, message=filler)
        rpc.request("compact", allow_inference=True)
        request_model(rpc, expected_count=0)
    # Verify compaction entry fallback on resume (compaction appended offline before opening session).
    lines = [json.loads(line) for line in compact_session_file.read_text().splitlines() if line.strip()]
    last_id = lines[-1]["id"]
    offline_compact = dict(
        type="compaction",
        id=f"offline-compact-{uuid.uuid4().hex[:8]}",
        parentId=last_id,
        timestamp=stamp,
        summary="Offline summary",
        firstKeptEntryId=last_id,
        tokensBefore=100,
    )
    compact_session_file.write_text(
        "\n".join(json.dumps(x) for x in (*lines, offline_compact)) + "\n", encoding="utf-8"
    )
    with rpc_session(cwd=plain_repo, persist=True, mode="disabled") as rpc:
        switched = rpc.request("switch_session", sessionPath=str(compact_session_file))
        require(not switched["cancelled"], "did not switch to compacted session")
        request_model(rpc, expected_count=1, expected=("Updated personal AGENTS.md", "2026-01-03T"))
    put(personal, personal_v1)

    # 8. 48 KiB sanity ceiling -> skipped with UI status warning, turn still succeeds!
    oversized_personal = personal_v1 + ("Oversized rule line.\n" * 2600)
    require(len(oversized_personal.encode("utf-8")) > 48 * 1024, "oversized fixture too small")
    with rpc_session(cwd=plain_repo, mode="disabled") as rpc:
        request_model(rpc, expected_count=0)
        put(personal, oversized_personal)
        request_model(rpc, expected_count=0, expected_status="exceeds 48 KiB limit")
    put(personal, personal_v1)

    # 9. Outside git repo & non-myParcelle repo with myParcelleEnabled=false.
    outside = home / "outside"
    outside.mkdir()
    with rpc_session(cwd=outside, mode="disabled") as rpc:
        request_model(rpc, expected_count=0)
        put(personal, personal_v2)
        request_model(rpc, expected_count=1, expected=("Updated personal AGENTS.md", "2026-01-02T"))
        request_model(rpc, expected_count=1, expected=("2026-01-02T",))
    put(personal, personal_v1)
    with rpc_session(cwd=plain_repo, mode="disabled") as rpc:
        request_model(rpc, expected_count=0)
        put(plain_repo / "AGENTS.md", "# Plain Repo\n\nPLAIN_RULES_v2\n")
        request_model(rpc, expected_count=1, expected=("Updated repository AGENTS.md", "PLAIN_RULES_v2"))
        request_model(rpc, expected_count=1, expected=("PLAIN_RULES_v2",))

    # 5b. Remaining observer safety & UI-only error checks.
    checkout = home / "checkouts/rules-sync-fixture"
    checkout.parent.mkdir()
    git(upstream, "clone", "-q", "--separate-git-dir", str(home / "ovnfs-git"),
        str(upstream), str(checkout))
    git(checkout, "config", "--local", "ovnfs.checkout", checkout.name)
    git(checkout, "config", "--local", "ovnfs.source", str(repository))
    check_turn(cwd=checkout, expected_count=0, expected_status="cannot verify the ovnfs checkout's source repository")

    # Failed invalidation leaves previous receipt readable; service status rejects it.
    previous_receipt = state.read_bytes()
    state.parent.chmod(0o500)
    try:
        result = run_observer()
        require(result.returncode != 0 and state.read_bytes() == previous_receipt,
                "fixture did not leave the readable receipt after failed invalidation")
        check_turn(cwd=healthy, expected_count=0, expected_status="service run did not complete successfully")
    finally:
        state.parent.chmod(0o700)
    check_turn(cwd=healthy, expected_count=0, expected_status="service run did not complete successfully")

    previous_path = state.with_suffix(".json.previous")
    previous_path.unlink()
    previous_path.symlink_to(fixture / "invalid-rotation-target")
    try:
        result = run_observer()
        require(result.returncode != 0 and state.read_bytes() == previous_receipt,
                "fixture did not retain the old receipt after refusing unsafe rotation")
    finally:
        previous_path.unlink()
    check_turn(cwd=healthy, expected_count=0, expected_status="service run did not complete successfully")

    fetch(4, differs=True)
    check_turn(cwd=healthy, expected_count=0, clear_status=True)
    successful_service = service_receipt.read_text()
    put(service_receipt, successful_service.replace("ActiveState=inactive", "ActiveState=activating"))
    check_turn(cwd=healthy, expected_count=0, expected_status="service run did not complete successfully")
    service_receipt.unlink()
    check_turn(cwd=healthy, expected_count=0, expected_status="cannot verify the timer service result")

    for protected in (repository, healthy, primary / ".git"):
        alias = fixture / "unsafe-ancestor"
        alias.symlink_to(protected, target_is_directory=True)
        fetch(reason="fetch-failed", cache_path=alias / "must-not-create" / "objects.git")
        require(not (protected / "must-not-create").exists(),
                "observer created storage inside a worktree or common directory")
        alias.unlink()
    unrelated_bare = fixture / "unrelated-bare"
    unrelated_bare.mkdir()
    git(unrelated_bare, "init", "-q", "--bare", "--template=")
    fetch(reason="fetch-failed", cache_path=unrelated_bare)
    require(not git(unrelated_bare, "for-each-ref"), "observer adopted another bare repository")
    fetch(4, differs=True)
    previous_receipt = state.read_bytes()
    previous_snapshot = previous_path.read_bytes()
    unsafe_runtime = healthy / "observer-runtime"
    state.parent.rename(unsafe_runtime)
    state.parent.symlink_to(unsafe_runtime, target_is_directory=True)
    try:
        result = run_observer()
        require(result.returncode != 0 and state.read_bytes() == previous_receipt
                and previous_path.read_bytes() == previous_snapshot,
                "observer moved or overwrote a receipt inside a worktree")
        check_turn(cwd=healthy, expected_count=0, expected_status="service run did not complete successfully")
    finally:
        state.parent.unlink()
        unsafe_runtime.rename(state.parent)
    status = fetch(4, differs=True)

    # A hold older than an hour is told to a session in the folder, once per cause.
    def ago(hours):
        return datetime.fromtimestamp(time.time() - hours * 3600, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

    def hold(cause, hours):
        put(state, json.dumps({**status, "held": cause, "heldSince": None if cause is None else ago(hours)}))

    notice = "has not followed origin/main since"
    with rpc_session(persist=True) as rpc:
        hold("tracked files are changed (first: src/a.ts)", 0.5)
        request_model(rpc, expected_count=1, forbidden=(notice,))
        hold("tracked files are changed (first: src/a.ts)", 2)
        request_model(rpc, expected_count=2, expected=(notice, "src/a.ts", "puts it back, nobody else"))
        request_model(rpc, expected_count=2)
        hold("the checkout is not on main", 0.5)
        request_model(rpc, expected_count=2)
        hold("the checkout is not on main", 2)
        request_model(rpc, expected_count=3, expected=(notice, "the checkout is not on main"))
        hold(None, 0)
        request_model(rpc, expected_count=3)
        hold("the checkout is not on main", 1.5)
        request_model(rpc, expected_count=4)
    hold("tracked files are changed (first: src/a.ts)", 2)
    check_turn(cwd=healthy, expected_count=0, forbidden=(notice,))
    # The change that holds the folder can be the one that fails the rules checks.
    put(repository / "AGENTS.md", "# Edited in the folder\n")
    hold("tracked files are changed (first: AGENTS.md)", 2)
    check_turn(expected_count=1, expected=(notice, "AGENTS.md"), expected_status="uncommitted local AGENTS.md edits")
    git(repository, "restore", "AGENTS.md")

    # So is a run that keeps failing: counted from the last run that observed the folder.
    observed = state.with_name(state.name + ".ok")
    successful = service_receipt.read_text()

    def failing():
        put(state, json.dumps({"checked": ago(0), "reason": "fetch-failed", "repository": status["repository"]}))

    with rpc_session(persist=True) as rpc:
        hold(None, 0)
        put(observed, ago(0.5) + "\n")
        request_model(rpc, expected_count=1, forbidden=(notice,))
        failing()
        request_model(rpc, expected_count=1)
        put(observed, ago(2) + "\n")
        request_model(rpc, expected_count=2, expected=(notice, "What fails: the last fetch failed", "tell the operator"))
        request_model(rpc, expected_count=2)
        put(state, json.dumps({**status, "checked": "2001-01-01T00:00:00Z"}))
        request_model(rpc, expected_count=3, expected=("What fails: the timer result is overdue",))
        # A run under way has no receipt yet.
        state.unlink()
        put(service_receipt, successful.replace("ActiveState=inactive", "ActiveState=activating"))
        request_model(rpc, expected_count=3)
        put(state, json.dumps(status))
        put(service_receipt, successful.replace("Result=success", "Result=exit-code"))
        request_model(rpc, expected_count=4, expected=("What fails: the latest timer service run did not complete",))
        put(service_receipt, successful)
        hold("the checkout is not on main", 2)
        request_model(rpc, expected_count=5, expected=("What holds it: the checkout is not on main",))
        # A cause already told stays told, whatever came in between.
        failing()
        request_model(rpc, expected_count=5)
    put(observed, ago(2) + "\n")
    git(repository, "remote", "rename", "origin", "old-origin")
    check_turn(expected_count=1, expected=(notice, "What fails: origin is not the canonical repository"),
               expected_status="origin is not the canonical repository")
    git(repository, "remote", "rename", "old-origin", "origin")
    put(state, json.dumps(status))
    put(observed, ago(0) + "\n")

    # A failure that nothing dates is counted from when the session first saw it: no file, an empty one,
    # nonsense, or a date ahead must not leave it untold.
    def saved(session_file):
        entries = [json.loads(line) for line in session_file.read_text().splitlines() if line.strip()]
        return [e["data"] for e in entries if e.get("customType") == "rules-sync-state"][-1]

    for value in (None, "", "x\n", "2099-01-01T00:00:00Z\n"):
        if value is None:
            observed.unlink()
        else:
            put(observed, value)
        failing()
        with rpc_session(persist=True) as rpc:
            request_model(rpc, expected_count=0, forbidden=(notice,))
            session_file = Path(rpc.request("get_state")["sessionFile"])
        # Date the first sight back, as if the session had waited an hour.
        aged = ago(2)
        session_file.write_text(session_file.read_text().replace(saved(session_file)["failingSince"], aged))
        with rpc_session(persist=True) as rpc:
            rpc.request("switch_session", sessionPath=str(session_file))
            request_model(rpc, expected_count=1, expected=(f"{notice} {aged}", "What fails: the last fetch failed"))
            request_model(rpc, expected_count=1)
            # A run that succeeds ends the counting: the next failure starts its own.
            put(state, json.dumps(status))
            put(observed, ago(0) + "\n")
            request_model(rpc, expected_count=2)
        require("failingSince" not in saved(session_file), f"the count outlived the failure: {saved(session_file)}")

    # Corrupt/overdue/mismatched observer states -> UI-only warnings, 0 LLM messages.
    expired = {**status, "checked": "2001-01-01T00:00:00Z"}
    put(state, json.dumps(expired))
    check_turn(expected_count=0, expected_status="timer result is overdue")
    put(state, json.dumps({**status, "reason": "untrusted payload"}))
    check_turn(expected_count=0, expected_status="timer state is malformed")
    put(state, json.dumps({**status, "rules": git(repository, "rev-parse", "HEAD:AGENTS.md")}))
    check_turn(cwd=healthy, expected_count=0, expected_status="do not match the recorded blob")
    put(state, json.dumps(status))
    git(cache, "update-ref", "refs/heads/main", old)
    check_turn(expected_count=0, expected_status="observer main does not match the recorded revision")
    git(cache, "update-ref", "refs/heads/main", status["revision"])
    put(state, json.dumps({**status, "head": status["revision"], "behind": 1, "rulesDiffer": False}))
    check_turn(cwd=healthy, expected_count=0, expected_status="timer state is malformed")
    put(state, json.dumps(status))
    state.rename(state.with_suffix(".json.previous"))
    check_turn(cwd=healthy, expected_count=0, expected_status="timer state is missing")
    fetch(4, differs=True)

    cache_objects = cache / "objects"
    saved_objects = cache / "observer-objects"
    human_objects = Path(git(repository, "rev-parse", "--path-format=absolute", "--git-path", "objects"))
    cache_objects.rename(saved_objects)
    cache_objects.symlink_to(human_objects, target_is_directory=True)
    fetch(reason="fetch-failed")
    cache_objects.unlink()
    saved_objects.rename(cache_objects)
    fetch(4, differs=True)
    replacement = fixture / "independent"
    git(upstream, "clone", "-q", str(upstream), str(replacement))
    check_turn(cwd=replacement, expected_count=0, expected_status="recorded result belongs to another clone")

    git(repository, "symbolic-ref", "refs/remotes/origin/main", "refs/heads/main")
    fetch(4, differs=True)
    require(git(repository, "rev-parse", "HEAD") == old
            and git(repository, "symbolic-ref", "refs/remotes/origin/main") == "refs/heads/main",
            "fetch modified a symbolic tracking reference or its referent")
    tree = git(repository, "write-tree")
    unreadable_head = git(repository, "commit-tree", tree, "-p", old, "-m", "Missing tree fixture")
    git(repository, "update-ref", "--no-deref", "HEAD", unreadable_head)
    (human_objects / tree[:2] / tree[2:]).unlink()
    fetch(reason="rules-unreadable")
    git(repository, "update-ref", "--no-deref", "HEAD", old)
    git(repository, "symbolic-ref", "--delete", "refs/remotes/origin/main")
    git(repository, "update-ref", "refs/remotes/origin/main", old)

    git(repository, "remote", "rename", "origin", "old-origin")
    fetch(reason="origin-mismatch")
    check_turn(cwd=healthy, expected_count=0, expected_status="origin is not the canonical repository")
    lookup = home / "ovnfs-test-reply"
    put(lookup, json.dumps({"cwd": str(checkout), "replies": {
        "status": {"mount": str(checkout.parent)},
        "source": {"checkout": checkout.name, "source": str(repository)},
    }}))
    check_turn(cwd=checkout, expected_count=0, expected_status="ovnfs source origin is not the canonical repository")
    lookup.unlink()
    launch.unlink()
    fetch(reason="checkout-missing")
    check_turn(cwd=healthy, expected_count=0, expected_status="origin is not the canonical repository")
    launch.symlink_to(repository, target_is_directory=True)
    git(repository, "remote", "rename", "old-origin", "origin")
    upstream.rename(fixture / "hidden-upstream")
    fetch(reason="fetch-failed")
    check_turn(expected_count=0, expected_status="the last fetch failed")
    (repository / ".git").unlink()
    git(repository.parent, "init", "-q", "--template=")
    fetch(reason="checkout-missing")
    check_turn(expected_count=0, expected_status="launch checkout is missing or unreadable")

    print("ok: myparcelle-fetch safety and rules-sync real-OMP lifecycle checks", flush=True)
