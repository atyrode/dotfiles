"""Observe the GitHub queue proxy and operate the restricted WSL toggle."""

import base64
from datetime import datetime
from email.utils import parsedate_to_datetime
import http.client
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

import yaml

REPOSITORY = "tyrode-dev/myParcelle"
REPO = f"repos/{REPOSITORY}/actions"
MAX_GAP = 300
IDLE_SECONDS = 20 * 60
COOLDOWN_SECONDS = 15 * 60
# Wake-on-pending: a queued job the PC can take, seen on two ticks in a row (2-4 min: ci-01 did not take it), turns the
# pool on. A start that did not bring the PC online is retried after this long, never sooner (a start takes minutes).
PENDING_SAMPLES = 2
ON_RETRY_SECONDS = 4 * 60
# Work the PC can take has waited this long with no PC runner online: an outage. Its first tick logs one `PC wait outage`
# line (operator-alerts counts them over seven days), and every tick of it keeps `pending.json` in the state directory,
# which operator-alerts turns into one direct message per outage.
ALERT_SECONDS = 5 * 60
OUTAGE_LINE = "PC wait outage"
STATUS = re.compile(r"WSL burst (on|off|draining): (\d+) active slots; operator hold=(yes|no); configured slots=(\d+)")
# Only protected refs wake the PC (the operator's decision, 9 December): a push to main, or a qualification dispatched on
# release-check/<sha>, or a pull request of this repository (never a fork's) whose own and main's workflow copies are eligible.
WAKE_EVENTS = {"push", "workflow_dispatch", "pull_request"}
ACTIVE_RUNS = {"queued", "in_progress"}
MAX_SLOTS = 3
# The PC runners' labels: a queued job asking only these can start there (`wsl-pool` is the PC's own).
SHARED_LABELS = {"self-hosted", "linux", "x64", "ci-shared", "ci-compare", "wsl-pool"}
# The full check's PC jobs live in one workflow, called at main; the PC's organisation runner group admits that workflow at
# refs/heads/main alone (myparcelle-ci-pc-pool.json). This exact call is the one reusable job a waking workflow may hold.
POOL_PATH = ".github/workflows/pc-pool.yml"
POOL_CALL = f"{REPOSITORY}/{POOL_PATH}@main"
# The PC's runners are listed in that group (its ID comes from the unit's environment, set from myparcelle-ci-pc-pool.json),
# read through the agents' App broker on dev-01 (github-agent-broker.nix): gh's configuration naming tyrode-dev's socket,
# and the placeholder token the broker replaces.
PC_RUNNER_GROUP_ID = os.environ.get("MYPARCELLE_PC_RUNNER_GROUP_ID", "")
PC_RUNNERS = f"/orgs/tyrode-dev/actions/runner-groups/{PC_RUNNER_GROUP_ID}/runners?per_page=100"
# The placeholder the broker replaces (github-agent-credential.bash): never a token.
BROKER_ENVIRONMENT = {"GH_CONFIG_DIR": "/etc/github-agent-broker/gh/tyrode-dev", "GH_TOKEN": "github-agent-broker"}
# The repository's own runners (ci-01's): no PC runner may remain among them.
REPOSITORY_RUNNERS = "runners?per_page=100"
ORIGINS = {
    "git@github.com:tyrode-dev/myParcelle.git",
    "https://github.com/tyrode-dev/myParcelle.git",
    "https://github.com/tyrode-dev/myParcelle",
}


RELEASE_MAX_AGE_SECONDS = 3 * 3600


def release_check_runs(listed):
    """Ids of the queued or in-progress full qualifications of check.yml on a release-check branch, and of those created within
    the last `RELEASE_MAX_AGE_SECONDS` (a run GitHub leaves queued or running for ever must not hold the PC on)."""
    every, recent = set(), set()
    for runs in listed:
        for run in runs["workflow_runs"]:
            # Only check.yml's full qualification (its run name), not another workflow or a targeted dispatch of check.yml
            # at the same release ref.
            if (
                run.get("event") != "workflow_dispatch"
                or not str(run.get("head_branch")).startswith("release-check/")
                or str(run.get("path", "")).partition("@")[0] != ".github/workflows/check.yml"
                or not str(run.get("name", "")).startswith("check full qualification")
            ):
                continue
            every.add(run["id"])
            try:
                created = datetime.fromisoformat(run["created_at"].replace("Z", "+00:00")).timestamp()
            except (KeyError, AttributeError, ValueError):
                continue
            if 0 <= time.time() - created < RELEASE_MAX_AGE_SECONDS:
                recent.add(run["id"])
    return every, recent


# The pool ON with fewer slots active than configured, on this many ticks in a row (12 min), is a stall, not slots
# re-registering between jobs (those last 3 to 5 ticks at most, 5 to 9 December): `on` starts the missing slots (the
# PC finishes an incomplete start and leaves running slots alone). 5 December: 0 of 3 slots for five hours after the PC
# woke, until the operator ran off and on by hand.
SHORT_SAMPLES = 6


def decide(previous, now, *, pool_on=False, held=False, slots=0, queued=False, pc_online=False,
           idle=False, reachable=True, observed=True, urgent=False, release_active=False, sticky=False, configured=0):
    """Return the next observation state and an optional fixed toggle command. `urgent`: the queued job belongs to a
    protected full check of a release, which is never noise: one sighting is enough, not two. `release_active`: such a
    check, younger than three hours, is queued or running, so the PC is never turned off under it. `sticky`: the
    operator turned the pool on, so it is never turned off for idleness."""
    last_flip, outage = previous.get("last_flip"), previous.get("github")
    if not 0 < now - previous.get("last", -MAX_GAP) <= MAX_GAP:
        previous = {}
    state = {"last": now, "pressure": 0, "idle_since": None, "waiting_since": None, "last_flip": last_flip, "short": 0}
    if not observed:
        # Nor was GitHub read: an outage stands until a read ends it.
        if outage:
            state["github"] = outage
        return state, None
    if queued and not pc_online and not held:
        since = previous.get("waiting_since")
        state["waiting_since"] = now if since is None else since
    retried = last_flip is None or now - last_flip >= ON_RETRY_SECONDS
    if queued and reachable and not held and (not pool_on or slots == 0):
        state["pressure"] = min(PENDING_SAMPLES, previous.get("pressure", 0) + 1)
        if retried and state["pressure"] >= (1 if urgent else PENDING_SAMPLES):
            return state, "on"
    if pool_on and reachable and not held and slots < configured:
        state["short"] = min(SHORT_SAMPLES, previous.get("short", 0) + 1)
        if retried and state["short"] >= SHORT_SAMPLES:
            return state, "on"
    cooled = last_flip is None or now - last_flip >= COOLDOWN_SECONDS
    if pool_on and idle:
        since = previous.get("idle_since")
        state["idle_since"] = now if since is None else since
        if cooled and not release_active and not sticky and now - state["idle_since"] >= IDLE_SECONDS:
            return state, "off"
    return state, None


# What the operator is told when the pool goes on or off, and why. dev-01 sees the PC only through `ci-burst status`:
# a stop it did not order is named by what it can tell apart (a hold, the PC unreachable), never guessed further.
# Who started the pool is the PC's record, not dev-01's: `idle-off` answers « kept, started by the operator » for a
# pool started with `on`, and only that answer makes `mode` manual here (which spares the next idle stops).
UNREACHABLE_SAMPLES = 2
KEPT = "WSL burst on: kept, started by the operator"
# The admin's PC CI section (tyrode-dev/website, admin/pages/pc-ci) writes every word the operator reads: dev-01 sends a
# cause from its fixed list (`CAUSES` there), the pool state that cause stands for, and slot counts.
ON_CAUSES = {"auto-start-release", "auto-start-main", "auto-start-confirmed", "console-start", "button-start",
             "slots-missing", "reachable-on"}


