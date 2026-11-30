"""Look for a process name in the slot's real host cgroup, not runc's path."""

import os
from pathlib import Path
import sys


def cgroup_for_pid(proc):
    for line in (proc / 'cgroup').read_text().splitlines():
        if line.startswith('0::/'):
            return Path(line[3:])
    raise ValueError('PID has no unified cgroup')


def members_match(group, name):
    def unreadable(error):
        raise error

    for directory, _, _ in os.walk(group, onerror=unreadable):
        for pid in (Path(directory) / 'cgroup.procs').read_text().split():
            if not pid.isascii() or not pid.isdecimal() or pid == '0':
                raise ValueError('invalid or non-visible cgroup PID')
            try:
                comm = (Path('/proc') / pid / 'comm').read_bytes()
            except (FileNotFoundError, ProcessLookupError):
                # A PID from cgroup.procs may exit before we read its name.
                continue
            if comm == name + b'\n':
                return True
    return False


def runner_contains(pid, engine, name):
    anchor = Path('/proc') / pid
    # Pin the proc directory so PID reuse cannot substitute a different init.
    fd = os.open(anchor, os.O_PATH | os.O_DIRECTORY)
    try:
        pinned = Path('/proc/self/fd') / str(fd)
        group = cgroup_for_pid(pinned)
        if not engine.is_absolute() or engine == Path('/') or not group.is_relative_to(engine):
            raise ValueError('container init is outside the expected engine cgroup')
        directory = Path('/sys/fs/cgroup') / group.relative_to('/')
        inode = directory.stat().st_ino
        if pid not in (directory / 'cgroup.procs').read_text().split():
            raise ValueError('container init missing from its cgroup.procs')
        found = members_match(directory, name)
        if cgroup_for_pid(pinned) != group or directory.stat().st_ino != inode:
            raise ValueError('container init changed cgroup during inspection')
        return found
    finally:
        os.close(fd)


if __name__ == '__main__':
    pid, cgroup, process = sys.argv[1:]
    try:
        result = runner_contains(pid, Path(cgroup), os.fsencode(process))
    except (OSError, ValueError) as error:
        sys.exit(f'ci-burst: cannot inspect live worker cgroup: {error}')
    print('present' if result else 'absent')
