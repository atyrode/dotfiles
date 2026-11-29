"""Seed writable Tern settings without contacting a running Tern process."""

import argparse
import base64
from contextlib import contextmanager, nullcontext
from datetime import datetime, timezone
from decimal import Decimal
import json
import os
from pathlib import Path, PureWindowsPath
import shutil
import stat
import subprocess
import sys
import tempfile
import time


PLUGIN = "omp-quota"


def windows_folder(name):
    # Use the interactive Windows user's environment, not WSL's HOME or an
    # inherited APPDATA value. cmd's builtin does not reparse the path as code.
    output = subprocess.check_output(
        ["cmd.exe", "/d", "/u", "/c", f"set {name}"],
        stdin=subprocess.DEVNULL, timeout=5,
    ).decode("utf-16-le")
    value = next((line.partition("=")[2] for line in output.splitlines()
                  if line.partition("=")[0].upper() == name), "")
    if not PureWindowsPath(value).is_absolute():
        raise ValueError(f"Windows did not report an absolute {name}")
    if os.name != "nt":
        value = subprocess.check_output(
            [shutil.which("wslpath") or "/bin/wslpath", "-u", value],
            stdin=subprocess.DEVNULL, timeout=5, text=True,
        ).rstrip("\r\n")
    folder = Path(value)
    if not folder.is_absolute() or not folder.is_dir():
        raise ValueError(f"Windows {name} is not accessible; check the Windows mount")
    return folder


def profile(platform):
    if platform == "windows":
        return windows_folder("APPDATA") / "Tern", windows_folder("LOCALAPPDATA")
    home = Path.home()
    config = (home / "Library/Application Support" if platform == "darwin"
              else Path(os.environ.get("XDG_CONFIG_HOME") or home / ".config"))
    return config / "Tern" if platform == "darwin" else config / "tern", Path(
        os.environ.get("XDG_STATE_HOME") or home / ".local/state"
    )


def special(path):
    try:
        info = path.lstat()
    except FileNotFoundError:
        return False
    return stat.S_ISLNK(info.st_mode) or bool(
        getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT
    )


def read(path):
    if special(path):
        raise ValueError(f"refusing to follow a link at {path}")
    try:
        if not stat.S_ISREG(path.stat().st_mode):
            raise ValueError(f"expected a regular file at {path}")
        return path.read_bytes()
    except FileNotFoundError:
        return None


def document(path, data, default):
    if data is None:
        return default
    value = json.loads(data.decode("utf-8-sig"), parse_float=Decimal)
    if type(value) is not type(default):
        raise ValueError(f"unexpected JSON type in {path}")
    return value


def json_value(value):
    # Keep fractional numbers exact, including values the seed does not own.
    if isinstance(value, Decimal):
        return str(value)
    if isinstance(value, list):
        return "[" + ", ".join(map(json_value, value)) + "]"
    if isinstance(value, dict):
        return "{" + ", ".join(f"{json_value(key)}: {json_value(item)}"
                               for key, item in value.items()) + "}"
    return json.dumps(value, allow_nan=False)


def encode(value):
    if isinstance(value, dict):
        rows = (f"  {json_value(key)}: {json_value(item)}" for key, item in value.items())
        return ("{\n" + ",\n".join(rows) + "\n}\n").encode("ascii")
    return (json_value(value) + "\n").encode("ascii")


def write(path, data, expected=None, check=False):
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    fd, tmp = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(data)
        if check and read(path) != expected:
            raise ValueError(f"{path} changed during seeding; retry with its current contents")
        if os.name != "nt" and expected is not None:
            os.chmod(tmp, stat.S_IMODE(path.stat().st_mode) | stat.S_IWUSR)
        os.replace(tmp, path)
    finally:
        Path(tmp).unlink(missing_ok=True)


def owned_directory(root, *parts, create=False):
    path = root
    for part in parts:
        path /= part
        if special(path):
            raise ValueError(f"refusing to follow a seed directory link at {path}")
        if create:
            path.mkdir(parents=True, exist_ok=True, mode=0o700)
        if special(path) or (path.exists() and not path.is_dir()):
            raise ValueError(f"expected a real seed directory at {path}")
    return path