def event(cause, active=0, configured=0, run=None, epoch=None):
    """One notice: a cause, slot counts and, for an automatic start, the workflow run it starts for. `epoch`: the PC's
    boot ID and cut count read before the state it reports (kept here, never sent): the button offered for that state
    names it."""
    return {"cause": cause, "active": active, "configured": configured, "run": int(run) if run else None,
            "epoch": epoch}


def tell(news, item):
    """Owe the operator `item`. `told` counts every notice owed, saved with the witness that owes it: `deliver` sees a
    notice that was owed but never queued and no longer lets a button act on the state before it."""
    news.append(item)
    memory["told"] = memory.get("told", 0) + 1


EPOCH = re.compile(r"(?m)^WSL burst epoch: ([0-9a-f-]{36}\.[0-9]{1,12})$")


def epoch_of(output):
    found = EPOCH.search(output)
    return found[1] if found else None


def cause_state(cause):
    return "on" if cause in ON_CAUSES else "unreachable" if cause == "unreachable" else "off"


def witness(memory, *, reachable, status, held, active, configured):
    """The operator-visible change between the last observed pool and this status, and the memory to keep. `memory`
    holds `seen` (on or off), `mode` (auto, manual or None while on), `lost` (ticks in a row without WSL), and
    `starting`, `stopping` or `pressed` (the button's verb) while a command has no known outcome (its answer was
    lost): this tick tells how it ended, once. The first observation after this unit is installed is not announced."""
    seen, mode, lost = memory.get("seen"), memory.get("mode"), memory.get("lost", 0)
    pressed = memory.get("pressed")
    events = []
    if not reachable:
        lost += 1
        if seen == "on" and lost == UNREACHABLE_SAMPLES:
            events.append(event("unreachable", active, configured))
        return {**memory, "lost": lost}, events
    back = seen == "on" and lost >= UNREACHABLE_SAMPLES
    memory = {**memory, "lost": 0}
    if status == "draining":
        return memory, events
    state = "on" if status == "on" else "off"
    if state == "on" and seen != "on":
        if pressed == "on":
            # The PC records a button start as the operator's (`on`): manual.
            mode = "manual"
            events.append(event("button-start", active, configured))
        elif memory.get("starting"):
            mode = "auto"
            events.append(event("auto-start-confirmed", active, configured))
        else:
            mode = None
            if seen is not None:
                events.append(event("console-start", active, configured))
    elif state == "off" and memory.get("starting"):
        events.append(event("start-no-effect", active, configured))
    elif state == "on" and back:
        events.append(event("reachable-on", active, configured))
    elif state == "off" and seen == "on":
        if pressed == "off":
            events.append(event("button-stop", active, configured))
        elif memory.get("stopping"):
            events.append(event("idle-stop-confirmed", active, configured))
        else:
            events.append(event("stopped-held" if held else "stopped-outside", active, configured))
    elif state == "off" and back:
        events.append(event("reachable-off", active, configured))
    return {**memory, "seen": state, "mode": mode if state == "on" else None, "starting": False, "stopping": False,
            "pressed": None}, events


# A refused command, as a cause from this list only: the PC's own message never reaches Discord.
REFUSALS = (
    (re.compile(r"isolation verification|isolation verifier|receipt"), "attest"),
    (re.compile(r"operator hold"), "hold"),
    (re.compile(r"apply is in progress|interrupted drain"), "apply"),
    (re.compile(r"disk|headroom|reserve"), "disk"),
    (re.compile(r"minting token"), "token"),
)


def refusal(error):
    """Why the PC refused a command it answered. A command without an answer is not a refusal."""
    text = error.stderr if isinstance(error.stderr, str) else (error.stderr or b"").decode("utf-8", "replace")
    for pattern, reason in REFUSALS:
        if pattern.search(text):
            return reason
    return "other"


# The transports are parameters of `main`: only the unit's own run (`__main__`, with `PC_CI_EVENT_FILE` and
# `PC_CI_CLAIM_FILE` set by the unit) builds the signed ones. Without them, as in a test or a run by hand, notices are
# printed and never sent nor queued, and no request is claimed.
NOTIFY_KEEP = 20
KEY_ID = re.compile(r"[a-z0-9-]{1,32}")
ROW_ID = re.compile(r"[1-9][0-9]{0,17}")


def credential(path, route):
    """The section URL of `route`, key id and private key, checked before anything is signed with them."""
    values = {}
    for line in Path(path).read_text().splitlines():
        name, _, value = line.partition("=")
        values[name.strip()] = value.strip()
    url, key_id = values["TYRODE_NOTIFY_URL"], values["TYRODE_NOTIFY_KEY_ID"]
    if not re.fullmatch(rf"https://[a-z0-9.-]+/api/pc-ci/{route}", url) or not KEY_ID.fullmatch(key_id):
        raise ValueError("pc-ci credential: unexpected URL or key id")
    return url, key_id, values["TYRODE_NOTIFY_PRIVATE_KEY"]


def next_stamp(last_stamp):
    """Strictly increasing per key and route: a retry with the same second is a replay to the server."""
    return max(int(time.time()), last_stamp + 1)


def post(url, key_id, private, payload, stamp):
    """POST `payload` signed (socle.ingest/v1) at timestamp `stamp` and return the parsed answer. Raises on any
    failure."""
    from cryptography.hazmat.primitives.serialization import load_der_private_key
    import urllib.request
    body = json.dumps(payload, ensure_ascii=False).encode()
    signature = load_der_private_key(base64.b64decode(private), None).sign(
        f"socle.ingest/v1\n{url}\n{key_id}\n{stamp}\n".encode() + body)
    request = urllib.request.Request(url, data=body, method="POST", headers={
        "content-type": "application/json", "content-length": str(len(body)), "x-socle-key": key_id,
        "x-socle-timestamp": str(stamp), "x-socle-signature": base64.b64encode(signature).decode(),
    })
    with urllib.request.urlopen(request, timeout=15) as answer:
        return json.loads(answer.read())


def signed_sender(path):
    """The production event transport: `send(item, last_stamp)` reports one notice and returns the timestamp used and
    the generation the admin numbered that state with."""
    def send(item, last_stamp):
        stamp = next_stamp(last_stamp)
        answer = post(*credential(path, "event"), {
            "schema": 1, "change": item["id"], "state": cause_state(item["cause"]), "cause": item["cause"],
            "active": item["active"], "configured": item["configured"], "run": item["run"],
        }, stamp)
        generation = answer["generation"]
        if not isinstance(generation, str) or not ROW_ID.fullmatch(generation):
            raise ValueError("pc-ci: unexpected generation")
        return stamp, generation
    return send


def signed_claimer(path):
    """The production claim transport: `claim(route, payload, last_stamp)` posts to `claim` or `result` with the claim
    key and returns the timestamp used and the answer."""
    def claim(route, payload, last_stamp):
        url, key_id, private = credential(path, "claim")
        stamp = next_stamp(last_stamp)
        return stamp, post(url.removesuffix("claim") + route, key_id, private, payload, stamp)
    return claim


def signed_beater(path):
    """The production heartbeat transport: `beat(payload, stamp)` posts the tick's observation to `heartbeat` with the
    event key. The admin answers 200 with nothing this unit uses, and keeps the latest heartbeat only."""
    def beat(payload, stamp):
        url, key_id, private = credential(path, "event")
        post(url.removesuffix("event") + "heartbeat", key_id, private, payload, stamp)
    return beat


