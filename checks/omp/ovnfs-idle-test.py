"""Exercise the scheduled command in a disposable home, without a mount."""

import json
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import time


fixture, *observer = sys.argv[1:]
empty = {"checkouts": [], "snapshots": []}
first = {
    "id": "instance-one", "name": "private-one", "path": "/absent/private-one",
    "source": "/inaccessible/source", "base": "capture", "git": True, "dirty": True,
    "created": "2020-01-01T10:00:00Z", "touched": "2020-01-02T10:00:00.123456789+01:00",
}
second = dict(first, id="instance-two", name="private-two", path="/absent/private-two", dirty=False)
orphan = {"checkout": "detached", "id": "s1", "created": first["created"], "orphan": True}

with tempfile.TemporaryDirectory() as temporary:
    home = Path(temporary).resolve()
    env = {"HOME": str(home)}
    default_state = home / ".local/state"
    relative_receipt = Path("atyrode/ovnfs/idle.json")
    calls = home / "calls"

    def run(command):
        result = subprocess.run(command, cwd=home, env=env, capture_output=True, timeout=20)
        assert result.returncode == 0 and not result.stdout and not result.stderr

    # The actual service command cannot start a server in an empty home.
    run(observer)
    assert not (default_state / relative_receipt).exists()
    assert not (default_state / "ovnfs/serve.log").exists()
    assert not (default_state / "ovnfs/admin.sock").exists()

    def observe(reply):
        calls.write_text("")
        (home / "reply").write_text(reply if isinstance(reply, str) else json.dumps(reply))
        run([*observer[:-1], fixture])
        assert calls.read_text().splitlines() == ["1", "--json", "ls", "--idle", "24h"]

    observe(empty)
    default_receipt = default_state / relative_receipt
    assert json.loads(default_receipt.read_bytes())["idleCount"] == 0
    state = home / "custom state"
    env["XDG_STATE_HOME"] = str(state)
    receipt = state / relative_receipt

    def expect(count, episode=None):
        data = json.loads(receipt.read_bytes())
        now = data["observedAt"]
        assert type(now) is int and started <= now <= time.time()
        assert data == {"observedAt": now, "idleCount": count, "episode": episode or (now if count else None)}
        assert stat.S_ISREG(receipt.lstat().st_mode) and stat.S_IMODE(receipt.stat().st_mode) == 0o600
        assert stat.S_IMODE(receipt.parent.stat().st_mode) == 0o700
        assert list(receipt.parent.iterdir()) == [receipt]

    started = int(time.time())
    observe({"checkouts": [first, second], "snapshots": [orphan, dict(orphan, id="s2", orphan=False, checkout=first["name"])]})
    expect(2)
    # Model a missed observation without sleeping or depending on clock ticks.
    old = {"observedAt": started - 86400, "episode": started - 172800, "idleCount": 2}
    receipt.write_text(json.dumps(old))
    before = receipt.read_bytes()
    unavailable = home / "unavailable"
    unavailable.touch()
    observe(empty)  # a nonzero client exit overrides even valid-looking output
    unavailable.unlink()
    assert receipt.read_bytes() == before
    for invalid in (
        "", "{", "null", "[]", {}, {"checkouts": []}, {"snapshots": []},
        '{"checkouts":[{}],"checkouts":[],"snapshots":[]}',
        dict(empty, checkouts=None), dict(empty, snapshots={}), dict(empty, snapshots=[{}]),
        dict(empty, checkouts=[first, {}]), dict(empty, checkouts=[first, dict(second, id=first["id"])]),
        dict(empty, checkouts=[first, dict(second, name=first["name"])]),
        dict(empty, checkouts=[dict(first, touched="not a date")]),
        dict(empty, checkouts=[dict(first, touched="2999-01-01T00:00:00Z")]),
        dict(empty, checkouts=[dict(first, id=None)]), dict(empty, checkouts=[dict(first, dirty=0)]),
    ):
        observe(invalid)
        assert receipt.read_bytes() == before

    # A reused name, an attachment with no local source and a changed count
    # still belong to the same episode. Already-open readers keep the old file.
    with receipt.open("rb") as reader:
        observe(dict(empty, checkouts=[dict(first, id="reopened", source="")]))
        assert reader.read() == before
    expect(1, old["episode"])
    observe(dict(empty, snapshots=[orphan]))
    expect(0)
    observe(dict(empty, checkouts=[first]))
    expect(1)
    assert json.loads(default_receipt.read_bytes())["idleCount"] == 0

    # Neither a foreign receipt nor an entire redirected directory is a place
    # for the observer to read or publish data.
    receipt.unlink()
    receipt.symlink_to(default_receipt)
    observe(dict(empty, checkouts=[first]))
    observe(empty)
    assert receipt.is_symlink() and json.loads(default_receipt.read_bytes())["idleCount"] == 0
    env["XDG_STATE_HOME"] = str(home / "redirect")
    (home / "redirect").mkdir()
    (home / "redirect/atyrode").symlink_to(default_state / "atyrode")
    observe(dict(empty, checkouts=[first]))
    assert json.loads(default_receipt.read_bytes())["idleCount"] == 0
