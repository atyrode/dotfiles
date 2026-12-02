"""Verify WSL slot-engine teardown, including processes in delegated child cgroups."""

import json
import os
from pathlib import Path
import subprocess
import sys


CGROUP = Path('/sys/fs/cgroup')
PROPERTIES = 'Id,LoadState,ActiveState,SubState,Result,MainPID,ControlPID,ControlGroup,Slice'


def expected_group(unit, slice_name):
    # The system manager places an instance in its assigned slice, even when
    # ControlGroup has already been cleared. Slice dashes encode its parents;
    # literal hyphens in an instance slice are escaped by systemd.
    if not slice_name.endswith('.slice') or '/' in slice_name or '/' in unit:
        raise ValueError('invalid slice or service name')
    parts = slice_name.removesuffix('.slice').split('-')
    parents = [] if slice_name == '-.slice' else ['-'.join(parts[:n]) + '.slice' for n in range(1, len(parts) + 1)]
    return CGROUP.joinpath(*parents, unit)


def member_sample(group):
    # Diagnostic only. The recursive kernel population flag has already ruled
    # out a successful stop. Limit work even for a wide, mostly empty subtree.
    pending = [group]
    samples = []
    entries_left = 512
    try:
        for _ in range(16):
            if not pending:
                break
            directory = pending.pop()
            name = json.dumps(str(directory.relative_to(group))[:128], ensure_ascii=True)
            with (directory / 'cgroup.procs').open() as pids:
                for pid in pids:
                    samples.append(f'{name}:{int(pid)}')
                    if len(samples) == 16:
                        return ','.join(samples + ['truncated'])
            with os.scandir(directory) as entries:
                for entry in entries:
                    if not entries_left:
                        return ','.join(samples + ['truncated'])
                    entries_left -= 1
                    if entry.is_dir(follow_symlinks=False):
                        pending.append(Path(entry.path))
    except (OSError, ValueError):
        samples.append('sample unavailable')
    if pending:
        samples.append('truncated')
    return ','.join(samples) or 'none observed'


def snapshot(unit):
    output = subprocess.run(['systemctl', 'show', '--all', '-p', PROPERTIES, '--', unit],
                            capture_output=True, check=True, text=True, timeout=5).stdout
    p = dict(line.split('=', 1) for line in output.splitlines())
    if p['Id'] != unit or p['LoadState'] != 'loaded':
        raise ValueError('engine unit not loaded')
    # An unmounted or unreadable hierarchy is not evidence that the unit disappeared.
    (CGROUP / 'cgroup.controllers').read_text()
    group = expected_group(unit, p['Slice'])
    path = '/' + str(group.relative_to(CGROUP))
    if p['ControlGroup'] and p['ControlGroup'] != path:
        raise ValueError(f'unexpected engine cgroup: {p["ControlGroup"]}, expected {path}')
    try:
        group.stat()
    except FileNotFoundError:
        populated = 'absent'
    else:
        events = dict(line.split() for line in (group / 'cgroup.events').read_text().splitlines())
        populated = events['populated']  # Recursive on cgroup v2; 0 includes every descendant.
        if populated not in ('0', '1'):
            raise ValueError('invalid cgroup population')
    members = member_sample(group) if populated == '1' else 'none'
    main, control = int(p['MainPID']), int(p['ControlPID'])
    print(f'{unit}: {p["ActiveState"]}/{p["SubState"]} result={p["Result"]} MainPID={main} ControlPID={control} '
          f'cgroup={path} populated={populated} members={members}', file=sys.stderr)
    return ((p['ActiveState'], p['SubState']) in (('inactive', 'dead'), ('failed', 'failed'))
            and main == control == 0 and populated in ('absent', '0'))


if __name__ == '__main__':
    try:
        quiet = snapshot(sys.argv[1])
    except (OSError, KeyError, ValueError, subprocess.SubprocessError) as error:
        print(f'{sys.argv[1]}: teardown observation unavailable: {error}', file=sys.stderr)
        sys.exit(2)
    sys.exit(0 if quiet else 1)
