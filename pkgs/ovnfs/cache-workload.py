"""Private payload for cache-trial.py. Never run directly on a host."""

import json
import os
from pathlib import Path
import subprocess
import time


SRC = Path('/tmp/repo')
STATE = Path('/tmp/state')
MOUNT = Path('/tmp/home/views')
CACHE = Path('node_modules')
CLI = ['/bin/ovnfs', '--state', str(STATE), '--mount', str(MOUNT)]


def git(root, *args):
    return subprocess.check_output(['/bin/git', *args], cwd=root, timeout=3).strip()


def seed():
    SRC.mkdir()
    git(SRC, 'init', '-q', '--template=', '-b', 'main')
    (SRC / '.gitignore').write_text('node_modules/\n')
    commits = []
    for i in range(4):
        # Keep commit identities identical between versions and repetitions.
        os.environ['GIT_AUTHOR_DATE'] = os.environ['GIT_COMMITTER_DATE'] = f'@170000000{i} +0000'
        (SRC / 'revision').write_text(str(i))
        git(SRC, 'add', '.gitignore', 'revision')
        git(SRC, '-c', 'user.name=Trial', '-c', 'user.email=trial@example.invalid',
            'commit', '-qm', f'base {i}')
        commits.append(git(SRC, 'rev-parse', 'HEAD').decode())
    files = {}
    for package in range(96):
        folder = CACHE / f'pkg-{package}' / 'dist'
        (SRC / folder).mkdir(parents=True)
        for part in range(32):
            name = folder / f'{part}.js'
            data = f'// {package}:{part}\n'.encode().ljust(4096, b' ')
            (SRC / name).write_bytes(data)
            files[name] = data
    alias = CACHE / 'alias.js'
    target = CACHE / 'pkg-0/dist/0.js'
    os.link(SRC / target, SRC / alias)
    files[alias] = files[target]
    return commits, files


def verify(root, revision, expected):
    assert (root / 'revision').read_text() == str(revision), root
    assert {path.relative_to(root) for path in (root / CACHE).rglob('*')
            if not path.is_dir()} == expected.keys(), root
    for name, data in expected.items():
        assert (root / name).read_bytes() == data, (root, name)


def elapsed(start):
    return round((time.monotonic() - start) * 1000, 2)


def until(proc, ready):
    deadline = time.monotonic() + 4
    while not ready():
        if time.monotonic() >= deadline:
            raise TimeoutError('No socket or completed cache walk')
        try:
            proc.wait(timeout=.005)
        except subprocess.TimeoutExpired:
            continue
        raise RuntimeError(f'Daemon exited: {proc.returncode}')


def client(proc, *args):
    assert proc.poll() is None
    result = subprocess.check_output([*CLI, '--json', *args], cwd=SRC, timeout=5)
    return json.loads(result) if result else None


def status(proc, count):
    info = client(proc, 'status')
    assert (info['pid'], info['state'], info['mount'], info['proto'], info['checkouts']) == (
        proc.pid, str(STATE), str(MOUNT), 'fuse', count), info
    assert os.path.ismount(MOUNT)
    return info


def open_view(proc, index, commit, bases):
    name = f'view-{index}'
    start = time.monotonic()
    view = client(proc, 'new', '--name', name, '--rev', commit)['checkout']
    opened = elapsed(start)
    assert view['name'] == name and view['path'] == str(MOUNT / name) and view['git']
    assert view['source'] == str(SRC) and view['base'] not in bases
    bases.add(view['base'])
    caches = STATE / 'bases' / view['base'] / 'caches'
    # The release atomically renames held; ledger builds publish walked instead.
    until(proc, lambda: any(caches.glob('*/held')) or any(caches.glob('*/walked')))
    walked = elapsed(start)
    assert git(MOUNT / name, 'rev-parse', 'HEAD').decode() == commit
    return {'open_ms': opened, 'walk_ready_ms': walked}


def sample(proc):
    # Linux process-wide counters, not CLI CPU or aggregate sandbox memory.
    root = Path('/proc') / str(proc.pid)
    stats = (root / 'stat').read_text().split()
    rss = {line.split(':')[0]: int(line.split()[1]) for line in
           (root / 'status').read_text().splitlines() if line.startswith(('VmRSS:', 'VmHWM:'))}
    return {'rss_kib': rss['VmRSS'], 'peak_kib': rss['VmHWM'],
            'cpu_ms': round(sum(map(int, stats[13:15])) * 1000 / os.sysconf('SC_CLK_TCK'))}


