"""Exercise launch-folder-guard.js in real OMP: the calls a scripted model makes from the launch folder."""

import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


sys.dont_write_bytecode = True
rpc_fixture, omp, guard = map(Path, sys.argv[1:])
spec = importlib.util.spec_from_file_location("context_check", rpc_fixture)
context = importlib.util.module_from_spec(spec)
spec.loader.exec_module(context)
require = context.require
put = context.put

# Answers each request with the next call of its script; a task spawned by the script runs the "child" one.
PROVIDER = """
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { AssistantMessageEventStream } from "@oh-my-pi/pi-ai";
export default (pi) => {
  pi.registerProvider("scripted", {
    baseUrl: "fixture://scripted", apiKey: "public-fixture-key", api: "scripted-api",
    models: [{ id: "test", name: "Scripted fixture", reasoning: false, input: ["text"],
      cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 }, contextWindow: 131072, maxTokens: 4096 }],
    streamSimple(model, context) {
      const scripts = JSON.parse(readFileSync(join(process.env.HOME, "scripts.json"), "utf8"));
      const role = context.messages.some(m => m.role === "user" && JSON.stringify(m.content).includes("child marker"))
        ? "child" : "main";
      const results = context.messages.filter(m => m.role === "toolResult")
        .map(m => ({ error: m.isError === true, text: m.content.map(c => c.text ?? "").join("") }));
      writeFileSync(join(process.env.HOME, `${role}.json`), JSON.stringify(results));
      const next = scripts[role]?.[results.length];
      const content = next ? { type: "toolCall", id: `${role}-${results.length}`, name: next[0], arguments: next[1] }
        : { type: "text", text: "done" };
      const message = { role: "assistant", content: [content], api: model.api, provider: model.provider,
        model: model.id, stopReason: next ? "toolUse" : "stop", timestamp: Date.now(),
        usage: { input: 1, output: 1, cacheRead: 0, cacheWrite: 0, totalTokens: 2,
          cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } } };
      const stream = new AssistantMessageEventStream();
      queueMicrotask(() => {
        stream.push({ type: "start", partial: message });
        if (next) {
          stream.push({ type: "toolcall_start", contentIndex: 0, partial: message });
          stream.push({ type: "toolcall_end", contentIndex: 0, toolCall: content, partial: message });
        } else {
          stream.push({ type: "text_start", contentIndex: 0, partial: message });
          stream.push({ type: "text_end", contentIndex: 0, content: "done", partial: message });
        }
        stream.push({ type: "done", reason: message.stopReason, message });
      });
      return stream;
    },
  });
};
"""

