"""Exercise the shared file applicator and the single apply confirmation."""

import json
import os
from pathlib import Path
import pty
import select
import shlex
import stat
import subprocess
import sys
import tempfile
import time
from unittest.mock import patch

from ruamel.yaml import YAML


bundle, omp_exe, tern_exe, apply_lib = map(Path, sys.argv[1:])
sys.path.insert(0, str(bundle))
import apply_settings
import tern


def snapshot(path):
    info = path.stat()
    return path.read_bytes(), info.st_ino, info.st_mtime_ns, stat.S_IMODE(info.st_mode)


def command(*args):
    return subprocess.run(args, text=True, capture_output=True)


def assert_success(result):
    assert result.returncode == 0, result.stdout + result.stderr
    return result.stdout


def apply_tool(root):
    for suffix in ("json", "yml"):
        live, defaults = (root / f"{name}.{suffix}" for name in ("live", "declared"))
        live.write_text('''{
  "nested": {"local": "untouched", "x/y.z": ["old", "extra"]},
  "flag": false, "profile": "local", "decimal": 0.12345678901234567890123456789,
  "order": [3, 2, 1], "blocked": "old-value", "blockedList": ["old"]
}
''')
        defaults.write_text('{"nested":{"x/y.z":["new"]},"flag":true,"profile":"declared","fresh":null,'
                            '"blocked":{"leaf":true},"blockedList":{"leaf":false}}')
        if suffix == "yml":
            live.write_text(live.read_text().rstrip().removesuffix("}") +
                            ', "timestamp": 2026-03-04T15:12:13.123456789Z, '
                            '"number": 3.1415, "numericString": "3.1415"}\n')
            defaults.write_text('nested:\n  x/y.z: [new]\nflag: true\nprofile: declared\nfresh: null\n'
                                'blocked:\n  leaf: true\nblockedList:\n  leaf: false\n'
                                'number: 5\nnumericString: 5\n')
        live.chmod(0o640)
        run = (sys.executable, bundle / "apply_settings.py", "--target", live, "--settings", defaults)
        before = snapshot(live)
        preview = json.loads(assert_success(command(*run, "plan", "--json")))
        assert preview["changes"] == [
            {"key": 'nested."x/y.z"', "live": '["old", "extra"]', "declared": '["new"]'},
            {"key": "flag", "live": "false", "declared": "true"},
            {"key": "profile", "live": '"local"', "declared": '"declared"'},
            {"key": "fresh", "live": None, "declared": "null"},
            {"key": "blocked", "live": '"old-value"', "declared": '{"leaf": true}'},
            {"key": "blockedList", "live": '["old"]', "declared": '{"leaf": false}'},
        ] + ([
            {"key": "number", "live": '3.1415', "declared": "5"},
            {"key": "numericString", "live": '"3.1415"', "declared": "5"},
        ] if suffix == "yml" else [])
        assert snapshot(live) == before
        live.write_text(live.read_text().replace("untouched", "tool edited"))
        concurrent = snapshot(live)
        stale = command(*run, "apply", "--expect", preview["fingerprint"])
        assert stale.returncode == 1 and "changed since inspection" in stale.stderr
        assert snapshot(live) == concurrent

        target = apply_settings.Settings(live, defaults)
        read = apply_settings.read_target

        def raced(path):
            path.write_text(path.read_text().replace("tool edited", "edited again"))
            return read(path)

        with patch.object(apply_settings, "read_target", raced):
            try:
                target.apply()
            except ValueError as error:
                assert "changed since inspection" in str(error)
            else:
                raise AssertionError("write did not detect the concurrent edit")
        assert "edited again" in live.read_text()
        assert not list(root.glob(f".{live.name}.*"))

        assert_success(command(*run, "apply"))
        after = snapshot(live)
        assert after[1] != concurrent[1] and after[3] == 0o640
        parsed = YAML(typ="safe", pure=True).load(live.read_text())
        expected_order = ["nested", "flag", "profile", "decimal", "order", "blocked", "blockedList"]
        if suffix == "yml":
            expected_order += ["timestamp", "number", "numericString"]
            assert "2026-03-04T15:12:13.123456789Z" in live.read_text()
        assert list(parsed) == expected_order + ["fresh"]
        assert parsed["nested"] == {"local": "edited again", "x/y.z": ["new"]}
        assert parsed["flag"] is True and parsed["profile"] == "declared" and parsed["fresh"] is None
        assert parsed["order"] == [3, 2, 1]
        assert parsed["blocked"] == {"leaf": True} and parsed["blockedList"] == {"leaf": False}
        assert "0.12345678901234567890123456789" in live.read_text()
        assert "in place" in assert_success(command(*run, "apply"))
        assert snapshot(live) == after

        for text, mode in (("{broken", 0o640), ("[]", 0o640), ("{}", 0o440), ("{}", 0o000)):
            live.write_text(text)
            live.chmod(mode)
            old = live.stat()
            result = command(*run, "apply")
            assert result.returncode == 1 and str(live) in result.stderr, result
            assert f"{live}: {live}:" not in result.stderr, result.stderr
            assert stat.S_IMODE(live.stat().st_mode) == mode and live.stat().st_ino == old.st_ino
            live.chmod(0o640)
            assert live.read_text() == text

        # Empty, whitespace-only, and comment-only YAML targets load as {}.
        if suffix == "yml":
            for empty_text in ("", "  \n  \n", "# comment only\n"):
                live.write_text(empty_text)
                assert_success(command(*run, "apply"))
                assert YAML(typ="safe").load(live.read_text())["flag"] is True

    # Ensure atomic write calls os.fsync before os.replace and read_target passes O_NOFOLLOW.
    sync_target, sync_declared = root / "sync.json", root / "sync-declared.json"
    sync_target.write_text('{"a": 1}\n')
    sync_declared.write_text('{"a": 2}\n')
    events = []
    real_fsync, real_replace = os.fsync, os.replace
    with (
        patch.object(os, "fsync", lambda fd: (events.append("fsync"), real_fsync(fd))[1]),
        patch.object(os, "replace", lambda src, dst: (events.append("replace"), real_replace(src, dst))[1]),
    ):
        apply_settings.Settings(sync_target, sync_declared).apply()
    assert events == ["fsync", "replace"], events

    link_target = root / "link.json"
    link_target.symlink_to(sync_target)
    try:
        apply_settings.read_target(link_target)
    except ValueError as error:
        assert "expected a real regular file" in str(error)
    else:
        raise AssertionError("read_target accepted a symlink")

    open_calls = []
    real_open = os.open

    def spy_open(path, flags, *args, **kwargs):
        open_calls.append(flags)
        return real_open(path, flags, *args, **kwargs)

    with patch.object(os, "open", spy_open):
        apply_settings.read_target(sync_target)
    if hasattr(os, "O_NOFOLLOW"):
        assert open_calls and (open_calls[0] & os.O_NOFOLLOW) != 0, open_calls

    live, defaults = root / "layout.yml", root / "layout-declared.yml"
    live.write_text("task:\n  showResolvedModelBadge: true\nlocal:\n  list:\n    - a: b\n      c: d\n")
    defaults.write_text("task:\n  disabledAgents: []\n")
    before = live.read_text()
    assert_success(command(sys.executable, bundle / "apply_settings.py", "--target", live,
                           "--settings", defaults, "apply"))
    assert live.read_text() == before.replace("\nlocal:", "\n  disabledAgents: []\nlocal:")


