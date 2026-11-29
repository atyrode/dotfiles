"""Exercise the shipped Tern seed against an isolated local or Windows profile."""

from decimal import Decimal
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
from types import SimpleNamespace
import tempfile
from unittest.mock import patch


bundle, platform = Path(sys.argv[1]), sys.argv[2]


def read(path):
    return json.loads(path.read_text(encoding="utf-8"), parse_float=Decimal)


def write(path, document):
    path.write_text(json.dumps(document, ensure_ascii=False), encoding="utf-8")


def user_env(root):
    env = os.environ.copy()
    env.pop("AGENT_TOOLS_DRY_RUN", None)
    if platform == "windows":
        roaming = root / "Roaming Profile"
        local = root / "Local Profile"
        roaming.mkdir(parents=True)
        local.mkdir(parents=True)
        env.update(APPDATA=str(roaming), LOCALAPPDATA=str(local))
        return env, roaming / "Tern", local / "atyrode/tern-seed"
    env.update(HOME=str(root), XDG_CONFIG_HOME=str(root / ".config"),
               XDG_STATE_HOME=str(root / ".state"))
    config = root / ("Library/Application Support/Tern" if platform == "darwin" else ".config/tern")
    return env, config, root / ".state/atyrode/tern-seed"


def invoke(args, env, seed=bundle / "settings.json", input=None):
    invocation = [sys.executable, str(bundle / "seed.py"), "--platform", platform,
                  "--seed", str(seed), "--classifier", str(bundle / "classify.jq"),
                  "--plugin", str(bundle / "omp-quota"), *args]
    return subprocess.run(invocation, env=env, input=input, text=True, capture_output=True)


def run(*args, env, seed=bundle / "settings.json", input=None):
    process = invoke(args, env, seed, input)
    assert process.returncode == 0, process.stderr
    return json.loads(process.stdout) if "--json" in args else process.stdout


def fail(args, env, message):
    process = invoke(args, env)
    assert process.returncode != 0 and message in process.stderr, (process.stdout, process.stderr)