def open_lock(path):
    if special(path):
        raise ValueError(f"refusing to follow a lock link at {path}")
    if os.name != "nt":
        return os.open(path, os.O_WRONLY | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)

    # O_NOFOLLOW is not available on Windows. Open the reparse point itself
    # and inspect the handle before handing it to the CRT for locking.
    import ctypes
    from ctypes import wintypes
    import msvcrt

    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    create = kernel.CreateFileW
    create.argtypes = (wintypes.LPCWSTR, wintypes.DWORD, wintypes.DWORD, wintypes.LPVOID,
                       wintypes.DWORD, wintypes.DWORD, wintypes.HANDLE)
    create.restype = wintypes.HANDLE
    close = kernel.CloseHandle
    close.argtypes = (wintypes.HANDLE,)
    attributes = kernel.GetFileInformationByHandleEx
    attributes.argtypes = (wintypes.HANDLE, ctypes.c_int, wintypes.LPVOID, wintypes.DWORD)
    generic_write, read_attributes, share_read_write, open_always = 0x40000000, 0x80, 3, 4
    open_reparse_point, file_attribute_tag_info = 0x00200000, 9
    handle = create(str(path), generic_write | read_attributes, share_read_write, None,
                    open_always, open_reparse_point, None)
    if handle == ctypes.c_void_p(-1).value:
        raise ctypes.WinError(ctypes.get_last_error())
    try:
        tag = (wintypes.DWORD * 2)()
        if not attributes(handle, file_attribute_tag_info, ctypes.byref(tag), ctypes.sizeof(tag)):
            raise ctypes.WinError(ctypes.get_last_error())
        if tag[0] & stat.FILE_ATTRIBUTE_REPARSE_POINT:
            raise ValueError(f"refusing to follow a lock link at {path}")
        return msvcrt.open_osfhandle(handle, os.O_WRONLY)
    except BaseException:
        close(handle)
        raise


@contextmanager
def lock(state):
    with os.fdopen(open_lock(state / ".lock"), "wb") as file:
        if not stat.S_ISREG(os.fstat(file.fileno()).st_mode):
            raise ValueError("expected a regular Tern seed lock file")
        if os.name == "nt":
            import msvcrt

            file.seek(0)
            msvcrt.locking(file.fileno(), msvcrt.LK_LOCK, 1)
        else:
            import fcntl

            deadline = time.monotonic() + 15
            while True:
                try:
                    fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except BlockingIOError:
                    if time.monotonic() >= deadline:
                        raise ValueError("another Tern seed run holds the lock") from None
                    time.sleep(0.1)
        yield  # Closing the file releases each platform's lock, even on error.


def classify(classifier, live, seed, snapshot, kept):
    program = classifier.read_text(encoding="utf-8") + "\nclassify(.live; .seed; .snapshot; .kept)"
    output = subprocess.check_output(
        ["jq", "-c", program], input=encode({"live": live, "seed": seed, "snapshot": snapshot, "kept": kept}),
    )
    return json.loads(output, parse_float=Decimal)


def get_leaf(doc, path):
    for key in path:
        doc = doc[key]
    return doc


def set_leaf(doc, path, value):
    for key in path[:-1]:
        if not isinstance(doc.get(key), dict):
            doc[key] = {}
        doc = doc[key]
    doc[path[-1]] = value


def review(result, live, seed, kept, reset_all):
    drift = result["drift"] + (result["accepted"] if reset_all else [])
    dirty = False
    keep_all = False
    for item in drift:
        key = item["key"]
        if reset_all:
            answer = "r"
        elif keep_all:
            answer = "k"
        else:
            print(f"{key}\n  local:   {json_value(item['live'])}\n  default: {json_value(item['seed'])}")
            try:
                answer = input("[k]eep local / [r]eset to default / keep [a]ll / [q]uit: ").lower()
            except EOFError:
                break
        if answer not in ("k", "r", "a"):
            break
        kept = [previous for previous in kept if previous["path"] != item["path"]]
        if answer == "r":
            set_leaf(live, item["path"], get_leaf(seed, item["path"]))
            dirty = True
            print(f"  reset {key}")
        else:
            kept.append(item)
            keep_all = keep_all or answer == "a"
            print(f"  kept {key}")
    return dirty, kept


