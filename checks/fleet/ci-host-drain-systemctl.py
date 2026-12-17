"""A systemctl for the drain check: it keeps each unit's state in a file under
$FAKE_SYSTEMCTL, answers `show` from it, and records every call (argv and
environment) in calls.jsonl. A unit's file may script its next answers
("script": a list of states consumed one per `show`, the last one staying),
and a state may "write" files, as the unit's own mint step would."""

import json
import os
import sys

root = os.environ["FAKE_SYSTEMCTL"]


def load(unit):
    with open(os.path.join(root, unit + ".json")) as f:
        return json.load(f)


def save(unit, state):
    with open(os.path.join(root, unit + ".json"), "w") as f:
        json.dump(state, f)


with open(os.path.join(root, "calls.jsonl"), "a") as log:
    log.write(json.dumps({"argv": sys.argv[1:], "environ": dict(os.environ)}) + "\n")

verb, *rest = sys.argv[1:]
unit = rest[-1]
state = load(unit)

if verb == "show":
    script = state.get("script")
    if script:
        step = script.pop(0) if len(script) > 1 else script[0]
        state.update(step)
        for path, content in step.get("write", {}).items():
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w") as f:
                f.write(content)
        save(unit, state)
    if state.get("show_fails"):
        sys.exit(1)
    print(f"ActiveState={state['ActiveState']}")
    print(f"SubState={state['SubState']}")
elif verb in ("stop", "start"):
    if state.get(verb + "_fails"):
        sys.exit(1)
    state.update(ActiveState="inactive", SubState="dead") if verb == "stop" else state.update(ActiveState="activating", SubState="start-pre")
    state.pop("script", None)
    save(unit, state)
else:
    sys.exit(f"fake systemctl: unexpected {verb}")