with tempfile.TemporaryDirectory(prefix="launch-folder-guard-") as temporary:
    fixture = Path(temporary).resolve()
    home = fixture / "home"
    folder = home / "myParcelle"
    own = home / "checkouts/own"
    env = context.clean_environment(home)
    env |= {"HTTP_PROXY": "http://127.0.0.1:9", "HTTPS_PROXY": "http://127.0.0.1:9"}
    extensions = home / ".omp/agent/extensions"
    put(extensions / "launch-folder-guard.js",
        guard.read_text().replace("@canonicalUrl@", "https://example.invalid/myParcelle.git"))
    put(extensions / "zz-scripted-provider.js", PROVIDER)
    put(folder / "src.txt", "alpha\n")
    put(folder / "src.ts", "const x = 1;\n")
    put(own / "a.txt", "alpha\n")
    put(own / "b.md", "alpha\n")
    link = home / "link-into-folder"
    link.symlink_to(folder, target_is_directory=True)
    subprocess.run(["git", "init", "-q", str(folder)], env=env, check=True)

    def snapshot():
        return {p.relative_to(folder).as_posix(): p.read_bytes() for p in folder.rglob("*")
                if p.is_file() and ".git" not in p.parts}

    before = snapshot()

    def run(variant, main, child=()):
        put(home / "scripts.json", json.dumps({"main": main, "child": list(child)}))
        for role in ("main", "child"):
            (home / f"{role}.json").unlink(missing_ok=True)
        result = subprocess.run(
            [str(omp), "-p", "go", "--model", "scripted/test", "--tools", "read,write,edit,eval,ast_edit,task"],
            cwd=folder, env=env | {"PI_EDIT_VARIANT": variant}, capture_output=True, text=True,
            timeout=context.TIMEOUT * 4,
        )
        require(result.returncode == 0 and (home / "main.json").exists(), f"omp failed: {result.stderr[-2000:]}")
        results = json.loads((home / "main.json").read_text())
        require(len(results) == len(main), f"the script did not finish: {results}")
        require(snapshot() == before, f"the launch folder was written under {variant}: {set(snapshot()) ^ set(before)}")
        return results

    def refused(result):
        require("Launch folder guard" in result["text"] and "atyrode ovnfs checkout" in result["text"],
                f"expected the refusal that names the way: {result}")

    def allowed(result):
        require(not result["error"] and "Launch folder guard" not in result["text"], f"expected success: {result}")

    def edit(text):
        return ["edit", {"input": text}]

    def write(path):
        return ["write", {"path": path, "content": "written\n"}]

    results = run("hashline", [
        write("new.txt"),
        write(str(folder / "src.txt")),
        write("~/myParcelle/deep/new.txt"),
        write(str(link / "new.txt")),
        edit("[src.txt#0000]\nPUT 1.=1:\n+beta\n"),
        edit(f"[{own}/a.txt#0000]\nMV {folder}/moved.txt\n"),
        ["ast_edit", {"ops": [{"pat": "const x = 1", "out": "const x = 2"}], "paths": ["**/*.ts"]}],
        ["eval", {"language": "js", "code": "print(JSON.stringify(await tool.write({path: 'cell.txt', content: 'x'})))"}],
        write("../checkouts/own/relative.txt"),
        write(str(own / "absolute.txt")),
        write("local://note.md"),
    ])
    for result in results[:8]:
        refused(result)
    for result in results[8:]:
        allowed(result)
    require((own / "relative.txt").read_text() == "written\n", "a write outside the folder did not land")

    # `ast_edit` rewrites all under where it starts: from above the folder it reaches in, beside it it does not.
    put(home / "myParcelle-old/n.ts", "const x = 1;\n")
    put(home / "myParcelle-old/deep/m.ts", "const x = 1;\n")

    # An applied rewrite would ask the model to accept it: the allowed calls search for what no file holds.
    def rewrite(path, pattern="const x = 1"):
        return ["ast_edit", {"ops": [{"pat": pattern, "out": "const x = 2"}], "paths": [path]}]

    results = run("hashline", [rewrite(path) for path in ("..", "~", "~/**/*.ts", "~/my*/src/*.ts")]
                  + [rewrite(path, "const y = 1") for path in ("~/myParcelle-old/n.ts", "~/myParcelle-old/deep/**/*.ts")])
    for result in results[:4]:
        refused(result)
    for result in results[4:]:
        allowed(result)

    results = run("apply_patch", [
        edit("*** Begin Patch\n*** Add File: added.txt\n+x\n*** End Patch"),
        edit(f"*** Begin Patch\n*** Update File: {own}/a.txt\n*** Move to: moved.txt\n@@\n-alpha\n+beta\n*** End Patch"),
        edit(f"*** Begin Patch\n*** Add File: {own}/patched.txt\n+x\n*** End Patch"),
    ])
    refused(results[0])
    refused(results[1])
    allowed(results[2])

    results = run("patch", [
        ["edit", {"path": str(own / "a.txt"), "edits": [{"op": "update", "rename": str(folder / "renamed.txt"),
                                                          "diff": "@@\n-alpha\n+beta"}]}],
    ])
    refused(results[0])

    results = run("replace", [
        ["edit", {"path": "src.txt", "old_string": "alpha", "new_string": "beta"}],
        ["edit", {"path": str(own / "a.txt"), "old_string": "alpha", "new_string": "beta"}],
    ])
    refused(results[0])
    allowed(results[1])

    # A body that looks like another format's headers is not a path.
    results = run("sloppy", [
        edit("@@:open src.txt\n@@:find\nalpha\n@@:rep\nbeta\n"),
        edit(f"@@:open {own}/b.md\n@@:find\nalpha\n@@:rep\n# src.txt\n[src.txt]\nMV src.txt\n"),
    ])
    refused(results[0])
    allowed(results[1])

    run("hashline", [["task", {"context": "fixture", "tasks": [{"task": "child marker", "solutionSpace": "one"}]}],
                     ["wait", {}]], child=[write("from-task.txt")])
    refused(json.loads((home / "child.json").read_text())[0])

    print("ok: the launch folder guard refuses file-tool writes below the folder in real OMP", flush=True)
