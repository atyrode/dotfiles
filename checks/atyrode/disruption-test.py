"""Exercise generation effects without activating a host or contacting a service manager."""

import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


analyzer = sys.argv[1]
enforcer = sys.argv[2]


def enforce(document, acknowledge=""):
    return subprocess.run(
        ["bash", "-ec", '''
          die() { exit "$1"; }
          log_event() { :; }
          EX_DATAERR=65 EX_UNAVAILABLE=69
          source "$1"
          disruption_enforce "$2" "" /fixture/generation "$3"
        ''', "fixture", enforcer, json.dumps(document), acknowledge],
        check=False,
    ).returncode


def unit(executable, machine="dev-01", owner=None):
    marker = "" if owner is None else f"X-Atyrode-SessionOwner={str(owner).lower()}\n"
    return (
        "[Unit]\nDescription=Fixture service\n"
        + marker
        + "[Service]\n"
        + f"ExecStart={executable}\nEnvironment=SESSION_MACHINE_NAME={machine}\n"
        + "Restart=always\n[Install]\nWantedBy=default.target\n"
    )


def put(root, relative, content):
    path = root / relative
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content)
    return path


def report(current, candidate, activation="home-manager", scope=None, extra=()):
    argv = [
        analyzer,
        "--host", "fixture",
        "--activation", activation,
        "--current", str(current),
        "--candidate", str(candidate),
    ]
    if activation == "home-manager":
        argv.extend(["--user", "fixture"])
    if scope is not None:
        argv.extend(["--scope", scope])
    argv.extend(extra)
    result = subprocess.run(argv, capture_output=True, text=True, check=True)
    value = json.loads(result.stdout)
    assert value["schemaVersion"] == 1, value
    return value


with tempfile.TemporaryDirectory(prefix="disruption-masks-") as directory:
    root = Path(directory)
    old = root / "old"
    new = root / "new"
    relative = "home-files/.config/systemd/user/console-getty.service"
    for generation in (old, new):
        path = generation / relative
        path.parent.mkdir(parents=True)
        path.symlink_to("/dev/null")
    unchanged = report(old, new)
    assert unchanged["status"] == "safe", unchanged
    assert not unchanged["effects"], unchanged
    (old / relative).unlink()
    put(old, relative, unit("/bin/shell", owner=True))
    wanted = (old / relative).parent / "default.target.wants"
    wanted.mkdir()
    (wanted / "console-getty.service").symlink_to("../console-getty.service")
    masked = report(old, new)
    assert masked["status"] == "blocked", masked
    assert any(effect["action"] == "stop" and effect["protected"]
               for effect in masked["effects"]), masked
    unmasked = report(new, old)
    assert any(effect["action"] == "start" for effect in unmasked["effects"]), unmasked
    (new / relative).unlink()
    (new / relative).symlink_to("/nonexistent-disruption-fixture")
    assert report(old, new)["status"] == "unknown"