# What this tick read of the pool, for the heartbeat: `state` is on, off or draining with the status's counts and hold,
# `unreachable` when SSH could not connect, and stays `unknown` when the status could not be read or made no sense.
sighting = {}
POOL_STATES = {"on", "off", "draining"}


def heartbeat(directory, beat, armed):
    """Send the admin's live view of the pool (pages/pc-ci): this tick's sighting and whether the controller is armed
    (`armed` here and a claim transport: toggles may run and button requests are claimed). Never queued nor retried, a
    lost heartbeat is only one tick of staleness; never part of the notices, a decision or a request. Each attempt's
    timestamp is saved before it is sent, so a heartbeat whose answer was lost never makes the next one a replay. A
    failure is logged when it starts and when it ends, not every tick (the route is absent until the admin deploys)."""
    state = sighting.get("state", "unknown")
    counts = ((sighting["active"], sighting["configured"], sighting["held"]) if state in POOL_STATES
              else (None, None, None))
    payload = {"schema": 1, "armed": armed, "state": state,
               **dict(zip(("active", "configured", "held"), counts))}
    if beat is None:
        return
    path = directory / "heartbeat.json"

    def keep(record):
        temporary = path.with_suffix(".tmp")
        temporary.write_text(json.dumps(record))
        temporary.replace(path)

    try:
        try:
            record = json.loads(path.read_text())
            if not isinstance(record, dict) or type(record.get("stamp")) is not int:
                raise ValueError("heartbeat record")
        except FileNotFoundError:
            record = {"stamp": 0, "failed": None}
        except ValueError:
            # Only the last timestamp was lost: the wall clock has moved past it since the last tick.
            print("heartbeat: record unreadable, restarted", file=sys.stderr, flush=True)
            record = {"stamp": 0, "failed": None}
        record["stamp"] = next_stamp(record["stamp"])
        keep(record)
        try:
            beat(payload, record["stamp"])
            failed = None
        except (OSError, KeyError, ValueError, TypeError, ImportError, http.client.HTTPException) as error:
            # The type and an HTTP status only, as for notices.
            code = getattr(error, "code", None)
            failed = f"{type(error).__name__}{f' {code}' if isinstance(code, int) else ''}"
        if failed != record.get("failed"):
            print(f"heartbeat: not sent ({failed})" if failed else "heartbeat: sent again", file=sys.stderr,
                  flush=True)
            record["failed"] = failed
            keep(record)
    except OSError as error:
        print(f"heartbeat: record not saved, not sent ({type(error).__name__})", file=sys.stderr, flush=True)


def deliver(directory, new, send, told):
    """Queue `new` events in `notify.json` and send whatever is queued through `send` (None: print only), in order. A
    failed send keeps the newest NOTIFY_KEEP for the next tick. `generation` is the admin's number for the newest
    state it holds from here and `epoch` that state's; both are None while one was refused, or while a notice owed
    (`told`, every notice the saved witness owes) never reached the queue. Nothing here raises: a notification never
    changes a decision or the unit's result. True only when everything is sent and the queue saved: only then may a
    button request be judged against `generation`."""
    for item in new:
        print(f"event: {item['cause']} ({item['active']}/{item['configured']})", flush=True)
    if send is None:
        return False
    path = directory / "notify.json"
    try:
        try:
            queued = json.loads(path.read_text())
        except FileNotFoundError:
            queued = {"pending": [], "stamp": 0, "generation": None, "epoch": None, "told": 0}
        if queued.get("told", 0) + len(new) != told:
            # A notice owed by an earlier tick was lost before it was queued (or the queue was lost): the admin's
            # newest state is not the one this unit knows, and no button for it may act. The notices still queued
            # predate the lost one: sent now, they would name a state that is gone, so they are dropped, and only a
            # notice observed from here on names a state again.
            queued["generation"] = queued["epoch"] = None
            queued["pending"] = []
        queued["told"] = told
        queued["pending"] = (queued["pending"] + [{**item, "id": f"pc-ci-{time.time_ns()}-{n}"}
                                                  for n, item in enumerate(new)])[-NOTIFY_KEEP:]
        while queued["pending"]:
            item = queued["pending"][0]
            try:
                queued["stamp"], queued["generation"] = send(item, queued.get("stamp", 0))
                queued["epoch"] = item.get("epoch")
            except (OSError, KeyError, ValueError, TypeError, ImportError) as error:
                # The type and an HTTP status only: never the server's text, nor anything of the credential.
                code = getattr(error, "code", None)
                refused = isinstance(code, int) and 400 <= code < 500 and code not in (408, 409, 429)
                print(f"notify: {'refused, dropped' if refused else 'not sent, kept for the next tick'} "
                      f"({type(error).__name__}{f' {code}' if code else ''})", file=sys.stderr, flush=True)
                if not refused:
                    break
                # Refused as it stands (malformed, unknown key): sending it again cannot pass, and the admin's newest
                # state is no longer the one this unit knows.
                queued["generation"] = queued["epoch"] = None
            queued["pending"].pop(0)
        temporary = path.with_suffix(".tmp")
        temporary.write_text(json.dumps(queued, ensure_ascii=False))
        temporary.replace(path)
        return not queued["pending"]
    except (OSError, KeyError, ValueError, TypeError, AttributeError) as error:
        print(f"notify: queue unusable, these messages are lost ({type(error).__name__})", file=sys.stderr, flush=True)
        return False


def occupancy(document, slots):
    """The PC runners online, and whether every configured PC slot is online and idle."""
    runners = document["runners"]
    if document["total_count"] != len(runners):
        raise ValueError("runner inventory exceeds one page")
    pc = {}
    for runner in runners:
        if runner["status"] != "online" or not any(
            label["name"] == "ci-shared" for label in runner["labels"]
        ):
            continue
        match = re.fullmatch(r"wsl-merge-([1-4])-[\da-f-]+", runner["name"])
        if match:
            number = int(match[1])
            busy = runner["busy"]
            if number in pc or type(busy) is not bool:
                raise ValueError("ambiguous runner occupancy")
            pc[number] = busy
    return len(pc), slots > 0 and pc.keys() == set(range(1, slots + 1)) and not any(pc.values())


def capture(*args, deadline=25, env=None, stdin=None):
    result = subprocess.run(args, check=True, capture_output=True, text=True, timeout=deadline, env=env, input=stdin)
    return result.stdout.strip()


def exclusive_choice(route):
    """Whether `route` is exactly `${{ fromJSON((g1) && (g2) && '[A]' || '[B]') }}` (any number of parenthesised
    conditions) with both literal label lists holding a label the PC lacks. Such an expression yields A or B whatever
    the conditions are; any other template may yield something this cannot see."""
    head, tail = "${{ fromJSON(", ") }}"
    if not (route.startswith(head) and route.endswith(tail)):
        return False
    body, at, groups = route[len(head):-len(tail)], 0, 0
    while body.startswith("(", at):
        depth, quoted = 0, False
        for index in range(at, len(body)):
            char = body[index]
            if char == "'":
                quoted = not quoted
            elif not quoted:
                depth += (char == "(") - (char == ")")
                if depth == 0:
                    break
        else:
            return False
        at, groups = index + 1, groups + 1
        if not body.startswith(" && ", at):
            return False
        at += 4
    final = re.fullmatch(r"'(\[[^'\[\]]*\])' \|\| '(\[[^'\[\]]*\])'", body[at:])
    if not groups or not final:
        return False
    for array in final.groups():
        try:
            labels = json.loads(array)
        except ValueError:
            return False
        # The labels GitHub's fromJSON yields: decoded, plain strings, never an empty list.
        if not isinstance(labels, list) or not labels or not all(isinstance(label, str) for label in labels):
            return False
        if {label.lower() for label in labels} <= SHARED_LABELS:
            return False
    return True