with tempfile.TemporaryDirectory(prefix="tern seed fixture ") as tmp:
    root = Path(tmp)
    env, config, state = user_env(root / "home Æ")
    settings = config / "settings.json"
    plugin_link = config / "plugins/omp-quota.path"
    plugin_package = config / "plugins/omp-quota"
    plan = run("status", "--json", env=env)
    assert plan["plugin"]["status"] == "missing" and plan["pending"]
    assert "widgets" in [change["key"] for change in plan["pending"]]
    assert not config.exists() and not state.exists()

    config.mkdir(parents=True)
    unrelated = ("host_key", "host_cert.der", "web-token")
    for name in unrelated:
        (config / name).write_bytes(b"unrelated fixture")
    first = run("apply", "--json", env=env)
    defaults = read(bundle / "settings.json")
    assert first["plugin"] == {"status": "configured", "reason": "new"}
    assert read(settings) == defaults and not settings.is_symlink()
    assert read(state / "last-applied.json") == defaults
    settings.chmod(0o444)
    try:
        fail(["apply"], env, "make it writable")
        assert read(settings) == defaults
    finally:
        settings.chmod(0o600)
    if platform == "windows":
        files = {item.name: item.read_bytes() for item in (bundle / "omp-quota").iterdir()}
        assert {item.name: item.read_bytes() for item in plugin_package.iterdir()} == files
        assert not plugin_link.exists()
        (plugin_package / "card.css").write_bytes(b"local development")
    else:
        assert plugin_link.read_text().strip() == str(bundle / "omp-quota")
        assert not plugin_package.exists()
        plugin_link.write_text("/local/development/omp-quota\n", encoding="utf-8")

    edited = defaults | {"theme_dark": "local-theme", "unmanaged": {"hello": "世界"}}
    del edited["pane_headers"]
    exact = "0.1234567890123456789"
    settings.write_text(json.dumps(edited | {"extra_precision": "number fixture"})
                        .replace('"number fixture"', exact), encoding="utf-8")
    edited["extra_precision"] = Decimal(exact)
    updated = root / "new-seed.json"
    revised = defaults | {"opacity": defaults["opacity"] + 1, "widgets": [{"id": "spacer"}]}
    write(updated, revised)
    record = (state / "drift.json").read_bytes()
    preview = run("status", "--json", env=env, seed=updated)
    assert {item["key"] for item in preview["pending"]} == {"opacity", "widgets"}
    assert {item["key"]: item["reason"] for item in preview["drift"]} == {
        "theme_dark": "local-edit", "pane_headers": "deleted-locally",
    }
    assert preview["plugin"]["status"] == "drift"
    assert (state / "drift.json").read_bytes() == record and read(settings) == edited
    applied = run("apply", "--json", env=env, seed=updated)
    assert applied["plugin"]["status"] == "drift"
    assert read(settings) == edited | {"opacity": revised["opacity"], "widgets": revised["widgets"]}
    assert read(state / "drift.json")["drift"] == preview["drift"]
    assert all((config / name).read_bytes() == b"unrelated fixture" for name in unrelated)
    if platform == "windows":
        assert (plugin_package / "card.css").read_bytes() == b"local development"
    else:
        assert plugin_link.read_text() == "/local/development/omp-quota\n"

    run("resolve", env=env, seed=updated, input="a\n")
    reviewed = run("status", "--json", env=env, seed=updated)
    assert not reviewed["pending"] and not reviewed["drift"] and len(reviewed["accepted"]) == 2
    run("resolve", "--reset-all", env=env, seed=updated)
    assert read(settings) == revised | {
        "unmanaged": edited["unmanaged"], "extra_precision": Decimal(exact),
    }

    # A pre-existing development link with no history is never adopted or
    # replaced, including when the Windows delivery would normally copy.
    new_env, other, _ = user_env(root / "other home")
    dev_link = other / "plugins/omp-quota.path"
    dev_link.parent.mkdir(parents=True)
    dev_link.write_text("development-copy\n", encoding="utf-8")
    assert run("apply", "--json", env=new_env)["plugin"]["status"] == "drift"
    assert dev_link.read_text() == "development-copy\n"
    assert not (other / "plugins/omp-quota").exists()

    bad_env, bad_config, _ = user_env(root / "invalid home")
    bad_config.mkdir(parents=True)
    bad_settings = bad_config / "settings.json"
    for malformed in (b"", b'{"truncated":'):
        bad_settings.write_bytes(malformed)
        fail(["apply"], bad_env, "Tern seed:")
        if len(sys.argv) > 3:
            activation = subprocess.run(
                ["bash", "-e", sys.argv[3]], env=bad_env, text=True, capture_output=True,
            )
            assert activation.returncode == 0, activation.stderr
            assert "warning: Tern seeding failed" in activation.stderr
        assert bad_settings.read_bytes() == malformed

    link_env, _, link_state = user_env(root / "linked home")
    external = root / "outside state"
    external.mkdir()
    link_state.parent.mkdir(parents=True)
    if platform == "windows":
        subprocess.run(["cmd.exe", "/d", "/c", "mklink", "/J", str(link_state), str(external)],
                       check=True, capture_output=True)
    else:
        link_state.symlink_to(external, target_is_directory=True)
    fail(["apply"], link_env, "seed directory link")
    assert not list(external.iterdir())
    if platform == "windows":
        link_state.rmdir()
    else:
        link_state.unlink()
        link_state.mkdir()
        (link_state / ".lock").symlink_to(external / "outside-lock")
        fail(["apply"], link_env, "seed lock link")
        assert not list(external.iterdir())

    # A destination created at the publication boundary is never replaced.
    module = runpy.run_path(str(bundle / "seed.py"))
    install = module["install_plugin"]
    race_plugins = root / "race home/Tern/plugins"
    if platform == "windows":
        publish = module["publish_windows"]

        def publish_collision(stage, destination):
            assert not stage.is_relative_to(race_plugins.parent)
            destination.mkdir()
            return publish(stage, destination)

        with patch.dict(install.__globals__, publish_windows=publish_collision):
            status = install(race_plugins, bundle / "omp-quota", True)
        assert not list((race_plugins / "omp-quota").iterdir())
    else:
        publish = os.link

        def link_collision(stage, destination):
            destination.write_bytes(b"new local entry\n")
            assert stage.is_relative_to(race_plugins.parent.parent / "atyrode/tern-seed/staging")
            assert not stage.is_relative_to(race_plugins.parent)
            return publish(stage, destination)

        with patch.object(os, "link", link_collision):
            status = install(race_plugins, bundle / "omp-quota", False)
        assert (race_plugins / "omp-quota.path").read_bytes() == b"new local entry\n"
    assert status["status"] == "drift"

    # The other valid entry name can appear even when the no-replace publish
    # succeeds. Report the conflict on the current apply, not the next one.
    other_plugins = root / "other race home/Tern/plugins"
    if platform == "windows":
        def publish_other(stage, destination):
            (destination.parent / "omp-quota.path").write_bytes(b"local link\n")
            return publish(stage, destination)

        with patch.dict(install.__globals__, publish_windows=publish_other):
            status = install(other_plugins, bundle / "omp-quota", True)
        assert (other_plugins / "omp-quota/plugin.toml").is_file()
        assert (other_plugins / "omp-quota.path").read_bytes() == b"local link\n"
    else:
        def link_other(stage, destination):
            (destination.parent / "omp-quota").mkdir()
            return publish(stage, destination)

        with patch.object(os, "link", link_other):
            status = install(other_plugins, bundle / "omp-quota", False)
        assert (other_plugins / "omp-quota.path").is_file()
        assert (other_plugins / "omp-quota").is_dir()
    assert status["status"] == "drift"

    if platform != "windows":
        # The build user cannot chown. Give the file no owner write bit and
        # simulate the positive access(2) result of a writable group/ACL.
        settings.chmod(0o464)
        seed_args = SimpleNamespace(platform=platform, command="status",
                                    seed=bundle / "settings.json", plugin=bundle / "omp-quota",
                                    classifier=bundle / "classify.jq")
        with patch.dict(os.environ, env), patch.object(os, "access", return_value=True) as access:
            result = module["run"](seed_args)
            access.assert_called_once_with(settings, os.W_OK)
        assert result["config"] == str(settings)

print(f"Tern seed verified for {platform}")
