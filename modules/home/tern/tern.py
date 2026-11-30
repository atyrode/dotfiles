"""Apply declared Tern settings and publish the pinned plugin without contacting Tern."""

import argparse
import base64
import json
import os
from pathlib import Path, PureWindowsPath
import shutil
import stat
import subprocess
import tempfile

from apply_settings import (
    Settings, arguments, display_value, identity, is_link, report, require_expected,
)


PLUGIN = "omp-quota"


def windows_folder():
    # Read the interactive Windows user's APPDATA, not WSL's environment.
    executable = shutil.which("cmd.exe")
    if executable is None:
        raise FileNotFoundError("cmd.exe was not found on PATH")
    cmd = Path(executable).absolute()
    # A WSL guest directory becomes a UNC path, which cmd.exe cannot use.
    output = subprocess.check_output(
        [str(cmd), "/d", "/u", "/c", "set APPDATA"],
        cwd=cmd.parent, stdin=subprocess.DEVNULL, timeout=5,
    ).decode("utf-16-le")
    value = next((line.partition("=")[2] for line in output.splitlines()
                  if line.partition("=")[0].upper() == "APPDATA"), "")
    if not PureWindowsPath(value).is_absolute():
        raise ValueError("Windows did not report an absolute APPDATA")
    if os.name != "nt":
        value = subprocess.check_output(
            [shutil.which("wslpath") or "/bin/wslpath", "-u", value],
            stdin=subprocess.DEVNULL, timeout=5, text=True,
        ).rstrip("\r\n")
    folder = Path(value)
    if not folder.is_absolute() or not folder.is_dir():
        raise ValueError("Windows APPDATA is not accessible; check the Windows mount")
    return folder


def profile(platform):
    if platform == "windows":
        return windows_folder() / "Tern"
    home = Path.home()
    if platform == "darwin":
        return home / "Library/Application Support/Tern"
    return Path(os.environ.get("XDG_CONFIG_HOME") or home / ".config") / "tern"


def inspect(path):
    try:
        return path.lstat()
    except FileNotFoundError:
        return None


def real_directory(path):
    info = inspect(path)
    if info and (is_link(info) or not stat.S_ISDIR(info.st_mode)):
        raise ValueError(f"expected a real directory at {path}")


def same_package(destination, source):
    info = inspect(destination)
    if not info or is_link(info) or not stat.S_ISDIR(info.st_mode):
        return False
    items = list(source.iterdir())
    if {item.name for item in items} != {item.name for item in destination.iterdir()}:
        return False
    for item in items:
        installed = destination / item.name
        if item.is_dir():
            if not same_package(installed, item):
                return False
        else:
            info = installed.lstat()
            if is_link(info) or not stat.S_ISREG(info.st_mode) or installed.read_bytes() != item.read_bytes():
                return False
    return True


