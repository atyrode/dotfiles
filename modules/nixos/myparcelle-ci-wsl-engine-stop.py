"""Verify WSL slot-engine teardown, including processes in delegated child cgroups."""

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
    members = []
    if populated == '1':
        def unreadable(error):
            raise error
        for directory, _, _ in os.walk(group, onerror=unreadable):
            for pid in (Path(directory) / 'cgroup.procs').read_text().split():
                members.append(f'{Path(directory).relative_to(group)}:{int(pid)}')
                if len(members) == 16:
                    break
            if len(members) == 16:
                break
    main, control = int(p['MainPID']), int(p['ControlPID'])
    print(f'{unit}: {p["ActiveState"]}/{p["SubState"]} result={p["Result"]} MainPID={main} ControlPID={control} '
          f'cgroup={path} populated={populated} members={",".join(members) or "none observed"}', file=sys.stderr)
    return ((p['ActiveState'], p['SubState']) in (('inactive', 'dead'), ('failed', 'failed'))
            and main == control == 0 and populated in ('absent', '0'))


if __name__ == '__main__':
    try:
        quiet = snapshot(sys.argv[1])
    except (OSError, KeyError, ValueError, subprocess.SubprocessError) as error:
        print(f'{sys.argv[1]}: teardown observation unavailable: {error}', file=sys.stderr)
        sys.exit(2)
    sys.exit(0 if quiet else 1)