def pool_safe(pool):
    """Whether main's pc-pool.yml, which the pinned call runs, is only called, and none of its jobs holds a write
    permission, a secret, an environment or a reusable job of its own."""
    if not isinstance(pool, dict) or not isinstance(pool.get("jobs"), dict):
        return False
    offered = pool.get("on")
    if offered != "workflow_call" and not (isinstance(offered, dict) and set(offered) == {"workflow_call"}):
        return False
    secrets = r'\bsecrets(?:\.|\s*\[)|"secrets"\s*:'
    if re.search(secrets, json.dumps([pool.get("env"), pool.get("defaults")])):
        return False
    for job in pool["jobs"].values():
        permissions = job.get("permissions", pool.get("permissions"))
        readonly = isinstance(permissions, dict) and set(permissions.values()) <= {"read", "none"}
        if not readonly or "uses" in job or "environment" in job or re.search(secrets, json.dumps(job)):
            return False
    return True


def eligible_events(document, pool=None):
    """The events under which a run of this workflow may wake the PC: it has a job the PC can take, and none of its jobs
    that may land on a shared runner holds a write permission, a secret or an environment. The one reusable job allowed
    is the pinned call of pc-pool.yml at main, when main's `pool` is safe (`pool_safe`); it counts as a PC job."""
    def labels(job):
        route = job.get("runs-on", "")
        if isinstance(route, str):
            return {route.lower()} | set(re.findall(r'"([a-z0-9-]+)"', route.lower()))
        if isinstance(route, list):
            return {str(label).lower() for label in route}
        return set()

    def on_pc(job):
        """Whether the job may be placed on the PC. It is assumed to, unless every label set it can resolve to holds a
        label the PC lacks: a plain list or string, or the one audited template form (see `exclusive_choice`). A runner
        group, a missing key, and every other template reach it. GitHub compares labels without case."""
        route = job.get("runs-on")
        if isinstance(route, list):
            return not all(isinstance(label, str) and "${{" not in label for label in route) or {
                label.lower() for label in route} <= SHARED_LABELS
        if not isinstance(route, str):
            return True
        if "${{" not in route:
            return route.lower() in SHARED_LABELS
        return not exclusive_choice(route)

    def privileged(job):
        # The effective permissions must be stated and read-only: an absent block inherits the repository default.
        permissions = job.get("permissions", document.get("permissions"))
        readonly = permissions == "read-all" or (
            isinstance(permissions, dict) and set(permissions.values()) <= {"read", "none"}
        )
        declarations = re.sub(r"\bsecrets\.GITHUB_TOKEN\b", "", json.dumps(job))
        return not readonly or "environment" in job or re.search(r'\bsecrets(?:\.|\s*\[)|"secrets"\s*:', declarations)

    jobs = list(document["jobs"].values())
    # Unknown scope fails closed: a reusable job's own routes and secrets are not read here (but the pinned pool's,
    # which `pool` holds), and a workflow-level `env` or `defaults` may hold a secret every job inherits.
    calls = [job for job in jobs if "uses" in job]
    if any(job["uses"] != POOL_CALL or "secrets" in job for job in calls) or (calls and not pool_safe(pool)) or re.search(
        r'\bsecrets(?:\.|\s*\[)|"secrets"\s*:', json.dumps([document.get("env"), document.get("defaults")])
    ):
        return set()
    shared = [job for job in jobs if "ci-shared" in labels(job)]
    pc_jobs = [job for job in jobs if "uses" not in job and on_pc(job)] + calls
    if any(privileged(job) for job in pc_jobs) or not (calls or any("ci-01-host" not in labels(job) for job in shared)):
        return set()
    offered = document["on"]
    return ({offered} if isinstance(offered, str) else set(offered)) & WAKE_EVENTS


def workflow_catalog(checkout):
    """{path: eligible events} of the workflows on origin/main today that may wake the PC (the revocation gate)."""
    def git(*args):
        return capture("git", "-C", str(checkout), *args)

    if git("config", "--get", "remote.origin.url") not in ORIGINS:
        raise ValueError("canonical myParcelle checkout has an unexpected origin")
    revision = git("rev-parse", "--verify", "refs/remotes/origin/main^{commit}")
    paths = git("ls-tree", "-r", "--name-only", revision, "--", ".github/workflows")
    catalog = {}
    listed = paths.splitlines()
    pool = None
    if POOL_PATH in listed:
        pool = yaml.load(git("show", "--no-textconv", f"{revision}:{POOL_PATH}"), Loader=yaml.BaseLoader)
    for path in listed:
        if not re.fullmatch(r"\.github/workflows/[a-zA-Z0-9_.-]+\.ya?ml", path):
            continue
        document = yaml.load(git("show", "--no-textconv", f"{revision}:{path}"), Loader=yaml.BaseLoader)
        events = eligible_events(document, pool)
        if events:
            catalog[path] = events
    if not catalog:
        raise ValueError("trusted origin/main has no eligible workflow routes")
    return catalog


def protected_ref(run):
    """A push to main, a dispatch on release-check/<its own commit>, or a pull request run (the caller has already required
    the repository's own head: never a fork's)."""
    sha, branch = run.get("head_sha"), run.get("head_branch")
    if not isinstance(sha, str) or not re.fullmatch(r"[0-9a-f]{40}", sha):
        return False
    return (run["event"] == "push" and branch == "main") or run["event"] == "pull_request" or (
        run["event"] == "workflow_dispatch" and branch == f"release-check/{sha}"
    )


def eligible_runs(document, catalog, trusted):
    """Active runs that may wake the PC: the repository's own (never a fork's), on a protected ref, of an eligible
    workflow and event today (`catalog`), whose commit `trusted(path, run)` proves is on protected main and whose
    own copy of the workflow is eligible for that event. A branch name proves nothing (release-check/* has no ruleset),
    and a run executes its own commit's workflow, scripts and local actions; anything unverifiable refuses the run."""
    runs = document["workflow_runs"]
    ids = []
    gate = []  # the operator's pull-request gate, read once per call and only when a pull request run is a candidate

    def open_for_pull_requests():
        if not gate:
            gate.append(pull_request_gate_open())
        return gate[0]

    for run in runs:
        path = run["path"].partition("@")[0]
        events = catalog.get(path, ())
        if (
            run["status"] in ACTIVE_RUNS
            and run["event"] in events
            and (run.get("head_repository") or {}).get("full_name") == REPOSITORY
            and protected_ref(run)
            and (run["event"] != "pull_request" or open_for_pull_requests())
            and trusted(path, run)
        ):
            ids.append(run["id"])
    if any(type(run_id) is not int or run_id <= 0 for run_id in ids):
        raise ValueError("invalid active workflow run ID")
    return sorted(set(ids))


def pull_request_gate_open():
    """The operator-owned rollout gate for pull-request work on the PC: the repository variable CI_PC_PR_WORK is exactly "1".
    Fail closed: an unset variable (404), a refusal, an outage or any other answer keeps pull requests from waking the PC."""
    try:
        document = api("actions/variables/CI_PC_PR_WORK", base=f"repos/{REPOSITORY}")
        return isinstance(document, dict) and document.get("value") == "1"
    except (GitHubUnavailable, subprocess.SubprocessError, ValueError, KeyError, TypeError) as error:
        print(f"PR wake gate closed: CI_PC_PR_WORK not readable ({error})", flush=True)
        return False


