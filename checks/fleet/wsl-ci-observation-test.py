"""Exercise the stock osquery projection against only synthetic table rows."""

import sqlite3
import sys
from pathlib import Path

sql = Path(sys.argv[1]).read_text()
db = sqlite3.connect(":memory:")
db.row_factory = sqlite3.Row
db.executescript("""
    CREATE TABLE uptime (total_seconds INTEGER);
    INSERT INTO uptime VALUES (600);
    CREATE TABLE interface_details (interface TEXT, ipackets INTEGER, opackets INTEGER);
    INSERT INTO interface_details VALUES ('other', 99, 99);
    CREATE TABLE file (directory TEXT, filename TEXT, mtime INTEGER, uid INTEGER,
                       type TEXT, size INTEGER, symlink INTEGER);
""")


def sample():
    row, = db.execute(sql)
    return row


blank = sample()
assert blank['registrar'] == 'unknown' and blank['received'] is None and blank['sent'] is None
db.execute("INSERT INTO interface_details VALUES ('fleet', 0, 3)")
now = blank['observed_utc']
directory = '/var/lib/myparcelle-ci-wsl/control/registrar-status'


def marker(name, age=0):
    db.execute("INSERT INTO file VALUES (?, ?, ?, 0, 'regular', 0, 0)", (directory, name, now - age))


marker('find-unreachable', 10)
fresh = sample()
assert fresh['registrar'] == 'find-unreachable' and fresh['last_call_utc'] == now - 10
assert fresh['received'] == 0 and fresh['sent'] == 3
marker('list-answered')
assert sample()['registrar'] == 'unknown'
for name, age in [('mint-failed', 301), ('find-unreachable', 700), ('drain-answered', -60),
                  ('delete-answered-extra', 0), ('other-answered', 0)]:
    db.execute("DELETE FROM file")
    marker(name, age)
    row = sample()
    assert row['registrar'] == 'unknown'
    assert row['last_call_utc'] == (now - age if age == 301 else None)
for invalid in ("uid = 1", "type = 'directory'", "symlink = 1", "size = 1"):
    db.execute("DELETE FROM file")
    marker('mint-failed')
    db.execute(f"UPDATE file SET {invalid}")
    assert sample()['registrar'] == 'unknown'
print('PASS: WSL CI observations distinguish absent, stale, ambiguous and fresh metadata')