def run_phase(reopening, exercise):
    metrics = {}
    log = Path('/tmp/daemon.log')
    with log.open('wb') as out:
        start = time.monotonic()
        proc = subprocess.Popen([*CLI, 'serve', '--proto', 'fuse', '--no-git-remotes'],
                                cwd=SRC, stdout=out, stderr=out,
                                env={**os.environ, 'GODEBUG': 'gctrace=1'})
        try:
            until(proc, (STATE / 'admin.sock').is_socket)
            status(proc, 4 if reopening else 0)
            metrics['ready_ms'] = elapsed(start)
            metrics['ready'] = sample(proc)
            exercise(proc, metrics)
        finally:
            if proc.poll() is None:
                proc.terminate()
            code = proc.wait(timeout=4)
            lines = log.read_text().splitlines()
            if code:
                print('\n'.join(line for line in lines if not line.startswith('gc '))[-1000:])
                raise RuntimeError(f'Daemon failed: {code}')
            assert not os.path.ismount(MOUNT)
            metrics['gc_cycles'] = sum(line.startswith('gc ') for line in lines)
    return metrics


def main():
    if (not __debug__ or Path(__file__) != Path('/workload.py') or os.getuid() != 0
            or Path.cwd() != Path('/tmp') or os.environ.get('HOME') != '/tmp/home'
            or Path('/run').exists() or Path('/home').exists() or Path('/sys').exists()
            or Path('/proc/self/uid_map').read_text().split()[-1] != '1'):
        raise SystemExit('Not inside the trial namespace')
    commits, original = seed()
    first, second, third, fresh = [MOUNT / f'view-{i}' for i in range(4)]
    private = CACHE / 'pkg-1/dist/1.js'
    changed = CACHE / 'pkg-2/dist/2.js'
    removed = CACHE / 'pkg-3/dist/3.js'
    added = CACHE / 'new.js'
    linked = CACHE / 'pkg-0/dist/0.js'
    current = {**original, changed: b'x' * 4096, added: b'new'}
    del current[removed]
    old = {k: v for k, v in original.items() if k not in (changed, removed)}
    dirty = {**old, private: b'private'}

    def opening(proc, metrics):
        bases = set()
        opens = metrics['views'] = []
        for i in range(3):
            opens.append(open_view(proc, i, commits[i], bases))
        metrics['three_bases'] = sample(proc)
        for i, root in enumerate((first, second, third)):
            verify(root, i, original)
        (first / private).write_bytes(b'private')
        assert (second / private).read_bytes() == (SRC / private).read_bytes() == original[private]
        # Link-count churn changes ctime only. A byte rewrite with identical
        # size and restored mtime, in contrast, must vanish from older views.
        os.link(SRC / linked, SRC / 'extra-link')
        assert (SRC / linked).stat().st_nlink == 3
        (SRC / 'extra-link').unlink()
        stamp = (SRC / changed).stat()
        (SRC / changed).write_bytes(current[changed])
        os.utime(SRC / changed, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
        (SRC / removed).unlink()
        (SRC / added).write_bytes(current[added])
        opens.append(open_view(proc, 3, commits[3], bases))
        verify(fresh, 3, current)
        verify(SRC, 3, current)
        for root in (first, second, third):
            assert (root / linked).read_bytes() == original[linked]
            assert not (root / added).exists()
            # A kernel-cached old descriptor may outlive the name. Never
            # accept new bytes, and demand exact absence on the cold remount.
            for name in (changed, removed):
                try:
                    assert (root / name).read_bytes() == original[name]
                except FileNotFoundError:
                    pass
        info = status(proc, 4)
        assert info['bases'] == 4
        metrics['heap_live'] = info['heap_live']
        time.sleep(.5)
        metrics['idle'] = sample(proc)

    def reopened(proc, metrics):
        start = time.monotonic()
        for i, (root, expected) in enumerate(zip((first, second, third, fresh),
                                                   (dirty, old, old, current), strict=True)):
            verify(root, i, expected)
        metrics['read_ms'] = elapsed(start)
        time.sleep(.5)
        metrics['idle'] = sample(proc)
        for i in range(4):
            client(proc, 'rm', f'view-{i}')
        status(proc, 0)
        verify(SRC, 3, current)

    result = {'initial': run_phase(False, opening), 'reopen': run_phase(True, reopened)}
    print(json.dumps(result), flush=True)


if __name__ == '__main__':
    main()
