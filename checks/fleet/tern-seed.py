"""Exercise the shipped Tern seed against an isolated local or Windows profile."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


bundle, platform = Path(sys.argv[1]), sys.argv[2]


def read(path):
    return json.loads(path.read_text(encoding="utf-8"))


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


def run(*args, env, seed=bundle / "settings.json", input=None):
    invocation = [sys.executable, str(bundle / "seed.py"), "--platform", platform,
                  "--seed", str(seed), "--classifier", str(bundle / "classify.jq"),
                  "--plugin", str(bundle / "omp-quota"), *args]
    output = subprocess.check_output(invocation, env=env, input=input, text=True)
    return json.loads(output) if "--json" in args else output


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
    write(settings, edited)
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
    assert read(settings) == revised | {"unmanaged": edited["unmanaged"]}

    # A pre-existing development link with no history is never adopted or
    # replaced, including when the Windows delivery would normally copy.
    new_env, other, _ = user_env(root / "other home")
    dev_link = other / "plugins/omp-quota.path"
    dev_link.parent.mkdir(parents=True)
    dev_link.write_text("development-copy\n", encoding="utf-8")
    assert run("apply", "--json", env=new_env)["plugin"]["status"] == "drift"
    assert dev_link.read_text() == "development-copy\n"
    assert not (other / "plugins/omp-quota").exists()

print(f"Tern seed verified for {platform}")