def same_package(package, source):
    if special(package) or not package.is_dir():
        return False
    shipped = list(source.iterdir())
    if {item.name for item in package.iterdir()} != {item.name for item in shipped}:
        return False
    for item in shipped:
        installed = package / item.name
        if special(installed) or not installed.is_file() or read(installed) != item.read_bytes():
            return False
    return True


def plugin_status(directory, source, windows):
    link = directory / f"{PLUGIN}.path"
    package = directory / PLUGIN
    if special(directory) or (directory.exists() and not directory.is_dir()):
        return {"status": "drift", "reason": "local-plugin-directory"}
    has_link = link.exists() or special(link)
    has_package = package.exists() or special(package)
    if not has_link and not has_package:
        return {"status": "missing", "reason": "new"}
    if not has_link and same_package(package, source):
        return {"status": "configured", "reason": "in-sync"}
    if (not windows and not has_package and not special(link) and link.is_file()
            and link.read_bytes().strip() == os.fsencode(source)):
        return {"status": "configured", "reason": "in-sync"}
    return {"status": "drift", "reason": "local-plugin-entry"}


def publish_windows(stage, destination):
    # DrvFS's Linux rename can replace an empty directory; use the native
    # no-replace primitive. Paths cross as JSON on stdin, never as shell code.
    paths = [str(stage), str(destination)]
    if os.name != "nt":
        converter = shutil.which("wslpath") or "/bin/wslpath"
        paths = [subprocess.check_output([converter, "-w", path], text=True, timeout=5).rstrip("\r\n")
                 for path in paths]
    script = """
      $ErrorActionPreference = 'Stop'
      $paths = ConvertFrom-Json -InputObject ([Console]::In.ReadToEnd())
      [IO.Directory]::Move($paths[0], $paths[1])
    """
    command = base64.b64encode(script.encode("utf-16-le")).decode("ascii")
    result = subprocess.run(
        ["powershell.exe", "-NoProfile", "-NonInteractive", "-EncodedCommand", command],
        input=json.dumps(paths).encode("ascii"), stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL, timeout=15,
    )
    if result.returncode:
        if destination.exists() or special(destination):
            raise FileExistsError(destination)
        raise ValueError("could not publish omp-quota in the native Windows profile")


def install_plugin(directory, source, windows):
    directory.mkdir(parents=True, exist_ok=True, mode=0o700)
    try:
        if not windows:
            link = directory / f"{PLUGIN}.path"
            with tempfile.TemporaryDirectory(prefix=".omp-quota.", dir=directory.parent) as tmp:
                stage = Path(tmp) / link.name
                stage.write_bytes(os.fsencode(source) + b"\n")
                current = plugin_status(directory, source, False)
                if current["status"] != "missing":
                    return current
                os.link(stage, link)  # Atomic and never replaces a local entry.
        else:
            # Roaming data can be on a different volume from LOCALAPPDATA.
            staging = owned_directory(directory.parent.parent, "atyrode", "tern-seed", "staging", create=True)
            if staging.stat().st_dev != directory.stat().st_dev:
                raise ValueError("omp-quota staging and destination must be on the same filesystem")
            with tempfile.TemporaryDirectory(prefix="omp-quota.", dir=staging) as tmp:
                stage = Path(tmp) / PLUGIN
                shutil.copytree(source, stage, copy_function=shutil.copyfile)
                current = plugin_status(directory, source, True)
                if current["status"] != "missing":
                    return current
                publish_windows(stage, directory / PLUGIN)
    except FileExistsError:
        current = plugin_status(directory, source, windows)
        if current["status"] == "missing":
            raise
        return current
    return {"status": "configured", "reason": "new"}


def report(result, settings, seed, plugin, applied=False):
    def select(rows, *fields):
        return [{key: row[key] for key in fields} for row in rows]

    return {
        "config": str(settings), "seed": str(seed),
        "applied" if applied else "pending": select(result["set"], "key", "reason", "to"),
        "drift": select(result["drift"], "key", "reason", "live", "seed"),
        "accepted": select(result["accepted"], "key", "reason", "live", "seed"),
        "inSyncCount": len(result["insync"]), "plugin": plugin,
    }