def long_values(root):
    # A rewrite must not fold a long quoted value: a fold after a backslash reads back as a space.
    live, declared = root / "long.yml", root / "long-declared.yml"
    live.write_text("local: keep\n")
    declared.write_text('rule: "' + r"a b|core\\.x|" * 10 + '"\n')
    assert_success(command(sys.executable, bundle / "apply_settings.py", "--target", live,
                           "--settings", declared, "apply"))
    assert YAML(typ="safe").load(live.read_text())["rule"] == r"a b|core\.x|" * 10


def apply_paired(root):
    live, models = root / "paired.yml", root / "paired-models.yml"
    declared, declared_models = root / "paired-declared.yml", root / "paired-models-declared.yml"
    live.write_text("local: keep\n")
    declared.write_text("flag: true\n")
    declared_models.write_text("providers:\n  fixture:\n    auth: none\n")
    run = (sys.executable, bundle / "apply_settings.py", "--target", live, "--settings", declared,
           "--target", models, "--settings", declared_models)
    preview = json.loads(assert_success(command(*run, "plan", "--json")))
    assert [change["key"] for change in preview["changes"]] == ["flag", "paired-models.yml:providers.fixture.auth"]
    assert not models.exists()
    # The plan covers every target: a later file changing alone still refuses it.
    models.write_text("providers:\n  local:\n    auth: none\n")
    before = snapshot(live), snapshot(models)
    stale = command(*run, "apply", "--expect", preview["fingerprint"])
    assert stale.returncode == 1 and "changed since inspection" in stale.stderr
    assert (snapshot(live), snapshot(models)) == before
    assert_success(command(*run, "apply"))
    assert YAML(typ="safe").load(live.read_text()) == {"local": "keep", "flag": True}
    assert YAML(typ="safe").load(models.read_text()) == {
        "providers": {"local": {"auth": "none"}, "fixture": {"auth": "none"}},
    }
    assert "in place" in assert_success(command(*run, "apply"))
    unpaired = command(*run[:-2], "plan")
    assert unpaired.returncode == 2 and "pairs" in unpaired.stderr