with tempfile.TemporaryDirectory(prefix="disruption-contract-") as directory:
    root = Path(directory)
    current = root / "old-home-manager-generation"
    candidate = root / "new-home-manager-generation"
    units = "home-files/.config/systemd/user/"
    agent = units + "docker.service"
    old_exe = "/nix/store/2nznq6pcv33namwd2w7fc42d2f9kjqxb-session-agent-0.6.2/bin/session-agent"
    new_exe = "/nix/store/ih8wab1r5zv4ccpary8m38728c2i1sc1-session-agent-0.6.2/bin/session-agent"
    put(current, agent, unit(old_exe, "%H"))
    put(candidate, agent, unit(new_exe, "dev-01"))
    changed = report(current, candidate)
    assert changed["status"] == "blocked", changed
    assert any(
        effect["service"] == "docker.service"
        and effect["protected"]
        and effect["action"] in ("restart", "stop")
        for effect in changed["effects"]
    ), changed

    # sd-switch reads the running unit's refusal flag, not a newly installed flag.
    new_refusal = root / "new-refusal-generation"
    put(new_refusal, agent, unit(new_exe).replace(
        "[Service]", "RefuseManualStop=true\n[Service]"))
    assert report(current, new_refusal)["status"] == "blocked"

    # Retaining a combined process while declaring its slot replaceable is unsafe on
    # the NEXT activation, even though this activation would keep the old process.
    guarded = root / "guarded-generation"
    split_generation = root / "split-generation"
    put(guarded, agent, unit(old_exe, owner=True).replace(
        "[Service]", "X-SwitchMethod=keep-old\nRefuseManualStop=true\n[Service]"))
    put(split_generation, agent, unit(new_exe, owner=False))
    assert report(guarded, split_generation)["status"] == "blocked"
    manager = root / "systemctl"
    def manager_answer(body):
        manager.write_text(f"#!{sys.executable}\n{body}\n")
        manager.chmod(0o755)
    runtime = ("--runtime", "--systemctl", str(manager), "--manager-user", "fixture")
    manager_answer("print('LoadState=loaded\\nActiveState=active')")
    assert report(guarded, split_generation, extra=runtime)["status"] == "blocked"
    manager_answer("print('LoadState=loaded\\nActiveState=inactive')")
    stopped = report(guarded, split_generation, extra=runtime)
    assert stopped["status"] == "safe", stopped
    assert any(effect["action"] == "start" for effect in stopped["effects"]), stopped
    manager_answer("raise SystemExit(1)")
    assert report(guarded, split_generation, extra=runtime)["status"] == "unknown"
    manager_answer("print('LoadState=loaded\\nActiveState=active')")
    returned = report(guarded, split_generation, extra=runtime)
    assert returned["status"] == "blocked", returned
    assert returned["fingerprint"] != stopped["fingerprint"]

    # A live definition cannot contradict the deployed role during direct service control.
    mutation = report(guarded, guarded, extra=(
        *runtime, "--mutate", "restart", "--service", "user:docker.service",
        "--live", str(split_generation / agent)))
    assert mutation["status"] == "unknown", mutation

    # NixOS switches global user units in every live manager, not only ours.
    global_old = root / "global-old-system"
    global_new = root / "global-new-system"
    for generation, executable in ((global_old, old_exe), (global_new, new_exe)):
        put(generation, "etc/systemd/system/placeholder", "")
        put(generation, "etc/systemd/user/docker.service", unit(executable, owner=True))
    run_user = root / "run-user"
    (run_user / "0").mkdir(parents=True)
    (run_user / "123456").mkdir()
    global_runtime = (
        *runtime, "--manager-user", "root", "--manager-uid", "0",
        "--run-user-dir", str(run_user),
    )
    manager_answer(
        "import sys\n"
        "state = 'active' if any(a.startswith('--machine=') for a in sys.argv) else 'inactive'\n"
        "print('LoadState=loaded\\nActiveState=' + state)"
    )
    assert report(global_old, global_new, "nixos", extra=global_runtime)["status"] == "blocked"
    manager_answer("print('LoadState=loaded\\nActiveState=inactive')")
    assert report(global_old, global_new, "nixos", extra=global_runtime)["status"] == "safe"
    manager_answer(
        "import sys\n"
        "if any(a.startswith('--machine=') for a in sys.argv): raise SystemExit(1)\n"
        "print('LoadState=loaded\\nActiveState=inactive')"
    )
    assert report(global_old, global_new, "nixos", extra=global_runtime)["status"] == "unknown"
    assert report(global_old, global_new, "nixos", extra=(
        *global_runtime, "--manager-user", "fixture", "--manager-uid", "123456",
    ))["status"] == "unknown"

    # Home Manager folds config-side drop-ins even when the base file is unchanged.
    dropin = root / "dropin-generation"
    put(dropin, agent, unit(old_exe, "%H"))
    put(dropin, agent + ".d/override.conf", "[Service]\nEnvironment=EXTRA=changed\n")
    assert report(current, dropin)["status"] == "blocked"

    # An unstatable ancestor is not an absent unit tree (ELOOP also fails under root).
    inaccessible = root / "inaccessible-generation"
    put(inaccessible, "home-files/.config/systemd/placeholder", "")
    (inaccessible / units).symlink_to("user")
    assert report(inaccessible, candidate)["status"] == "unknown"

    # Merely labelling a replacement as transport cannot remove the incumbent's protection.
    put(candidate, agent, unit(new_exe, owner=False))
    assert report(current, candidate)["status"] == "blocked"

    # Once both generations explicitly separate ownership, updating only transport is safe.
    put(current, agent, unit(old_exe, owner=False))
    host = units + "session-host.service"
    host_exe = "/nix/store/fixed-terminal-host/bin/session-host"
    put(current, host, unit(host_exe, owner=True))
    put(candidate, host, unit(host_exe, owner=True))
    transport = report(current, candidate)
    assert transport["status"] == "safe", transport
    put(candidate, host, unit("/nix/store/replacement-host/bin/session-host", owner=True))
    assert report(current, candidate)["status"] == "blocked"
    (candidate / host).unlink()
    removed = report(current, candidate)
    assert removed["status"] == "blocked", removed
    assert any(
        effect["service"] == "session-host.service"
        and effect["protected"] and effect["action"] == "stop"
        for effect in removed["effects"]
    ), removed
    put(candidate, host, unit(host_exe, owner=True))
    retained = unit(host_exe, owner=True).replace(
        "[Service]", "X-SwitchMethod=keep-old\nRefuseManualStop=true\n[Service]"
    )
    put(current, host, retained)
    put(candidate, host, retained.replace(host_exe, "/nix/store/new-host/bin/session-agent"))
    kept = report(current, candidate)
    assert kept["status"] == "safe", kept
    assert any(
        effect["service"] == "session-host.service" and effect["action"] == "keep"
        for effect in kept["effects"]
    ), kept
    put(current, host, unit(host_exe, owner=True))
    put(candidate, host, unit(host_exe, owner=True))

    # A Caddy-only system change must not become a restart of unchanged embedded user units.
    put(candidate, agent, unit(old_exe, owner=False))
    old_system = root / "old-system"
    new_system = root / "new-system"
    for system, home, caddy in ((old_system, current, "old"), (new_system, candidate, "new")):
        put(system, "etc/systemd/system/home-manager-alex.service",
            f"[Service]\nType=oneshot\nExecStart=/fixture/hm-setup-env {home}\nUser=alex\n")
        put(system, "etc/systemd/system/caddy.service",
            f"[Service]\nExecStart=/nix/store/{caddy}-caddy/bin/caddy\n")
    caddy = report(old_system, new_system, "nixos")
    assert caddy["status"] == "safe", caddy
    assert not any(
        effect["service"] in ("docker.service", "session-host.service")
        and effect["action"] in ("stop", "restart")
        for effect in caddy["effects"]
    ), caddy

    # NixOS renders restartIfChanged = false as Service.X-RestartIfChanged=false:
    # a changed session owner is kept running, not restarted.
    owner_path = "etc/systemd/system/session-owner.service"
    for system, executable in ((old_system, "old"), (new_system, "new")):
        put(system, owner_path, unit(f"/nix/store/{executable}-owner/bin/owner", owner=True))
    assert report(old_system, new_system, "nixos")["status"] == "blocked"
    flags = "[Service]\nX-RestartIfChanged=false\nX-StopIfChanged=false"

    def owner_effect(report_):
        return [e["action"] for e in report_["effects"] if e["service"] == "session-owner.service"]

    # The new unit's flags decide: the first switch that adds them keeps the owner.
    put(new_system, owner_path, unit("/nix/store/new-owner/bin/owner", owner=True).replace("[Service]", flags))
    adopted = report(old_system, new_system, "nixos")
    assert adopted["status"] == "safe" and owner_effect(adopted) == ["keep"], adopted
    # Once both generations carry them, a changed owner is kept too.
    put(old_system, owner_path, unit("/nix/store/old-owner/bin/owner", owner=True).replace("[Service]", flags))
    kept_owner = report(old_system, new_system, "nixos")
    assert kept_owner["status"] == "safe" and owner_effect(kept_owner) == ["keep"], kept_owner
    # Rolling back to a generation without them restarts the owner.
    put(new_system, owner_path, unit("/nix/store/new-owner/bin/owner", owner=True))
    rollback = report(old_system, new_system, "nixos")
    assert rollback["status"] == "blocked" and owner_effect(rollback) == ["restart"], rollback
    (old_system / owner_path).unlink()
    (new_system / owner_path).unlink()

    # sshd's listener restart can preserve sessions, but removal still closes access.
    ssh = "etc/systemd/system/sshd.service"
    for system, executable in ((old_system, "old"), (new_system, "new")):
        put(system, ssh, f"[Service]\nKillMode=process\nExecStart=/fixture/{executable}-sshd\n")
    assert report(old_system, new_system, "nixos")["status"] == "safe"
    put(new_system, ssh, "[Service]\nKillMode=control-group\nExecStart=/fixture/new-sshd\n")
    assert report(old_system, new_system, "nixos")["status"] == "blocked"
    (new_system / ssh).unlink()
    assert report(old_system, new_system, "nixos")["status"] == "blocked"
    (old_system / ssh).unlink()

    # Socket-activated WSL has no sshd.service. The template can be inactive
    # normally; that must not clear a refusal to remove the next login path.
    socket = "etc/systemd/system/sshd.socket"
    template = "etc/systemd/system/sshd@.service"
    keys = "etc/ssh/authorized_keys.d/alex"
    for system in (old_system, new_system):
        put(system, socket, "[Socket]\nListenStream=22\nAccept=yes\n")
        put(system, template, "[Service]\nExecStart=/fixture/sshd -i\n")
        put(system, keys, "ssh-ed25519 retained\nssh-ed25519 removed\n")
    manager_answer("print('LoadState=loaded\\nActiveState=inactive')")
    assert report(old_system, new_system, "nixos-wsl", extra=runtime)["status"] == "safe"
    for path in (socket, template):
        (new_system / path).unlink()
        removal = report(old_system, new_system, "nixos-wsl", extra=runtime)
        assert removal["status"] == "blocked" and not removal["fingerprint"], removal
        assert any(Path(path).name in reason for reason in removal["reasons"]), removal
        (new_system / path).symlink_to("/dev/null")
        assert report(old_system, new_system, "nixos-wsl", extra=runtime)["status"] == "blocked"
        (new_system / path).unlink()
        put(new_system, path, (old_system / path).read_text())
    put(new_system, socket, "[Socket]\nListenStream=2222\nAccept=yes\n")
    endpoint_removed = report(old_system, new_system, "nixos-wsl", extra=runtime)
    assert endpoint_removed["status"] == "blocked", endpoint_removed
    assert any("ListenStream endpoint" in reason for reason in endpoint_removed["reasons"]), endpoint_removed
    put(new_system, socket, "[Socket]\nListenStream=22\nListenStream=2222\nAccept=yes\n")
    assert report(old_system, new_system, "nixos-wsl", extra=runtime)["status"] == "safe"
    reset = put(new_system, f"{socket}.d/reset.conf", "[Socket]\nListenStream=\nListenStream=2222\n")
    assert report(old_system, new_system, "nixos-wsl", extra=runtime)["status"] == "blocked"
    reset.write_text("[Socket]\nListenStream=22\nListenDatagram=\nListenStream=2222\n")
    assert report(old_system, new_system, "nixos-wsl", extra=runtime)["status"] == "blocked"
    reset.write_text("[Socket]\nListenDatagram=\nListenStream=22\n")
    assert report(old_system, new_system, "nixos-wsl", extra=runtime)["status"] == "safe"
    reset.unlink()
    reset.parent.rmdir()
    put(new_system, socket, (old_system / socket).read_text())

    put(new_system, keys, "ssh-ed25519 retained\n")
    fewer_keys = report(old_system, new_system, "nixos-wsl", extra=runtime)
    assert fewer_keys["status"] == "blocked" and not fewer_keys["fingerprint"], fewer_keys
    assert any("authorized keys are removed for alex" in reason for reason in fewer_keys["reasons"]), fewer_keys
    assert "ssh-ed25519 removed" not in json.dumps(fewer_keys), fewer_keys
    ack = fewer_keys["sshRemovalFingerprint"]
    assert len(ack) == 64 and enforce(fewer_keys) == 69
    assert enforce(fewer_keys, ack) == 0
    assert enforce(fewer_keys, "0" * 64) == 65
    key_old, key_new = root / "old-key-only", root / "new-key-only"
    for system in (key_old, key_new):
        put(system, socket, (old_system / socket).read_text())
    put(key_old, keys, "ssh-ed25519 retired\n")
    unscoped_keys = report(key_old, key_new, "nixos-wsl", extra=runtime)
    scoped = report(key_old, key_new, "nixos-wsl", scope="system:sshd.socket", extra=runtime)
    assert scoped["status"] == "blocked" and not scoped["effects"], scoped
    assert "sshRemovalFingerprint" not in scoped, scoped
    assert enforce(scoped, unscoped_keys["sshRemovalFingerprint"]) == 65
    (new_system / keys).unlink()
    all_keys = report(old_system, new_system, "nixos-wsl", extra=runtime)
    assert all_keys["status"] == "blocked", all_keys
    restored = report(new_system, old_system, "nixos-wsl", extra=runtime)
    assert restored["status"] == "safe" and enforce(restored, ack) == 65, restored
    for path in (socket, template):
        (new_system / path).unlink()
        (old_system / path).unlink()
    (old_system / keys).unlink()

    put(candidate, agent, unit(new_exe, owner=True))
    embedded = report(old_system, new_system, "nixos")
    assert embedded["status"] == "blocked", embedded

    # Declared task scope cannot silently authorize a second, otherwise unprotected service.
    put(current, agent, unit(old_exe, owner=False))
    put(candidate, agent, unit(old_exe, owner=False))
    put(current, units + "worker.service", unit("/nix/store/old-worker/bin/worker"))
    put(candidate, units + "worker.service", unit("/nix/store/new-worker/bin/worker"))
    scoped = report(current, candidate, scope="user:docker.service")
    assert scoped["status"] == "blocked", scoped

    # Missing or unreadable candidate state is not an empty, harmless generation.
    missing = subprocess.run(
        [analyzer, "--host", "fixture", "--activation", "home-manager",
         "--current", str(current), "--candidate", str(root / "missing-generation")],
        capture_output=True, text=True,
    )
    assert missing.returncode != 0 or json.loads(missing.stdout)["status"] == "unknown", missing.stdout
    put(candidate, host, "not a systemd unit\n")
    malformed = report(current, candidate)
    assert malformed["status"] in ("unknown", "blocked"), malformed

    # The read-only preview fingerprint is bound to the exact transition, not a package label.
    put(candidate, host, unit(host_exe, owner=True))
    first = report(current, candidate)
    next_candidate = root / "another-home-manager-generation"
    shutil.copytree(candidate, next_candidate)
    put(next_candidate, units + "worker.service", unit("/nix/store/another-worker/bin/worker"))
    second = report(current, next_candidate)
    assert first["fingerprint"] != second["fingerprint"], (first, second)

    # Malformed or missing fingerprint/status reports must fail closed.
    assert enforce({"status": "safe"}) == 69
    assert enforce({"status": "safe", "fingerprint": None}) == 69
    assert enforce({"status": "safe", "fingerprint": "not-hex"}) == 69
    assert enforce({"fingerprint": "0" * 64}) == 69
    assert enforce({"status": "blocked", "sshRemovalFingerprint": None}, "0" * 64) == 65

    # Activation lock uses a private 0700 directory and does not leak its FD to child commands.
    with tempfile.TemporaryDirectory(prefix="disruption-lock-") as lock_tmp:
        lock_check = subprocess.run(
            ["bash", "-ec", '''
              die() { printf '%s\\n' "$2" >&2; exit "$1"; }
              EX_UNAVAILABLE=69
              test_hooks=1
              TMPDIR="$1"
              atyrode_disruption="$2"
              source "$3"
              activation_lock
              lock_dir="$(activation_lock_dir)"
              python3 -c '
import os, stat, sys
mode = stat.S_IMODE(os.stat(sys.argv[1]).st_mode)
assert mode == 0o700, oct(mode)
' "$lock_dir"
              test -z "${ATYRODE_ACTIVATION_LOCK_FD:-}"
              fd_num="$activation_lock_fd"
              # Confirm the probe sees an inherited FD (Linux and macOS, no /proc).
              python3 -c 'import os, sys; os.fstat(int(sys.argv[1]))' "$fd_num"
              without_activation_lock_fd python3 -c '
import errno, os, sys
try:
    os.fstat(int(sys.argv[1]))
except OSError as error:
    if error.errno == errno.EBADF:
        raise SystemExit(0)
    raise
raise SystemExit("lock fd leaked to child process")
' "$fd_num"
            ''', "fixture", lock_tmp, analyzer, enforcer],
            capture_output=True, text=True, check=False,
        )
        assert lock_check.returncode == 0, lock_check.stderr

print("disruption contract: same-version restart, ownership boundary, embedded units, scope, unknown state, and fingerprint passed")