def run(args):
    config, state_home = profile(args.platform)
    if not config.is_absolute() or not state_home.is_absolute():
        raise ValueError("Tern configuration and state folders must be absolute")
    if special(config):
        raise ValueError(f"refusing to follow a Tern configuration link at {config}")
    apply = args.command == "apply" and os.environ.get("AGENT_TOOLS_DRY_RUN") != "1"
    mutating = apply or args.command == "resolve"
    state = owned_directory(state_home, "atyrode", "tern-seed")
    if special(state / ".lock"):
        raise ValueError("refusing to follow a Tern seed lock link")
    settings, directory = config / "settings.json", config / "plugins"
    last, decisions = state / "last-applied.json", state / "kept.json"
    native_windows = args.platform == "windows"
    if mutating:
        owned_directory(state_home, "atyrode", "tern-seed", create=True)
    with lock(state) if mutating else nullcontext():
        raw = read(settings)
        if raw is not None and (not settings.stat().st_mode & stat.S_IWUSR or not os.access(settings, os.W_OK)):
            raise ValueError(f"{settings} is read-only; make it writable in your profile and retry")
        live = document(settings, raw, {})
        seed = document(args.seed, args.seed.read_bytes(), {})
        snapshot = document(last, read(last), {})
        kept = document(decisions, read(decisions), [])
        result = classify(args.classifier, live, seed, snapshot, kept)
        plugin = plugin_status(directory, args.plugin, native_windows)
        if apply:
            for change in result["set"]:
                set_leaf(live, change["path"], get_leaf(seed, change["path"]))
            if result["set"]:
                write(settings, encode(live), raw, check=True)
            write(last, encode(seed))
            if plugin["status"] == "missing":
                plugin = install_plugin(directory, args.plugin, native_windows)
        elif args.command == "resolve":
            dirty, kept = review(result, live, seed, kept, args.reset_all)
            if dirty:
                write(settings, encode(live), raw, check=True)
            elif read(settings) != raw:
                raise ValueError("settings.json changed during review; retry")
            write(decisions, encode(kept))
            result = classify(args.classifier, live, seed, snapshot, kept)
        result = report(result, settings, args.seed, plugin, applied=apply)
        if apply or args.command == "resolve":
            timestamp = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
            write(state / "drift.json", encode({"generatedAt": timestamp, **result}))
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--platform", choices=("linux", "darwin", "windows"), required=True)
    for name in ("seed", "plugin", "classifier"):
        parser.add_argument(f"--{name}", type=Path, required=True)
    parser.add_argument("command", choices=("apply", "status", "resolve"))
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--reset-all", action="store_true", help="reset previously kept settings too (resolve only)")
    args = parser.parse_args()
    try:
        result = run(args)
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        # A failed interop command may carry the private Windows profile path
        # in its argv. Identify the boundary without dumping that command.
        detail = "could not query Windows folders or classify the settings" if isinstance(
            error, subprocess.SubprocessError
        ) else str(error)
        print(f"Tern seed: {detail}", file=sys.stderr)
        return 1
    if args.json:
        print(json_value(result))
    else:
        verb = "applied" if "applied" in result else "pending"
        changes = result[verb]
        print(f"Tern seed: {len(changes)} {verb}, {len(result['drift'])} unreviewed local changes, "
              f"{result['inSyncCount']} in sync; {len(result['accepted'])} reviewed")
        for change in changes:
            print(f"  + {change['key']} = {json_value(change['to'])} [{change['reason']}]")
        for item in result["drift"]:
            print(f"  ~ {item['key']}: local {json_value(item['live'])} / "
                  f"default {json_value(item['seed'])} [{item['reason']}]")
        if result["drift"]:
            suffix = "-windows" if args.platform == "windows" else ""
            print(f"  review with: atyrode-tern-seed{suffix} resolve")
        print(f"  omp-quota: {result['plugin']['status']} [{result['plugin']['reason']}]")
    return 0


if __name__ == "__main__":
    sys.exit(main())
