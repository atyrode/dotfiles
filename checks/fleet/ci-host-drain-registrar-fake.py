"""The CI host's registrar command (modules/nixos/myparcelle-ci-registrar.nix) for the drain check:
it answers the verbs from $FAKE_REGISTRAR/state.json and records every call. The state:

    runners  {id: {"name": ..., "busy": bool, "delete": [status, ...]}}, the caller's runners (a
             delete answer is consumed per call, the last stays; a 2xx removes the runner; "busy_after"
             sets `busy` once a delete was refused, as a job arriving meanwhile does)
    down     the registrar cannot be reached: exit 75, as the command does
    refuse   the forced command refuses: exit 64 and its refusal line
    down_after  answers this many calls, then behaves as `down`
"""

import json
import os
import sys

root = os.environ["FAKE_REGISTRAR"]
path = os.path.join(root, "state.json")
with open(path) as f:
    state = json.load(f)

with open(os.path.join(root, "calls.jsonl"), "a") as log:
    log.write(json.dumps({"argv": sys.argv[1:], "environ": dict(os.environ)}) + "\n")

limit = state.get("down_after")
if limit is not None:
    state["down_after"] = limit - 1
    with open(path, "w") as f:
        json.dump(state, f)
if state.get("down") or (limit is not None and limit <= 0):
    print("ssh: connect to host dev-01.tyrode.dev port 22: Connection refused", file=sys.stderr)
    sys.exit(75)
if state.get("refuse"):
    print("Only mint NAME, find NAME, list, delete ID and drain ID are available on this SSH endpoint.", file=sys.stderr)
    sys.exit(64)

verb, *args = sys.argv[1:]
runners = state["runners"]
if verb == "list":
    print(json.dumps({"total_count": len(runners), "runners": [
        {"id": int(rid), "name": r["name"], "busy": r["busy"]} for rid, r in runners.items()]}))
elif verb == "delete":
    runner = runners.get(args[0])
    answers = runner["delete"] if runner else [404]
    status = answers.pop(0) if len(answers) > 1 else answers[0]
    if runner and 200 <= status < 300:
        del runners[args[0]]
    elif runner and "busy_after" in runner:
        runner["busy"] = runner["busy_after"]
    print(status)
else:
    sys.exit(f"fake registrar: unexpected {verb}")
with open(path, "w") as f:
    json.dump(state, f)