def windows_appdata(root):
    system32 = root / "windows mounts/d/Windows/System32"
    system32.mkdir(parents=True)
    cmd = system32 / "cmd.exe"
    cmd.write_text(f"#!{sys.executable}\n" + r'''import os, sys
assert os.path.samefile(os.getcwd(), os.path.dirname(sys.argv[0]))
assert sys.argv[1:] == ["/d", "/u", "/c", "set APPDATA"]
sys.stdout.buffer.write("APPDATA=D:\\Users\\Fixture\\AppData\\Roaming\r\n".encode("utf-16-le"))
''')
    cmd.chmod(0o755)
    appdata = root / "windows mounts/d/Users/Fixture/AppData/Roaming"
    appdata.mkdir(parents=True)
    converter = system32 / "wslpath"
    converter.write_text(f"#!{sys.executable}\n" + r'''import os, sys
assert sys.argv[1:] == ["-u", "D:\\Users\\Fixture\\AppData\\Roaming"]
print(os.environ["FIXTURE_APPDATA"])
''')
    converter.chmod(0o755)
    with patch.dict(os.environ, PATH=str(system32), FIXTURE_APPDATA=str(appdata)):
        assert tern.windows_folder() == appdata


def plugin_publication(root):
    profile = root / "tern-profile"
    plugins = profile / "plugins"
    plugins.mkdir(parents=True)
    source = bundle / "omp-quota"
    linked, duplicate = plugins / "omp-quota.path", plugins / "omp-quota"
    linked.write_text("/development/omp-quota\n")
    duplicate.mkdir()
    (duplicate / "local.txt").write_text("old copy")
    sibling = plugins / "other-plugin"
    sibling.mkdir()
    plug = tern.Plugin(plugins, source, False)
    publish = plug.publish

    def inspect_stage(stage):
        assert stage.parents[1] == profile.parent, stage
        assert duplicate.is_dir() and linked.read_text().startswith("/development/")
        publish(stage)

    with patch.object(plug, "publish", inspect_stage):
        plug.apply()
    assert linked.read_text() == str(source) + "\n"
    assert not duplicate.exists() and sibling.is_dir()
    assert not list(root.glob(".atyrode-omp-quota.*"))
    after = snapshot(linked)
    plug = tern.Plugin(plugins, source, False)
    assert plug.changes == []
    plug.apply()
    assert snapshot(linked) == after