def trusted(path, run):
    """Whether the run's commit is on main (the one ruleset-protected branch; not required for a pull request's) and its
    own copy of `path` may wake the PC for its event, read from GitHub. Main's later edits to the file do not matter;
    main's current disallowance does (the catalog). A run that calls the pool is judged by the pool revision GitHub
    resolved for that exact attempt (its attempt record's `referenced_workflows`, a commit of main), never by main's copy
    today."""
    base = f"repos/{REPOSITORY}"
    sha, event = run["head_sha"], run["event"]

    def on_main(commit):
        # Comparing the commit with main: `ahead` (main has it, plus later commits) or `identical` puts it on main.
        return api(f"compare/{commit}...main?per_page=1", base=base).get("status") in {"ahead", "identical"}

    def workflow_at(file, ref):
        document = api(f"contents/{file}?ref={ref}", base=base)
        if not isinstance(document, dict) or document.get("type") != "file" or document.get("encoding") != "base64":
            raise ValueError(f"{file} at {ref} is not a readable file")
        return yaml.load(base64.b64decode(document["content"], validate=False).decode(), Loader=yaml.BaseLoader)

    # A pull request's commit is not on main (by definition): its own copy of the workflow must pass the same test, and
    # main's current copy must too (the catalog), so a branch cannot make a workflow eligible that main does not allow.
    if event != "pull_request" and not on_main(sha):
        return False
    try:
        workflow = workflow_at(path, sha)
        pool = None
        if any("uses" in job for job in workflow["jobs"].values()):
            attempt = run["run_attempt"]
            if type(attempt) is not int or attempt < 1:
                return False
            record = api(f"actions/runs/{run['id']}/attempts/{attempt}", base=base)
            # The record of that run, that attempt, at that commit. Exactly one callee, the pinned pool at main, at a
            # commit of main; the jobs run that revision of the pool.
            bound = (record.get("id"), record.get("run_attempt"), record.get("head_sha")) == (run["id"], attempt, sha)
            called = record.get("referenced_workflows") if bound else None
            if not isinstance(called, list) or len(called) != 1 or not isinstance(called[0], dict):
                return False
            revision = called[0].get("sha")
            if (called[0].get("path"), called[0].get("ref")) != (POOL_CALL, "refs/heads/main") or not (
                isinstance(revision, str) and re.fullmatch(r"[0-9a-f]{40}", revision) and on_main(revision)
            ):
                return False
            pool = workflow_at(POOL_PATH, revision)
        return event in eligible_events(workflow, pool)
    except (KeyError, TypeError, ValueError, AttributeError, yaml.YAMLError):
        return False


def has_queued_job(document):
    jobs = document["jobs"]
    if document["total_count"] != len(jobs):
        raise ValueError("job inventory exceeds one page")
    eligible = False
    for job in jobs:
        if job["status"] != "queued":
            continue
        if not isinstance(job["labels"], list) or not all(isinstance(label, str) for label in job["labels"]):
            raise ValueError("invalid queued job labels")
        labels = set(job["labels"])
        if "ci-shared" not in labels or not labels <= SHARED_LABELS:
            continue
        group, group_name = job["runner_group_id"], job["runner_group_name"]
        if group is None or group_name is None:
            # GitHub has not filled the group yet (seen 14 s after a run was created, 9 December 18:14): not seen this pass,
            # never eligible, and the raw values are logged so the next occurrence says what GitHub sent.
            print(f"queued job {job.get('name')!r}: runner group not filled by GitHub ({group!r}, {group_name!r}); not seen this pass", flush=True)
            continue
        if type(group) is not int or group < 0 or not isinstance(group_name, str):
            raise ValueError("invalid queued job runner group")
        # Queued, group-free jobs in the checked-in shared workflow have not been assigned a runner yet: GitHub reports
        # 0 and an empty name. A job held for another group (the default one included) can never reach the PC's.
        eligible |= group == int(PC_RUNNER_GROUP_ID) or (group == 0 and group_name == "")
    return eligible


# GitHub reads that fail on their own and pass on their own (the shared quota, throttling, a server error, the network)
# wait for the next tick instead of failing the unit: the quota ran out on 8 December 21:03 and every two-minute tick
# alerted until it refilled. Only an outage that outlasts this grace fails the unit.
GITHUB_GRACE = 30 * 60
# gh reports a failure without an HTTP response through Go's network errors or its own connection notice.
NETWORK = re.compile(
    r"error connecting to |dial tcp|i/o timeout|TLS handshake timeout|connection reset|connection refused"
    r"|no such host|network is unreachable|context deadline exceeded|Client\.Timeout|\bEOF\b|GOAWAY|stream error"
    r"|(?:read|write) tcp ",
    re.IGNORECASE,
)


class GitHubUnavailable(Exception):
    """A transient GitHub failure; `until` is the wall-clock time before which a new read fails the same way."""

    def __init__(self, reason, until=None):
        super().__init__(reason)
        self.until = until


class GitHubRefused(subprocess.SubprocessError):
    """GitHub answered, with an error that will not pass on its own: it is reachable, and the unit must fail."""


def unavailable(code, headers, message):
    """The failure an HTTP error answer stands for: transient for the quota, throttling and server errors, real otherwise
    (a revoked token, a lost permission, a moved endpoint). `message` is GitHub's, None when the body did not arrive."""
    now = time.time()
    retry, remaining, reset = (headers.get(name, "") for name in ("retry-after", "x-ratelimit-remaining", "x-ratelimit-reset"))
    deadlines = []
    if retry.isdigit():
        deadlines.append(now + int(retry))
    elif retry:
        try:
            deadlines.append(parsedate_to_datetime(retry).timestamp())
        except (TypeError, ValueError):
            pass
    if remaining == "0" and reset.isdigit():
        deadlines.append(int(reset))
    until = max(deadlines, default=None)
    # GitHub sends `Retry-After` only to throttle. The request that spends the last of the quota carries `remaining: 0`
    # too: GitHub's message, when it arrived, tells a limit from a permission refused on that request.
    limited = bool(retry) or ("rate limit" in message.lower() if message is not None else remaining == "0")
    if code == 429 or (code == 403 and limited):
        # GitHub asks for at least a minute after a secondary limit that names no time.
        return GitHubUnavailable(f"rate limited, HTTP {code}", until or now + 60)
    if code == 408 or code >= 500:
        return GitHubUnavailable(f"HTTP {code}", until)
    return GitHubRefused(f"GitHub answered HTTP {code}: {message or 'no readable body'}")


# ETag and document of each read, kept between ticks: an unchanged answer to a conditional read is a 304, which GitHub
# does not charge to the quota. `seen` holds this tick's reads and replaces `etags` on disk.
etags = {}
seen = {}


def api(path, base=REPO):
    """GitHub's answer to `base/path`, or to `path` itself when it starts with `/` (outside the repository: the
    organisation's PC runner group, read through the agents' App broker, whose token reads the organisation's runners;
    the operator's login cannot)."""
    cached = etags.get(path)
    condition = ("-H", f"If-None-Match: {cached[0]}") if cached else ()
    environment = {**os.environ, **BROKER_ENVIRONMENT} if path.startswith("/") else None
    try:
        # A body cut off in the middle of a character must reach the network check below, not fail to decode.
        result = subprocess.run(("gh", "api", "--include", *condition, path[1:] if path.startswith("/") else f"{base}/{path}"),
                                capture_output=True, text=True, errors="replace", timeout=25, env=environment)
    except subprocess.TimeoutExpired:
        raise GitHubUnavailable("no answer in 25 s") from None
    head, _, body = re.sub(r"\r\n", "\n", result.stdout).partition("\n\n")
    status, *lines = head.split("\n")
    answer = re.fullmatch(r"HTTP/[\d.]+ (\d{3})(?: .*)?", status)
    error = result.stderr.strip()
    # A connection lost before the answer, or in the middle of a successful one.
    if result.returncode and NETWORK.search(error) and (not answer or answer[1].startswith("2")):
        raise GitHubUnavailable(f"network: {error.splitlines()[-1]}")
    if not answer:
        raise subprocess.SubprocessError(f"gh api {path}: {error or f'gh exited {result.returncode} without an answer'}")
    code = int(answer[1])
    headers = {name.strip().lower(): value.strip() for name, _, value in (line.partition(":") for line in lines)}
    if code == 304 and cached:
        etag, document = cached
    elif 200 <= code < 300:
        if result.returncode:
            raise subprocess.SubprocessError(f"gh api {path}: HTTP {code} but gh exited {result.returncode}: {error}")
        etag, document = headers.get("etag"), json.loads(body)
    else:
        try:
            message = str(json.loads(body)["message"])
        except (KeyError, TypeError, ValueError):
            message = None
        raise unavailable(code, headers, message)
    if etag:
        seen[path] = [etag, document]
    return document


