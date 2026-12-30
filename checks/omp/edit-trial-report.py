"""Numbers for the trial of Sonnet's edit format (#1318), read from this machine's OMP data.

Run by hand after `omp stats --summary`; no check uses it:

    python3 checks/omp/edit-trial-report.py
    python3 checks/omp/edit-trial-report.py --draw 6 --since 2026-12-30 --out DIR

It prints counts only. --draw writes whole edit requests and results to DIR, to be read by hand. They are private:
keep DIR outside the repository.
"""

import argparse
import collections
import json
import os
import random
import re
import sqlite3
import statistics
from datetime import datetime, timezone

DAY = 86_400_000
START = int(datetime(2026, 12, 29, 3, 57, tzinfo=timezone.utc).timestamp() * 1000)  # first apply of the setting
ARMS = ("hashline", "sloppy")
SESSIONS = os.path.expanduser("~/.omp/agent/sessions")
CHANGE = {
    "hashline": re.compile(r"^(?:PUT|CUT|REM|MV)\b", re.M),
    "sloppy": re.compile(r"^@@:(?:rep|repn|before|after)\b", re.M),
}


def load():
    """The calls of Sonnet subagents, three days on each side of the start, by arm and session."""
    db = sqlite3.connect("file:" + os.path.expanduser("~/.omp/stats.db") + "?mode=ro", uri=True)
    rows = db.execute(
        """SELECT s.started_at>=:t, t.session_file, t.tool_name, t.is_error, t.timestamp, t.tool_call_id
           FROM tool_calls t JOIN session_rollup s ON s.session_file=t.session_file
           WHERE t.agent_type='subagent' AND t.model='claude-sonnet-5-6' AND t.tool_name IN ('edit','bash')
             AND t.timestamp>=:t-3*:d AND t.timestamp<:t+3*:d
             AND s.started_at>=:t-3*:d AND (s.started_at>=:t)=(t.timestamp>=:t)
           ORDER BY t.session_file, t.timestamp, t.id""",
        {"t": START, "d": DAY},
    ).fetchall()
    db.close()
    calls = collections.defaultdict(list)
    for sloppy, session, name, error, at, call in rows:
        calls[ARMS[sloppy], session].append((name, bool(error), at, call))
    return calls


def ratio(part, whole, scale=100):
    return round(scale * part / whole, 1) if whole else None


def summary(calls):
    print("arm | agents | edits | failed % | good edits per 100 bash")
    for arm in ARMS:
        sessions = [c for (a, _), c in calls.items() if a == arm]
        edits = [error for c in sessions for name, error, _, _ in c if name == "edit"]
        bash = sum(name == "bash" for c in sessions for name, *_ in c)
        print(arm, len(sessions), len(edits), ratio(sum(edits), len(edits)), ratio(len(edits) - sum(edits), bash), sep=" | ")


def equal_exposure(calls):
    print("\nfirst N bash calls of every agent with at least N | arm | agents | edits | failed % | good per 100 bash")
    for limit in (20, 40, 60, 100):
        for arm in ARMS:
            agents = edits = failed = 0
            for (a, _), session in calls.items():
                if a != arm or sum(name == "bash" for name, *_ in session) < limit:
                    continue
                agents += 1
                bash = 0
                for name, error, _, _ in session:
                    if name == "bash":
                        bash += 1
                        if bash > limit:
                            break
                    else:
                        edits += 1
                        failed += error
            print(limit, arm, agents, edits, ratio(failed, edits), ratio(edits - failed, agents * limit), sep=" | ")


def entries(session):
    path = session if os.path.isabs(session) else os.path.join(SESSIONS, session)
    if os.path.exists(path):
        with open(path, errors="ignore") as lines:
            for line in lines:
                if '"edit"' in line:
                    try:
                        yield json.loads(line).get("message") or {}
                    except ValueError:
                        continue


def good_edits(calls):
    """(arm, session, call id, time, request) of every successful edit whose session file is still there."""
    for (arm, session), made in calls.items():
        good = {call: at for name, error, at, call in made if name == "edit" and not error}
        if not good:
            continue
        for message in entries(session):
            content = message.get("content")
            for part in content if isinstance(content, list) else []:
                if isinstance(part, dict) and part.get("type") == "toolCall" and part.get("id") in good:
                    yield arm, session, part["id"], good.pop(part["id"]), str((part.get("arguments") or {}).get("input", ""))


def changes(calls, edits):
    print("\narm | good edits found | changes | per edit (mean, median) | changes per 100 bash")
    for arm in ARMS:
        counts = [len(CHANGE["sloppy" if "@@:" in text else "hashline"].findall(text)) for a, _, _, _, text in edits if a == arm]
        bash = sum(name == "bash" for (a, _), c in calls.items() if a == arm for name, *_ in c)
        mean = round(sum(counts) / len(counts), 2) if counts else None
        print(arm, len(counts), sum(counts), f"{mean}, {statistics.median(counts or [0])}", ratio(sum(counts), bash), sep=" | ")


def draw(edits, count, since, out):
    """Writes `count` successful sloppy edits, one per session, with their results."""
    after = int(datetime.fromisoformat(since).replace(tzinfo=timezone.utc).timestamp() * 1000)
    by_session = collections.defaultdict(list)
    for arm, session, call, at, text in edits:
        if arm == "sloppy" and at >= after:
            by_session[session].append((call, text))
    os.makedirs(out, mode=0o700, exist_ok=True)
    pick = random.Random(1318)
    chosen = pick.sample(sorted(by_session), min(count, len(by_session)))
    for number, session in enumerate(chosen, 1):
        call, text = pick.choice(by_session[session])
        result = next((m.get("content") for m in entries(session) if m.get("role") == "toolResult" and m.get("toolCallId") == call), None)
        with open(os.path.join(out, f"{number:02}.txt"), "w") as file:
            file.write(f"REQUEST\n{text}\n\nRESULT\n{json.dumps(result, indent=1, ensure_ascii=False)}\n")
    print(f"\n{len(chosen)} edits from {len(by_session)} sessions written to {out}")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--draw", type=int, default=0)
    parser.add_argument("--since", default="2026-12-29")
    parser.add_argument("--out")
    args = parser.parse_args()
    if args.draw and not args.out:
        parser.error("--draw needs --out")
    calls = load()
    edits = list(good_edits(calls))
    summary(calls)
    equal_exposure(calls)
    changes(calls, edits)
    if args.draw:
        draw(edits, args.draw, args.since, args.out)


main()
