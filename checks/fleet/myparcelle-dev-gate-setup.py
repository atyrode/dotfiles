#!/usr/bin/env python3
"""The operator's settings command, driven through a terminal as he would, with
stand-ins for sudo, curl, ip and systemctl that record their arguments."""

import base64
import os
import pty
import re
import select
import subprocess
import sys
import time
from pathlib import Path

SETUP = "/etc/dev-gate/setup"
STUBS = {
    "sudo": '#!/bin/bash\necho "sudo $*" >> /argv.log; [ "$1" = -v ] && exit 0; exec "$@"\n',
    "ip": '#!/bin/bash\necho "2: ens3 inet ADDRESS/22"\n',
    "systemctl": '#!/bin/bash\necho "systemctl $*" >> /argv.log; [ -e /running ]\n',
    "curl": '#!/bin/bash\necho "curl $*" >> /argv.log; env >> /env.log; cat >/dev/null\ncase "$*" in *oauth2.googleapis*) [ -e /refusing ] && echo \'{"error":"invalid_client"}\' || echo \'{"error":"invalid_grant"}\';; *) [ -e /elsewhere ] && echo "302 https://accounts.google.com/signin/oauth/error?authError=MISMATCH" || echo "302 https://accounts.google.com/v3/signin/identifier";; esac\n',
}
# How Google names the error in the address of its error page.
MISMATCH = base64.urlsafe_b64encode(b"\n\x15redirect_uri_mismatch").decode()
stubs = Path("/tmp/setup-stubs")
stubs.mkdir()
for name, text in STUBS.items():
    (stubs / name).write_text(text.replace("#!/bin/bash", "#!/usr/bin/env bash").replace("ADDRESS", sys.argv[1]).replace("MISMATCH", MISMATCH))
    (stubs / name).chmod(0o755)
PATH = f"{stubs}:{os.environ['PATH']}"


def run(arguments, answers, env=None):
    pid, terminal = pty.fork()
    if pid == 0:
        os.execvpe("bash", ["bash", SETUP, *arguments], {"PATH": PATH, "TERM": "xterm", "HOME": "/root", **(env or {})})
    out, left = b"", list(answers)
    while select.select([terminal], [], [], 20)[0]:
        try:
            data = os.read(terminal, 4096)
        except OSError:
            break
        out += data
        if left and out.endswith(b": "):
            time.sleep(0.05)
            os.write(terminal, (left.pop(0) + "\n").encode())
    return os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]), out.decode()


def sh(command):
    return subprocess.run(command, shell=True, capture_output=True, text=True).stdout


def ck(name, passed, detail=""):
    assert passed, f"{name}: {detail}"
    print("ok   " + name)


ID = "1003412414171-abcdef.apps.googleusercontent.com"
P = "GOC" + "SPX-" + "Zz9_" * 7
c, o = run(["setup"], ["bad", ID, "nope", P, "Ana@Example.test", "notmail", "ana@example.test", "bo@example.test", ""])
ck("setup", c == 0, o)
ck("test users are mentioned", "test users" in o)
ck("no secret shown", P not in o)
ls = sh("cd /var/lib/dev-gate; stat -c '%n %U:%G %a' . *")
ck("ownership", ls == ". root:root 711\nclient.env root:root 600\npeople root:dev-gate 640\n", ls)
ck("people", sh("cat /var/lib/dev-gate/people") == "ana@example.test\nbo@example.test\n")
env = sh("cat /var/lib/dev-gate/client.env")
ck("env", len(env.split("\n")) == 4 and P in env and ID in env, env)
log = sh("cat /argv.log")
cookie = re.search(r"COOKIE_\w+=(.*)", env)[1]
ck("cookie 43", len(cookie) == 43)
ck("no value in arguments", not any(v in log for v in (P, cookie, ID, "example.test")), log)
c, o = run([], ["", ""])
ck(
    "repeat keeps all",
    c == 0 and sh("cat /var/lib/dev-gate/client.env") == env and "kept" in o,
    o,
)
c, o = run(["add"], ["Cy@example.test"])
ck("add", c == 0 and "cy@example.test" in sh("cat /var/lib/dev-gate/people"), o)
c, o = run(["add"], ["cy@example.test"])
ck("add twice refused", c == 1, o)
c, o = run(["remove"], ["ana@example.test"])
ck("remove", c == 0 and sh("cat /var/lib/dev-gate/people") == "bo@example.test\ncy@example.test\n", o)
c, o = run(["remove"], ["zed@example.test"])
ck("remove unknown", c == 1, o)
run(["remove"], ["cy@example.test"])
c, o = run(["remove"], ["bo@example.test"])
ck("last kept", c == 1 and "last" in o, o)
keep = sh("cat /var/lib/dev-gate/client.env")
open("/refusing", "w")
c, o = run([], ["", "GOC" + "SPX-" + "Bad0_" * 7])
ck("settings Google refuses replace nothing", c == 1 and "nothing was changed" in o and sh("cat /var/lib/dev-gate/client.env") == keep, o)
os.remove("/refusing")
open("/elsewhere", "w")
c, o = run([], ["321535103600-abcother.apps.googleusercontent.com", ""])
ck("a client without the return address is not stored", c == 1 and "Tyrode auth" in o and sh("cat /var/lib/dev-gate/client.env") == keep, o)
os.remove("/elsewhere")
c, o = run([], ["321535103600-gqtl67emx.apps.googleusercontent.com"])
ck("dev's own client is refused", c == 1 and "dev's own sign-in" in o and sh("cat /var/lib/dev-gate/client.env") == keep, o)
c, o = run([], ["", ""], {"SHELLOPTS": "allexport"})
ck("nothing exported to other programs", c == 0 and P not in sh("cat /env.log") and cookie not in sh("cat /env.log"), o)
c, o = run([], [], {"CLAUDECODE": "1"})
ck("agent refused", c == 1 and "agent" in o, o)
c, o = run(["add", "x@example.test"], [])
ck("address argument refused", c == 1, o)
r = subprocess.run(["bash", SETUP], stdin=subprocess.DEVNULL, capture_output=True, text=True, env={"PATH": PATH})
ck("no terminal refused", r.returncode == 1 and "terminal" in r.stderr, r.stderr)
c, o = run(["status"], [])
print(o)
ck("leftovers", sh("ls -A /var/lib/dev-gate").split() == ["client.env", "people"], sh("ls -A /var/lib/dev-gate"))