def terminal(argv, reply):
    master, slave = pty.openpty()
    try:
        with tempfile.TemporaryFile() as log, subprocess.Popen(argv, stdin=slave, stdout=slave, stderr=log) as child:
            os.close(slave)
            slave = None
            output, answered = b"", False
            deadline = time.monotonic() + 20
            try:
                while time.monotonic() < deadline:
                    if not select.select([master], [], [], 0.1)[0]:
                        continue
                    try:
                        part = os.read(master, 65536)
                    except OSError:
                        break  # Linux's PTY returns EIO on slave close.
                    if not part:
                        break
                    output += part
                    if reply is not None and not answered and b"Apply these declared settings?" in output:
                        os.write(master, reply)
                        answered = True
                assert child.poll() is not None or child.wait(timeout=1) == 0
                assert child.returncode == 0, output.decode()
                log.seek(0)
                errors = log.read()
                assert b"Apply these declared settings?" not in errors
            finally:
                if child.poll() is None:
                    child.kill()
            assert output.count(b"Apply these declared settings?") == (reply is not None), output.decode()
            return (output + errors).decode()
    finally:
        if slave is not None:
            os.close(slave)
        os.close(master)


def settings_list_rendering():
    retained = [{"match": f"keep {i}"} for i in range(14)]
    removed = [{"match": f"old {i}"} for i in (0, 3, 1, 6, 2, 5, 4)]
    added = [{"match": f"new {i}"} for i in (5, 3, 6, 0, 4, 1, 2)]

    def change(key, live, declared):
        return {"source": "omp", "key": key, "live": json.dumps(live), "declared": json.dumps(declared)}

    changes = [
        change("bash.patterns", retained[:8] + removed + retained[8:], added + retained),
        change("order", [3, 2, 1], [1, 2, 3]),
        change("duplicates", [[1], [1]], [[1]]),
        change("tools.approvalMode", "live", "declared"),
        change("to-list", None, [1]),
        change("from-list", [1], None),
        change("object", {"list": [1]}, {"list": [2]}),
    ]
    argv = (
        "bash", "-c",
        'source "$1"; source "$2"; settings_confirm "$3"',
        "fixture", apply_lib.with_name("narrate.sh"), apply_lib, json.dumps(changes),
    )
    expected = [
        "  [omp] bash.patterns: 7 of 21 entries removed; 7 added",
        *(f"      - {json.dumps(item, separators=(',', ':'))}" for item in removed),
        *(f"      + {json.dumps(item, separators=(',', ':'))}" for item in added),
        "  [omp] order: entries reordered",
        "  [omp] duplicates: 1 of 2 entries removed; 0 added",
        "      - [1]",
        '  [omp] tools.approvalMode: "live" -> "declared"',
        "  [omp] to-list: null -> [1]",
        "  [omp] from-list: [1] -> null",
        '  [omp] object: {"list": [1]} -> {"list": [2]}',
    ]
    interactive_output = terminal(argv, b"\n")
    assert interactive_output.splitlines()[:len(expected)] == expected, interactive_output
    unattended = command(*argv)
    assert_success(unattended)
    assert unattended.stderr.splitlines() == ["Applying declared settings (no terminal):", *expected]