def outage_detail(reason, until):
    if until is None:
        return reason
    return f"{reason}; retry after {time.strftime('%H:%M:%SZ', time.gmtime(until))}"


# Queued and running runs passed one page (100) on 8 December, and the failed read reset the pressure count each time it
# reached two, so the pool never turned on. A listing ends at its first short page: GitHub's `total_count` for a status
# filter counts runs it does not list (9 December 11:53: queued 12 on page one, 13 on page two, 11 runs listed in all),
# and waiting for it failed every tick that reached two pressure samples, so the pool again never turned on.
MAX_PAGES = 10


def api_all(path, key):
    """Every page of a listing as one document, up to its first short page. Pages that disagree on `total_count` or
    repeat an item (the listing moved between reads) raise, and so does a listing still full after `MAX_PAGES`, so a
    shifted or cut listing never passes as complete."""
    size = int(re.search(r"[?&]per_page=(\d+)", path)[1])
    document = api(path)
    items = list(document[key])
    last = document[key]
    for page in range(2, MAX_PAGES + 1):
        if len(last) < size:
            break
        more = api(f"{path}&page={page}")
        if more["total_count"] != document["total_count"]:
            raise ValueError("run inventory changed between pages")
        last = more[key]
        items += last
    else:
        if len(last) == size:
            raise ValueError(f"run inventory exceeds {MAX_PAGES} pages")
    if len({item["id"] for item in items}) != len(items):
        raise ValueError("run inventory changed between pages")
    return {**document, key: items}


# A run GitHub left queued without publishing any job (five since 7 December 19:28) has no queued job to find: sampling
# only one run per tick kept landing on one, so pressure never met a queued shared job. Look at a few runs per tick.
SAMPLE_RUNS = 5


def ssh_command(verb, *, diagnostics=False):
    if verb not in {"auto-on", "idle-off", "status", "epoch", "button-on", "button-off"}:
        raise ValueError("unexpected WSL toggle verb")
    identity = Path.home() / ".ssh/atyrode-wsl-ci-toggle"
    options = ("-v",) if diagnostics and verb == "status" else ()
    return (
        "ssh", *options, "-F", "/dev/null", "-6", "-T", "-i", str(identity),
        "-o", "IdentitiesOnly=yes", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
        "-o", "GlobalKnownHostsFile=/dev/null", "-o", f"UserKnownHostsFile={identity}.known_hosts",
        "-o", "KexAlgorithms=curve25519-sha256", "-o", "ConnectTimeout=8",
        "wsl-ci-toggle@wsl.fleet", verb,
    )


def _status_unreachable(error):
    timed_out = isinstance(error, subprocess.TimeoutExpired)
    # TimeoutExpired carries bytes even with subprocess text mode.
    trace = (error.stderr or b"").decode("ascii", errors="replace") if timed_out else (error.stderr or "")
    # Inspect this same attempt: a separate probe can succeed while SSH hangs
    # in the handshake or session. Without phase evidence, fail the tick.
    if re.search(r"(?m)^debug1: Connection established\.\r?$", trace):
        return False
    if timed_out:
        return re.search(r"(?m)^debug1: Connecting to wsl\.fleet \[[^\]\r\n]+\] port 22\.\r?$", trace) is not None
    # OpenSSH uses 255 for authentication and host-key errors too. Match
    # only a final TCP connect diagnostic in the forced C locale.
    return error.returncode == 255 and re.search(
        r"(?m)^ssh: connect to host wsl\.fleet port 22: "
        r"(?:Connection timed out|Connection refused|No route to host|Network is unreachable"
        r"|Host is down|Network is down)\Z",
        trace.rstrip(),
    ) is not None


def _unreachable_reason(error):
    """What the unreachable verdict (`_status_unreachable`) saw, for the journal alone: a refusal means a host answered
    with sshd closed, anything else that the overlay carried nothing. Never part of a notice, an alert or a decision."""
    if isinstance(error, subprocess.TimeoutExpired):
        return "no answer within the deadline"
    final = (error.stderr or "").rstrip().rpartition(": ")[2]
    return final.lower()


def ssh(verb, *, deadline=25, stdin=None):
    return capture(*ssh_command(verb, diagnostics=True), deadline=deadline, env={**os.environ, "LC_ALL": "C"},
                   stdin=stdin)


# What the operator was last told about the pool (`witness`), in wall-clock terms: kept through a reboot and through
# every save of the tick's observations.
memory = {}
# `starting`/`stopping`/`pressed`: a command whose answer was lost, told by the next tick; `healing`: the operator was
# told of this shortage of slots already; `told`: every notice owed so far (`tell`).
MEMORY = ("seen", "mode", "lost", "refused", "starting", "stopping", "pressed", "healing", "told")


def save(path, boot, state):
    temporary = path.with_suffix(".tmp")
    temporary.write_text(json.dumps({**state, **memory, "boot": boot}))
    temporary.replace(path)


def toggle(action, news, *, urgent, sampled, active, configured, epoch):
    """Run `action` (decide's on or off) on the PC as this unit's own `auto-on` or `idle-off`, and record what the
    operator is told. A failure is re-raised for the unit; a lost answer leaves `starting` or `stopping` for `witness`."""
    try:
        output = ssh("auto-on" if action == "on" else "idle-off", deadline=900)
    except subprocess.CalledProcessError as error:
        if error.returncode == 255:
            # OpenSSH's own failure (the connection, not the PC): the outcome is unknown, like a timeout; the next
            # tick tells how it ended.
            raise
        # The PC answered: the command did not happen, and the next tick has nothing left to tell of it.
        memory.update(starting=False, stopping=False)
        if action == "on":
            reason = refusal(error)
            if memory.get("refused") != reason:
                memory["refused"] = reason
                tell(news, event(f"start-refused-{reason}", active, configured, epoch=epoch))
        raise
    print(output, flush=True)
    memory.update(starting=False, stopping=False)
    if action == "off" and output == KEPT:
        # The PC's record: the operator started it. No message, he knows; no more idle stops while it stays on.
        memory["mode"] = "manual"
    elif action == "off":
        # The stop's own cut moved the epoch; the PC prints the new one.
        tell(news, event("idle-stop", 0, configured, epoch=epoch_of(output)))
        memory.update(seen="off", mode=None)
    elif memory.get("seen") == "on":
        # One notice per shortage: the retries every 12 min while the slots stay missing say nothing new.
        if not memory.get("healing"):
            tell(news, event("slots-missing", active, configured, epoch=epoch))
        memory["healing"] = True
    else:
        tell(news, event("auto-start-release" if urgent else "auto-start-main", active, configured, run=sampled,
                         epoch=epoch))
        memory.update(seen="on", mode="auto", refused=None)


