"""Manual Linux/NixOS pilot; not a package, service or CI check.

Use a new private /tmp directory containing two reviewed, verified upstream
source trees named by commit and an offline `go mod download` cache (modules/).
Run with Go, bubblewrap and fuse3 on PATH, as a non-root user:
  systemd-run --user --scope --collect -p MemoryMax=1G -p MemorySwapMax=0 \
    -p CPUQuota=100% -p TasksMax=96 python3 -I -B cache-trial.py \
    /tmp/... RELEASE_SHA CANDIDATE_SHA build
Then repeat with `measure` in place of `build`. Delete the private directory
when finished. No checkout, user configuration or system socket enters a run.
"""

import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time


class PressureStop(SystemExit):
    pass


def admit(reserve_mib=0):
    info = Path('/proc/meminfo').read_text()
    kib = int(re.search(r'^MemAvailable:\s+(\d+)', info, re.M)[1])
    pressure = Path('/proc/pressure/memory').read_text()
    avg = {line.split()[0]: float(line.split()[1].split('=')[1])
           for line in pressure.splitlines()}
    if kib < (16 * 1024 + reserve_mib) * 1024 or avg['some'] >= 1 or avg['full'] >= .25:
        raise PressureStop(f'Pressure stop: {kib} KiB available, PSI avg10 {avg}')


def await_capacity(deadline, reserve_mib):
    consecutive = 0
    while True:
        try:
            # Leave space for this workload on top of the continuous floor.
            admit(reserve_mib if consecutive == 3 else 0)
        except PressureStop:
            if not deadline:
                raise
            consecutive = 0
        else:
            if consecutive == 3:
                return
            consecutive += 1
        if deadline and time.time() + 10 >= deadline:
            raise SystemExit('Admission window closed')
        time.sleep(10)


def limits():
    group = Path('/proc/self/cgroup').read_text().strip().removeprefix('0::/')
    base = Path('/sys/fs/cgroup') / group
    if not group.endswith('.scope') or os.getuid() == 0:
        raise SystemExit('Run in an unprivileged transient resource scope')
    for key, limit in [('memory.max', 2**30), ('memory.swap.max', 0), ('pids.max', 96)]:
        if int((base / key).read_text()) > limit:
            raise SystemExit(f'Unsafe {key}')
    quota, period = map(int, (base / 'cpu.max').read_text().split())
    if quota > period:
        raise SystemExit('CPU quota exceeds one core')
    os.sched_setaffinity(0, {max(os.sched_getaffinity(0))})


def sandbox(args, seconds, pass_fds=()):
    # No inherited session variables, descriptors, working tree or shared /tmp.
    cmd = [shutil.which('bwrap'), '--unshare-all', '--unshare-user', '--uid', '0', '--gid', '0',
           '--new-session', '--die-with-parent', '--hostname', 'trial',
           '--cap-drop', 'ALL', '--clearenv', '--dev', '/dev', '--proc', '/proc',
           '--size', str(512 << 20), '--tmpfs', '/tmp', '--dir', '/tmp/home',
           '--setenv', 'HOME', '/tmp/home', '--setenv', 'PATH', '/bin',
           '--setenv', 'GOMAXPROCS', '1', '--setenv', 'GOMEMLIMIT', '512MiB']
    admit()
    deadline = time.monotonic() + seconds
    with subprocess.Popen(cmd + args, env={}, cwd='/', stdin=subprocess.DEVNULL,
                          pass_fds=pass_fds) as child:
        try:
            while True:
                admit()
                if time.monotonic() >= deadline:
                    raise SystemExit('Sandbox deadline exceeded')
                try:
                    rc = child.wait(timeout=.2)
                except subprocess.TimeoutExpired:
                    continue
                if rc:
                    raise SystemExit(f'Sandbox failed: {rc}')
                return
        finally:
            # This exact child owns the PID namespace. Never signal a daemon by name.
            if child.poll() is None:
                child.kill()
                child.wait(timeout=3)