class Plugin:
    def __init__(self, directory, source, windows):
        real_directory(directory)
        self.directory, self.source, self.windows = directory, source, windows
        self.package, self.link = directory / PLUGIN, directory / f"{PLUGIN}.path"
        self.destination = self.package if windows else self.link
        self.alternate = self.link if windows else self.package
        self.payload = os.fsencode(source) + b"\n"
        self.entries, self.current = self.inspect()
        self.changes = [] if self.current else [{
            "key": PLUGIN + " plugin",
            "live": self.describe(),
            "declared": display_value("pinned package copy" if windows else str(source)),
        }]

    def inspect(self):
        package, link = inspect(self.package), inspect(self.link)
        contents = self.link.read_bytes() if link and not is_link(link) and stat.S_ISREG(link.st_mode) else None
        copy_matches = self.windows and same_package(self.package, self.source)
        current = (copy_matches and link is None if self.windows
                   else package is None and contents == self.payload)
        return (identity(package), identity(link), contents, copy_matches), current

    def describe(self):
        package, link, contents, matches = self.entries
        entries = []
        if package is not None:
            entries.append("pinned package copy" if matches else "local omp-quota entry")
        if link is not None:
            entries.append(os.fsdecode(contents).strip() if contents is not None else "local omp-quota.path entry")
        return display_value(" + ".join(entries)) if entries else None

    def apply(self):
        if self.current:
            return
        self.directory.mkdir(parents=True, exist_ok=True, mode=0o700)
        # A same-filesystem rename without exposing a partially written entry to
        # Tern's directory scanner. The workspace is a sibling of the profile.
        with tempfile.TemporaryDirectory(prefix=".atyrode-omp-quota.", dir=self.directory.parent.parent) as temp:
            stage = Path(temp) / self.destination.name
            if self.windows:
                shutil.copytree(self.source, stage, copy_function=shutil.copyfile)
            else:
                stage.write_bytes(self.payload)
            if self.inspect()[0] != self.entries:
                raise ValueError(f"{self.directory}: omp-quota changed during staging; run apply again")
            self.publish(stage)

    def publish(self, stage):
        moved = []
        try:
            if inspect(self.alternate) is not None:
                backup = stage.parent / "previous-alternate"
                self.alternate.rename(backup)
                moved.append((backup, self.alternate))
            if self.windows:
                if not self.entries[3]:
                    if inspect(self.destination) is not None:
                        backup = stage.parent / "previous-package"
                        self.destination.rename(backup)
                        moved.append((backup, self.destination))
                    publish_windows(stage, self.destination)
            else:
                # A regular .path entry can be replaced in one rename. Only a
                # directory occupying that name needs to be moved aside first.
                info = inspect(self.destination)
                if info and stat.S_ISDIR(info.st_mode):
                    backup = stage.parent / "previous-path"
                    self.destination.rename(backup)
                    moved.append((backup, self.destination))
                if self.entries[2] != self.payload:
                    os.replace(stage, self.destination)
        except BaseException:
            for backup, destination in reversed(moved):
                if inspect(destination) is None:
                    backup.rename(destination)
            raise


def publish_windows(stage, destination):
    if os.name == "nt":
        stage.rename(destination)
        return
    # DrvFS rename can replace an empty directory. Use native no-replace
    # publication instead, with paths as JSON data, never PowerShell source.
    converter = shutil.which("wslpath") or "/bin/wslpath"
    paths = [subprocess.check_output([converter, "-w", str(path)], text=True, timeout=5).rstrip("\r\n")
             for path in (stage, destination)]
    script = """
      $ErrorActionPreference = 'Stop'
      $paths = ConvertFrom-Json -InputObject ([Console]::In.ReadToEnd())
      [IO.Directory]::Move($paths[0], $paths[1])
    """
    command = base64.b64encode(script.encode("utf-16-le")).decode("ascii")
    subprocess.run(
        ["powershell.exe", "-NoProfile", "-NonInteractive", "-EncodedCommand", command],
        input=json.dumps(paths).encode("ascii"), stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL, timeout=15, check=True,
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--platform", choices=("linux", "darwin", "windows"), required=True)
    parser.add_argument("--settings", type=Path, required=True)
    parser.add_argument("--plugin", type=Path, required=True)
    args = arguments(parser)
    path = "Tern/settings.json"
    try:
        config = profile(args.platform)
        path = config / "settings.json"
        if not config.is_absolute():
            raise ValueError("Tern profile must be absolute")
        real_directory(config)
        settings = Settings(path, args.settings)
        plugin = Plugin(config / "plugins", args.plugin, args.platform == "windows")
        token = settings.fingerprint(plugin.entries)
        apply = args.command == "apply"
        if apply:
            require_expected(path, token, args.expect)
            settings.apply()
            plugin.apply()
        report(path, settings.changes + plugin.changes, token, apply, args.json)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        detail = "could not access the native Windows profile" if isinstance(error, subprocess.SubprocessError) else str(error)
        parser.exit(1, f"warning: {path}: {detail}\n")


if __name__ == "__main__":
    main()