OPPOSITE = {"on": "off", "off": "on"}


def press(path, claim, news, eligible):
    """The operator's button (the admin's pages/pc-ci): report what is owed, then, when this tick's reports are all
    sent (`eligible`), claim one confirmed request and hand it to the PC only if the request's generation is still the
    newest state reported from here, the pool as observed right then is in the state the button was offered for, and
    it has not expired. The PC checks the epoch of that state, the pool state and the deadline again under its own
    transition lock, and its hold, attestation and cutoff decide as they do for its console. A command whose answer
    was lost is reported unknown and never run again."""
    book_path = path.with_name("button.json")
    try:
        book = json.loads(book_path.read_text())
    except FileNotFoundError:
        book = {"stamp": 0}

    def keep():
        temporary = book_path.with_suffix(".tmp")
        temporary.write_text(json.dumps(book))
        temporary.replace(book_path)

    def send(route, payload):
        book["stamp"], answer = claim(route, {"schema": 1, **payload}, book["stamp"])
        keep()
        return answer

    if "running" in book:
        # Claimed by a tick that ended before its outcome was recorded: it may have run, so it never runs again.
        book["result"] = {"id": book.pop("running"), "outcome": "unknown"}
        keep()
    if "result" in book:
        send("result", book["result"])
        del book["result"]
        keep()
    if not eligible:
        # The admin may not hold the newest state: a request now would be judged against an older one.
        return
    queued = json.loads(path.with_name("notify.json").read_text())
    request = send("claim", {})["request"]
    if request is None:
        return
    if not (isinstance(request, dict) and request.keys() == {"id", "want", "generation", "expiresAt"}
            and isinstance(request["id"], str) and ROW_ID.fullmatch(request["id"]) and request["want"] in OPPOSITE
            and isinstance(request["expiresAt"], str)):
        raise ValueError("pc-ci: unexpected request")
    want = request["want"]
    deadline = int(datetime.fromisoformat(request["expiresAt"].replace("Z", "+00:00")).timestamp())
    epoch = queued.get("epoch")
    outcome = judge(request, queued.get("generation"), epoch, deadline)
    if outcome is None:
        book["running"] = request["id"]
        keep()
        outcome = pressed(path, want, news, epoch, deadline)
        del book["running"]
    book["result"] = {"id": request["id"], "outcome": outcome}
    keep()
    print(f"button: request {request['id']} ({want}): {outcome}", flush=True)
    send("result", book["result"])
    del book["result"]
    keep()


def judge(request, generation, epoch, deadline):
    """None when `request` still holds right now; otherwise the outcome to report instead of running it."""
    if request["generation"] != generation or epoch is None:
        return "superseded"
    try:
        match = STATUS.fullmatch(ssh("status"))
    except (subprocess.TimeoutExpired, subprocess.CalledProcessError) as error:
        return "refused-unreachable" if _status_unreachable(error) else "refused-other"
    if not match:
        return "refused-other"
    if match[1] != OPPOSITE[request["want"]]:
        return "superseded"
    if time.time() >= deadline:
        return "expired"
    return None


def pressed(path, want, news, epoch, deadline):
    """Hand the PC its `button-on` or `button-off` (the operator's verb, recorded by the PC as his) with the epoch and
    deadline it must still match under its transition lock, and return the outcome. What the operator is told and the
    memory of the pool follow it; a lost answer leaves `pressed` for `witness`."""
    if not (path.parent / "armed").is_file():
        # Disarmed since the claim: nothing reaches the PC.
        return "superseded"
    try:
        output = ssh(f"button-{want}", deadline=900, stdin=f"{epoch} {deadline}\n")
        outcome = "done"
    except subprocess.CalledProcessError as error:
        if error.returncode != 255:
            stderr = error.stderr or ""
            if "button request is stale" in stderr:
                return "superseded"
            if "button request expired" in stderr:
                return "expired"
            return f"refused-{refusal(error)}"
        outcome = "unknown"
    except subprocess.TimeoutExpired:
        outcome = "unknown"
    state = json.loads(path.read_text())
    memory.clear()
    memory.update({key: state[key] for key in MEMORY if key in state})
    if outcome == "unknown":
        memory["pressed"] = want
    elif want == "on":
        started = re.search(r"WSL burst on: (\d) slots", output)
        slots = int(started[1]) if started else 0
        # A start makes no cut: the epoch stays the one the request named.
        tell(news, event("button-start", slots, slots, epoch=epoch))
        memory.update(seen="on", mode="manual", refused=None, pressed=None)
    else:
        tell(news, event("button-stop", epoch=epoch_of(output)))
        memory.update(seen="off", mode=None, pressed=None)
    # The autoscaler's own cooldown starts now: no automatic toggle right behind the operator's.
    save(path, state["boot"], {**state, "last_flip": time.monotonic()})
    return outcome


def main(send=None, claim=None, beat=None):
    path = Path(os.environ["STATE_DIRECTORY"]) / "decision.json"
    responses = path.with_name("responses.json")
    boot = Path("/proc/sys/kernel/random/boot_id").read_text().strip()
    now = time.monotonic()
    memory.clear()
    sighting.clear()
    news = []

    def armed():
        """Armed as the admin shows it: this unit may toggle, and claims the operator's button requests (`press`)."""
        return claim is not None and (path.parent / "armed").is_file()

    try:
        previous = json.loads(path.read_text())
        memory.update({key: previous[key] for key in MEMORY if key in previous})
        if previous.get("boot") != boot:
            # Monotonic times do not survive a reboot; a GitHub outage is in wall-clock time and does.
            kept = {"last_flip": now} if previous.get("last_flip") is not None else {}
            previous = {**kept, "github": previous["github"]} if previous.get("github") else kept
    except FileNotFoundError:
        previous = {}
    except (AttributeError, OSError, ValueError) as error:
        print(f"decision=wait; state unreadable: {error}", file=sys.stderr)
        save(path, boot, {"last_flip": now})
        heartbeat(path.parent, beat, armed())
        return 1
    try:
        result = observe(path, responses, boot, now, previous, news, button=claim is not None)
    finally:
        # Before this tick's notices: a change they report is newer than the pool the heartbeat saw.
        heartbeat(path.parent, beat, armed())
        eligible = deliver(path.parent, news, send, memory.get("told", 0))
    if armed():
        news = []
        try:
            press(path, claim, news, eligible)
        except (OSError, KeyError, ValueError, TypeError, ImportError, subprocess.SubprocessError) as error:
            # The type and an HTTP status only, as for notices.
            code = getattr(error, "code", None)
            print(f"button: not claimed ({type(error).__name__}{f' {code}' if isinstance(code, int) else ''})",
                  file=sys.stderr, flush=True)
        finally:
            deliver(path.parent, news, send, memory.get("told", 0))
    return result