def trusted_tool(path):
    resolved = Path(path).resolve(strict=True)
    if not resolved.is_relative_to('/nix/store'):
        raise SystemExit('Need immutable Nix tools')
    return resolved


def build(root, revisions):
    go = trusted_tool(shutil.which('go')).parents[1]
    output = root / 'build'
    # Reuse completed Go cache actions after a pressure stop, not the binaries.
    output.mkdir(mode=0o700, exist_ok=True)
    for revision in revisions:
        print('Building', revision, flush=True)
        sandbox(['--disable-userns', '--ro-bind', go, '/go', '--ro-bind', root / revision,
                 '/src', '--ro-bind', root / 'modules', '/modules', '--bind', output, '/out',
                 '--chdir', '/src', '--setenv', 'CGO_ENABLED', '0', '--setenv', 'GOENV', 'off',
                 '--setenv', 'GOPROXY', 'off', '--setenv', 'GOTOOLCHAIN', 'local',
                 '--setenv', 'GOCACHE', '/out/cache', '--setenv', 'GOMODCACHE', '/modules',
                 '--setenv', 'GOTMPDIR', '/out',
                 '/go/bin/go', 'build', '-p=1', '-mod=readonly', '-trimpath', '-buildvcs=false',
                 '-ldflags=-s -w', '-o', '/out/' + revision, '.'], 100)


def measure(root, revisions):
    python = trusted_tool(sys.executable)
    git = trusted_tool('/run/current-system/sw/bin/git')
    fuse = trusted_tool(shutil.which('fusermount3'))
    # Resolve libraries only for trusted runtime tools, never ldd the trial binaries.
    closure = {python.parents[1]}
    for exe in (python, git, fuse):
        libs = subprocess.check_output(['ldd', exe], text=True)
        for lib in re.findall(r'/nix/store/\S+', libs):
            # A SONAME link can point into a different split Nix output.
            for path in (Path(lib), trusted_tool(lib)):
                closure.add(Path(*path.parts[:4]))
    # CAP_SYS_ADMIN is private to the new user namespace, for fusermount3.
    args = ['--cap-add', 'CAP_SYS_ADMIN', '--dev-bind', '/dev/fuse', '/dev/fuse',
            '--symlink', '/proc/self/mounts', '/etc/mtab', '--ro-bind', git, '/bin/git',
            '--ro-bind', fuse, '/bin/fusermount3', '--chdir', '/tmp', '--setenv', 'GOGC', '50']
    for path in sorted(closure):
        args += ['--ro-bind', path, path]
    for revision in (*revisions, *reversed(revisions), *revisions):
        print('Measuring', revision, flush=True)
        with Path(__file__).with_name('cache-workload.py').open('rb') as payload:
            sandbox(args + ['--ro-bind-data', str(payload.fileno()), '/workload.py',
                            '--ro-bind', root / 'build' / revision, '/bin/ovnfs',
                            python, '-I', '-B', '/workload.py'], 30, (payload.fileno(),))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('workspace', type=Path)
    parser.add_argument('revisions', nargs=2)
    parser.add_argument('phase', choices=('build', 'measure'))
    parser.add_argument('--admit-before', type=int, help='Latest admission time (Unix seconds)')
    args = parser.parse_args()
    root = args.workspace.resolve(strict=True)
    if (root.parent != Path('/tmp') or root.stat().st_uid != os.getuid()
            or root.stat().st_mode & 0o077 or len(set(args.revisions)) != 2
            or not all(re.fullmatch('[a-f0-9]{40}', rev) for rev in args.revisions)):
        parser.error('Need private temporary workspace and two distinct full revisions')
    limits()
    for path in [root / 'build', root / 'modules', *(root / rev for rev in args.revisions),
                 *(root / 'build' / rev for rev in args.revisions)]:
        if path.is_symlink():
            parser.error('Sandbox inputs and outputs must not be symlinks')
    await_capacity(args.admit_before, 768 if args.phase == 'build' else 128)
    (build if args.phase == 'build' else measure)(root, args.revisions)


if __name__ == '__main__':
    main()
