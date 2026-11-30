import os
from pathlib import Path
import runpy
import signal
import subprocess
import sys
import tempfile


module = runpy.run_path(sys.argv[1])
with tempfile.TemporaryDirectory() as scratch:
    root = Path(scratch)
    nested = root / 'docker' / 'nested'
    nested.mkdir(parents=True)
    worker = subprocess.Popen([sys.executable, '-c', '''
import ctypes, os, signal
os.setsid()
if os.fork():
    os._exit(0)
assert ctypes.CDLL(None).prctl(15, b'Runner.Worker', 0, 0, 0) == 0
print(os.getpid(), flush=True)
signal.pause()
'''], stdout=subprocess.PIPE, text=True)
    pid = int(worker.stdout.readline())
    try:
        assert worker.wait(timeout=5) == 0
        proc = Path('/proc') / str(pid)
        assert module['cgroup_for_pid'](proc).is_absolute()
        for directory in (root, nested.parent):
            (directory / 'cgroup.procs').write_text('')
        (nested / 'cgroup.procs').write_text(f'{pid}\n')
        assert module['members_match'](root, b'Runner.Worker')
        assert not module['members_match'](root, b'RunnerXWorker')
        (nested / 'cgroup.procs').unlink()
        try:
            module['members_match'](root, b'Runner.Worker')
        except FileNotFoundError:
            pass
        else:
            raise AssertionError('missing cgroup inventory was treated as empty')
    finally:
        os.kill(pid, signal.SIGTERM)
print('PASS: host proc scan sees a reparented, session-detached worker in a descendant cgroup')
