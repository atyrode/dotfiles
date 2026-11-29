"""Exercise the shipped Tern settings CLI against a native Windows profile."""

from decimal import Decimal
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def read(path):
    return json.loads(path.read_text(encoding="utf-8-sig"), parse_float=Decimal)


def files(directory):
    return {item.relative_to(directory): item.read_bytes()
            for item in directory.rglob("*") if item.is_file()}


def exercise(bundle, root):
    roaming = root / "Roaming Profile Æ"
    local = root / "Local Profile Æ"
    roaming.mkdir()
    local.mkdir()
    env = os.environ | {"APPDATA": str(roaming), "LOCALAPPDATA": str(local),
                        "PYTHONIOENCODING": "utf-8"}
    config = roaming / "Tern"
    settings = config / "settings.json"
    plugins = config / "plugins"
    pinned = plugins / "omp-quota"
    link = plugins / "omp-quota.path"
    declaration = bundle / "settings.json"
    source = bundle / "omp-quota"
    shipped = files(source)
    assert shipped

    def run(mode, *args, succeeds=True):
        process = subprocess.run(
            [sys.executable, str(bundle / "tern.py"), "--platform", "windows",
             "--settings", str(declaration), "--plugin", str(source), mode, "--json", *args],
            env=env, stdin=subprocess.DEVNULL, capture_output=True, encoding="utf-8",
        )
        if succeeds:
            assert process.returncode == 0, process.stderr
            report = json.loads(process.stdout)
            assert Path(report["settings"]) == settings, report
            assert report["fingerprint"], report
            return report
        assert process.returncode != 0 and str(settings) in process.stderr, process

    fresh = run("plan")
    assert fresh["changes"]
    assert not list(roaming.iterdir()) and not list(local.iterdir())
    run("apply", "--expect", fresh["fingerprint"])
    declared = read(declaration)
    assert read(settings) == declared
    assert files(pinned) == shipped and not link.exists()
    assert run("plan")["changes"] == []

    # Existing package and development pointer both yield to the pinned
    # package. A different plugin, identity and undeclared settings stay put.
    (pinned / "stale-file").write_bytes(b"old package")
    link.write_text(r"C:\Local Development\omp-quota", encoding="utf-8")
    (plugins / "other-plugin.path").write_bytes(b"other package")
    (config / "host_key").write_bytes(b"unrelated data")
    edited = json.dumps(declared | {"theme": "local edit", "widgets": [{"id": "custom"}],
                                   "carly": {"voice": "local voice", "custom": "世界"}},
                        ensure_ascii=False)
    precision = "0.1234567890123456789"
    settings.write_text(edited[:-1] + f', "extra_precision": {precision}}}', encoding="utf-8-sig")
    before = files(roaming)
    preview = run("plan")
    changes = {row["key"]: row for row in preview["changes"]}
    assert json.loads(changes["theme"]["live"]) == "local edit"
    assert json.loads(changes["theme"]["declared"]) == declared["theme"]
    assert json.loads(changes["widgets"]["declared"]) == declared["widgets"]
    assert json.loads(changes["carly.voice"]["declared"]) == declared["carly"]["voice"]
    assert any("omp-quota" in key for key in changes), changes
    assert files(roaming) == before and not list(local.iterdir())

    settings.write_bytes(before[settings.relative_to(roaming)].replace(b"local edit", b"new edit"))
    raced = files(roaming)
    run("apply", "--expect", preview["fingerprint"], succeeds=False)
    assert files(roaming) == raced

    # The standalone helper also supports explicit application without a
    # fingerprint. Subsequent runs have no changes to report or write.
    assert run("apply")["changes"]
    assert read(settings) == declared | {"carly": declared["carly"] | {"custom": "世界"},
                                        "extra_precision": Decimal(precision)}
    assert files(pinned) == shipped and not link.exists()
    assert (plugins / "other-plugin.path").read_bytes() == b"other package"
    assert (config / "host_key").read_bytes() == b"unrelated data"
    converged = files(roaming)
    mtime = settings.stat().st_mtime_ns
    assert run("apply")["changes"] == []
    assert files(roaming) == converged and settings.stat().st_mtime_ns == mtime
    assert not list(local.iterdir())

    settings.write_bytes(b'{"theme":')
    (pinned / "stale-file").write_bytes(b"must stay after settings error")
    malformed = files(roaming)
    run("plan", succeeds=False)
    run("apply", succeeds=False)
    assert files(roaming) == malformed

    settings.write_text(edited, encoding="utf-8")
    settings.chmod(0o444)
    try:
        locked = files(roaming)
        run("apply", succeeds=False)
        assert files(roaming) == locked
    finally:
        settings.chmod(0o600)


if __name__ == "__main__":
    assert os.name == "nt", "This fixture requires native Windows filesystem semantics"
    with tempfile.TemporaryDirectory(prefix="tern settings fixture ") as temp:
        exercise(Path(sys.argv[1]).resolve(), Path(temp))