def combined_confirmation(root):
    os.environ["HOME"] = str(root / "home")
    os.environ["XDG_CONFIG_HOME"] = str(root / "config")
    os.environ["XDG_STATE_HOME"] = str(root / "unused-state")
    omp = Path.home() / ".omp/agent/config.yml"
    omp.parent.mkdir(parents=True)
    omp.write_text("tools:\n  approvalMode: fixture\n  local: keep\n")
    models = omp.with_name("models.yml")
    models.write_text("providers:\n  local-fixture:\n    auth: none\n")
    config = tern.profile("darwin" if sys.platform == "darwin" else "linux") / "settings.json"
    config.parent.mkdir(parents=True)
    config.write_text('{"theme":"fixture","local":"keep"}')
    candidate = root / "candidate"
    helpers = candidate / "home-path/libexec/atyrode"
    helpers.mkdir(parents=True)
    (helpers / "omp-settings").symlink_to(omp_exe)
    (helpers / "tern-settings").symlink_to(tern_exe)
    shell = f'''set -euo pipefail
source {shlex.quote(str(apply_lib.with_name('narrate.sh')))}
source {shlex.quote(str(apply_lib))}
settings_programs=() settings_plans=() settings_changes='[]' settings_failed=0
settings_plan {shlex.quote(str(candidate))} fixture
if [[ "$1" == preview ]]; then
  settings_preview '{{}}'
else
  if [[ "$settings_changes" != '[]' || "$settings_failed" == 0 ]] && settings_confirm "$settings_changes" "${{2:-}}"; then
    settings_apply
  fi
  printf 'follow-up continued\\n'
  exit "$settings_failed"
fi'''
    invocation = ("bash", "-c", shell, "fixture")
    before = snapshot(omp), snapshot(models), snapshot(config)
    preview = json.loads(assert_success(command(*invocation, "preview")))
    keys = {change["key"] for change in preview["settingsChanges"]}
    assert preview["settingsReadable"] and {"tools.approvalMode", "theme", "omp-quota plugin"} <= keys
    assert any(key.startswith("models.yml:providers.") for key in keys)
    assert (snapshot(omp), snapshot(models), snapshot(config)) == before

    declined = terminal((*invocation, "apply"), b"n\n")
    assert "next apply will offer the changes again" in declined
    assert "tools.approvalMode" in declined and "omp-quota plugin" in declined
    assert (snapshot(omp), snapshot(models), snapshot(config)) == before
    assert json.loads(assert_success(command(*invocation, "preview"))) == preview

    kept = command(*invocation, "apply", "keep")
    assert "follow-up continued" in assert_success(kept)
    assert "differences left in place" in kept.stderr
    assert 'tools.approvalMode: "fixture" -> ' in kept.stderr
    assert 'theme: "fixture" -> ' in kept.stderr and "omp-quota plugin" in kept.stderr
    assert "Apply these declared settings?" not in kept.stderr
    assert (snapshot(omp), snapshot(models), snapshot(config)) == before

    accepted = terminal((*invocation, "apply"), b"\n")
    assert "follow-up continued" in accepted
    assert "in place" in command(*invocation, "apply").stderr
    assert json.loads(config.read_text())["local"] == "keep"
    assert YAML(typ="safe").load(omp.read_text())["tools"]["local"] == "keep"
    assert "local-fixture" in YAML(typ="safe").load(models.read_text())["providers"]
    assert (config.parent / "plugins/omp-quota.path").is_file()
    declared = omp.read_text(), config.read_text()
    omp.write_text("tools:\n  approvalMode: fixture\n  local: keep\n")
    config.write_text('{"theme":"fixture","local":"keep"}')
    forced = terminal((*invocation, "apply", "declared"), None)
    assert "follow-up continued" in forced and "Applying declared settings:" in forced
    assert 'tools.approvalMode: "fixture" -> ' in forced and 'theme: "fixture" -> ' in forced
    assert (omp.read_text(), config.read_text()) == declared

    omp.write_text("{broken")
    config.write_text('{"theme":"fixture","local":"keep"}')
    failed = command(*invocation, "apply")
    assert failed.returncode == 1 and "follow-up continued" in failed.stdout
    assert f"warning: {omp}: malformed" in failed.stderr and f"{omp}: {omp}:" not in failed.stderr
    assert "(no terminal)" in failed.stderr
    assert 'theme: "fixture" -> ' in failed.stderr and "Apply these declared settings?" not in failed.stderr
    assert omp.read_text() == "{broken" and json.loads(config.read_text())["theme"] != "fixture"

    config.write_text('{"theme":"detached"}')
    detached = subprocess.run([*invocation, "apply"], capture_output=True, text=True, timeout=5,
                              env=dict(os.environ, apply_job_live="false", _ATYRODE_TEST_TTY="1"))
    assert detached.returncode == 1 and 'theme: "detached" -> ' in detached.stderr
    assert "Apply these declared settings?" not in detached.stderr
    assert json.loads(config.read_text())["theme"] != "detached"
    assert not Path(os.environ["XDG_STATE_HOME"]).exists()


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    apply_tool(root)
    apply_paired(root)
    long_values(root)
    windows_appdata(root)
    plugin_publication(root)
    combined_confirmation(root)
    settings_list_rendering()