def observe(path, responses, boot, now, previous, news, button=False):
    seen.clear()
    etags.clear()
    try:
        etags.update(json.loads(responses.read_text()))
    except (OSError, TypeError, ValueError):
        # Only a cache: without it every read is charged.
        pass
    sampled = previous.get("sampled_run", 0)
    try:
        epoch = None
        if button:
            # Read before the status it stands for: a transition in between leaves an older epoch, which can only make
            # a button stale, never let it act on a newer pool.
            try:
                epoch = epoch_of(ssh("epoch"))
            except subprocess.SubprocessError:
                pass
        try:
            status = ssh("status")
            reachable = True
            shown = status
        except (subprocess.TimeoutExpired, subprocess.CalledProcessError) as error:
            if not _status_unreachable(error):
                raise
            # Windows asleep or WSL stopped: nothing can start it from here, but queued work still counts toward the alert.
            status, reachable = "wsl unreachable", False
            shown = f"{status} ({_unreachable_reason(error)})"
            sighting["state"] = "unreachable"
        if reachable:
            match = STATUS.fullmatch(status)
            if not match:
                raise ValueError(f"WSL status is unavailable: {status!r}")
            pool_on, active, held, configured = match[1] == "on", int(match[2]), match[3] == "yes", int(match[4])
            if not 0 <= active <= MAX_SLOTS or not 0 <= configured <= MAX_SLOTS:
                raise ValueError("WSL pool exceeds the three-slot authorization")
            sighting.update(state=match[1], active=active, configured=configured, held=held)
        else:
            pool_on, active, held, configured = False, 0, False, 0
        kept, events = witness(memory, reachable=reachable, status=match[1] if reachable else None, held=held,
                               active=active, configured=configured)
        memory.clear()
        memory.update(kept)
        for item in events:
            tell(news, {**item, "epoch": epoch})
        if memory.get("seen") == "on":
            memory["refused"] = None
        if reachable and (not pool_on or active >= configured):
            # The shortage is over (or the pool is off): the next one is told again.
            memory.pop("healing", None)
        if not (path.parent / "armed").is_file():
            print(f"{shown}; decision=status-only (waiting for operator attestation)", flush=True)
            save(path, boot, decide(previous, now, observed=False)[0])
            return 0
        outage = previous.get("github")
        if outage and outage.get("until") is not None and time.time() < outage["until"]:
            # Polling before the announced reset would fail the same way and spend what the quota has left.
            raise GitHubUnavailable(outage["reason"], outage["until"])
        if not re.fullmatch(r"[1-9][0-9]*", PC_RUNNER_GROUP_ID) or PC_RUNNER_GROUP_ID == "1":
            raise ValueError("the PC runner group ID is not set")
        runners = api(PC_RUNNERS)
        # GitHub answered: a failure later in this tick is a new outage, not part of the old one.
        previous.pop("github", None)
        # A PC runner registered at the repository, outside the group, would take any of myParcelle's workflows: none
        # may survive the move to the group (the PC's token can no longer register one there).
        legacy = api(REPOSITORY_RUNNERS)
        if legacy["total_count"] != len(legacy["runners"]):
            raise ValueError("repository runner inventory exceeds one page")
        if any(runner["name"].startswith("wsl-") for runner in legacy["runners"]):
            raise ValueError("a PC runner is still registered at the repository, outside the runner wall: delete it")
        pc_online, idle = occupancy(runners, configured)
        idle = idle and active == configured
        queued = urgent = False
        catalog = workflow_catalog(Path.home() / "myParcelle")
        listed = [api_all("runs?status=queued&per_page=100", "workflow_runs"),
                  api_all("runs?status=in_progress&per_page=100", "workflow_runs")]
        candidates = sorted(set(sum((eligible_runs(runs, catalog, trusted) for runs in listed), [])))
        # An eligible release-check dispatch is a full check of a release (the ref is its own commit's, proven above).
        releases, recent = release_check_runs(listed)
        release_active = any(run in recent for run in candidates)
        # An idle, complete pool takes queued work by itself; otherwise look for a queued job only the PC can still take.
        if not idle:
            ordered = [run for run in candidates if run > sampled] + [run for run in candidates if run <= sampled]
            for run in ordered[:SAMPLE_RUNS]:
                sampled = run
                if has_queued_job(api(f"runs/{run}/jobs?filter=latest&per_page=100")):
                    queued, urgent = True, run in releases
                    break
        now = time.monotonic()
        state, action = decide(previous, now, pool_on=pool_on, held=held, slots=active, queued=queued,
                               pc_online=pc_online > 0, idle=idle, reachable=reachable, urgent=urgent, release_active=release_active,
                               sticky=memory.get("mode") == "manual", configured=configured)
        idle_for = 0 if state["idle_since"] is None else int(now - state["idle_since"])
        print(f"{shown}; pc-online={pc_online}; sampled-run={sampled or '-'}; queued-shared={queued}; "
              f"pressure-samples={state['pressure']}; idle-seconds={idle_for}; release-active={release_active}; decision={action or 'wait'}; "
              f"mode={memory.get('mode') or '-'}", flush=True)
        ongoing = previous.get("outage", False)
        if action:
            # A disconnected command may still finish on WSL. Commit the
            # cooldown before issuing it so an ambiguous result cannot flap.
            previous = {**state, "last_flip": now, "sampled_run": sampled, "outage": ongoing}
            # Saved with the cooldown: if the answer is lost, the next tick still tells whose change it was.
            memory["starting" if action == "on" else "stopping"] = True
            save(path, boot, previous)
            if not (path.parent / "armed").is_file():
                print("decision=status-only (disarmed before toggle)", flush=True)
                return 0
            toggle(action, news, urgent=urgent, sampled=sampled, active=active, configured=configured, epoch=epoch)
            # The wait for a PC runner goes on until one is online, whatever was started.
            state = {**decide(previous, time.monotonic(), observed=False)[0], "waiting_since": state["waiting_since"]}
        pending = path.with_name("pending.json")
        waiting = state["waiting_since"]
        if waiting is not None and time.monotonic() - waiting >= ALERT_SECONDS:
            if not ongoing:
                print(f"{OUTAGE_LINE}: work queued for {int(time.monotonic() - waiting) // 60} min and no PC runner "
                      f"online ({status})", flush=True)
            state["outage"] = True
            temporary = pending.with_suffix(".tmp")
            temporary.write_text(json.dumps({
                "cause": "start" if reachable else "unreachable", "status": status, "updated": time.time(),
            }))
            temporary.replace(pending)
        else:
            pending.unlink(missing_ok=True)
        save(path, boot, {**state, "sampled_run": sampled})
        try:
            temporary = responses.with_suffix(".tmp")
            temporary.write_text(json.dumps(seen))
            temporary.replace(responses)
        except OSError as error:
            # Only a cache: the decision above stands, and the next reads are charged in full.
            print(f"response cache not saved: {error}", file=sys.stderr)
    except GitHubUnavailable as error:
        # Keep the burst state as it was: the observations it holds age out through `MAX_GAP` if the outage lasts.
        wall = time.time()
        outage = {"since": (previous.get("github") or {}).get("since", wall), "until": error.until, "reason": str(error)}
        save(path, boot, {**previous, "github": outage})
        detail = outage_detail(outage["reason"], error.until)
        if wall - outage["since"] >= GITHUB_GRACE:
            print(f"decision=wait; github unavailable for {int(wall - outage['since']) // 60} min ({detail})",
                  file=sys.stderr)
            return 1
        print(f"decision=wait; github unavailable ({detail})", flush=True)
        return 0
    except (AttributeError, KeyError, OSError, TypeError, ValueError, subprocess.SubprocessError, yaml.YAMLError) as error:
        print(f"decision=wait; observation or toggle failed: {error}", file=sys.stderr)
        reset, _ = decide(previous, time.monotonic(), observed=False)
        if isinstance(error, GitHubRefused):
            # GitHub answered: an outage that follows starts its own grace.
            reset.pop("github", None)
        save(path, boot, {**reset, "sampled_run": sampled})
        return 1
    return 0


if __name__ == "__main__":
    if sys.argv[1:] == ["--status"]:
        # Operator alerts consume both streams, with their own timeout.
        os.execvp("ssh", ssh_command("status"))
    events, claims = os.environ.get("PC_CI_EVENT_FILE"), os.environ.get("PC_CI_CLAIM_FILE")
    sys.exit(main(send=signed_sender(events) if events else None, claim=signed_claimer(claims) if claims else None,
                  beat=signed_beater(events) if events else None))
