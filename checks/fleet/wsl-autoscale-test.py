from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
import base64
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import socket
import urllib.request

os.environ["MYPARCELLE_PC_RUNNER_GROUP_ID"] = "7"
module = runpy.run_path(sys.argv.pop())
PC_RUNNERS = module["PC_RUNNERS"]
REPOSITORY_RUNNERS = module["REPOSITORY_RUNNERS"]
# The repository holds no PC runner (the move to the organisation group is complete).
NO_LEGACY = {REPOSITORY_RUNNERS: {"total_count": 2, "runners": [{"name": "ci-01-1-1"}, {"name": "dev-01-ops-1-1"}]}}


def no_network(*_args, **_kwargs):
    raise AssertionError("a test reached the network")


# No test may reach admin.tyrode.dev or any host: the transport is injected (a fake here), and any connection fails
# the test loudly instead of being taken for a send that failed.
socket.socket.connect = no_network
urllib.request.urlopen = no_network
decide = module["decide"]
witness = module["witness"]
refusal = module["refusal"]
SHORT_SAMPLES = module["SHORT_SAMPLES"]
IDLE_SECONDS = module["IDLE_SECONDS"]
occupancy = module["occupancy"]
eligible_events = module["eligible_events"]
eligible_runs = module["eligible_runs"]
has_queued_job = module["has_queued_job"]
# A run whose code is a branch of the repository itself.
OWN = {"head_repository": {"full_name": "tyrode-dev/myParcelle"}}
SHA = "a" * 40
# A full qualification dispatched on release-check/<its own commit>: a protected ref.
QUALIFICATION = {**OWN, "event": "workflow_dispatch", "head_sha": SHA, "head_branch": f"release-check/{SHA}"}


class AutoscalerTest(unittest.TestCase):
    def test_pending_pc_work_on_two_ticks_wakes_the_pool(self):
        state, action = decide({}, 120, queued=True)
        self.assertIsNone(action)
        self.assertEqual(state["waiting_since"], 120)
        self.assertEqual(decide(state, 240, queued=True)[1], "on")
        self.assertEqual(decide(state, 240, queued=True)[0]["waiting_since"], 120)
        self.assertIsNone(decide(state, 240, queued=False)[1])
        self.assertIsNone(decide(state, 240, held=True, queued=True)[1])
        self.assertIsNone(decide(state, 240, pool_on=True, slots=1, queued=True)[1])
        # On, but no slot came up: start it again.
        self.assertEqual(decide(state, 240, pool_on=True, slots=0, queued=True)[1], "on")
        # Nothing can start an unreachable PC, but the wait for it goes on.
        unreachable, action = decide(state, 240, queued=True, reachable=False)
        self.assertIsNone(action)
        self.assertEqual(unreachable["waiting_since"], 120)
        # A PC runner online, or an operator hold, is no wait to alert on.
        self.assertIsNone(decide(state, 240, queued=True, pc_online=True)[0]["waiting_since"])
        self.assertIsNone(decide(state, 240, queued=True, held=True)[0]["waiting_since"])
        # Observations older than one tick gap start over.
        self.assertIsNone(decide(state, 600, queued=True)[1])
        # No ci-01 saturation is needed: the planner sent the job to the pool because ci-01 had no room for it.
        self.assertEqual(decide(decide({}, 120, queued=True, idle=False)[0], 240, queued=True)[1], "on")

    def test_twenty_minutes_idle_and_busy_resets(self):
        state = {}
        for now in range(120, 1320, 120):
            state, action = decide(state, now, pool_on=True, idle=True)
            self.assertIsNone(action)
        self.assertEqual(decide(state, 1320, pool_on=True, idle=True)[1], "off")
        busy, action = decide(state, 1320, pool_on=True, idle=False)
        self.assertIsNone(action)
        self.assertIsNone(decide(busy, 1440, pool_on=True, idle=True)[1])

    def test_a_pool_the_operator_turned_on_is_never_turned_off_for_idleness(self):
        state = {}
        for now in range(120, 3 * IDLE_SECONDS, 120):
            state, action = decide(state, now, pool_on=True, idle=True, slots=3, configured=3, sticky=True)
            self.assertIsNone(action)
        self.assertEqual(decide(state, 3 * IDLE_SECONDS, pool_on=True, idle=True, slots=3, configured=3)[1], "off")

    def test_a_stalled_slot_is_restarted_but_slots_between_jobs_are_not(self):
        state = {}
        for now in range(1, SHORT_SAMPLES):
            state, action = decide(state, 120 * now, pool_on=True, slots=1, configured=3, sticky=True)
            self.assertIsNone(action)
        self.assertEqual(decide(state, 120 * SHORT_SAMPLES, pool_on=True, slots=1, configured=3)[1], "on")
        # A full tick in between restarts the count; a hold or an unreachable PC is never restarted from here.
        full, _ = decide(state, 120 * SHORT_SAMPLES, pool_on=True, slots=3, configured=3)
        self.assertIsNone(decide(full, 120 * SHORT_SAMPLES + 120, pool_on=True, slots=1, configured=3)[1])
        self.assertIsNone(decide(state, 120 * SHORT_SAMPLES, pool_on=True, held=True, slots=1, configured=3)[1])
        self.assertIsNone(decide({**state, "last_flip": 120 * SHORT_SAMPLES - 60}, 120 * SHORT_SAMPLES,
                                 pool_on=True, slots=1, configured=3)[1])

    def test_who_turned_the_pool_on_and_why_it_stopped(self):
        on = {"reachable": True, "status": "on", "held": False, "active": 3, "configured": 3}
        off = {**on, "status": "off", "active": 0, "configured": 0}
        # The first observation is not news. Who started a pool is the PC's record, learnt from `idle-off`: unknown here.
        memory, events = witness({}, **on)
        self.assertEqual((memory["mode"], events), (None, []))
        memory, events = witness({"seen": "off"}, **on)
        self.assertEqual((memory["mode"], [e["cause"] for e in events]), (None, ["console-start"]))
        # This unit's start whose answer was lost is still its own, told late; so is a lost idle stop.
        memory, events = witness({"seen": "off", "starting": True}, **on)
        self.assertEqual((memory["mode"], memory["starting"], [e["cause"] for e in events]),
                         ("auto", False, ["auto-start-confirmed"]))
        self.assertEqual([e["cause"] for e in witness({"seen": "on", "stopping": True}, **off)[1]],
                         ["idle-stop-confirmed"])
        # The button's command whose answer was lost: told as the operator's, his start a manual pool.
        memory, events = witness({"seen": "off", "pressed": "on"}, **on)
        self.assertEqual((memory["mode"], memory["pressed"], [e["cause"] for e in events]),
                         ("manual", None, ["button-start"]))
        self.assertEqual([e["cause"] for e in witness({"seen": "on", "pressed": "off"}, **off)[1]], ["button-stop"])
        # A start of this unit records itself; seeing it on again is not news.
        self.assertEqual(witness({"seen": "on", "mode": "auto"}, **on),
                         ({"seen": "on", "mode": "auto", "lost": 0, "starting": False, "stopping": False,
                           "pressed": None}, []))
        memory, events = witness({"seen": "on", "mode": "manual"}, **{**off, "held": True})
        self.assertEqual((memory["mode"], [e["cause"] for e in events]), (None, ["stopped-held"]))
        self.assertEqual([e["cause"] for e in witness({"seen": "on"}, **off)[1]], ["stopped-outside"])
        self.assertEqual(witness({"seen": "off"}, **off)[1], [])
        # Unreachable on two ticks in a row while on is one message, and its end another; a draining pool is no news.
        gone = {**off, "reachable": False, "status": None}
        memory, events = witness({"seen": "on", "mode": "manual"}, **gone)
        self.assertEqual(events, [])
        memory, events = witness(memory, **gone)
        self.assertEqual([e["cause"] for e in events], ["unreachable"])
        self.assertEqual(witness(memory, **gone)[1], [])
        memory, events = witness(memory, **on)
        self.assertEqual(([e["cause"] for e in events], memory["mode"]), (["reachable-on"], "manual"))
        self.assertEqual(witness({"seen": "on", "mode": "auto"}, **{**on, "status": "draining"})[1], [])

    def test_a_refusal_is_told_as_a_fixed_cause_never_the_pcs_text(self):
        stale = subprocess.CalledProcessError(1, "ssh", stderr="ci-burst: isolation verification is stale /secret/path")
        self.assertEqual(refusal(stale), "attest")
        self.assertEqual(refusal(subprocess.CalledProcessError(1, "ssh", stderr="operator hold is set; x")), "hold")
        # A command without an answer is not a refusal: the next tick tells how it ended.
        off = {"reachable": True, "status": "off", "held": False, "active": 0, "configured": 0}
        self.assertEqual([e["cause"] for e in witness({"seen": "off", "starting": True}, **off)[1]], ["start-no-effect"])
        self.assertEqual(refusal(subprocess.CalledProcessError(1, "ssh", stderr="ghp_token leaked")), "other")

    def test_error_clears_observations_but_retains_flip_cooldown(self):
        pending = {"queued": True}
        state, action = decide({"last": 200, "pressure": 1, "last_flip": 300, "waiting_since": 100},
                               300, observed=False, **pending)
        self.assertIsNone(action)
        self.assertEqual(state["pressure"], 0)
        self.assertIsNone(state["idle_since"])
        self.assertIsNone(state["waiting_since"])
        self.assertEqual(state["last_flip"], 300)
        state, action = decide(state, 400, **pending)
        self.assertIsNone(action)
        # Two samples, but the last start is under four minutes old.
        state, action = decide(state, 520, **pending)
        self.assertIsNone(action)
        self.assertEqual(decide(state, 640, **pending)[1], "on")

    def test_only_online_shared_runners_count(self):
        def runner(name, busy, label="ci-shared", status="online"):
            return {"name": name, "busy": busy, "labels": [{"name": label}], "status": status}

        runners = [runner(f"ci-01-{slot}-1000", True) for slot in range(1, 5)]
        runners += [runner("wsl-merge-1-a1b2", False), runner("ci-01-5-1000", False, "ci-01-light")]
        snapshot = {"total_count": len(runners), "runners": runners}
        self.assertEqual(occupancy(snapshot, 1), (1, True))
        self.assertEqual(occupancy(snapshot, 2), (1, False))
        self.assertEqual(occupancy(snapshot, 0), (1, False))
        runners[4]["busy"] = True
        self.assertEqual(occupancy(snapshot, 1), (1, False))
        runners[4]["status"] = "offline"
        self.assertEqual(occupancy(snapshot, 1), (0, False))
        runners[4]["status"] = "online"
        runners.append(runner("wsl-merge-1-c3d4", True))
        with self.assertRaises(ValueError):
            occupancy({**snapshot, "total_count": len(runners)}, 1)
        with self.assertRaises(ValueError):
            occupancy(snapshot, 1)

    def test_trusted_route_and_event_filter(self):
        shared = {"runs-on": ["self-hosted", "ci-shared"], "permissions": {"contents": "read"}}
        host = {"runs-on": ["self-hosted", "ci-01-host"], "permissions": {"issues": "write"}}
        mixed = {"on": ["pull_request", "merge_group", "workflow_dispatch", "schedule", "pull_request_target", "push"],
                 "jobs": {"typecheck": shared, "report": host}}
        self.assertEqual(eligible_events(mixed), {"workflow_dispatch", "push", "pull_request"})
        self.assertEqual(eligible_events({
            "on": "workflow_dispatch", "jobs": {"capture": shared},
        }), {"workflow_dispatch"})
        for job in (host, {**shared, "environment": "protected"},
                    {**shared, "env": {"BOT": "${{ secrets.CI_BOT }}"}},
                    {**shared, "permissions": {"contents": "write"}}):
            self.assertEqual(eligible_events({"on": "push", "jobs": {"job": job}}), set())
            # One privileged job that may land on a shared runner keeps the whole workflow from waking the PC.
            self.assertEqual(eligible_events({"on": "push", "jobs": {"safe": shared, "job": job}}),
                             set() if job is not host else {"push"})

    def test_only_the_pinned_pool_call_is_a_reusable_job_that_wakes_the_pc(self):
        read = {"contents": "read"}
        pool = {"on": {"workflow_call": {"inputs": {}}}, "permissions": {}, "jobs": {
            "guard": {"runs-on": "ubuntu-24.04", "permissions": read, "steps": [{"run": "bun scripts/ci/pc-guard.ts"}]},
            "suite-shard": {"needs": "guard", "runs-on": "${{ fromJSON(needs.guard.outputs.route) }}", "permissions": read},
        }}
        call = {"uses": "tyrode-dev/myParcelle/.github/workflows/pc-pool.yml@main", "permissions": read,
                "with": {"route": "${{ needs.runners.outputs.shards }}"}}
        host = {"runs-on": ["self-hosted", "ci-01-host"], "permissions": {"issues": "write"}}
        check = {"on": ["pull_request", "workflow_dispatch", "push"], "jobs": {"suite-shard": call, "report": host}}
        # A pull request is eligible here too (#1106); CI_PC_PR_WORK gates it in `eligible_runs`.
        self.assertEqual(eligible_events(check, pool), {"pull_request", "workflow_dispatch", "push"})
        # Without main's pool, or with an unsafe one, the call is unknown scope.
        self.assertEqual(eligible_events(check), set())
        for unsafe in ({**pool, "on": "push"},
                       {**pool, "jobs": {**pool["jobs"], "guard": {**pool["jobs"]["guard"], "permissions": {"contents": "write"}}}},
                       {**pool, "jobs": {**pool["jobs"], "x": {"permissions": read, "env": {"T": "${{ secrets.T }}"}}}},
                       {**pool, "jobs": {**pool["jobs"], "x": {"permissions": read, "uses": "o/r/.github/workflows/x.yml@main"}}},
                       # No stated permissions anywhere: the repository default.
                       {"on": pool["on"], "jobs": {**pool["jobs"], "x": {"runs-on": "ubuntu-24.04"}}}):
            self.assertEqual(eligible_events(check, unsafe), set())
        # Any other call, a local copy, another ref or inherited secrets: refused.
        for other in ({**call, "uses": "./.github/workflows/pc-pool.yml"},
                      {**call, "uses": "tyrode-dev/myParcelle/.github/workflows/pc-pool.yml@feature"},
                      {**call, "uses": "tyrode-dev/myParcelle/.github/workflows/other.yml@main"},
                      {**call, "secrets": "inherit"}, {**call, "permissions": {"contents": "write"}}):
            self.assertEqual(eligible_events({**check, "jobs": {"suite-shard": other, "report": host}}, pool), set(), other)

    def test_every_job_the_pc_may_take_is_inspected(self):
        shared = {"runs-on": ["self-hosted", "ci-shared"], "permissions": {"contents": "read"}}
        write = {"permissions": {"contents": "write"}}
        for route in ("self-hosted", ["self-hosted"], ["self-hosted", "linux", "ci-compare"],
                      "${{ fromJSON(needs.plan.outputs.route) }}", "${{ fromJSON(vars.ROUTE || '[\"ubuntu-24.04\"]') }}",
                      "${{ matrix.os }}", "${{ format('{0}', 'self-hosted') }}", "${{ fromJSON('[\"ubuntu-24.04\"]') || inputs.route }}",
                      "${{ fromJSON(format('[\"{0}\"]', matrix.os)) }}",
                      "${{ fromJSON((vars.A == '1') && '[\"self-hosted\",\"ci-01\"]' || 'self-hosted') }}",
                      "${{ fromJSON(vars.A == '1' && '[\"ci-01\"]' || '[\"ci-01\"]') }}",
                      "${{ fromJSON((vars.A == '1') && '[\"ci-01\"]' || '[\"ci-01\"]' || matrix['os']) }}",
                      "${{ fromJSON((vars.A) && '[\"ci-01\"]' || '[\"self-hosted\",\"ci\\u002dshared\"]') }}",
                      "${{ fromJSON((vars.A) && '[\"ci-01\"]' || '[]') }}", "${{ fromJSON((vars.A) && '[\"ci-01\"]' || '[1]') }}",
                      "${{ fromJSON((vars['A']) && '[\"ci-01\"]' || '[\"self-hosted\"]') }}", ["Self-Hosted", "CI-Shared"], "Self-Hosted",
                      "${{ fromJSON('[\"Self-Hosted\",\"CI-SHARED\"]') }}", {"group": "pool"}, None):
            job = {**write, **({} if route is None else {"runs-on": route})}
            self.assertEqual(eligible_events({"on": "push", "jobs": {"ok": shared, "bad": job}}), set(), route)
        # Not the PC: another label, a condition that only reads a variable, a hosted runner.
        for route in (["self-hosted", "ci-01-host"], "ubuntu-24.04",
                      "${{ fromJSON((vars.HOSTED != '1' || (vars.X || '1') == '0') && '[\"self-hosted\",\"ci-01-light\"]' || '[\"ubuntu-24.04\"]') }}"):
            self.assertEqual(eligible_events({"on": "push", "jobs": {"ok": shared, "other": {**write, "runs-on": route}}}), {"push"}, route)
        for permissions in ({"contents": "admin"}, {"contents": "Write"}, "write-all", "none", {"contents": ""}):
            self.assertEqual(eligible_events({"on": "push", "permissions": permissions, "jobs": {"ok": {**shared, "permissions": permissions}}}), set(), permissions)
        # Permissions must be stated: an absent block inherits the repository default.
        self.assertEqual(eligible_events({"on": "push", "jobs": {"ok": {"runs-on": ["self-hosted", "ci-shared"]}}}), set())
        self.assertEqual(eligible_events({"on": "push", "permissions": {"contents": "read"},
                                          "jobs": {"ok": {"runs-on": ["self-hosted", "ci-shared"]}}}), {"push"})

    def test_a_release_check_wakes_the_pc_at_the_first_sighting_and_other_work_needs_two(self):
        pending = {"queued": True, "reachable": True}
        # An ordinary queued shared job must be seen twice.
        state, action = decide({}, 100, **pending)
        self.assertIsNone(action)
        self.assertEqual(decide(state, 220, **pending)[1], "on")
        # One of a release's full check is never noise: the first sighting starts the PC.
        self.assertEqual(decide({}, 100, urgent=True, **pending)[1], "on")
        # Still nothing when an operator holds the PC, or one is already online, or the start was just retried.
        self.assertIsNone(decide({}, 100, urgent=True, held=True, **pending)[1])
        self.assertIsNone(decide({"last": 40, "last_flip": 40}, 100, urgent=True, **pending)[1])

    def test_the_pc_is_never_turned_off_under_a_release_check(self):
        def idle_for_a_while(**extra):
            state, action, now = {}, None, 100
            while now <= 100 + IDLE_SECONDS + 240 and action is None:
                state, action = decide(state, now, pool_on=True, idle=True, slots=3, **extra)
                now += 120
            return action

        self.assertEqual(idle_for_a_while(), "off")
        self.assertIsNone(idle_for_a_while(release_active=True))

    def test_a_same_repository_pull_request_run_of_an_eligible_workflow_wakes_the_pc_a_fork_s_never(self):
        check = ".github/workflows/check.yml"
        safe = "on: [workflow_dispatch, pull_request]\npermissions: {contents: read}\njobs:\n  a:\n    runs-on: [self-hosted, ci-shared]\n"
        privileged = "on: [pull_request]\npermissions: {contents: write}\njobs:\n  a:\n    runs-on: [self-hosted, ci-shared]\n"
        files = {"b" * 40: safe, "c" * 40: privileged}
        asked = []

        gate = {"value": "1"}

        def api(path, base):
            asked.append(path)
            if path == "actions/variables/CI_PC_PR_WORK":
                if gate is None:
                    raise module["GitHubRefused"]("HTTP 404")
                return gate
            commit = path.rsplit("ref=", 1)[-1]
            return {"type": "file", "encoding": "base64", "content": base64.b64encode(files[commit].encode()).decode()}

        def pull(number, head, **fields):
            return {"id": number, "path": check, "status": "queued", "event": "pull_request", "head_sha": head, "head_branch": "feature",
                    "head_repository": {"full_name": "tyrode-dev/myParcelle"}, **fields}

        runs = {"workflow_runs": [
            pull(1, "b" * 40),
            # A fork's run, and one whose own copy of the workflow is privileged.
            pull(2, "b" * 40, head_repository={"full_name": "someone/myParcelle"}),
            pull(3, "c" * 40),
        ]}
        with patch.dict(module["trusted"].__globals__, {"api": api}):
            self.assertEqual(eligible_runs(runs, {check: {"pull_request", "workflow_dispatch"}}, module["trusted"]), [1])
            # Main's current copy no longer offers the event, or does not exist: no wake, whatever the branch's copy says.
            self.assertEqual(eligible_runs(runs, {check: {"workflow_dispatch"}}, module["trusted"]), [])
            self.assertEqual(eligible_runs(runs, {}, module["trusted"]), [])
        # A pull request's commit is never compared with main (it is not on it): only the gate and its own workflow copy are read.
        self.assertTrue(all(path.startswith("contents/") or path == "actions/variables/CI_PC_PR_WORK" for path in asked))
        # The gate is read once per call, however many pull request runs are active, and not at all without one.
        asked.clear()
        gate = {"value": "1"}
        many = {"workflow_runs": [pull(number, "b" * 40) for number in range(10, 18)]}
        with patch.dict(module["trusted"].__globals__, {"api": api}):
            self.assertEqual(len(eligible_runs(many, {check: {"pull_request"}}, module["trusted"])), 8)
        self.assertEqual(asked.count("actions/variables/CI_PC_PR_WORK"), 1)
        asked.clear()
        with patch.dict(module["trusted"].__globals__, {"api": api}):
            eligible_runs({"workflow_runs": []}, {check: {"pull_request"}}, module["trusted"])
        self.assertEqual(asked, [])
        # The operator's rollout gate: closed ("0", unset/404, anything else) means a same-repository pull request run never wakes it;
        # (a protected push or dispatch never reads it: `trusted` asks only for a pull request.)
        for closed in ({"value": "0"}, {"value": ""}, {}, None):
            gate = closed
            with patch.dict(module["trusted"].__globals__, {"api": api}):
                self.assertEqual(eligible_runs({"workflow_runs": [runs["workflow_runs"][0]]}, {check: {"pull_request", "workflow_dispatch", "push"}}, module["trusted"]), [], closed)

    def test_a_release_check_holds_the_pc_on_only_while_it_is_younger_than_three_hours(self):
        release_check_runs = module["release_check_runs"]
        now = 1_000_000.0
        stamp = lambda age: __import__("datetime").datetime.fromtimestamp(now - age, __import__("datetime").timezone.utc).isoformat().replace("+00:00", "Z")
        run = lambda number, age, **fields: {"id": number, "event": "workflow_dispatch", "head_branch": f"release-check/{SHA}", "created_at": stamp(age),
                                              "path": ".github/workflows/check.yml", "name": "check full qualification (suite shards: 4)", **fields}
        listed = [{"workflow_runs": [run(1, 3600), run(2, 3 * 3600 + 60), run(3, 60, event="push", head_branch="main"), run(4, 60, created_at="never")]}]
        with patch.object(module["time"], "time", return_value=now):
            every, recent = release_check_runs(listed)
        # Another eligible workflow, and a targeted dispatch of check.yml at the very same release ref, are not full checks.
        other = {"workflow_runs": [run(5, 60, path=".github/workflows/visual-compare.yml"), run(6, 60, name="check on-request tests/browser/a.spec.ts slot 1"),
                                   run(7, 60, path=".github/workflows/check.yml@refs/heads/release-check/x")]}
        with patch.object(module["time"], "time", return_value=now):
            self.assertEqual(release_check_runs([other]), ({7}, {7}))
        # A run left queued for days is still a release check, but no longer holds the PC; an unreadable age cannot.
        self.assertEqual((every, recent), ({1, 2, 4}, {1}))

    def test_only_protected_refs_on_main_running_an_eligible_workflow_wake_the_pc(self):
        check = ".github/workflows/check.yml"
        catalog = {check: {"workflow_dispatch", "push"}}
        other, branch_only, unknown, privileged, malformed = "b" * 40, "d" * 40, "c" * 40, "e" * 40, "f" * 40
        safe = "on: [workflow_dispatch, push]\npermissions: {contents: read}\njobs:\n  a:\n    runs-on: [self-hosted, ci-shared]\n"
        # `other` is on main and carries a harmlessly different workflow; `privileged` is on main but its revision of the
        # workflow holds a secret in its workflow-level env, or a reusable job; `branch_only` was never merged
        # (release-check/* has no ruleset: its name proves nothing); `unknown` is a commit GitHub lacks.
        files = {
            SHA: safe, other: safe + "    env:\n      X: y\n", branch_only: safe,
            privileged: "env:\n  T: ${{ secrets.T }}\n" + safe, malformed: "on: [",
        }
        compare = {SHA: "ahead", other: "identical", branch_only: "diverged", privileged: "ahead", malformed: "ahead"}
        responses = {
            **{f"compare/{sha}...main?per_page=1": {"status": status} for sha, status in compare.items()},
            **{f"contents/{check}?ref={sha}": {"type": "file", "encoding": "base64",
                                              "content": base64.b64encode(text.encode()).decode()} for sha, text in files.items()},
            f"compare/{unknown}...main?per_page=1": {},
        }
        asked = []

        def api(path, base):
            self.assertEqual(base, "repos/tyrode-dev/myParcelle")
            asked.append(path)
            return responses[path]

        def run(number, **fields):
            return {"id": number, "path": check, "status": "queued", **QUALIFICATION, **fields}

        runs = {"total_count": 12, "workflow_runs": [
            run(1),
            run(2, event="push", head_branch="main"),
            # A same-repository pull request, whatever its workflow.
            run(3, event="pull_request", head_branch="feature"),
            # A same-repository branch dispatch on main's commit, then on another main commit whose file differs harmlessly.
            run(4, head_branch="feature"),
            run(5, head_branch="feature", head_sha=other),
            # A release-check run on main's commit whose revision of the workflow is privileged, one whose commit is not
            # on main, and one whose workflow content is unreadable.
            run(6, head_sha=privileged, head_branch=f"release-check/{privileged}"),
            run(7, head_sha=branch_only, head_branch=f"release-check/{branch_only}"),
            run(12, head_sha=malformed, head_branch=f"release-check/{malformed}"),
            # A release-check branch that does not name its own commit.
            run(8, head_branch=f"release-check/{other}"),
            # A fork's run, a finished run, and a commit GitHub cannot place.
            run(9, head_repository={"full_name": "someone/myParcelle"}),
            run(10, status="completed"),
            run(11, head_sha=unknown, head_branch=f"release-check/{unknown}"),
        ]}
        with patch.dict(module["trusted"].__globals__, {"api": api}):
            self.assertEqual(eligible_runs(runs, catalog, module["trusted"]), [1, 2])
        # Only runs that pass every other condition cost a read; a commit off main costs no contents read.
        self.assertEqual(asked, [
            f"compare/{SHA}...main?per_page=1", f"contents/{check}?ref={SHA}",
            f"compare/{SHA}...main?per_page=1", f"contents/{check}?ref={SHA}",
            f"compare/{privileged}...main?per_page=1", f"contents/{check}?ref={privileged}",
            f"compare/{branch_only}...main?per_page=1",
            f"compare/{malformed}...main?per_page=1", f"contents/{check}?ref={malformed}",
            f"compare/{unknown}...main?per_page=1",
        ])
        # Main's own later edit of the workflow does not refuse a run of an eligible earlier revision.
        with patch.dict(module["trusted"].__globals__, {"api": api}):
            self.assertEqual(eligible_runs({"workflow_runs": [run(5, head_sha=other, head_branch=f"release-check/{other}")]},
                                           catalog, module["trusted"]), [5])
            # A workflow main disallows today, or for an event it no longer offers, wakes nothing, whatever the run's revision.
            self.assertEqual(eligible_runs(runs, {check: {"push"}}, module["trusted"]), [2])
            self.assertEqual(eligible_runs(runs, {}, module["trusted"]), [])

    def test_a_pool_call_is_judged_by_the_pool_revision_github_resolved_for_that_attempt(self):
        check, pool_path = ".github/workflows/check.yml", ".github/workflows/pc-pool.yml"
        resolved, unsafe, off_main = "1" * 40, "2" * 40, "3" * 40
        caller = ("on: [workflow_dispatch, push]\npermissions: {contents: read}\njobs:\n  pool:\n"
                  "    uses: tyrode-dev/myParcelle/.github/workflows/pc-pool.yml@main\n")
        safe = ("on: workflow_call\njobs:\n  suite-shard:\n    permissions: {contents: read}\n"
                "    runs-on: [self-hosted, ci-shared]\n")
        encoded = {"type": "file", "encoding": "base64"}
        files = {(check, SHA): caller, (pool_path, resolved): safe, (pool_path, off_main): safe,
                 (pool_path, unsafe): safe.replace("contents: read", "contents: write")}
        call = {"path": "tyrode-dev/myParcelle/.github/workflows/pc-pool.yml@main", "ref": "refs/heads/main", "sha": resolved}
        responses = {
            **{f"compare/{sha}...main?per_page=1": {"status": "ahead"} for sha in (SHA, resolved, unsafe)},
            f"compare/{off_main}...main?per_page=1": {"status": "diverged"},
            **{f"contents/{file}?ref={ref}": {**encoded, "content": base64.b64encode(text.encode()).decode()}
               for (file, ref), text in files.items()},
        }
        asked = []

        def api(path, base):
            asked.append(path)
            return responses[path]

        def judged(*referenced, attempt=2, **record):
            responses[f"actions/runs/9/attempts/{attempt}"] = {
                "id": 9, "run_attempt": attempt, "head_sha": SHA, **record, "referenced_workflows": list(referenced)}
            run = {"id": 9, "run_attempt": attempt, **QUALIFICATION}
            with patch.dict(module["trusted"].__globals__, {"api": api}):
                return module["trusted"](check, run)

        self.assertTrue(judged(call))
        # The pool is read at the revision that attempt resolved, never main's copy today.
        self.assertIn(f"contents/{pool_path}?ref={resolved}", asked)
        self.assertNotIn(f"contents/{pool_path}?ref=main", asked)
        self.assertFalse(judged({**call, "sha": unsafe}))
        self.assertFalse(judged({**call, "sha": off_main}))
        for refused in ({**call, "ref": "refs/heads/feature"}, {**call, "path": call["path"].replace("@main", "@feature")},
                        {**call, "sha": "main"}):
            self.assertFalse(judged(refused), refused)
        self.assertFalse(judged())
        self.assertFalse(judged(call, {**call, "path": "tyrode-dev/myParcelle/.github/workflows/other.yml@main"}))
        self.assertFalse(judged(call, attempt=0))
        # The record must be that run's, of that attempt, at that commit.
        for other in ({"id": 10}, {"run_attempt": 1}, {"head_sha": "b" * 40}):
            self.assertFalse(judged(call, **other), other)

    def test_a_queued_job_whose_runner_group_is_not_filled_is_not_seen_and_the_pass_goes_on(self):
        shared = {"status": "queued", "labels": ["self-hosted", "linux", "x64", "ci-shared"]}
        unfilled = {**shared, "name": "suite-shard 1", "runner_group_id": None, "runner_group_name": None}
        eligible = {**shared, "name": "engines", "runner_group_id": 0, "runner_group_name": ""}
        with redirect_stdout(StringIO()) as printed:
            self.assertTrue(has_queued_job({"total_count": 2, "jobs": [unfilled, eligible]}))
            self.assertFalse(has_queued_job({"total_count": 1, "jobs": [unfilled]}))
        self.assertIn("'suite-shard 1': runner group not filled by GitHub (None, None); not seen this pass", printed.getvalue())
        # A filled group other than 1, 0 with a name, or a malformed value stays ineligible or refused as before.
        self.assertFalse(has_queued_job({"total_count": 1, "jobs": [{**eligible, "runner_group_id": 8, "runner_group_name": "pool"}]}))
        with self.assertRaises(ValueError):
            has_queued_job({"total_count": 1, "jobs": [{**eligible, "runner_group_id": "0"}]})

    def test_effective_job_labels_and_incomplete_responses(self):
        jobs = {"total_count": 3, "jobs": [
            {"status": "queued", "labels": ["self-hosted", "ci-01-host"]},
            {"status": "queued", "labels": ["self-hosted", "ci-shared", "ci-01-host"]},
            {"status": "in_progress", "labels": ["self-hosted", "linux", "x64", "ci-shared"],
             "runner_group_id": 0, "runner_group_name": ""},
        ]}
        self.assertFalse(has_queued_job(jobs))
        # A job that also asks ci-compare (the consumer's on-request and full-run work) is demand for the pool like any shared job.
        compare = {"total_count": 1, "jobs": [{"status": "queued", "labels": ["self-hosted", "linux", "x64", "ci-shared", "ci-compare"],
                                               "runner_group_id": 0, "runner_group_name": ""}]}
        self.assertTrue(has_queued_job(compare))
        jobs["jobs"][-1].update(status="queued", runner_group_id=2)
        self.assertFalse(has_queued_job(jobs))
        # A job held for the default group (ci-01's, where the PC no longer registers) is no demand for the PC.
        jobs["jobs"][-1]["runner_group_id"] = 1
        self.assertFalse(has_queued_job(jobs))
        jobs["jobs"][-1]["runner_group_id"] = 7
        self.assertTrue(has_queued_job(jobs))
        jobs["jobs"][-1]["runner_group_id"] = 0
        jobs["jobs"][-1]["status"] = "queued"
        self.assertTrue(has_queued_job(jobs))
        jobs["jobs"][-1]["runner_group_id"] = "0"
        with self.assertRaises(ValueError):
            has_queued_job(jobs)
        jobs["jobs"][-1]["runner_group_id"] = 1
        with self.assertRaises(ValueError):
            has_queued_job({**jobs, "total_count": 4})
        jobs["jobs"][0]["labels"] = None
        with self.assertRaises(ValueError):
            has_queued_job(jobs)

    def test_unarmed_tick_calls_only_ssh_status(self):
        main = module["main"]
        with tempfile.TemporaryDirectory() as directory, patch.dict(
            os.environ, {"STATE_DIRECTORY": directory},
        ), patch.dict(main.__globals__, {
            "ssh": lambda verb: (
                "WSL burst off: 0 active slots; operator hold=no; configured slots=0"
                if verb == "status" else self.fail(f"unarmed SSH command {verb}")
            ),
            "api": lambda path: self.fail(f"unarmed API call {path}"),
        }):
            self.assertEqual(main(), 0)
            self.assertFalse(Path(directory, "armed").exists())


class AutoscalerMainTest(unittest.TestCase):
    def setUp(self):
        directory = self.enterContext(tempfile.TemporaryDirectory())
        self.enterContext(patch.dict(os.environ, {"STATE_DIRECTORY": directory}))
        self.stdout = self.enterContext(redirect_stdout(StringIO()))
        self.stderr = self.enterContext(redirect_stderr(StringIO()))
        self.main = module["main"]
        self.state = Path(directory, "decision.json")
        self.state.write_text(json.dumps({
            "boot": Path("/proc/sys/kernel/random/boot_id").read_text().strip(),
            "last": 1080, "last_flip": 120, "pressure": 2, "idle_since": 900, "sampled_run": 7,
        }))
        self.state.with_name("armed").touch()
        self.enterContext(patch.object(module["time"], "monotonic", return_value=1200))
        self.run = self.enterContext(patch.object(subprocess, "run"))

    def idle_tick(self, mode, answer="Slots stopped.\nWSL burst off: no listening runners"):
        """One tick 25 idle minutes into a complete, idle pool last seen on in `mode`."""
        state = json.loads(self.state.read_text())
        self.state.write_text(json.dumps({**state, "last": 1080, "idle_since": 1200 - 25 * 60, "last_flip": 0,
                                          "seen": "on", "mode": mode, "lost": 0}))
        self.run.side_effect = lambda args, **_: subprocess.CompletedProcess(args, 0, stdout={
            "status": "WSL burst on: 3 active slots; operator hold=no; configured slots=3",
            "idle-off": answer,
        }[args[-1]])
        empty = {"total_count": 0, "workflow_runs": []}
        responses = {
            **NO_LEGACY, PC_RUNNERS: {"total_count": 3, "runners": [
                {"name": f"wsl-merge-{i}-ab12", "status": "online", "labels": [{"name": "ci-shared"}], "busy": False}
                for i in range(1, 4)
            ]},
            "runs?status=queued&per_page=100": empty, "runs?status=in_progress&per_page=100": empty,
        }
        def offline(_events, _stamp):
            raise OSError("offline")
        with patch.dict(self.main.__globals__, {"api": responses.__getitem__, "workflow_catalog": lambda _checkout: {}}):
            self.assertEqual(self.main(send=offline), 0)
        return [call.args[0][-1] for call in self.run.call_args_list]

    def test_an_idle_pool_the_operator_started_stays_on_and_an_automatic_one_goes_off_with_a_notice(self):
        # Whatever dev-01 believes, the PC keeps a pool the operator started, and dev-01 then stops asking.
        self.assertEqual(self.idle_tick(None, answer="WSL burst on: kept, started by the operator"), ["status", "idle-off"])
        saved = json.loads(self.state.read_text())
        self.assertEqual((saved["seen"], saved["mode"], saved["stopping"]), ("on", "manual", False))
        self.assertFalse(Path(self.state.parent, "notify.json").exists() and
                         json.loads(Path(self.state.parent, "notify.json").read_text())["pending"])
        self.run.reset_mock()
        self.assertEqual(self.idle_tick("manual"), ["status"])
        self.assertIn("decision=wait; mode=manual", self.stdout.getvalue())
        self.run.reset_mock()
        self.assertEqual(self.idle_tick("auto"), ["status", "idle-off"])
        saved = json.loads(self.state.read_text())
        self.assertEqual((saved["seen"], saved["mode"]), ("off", None))
        # Not delivered (no network here): kept for the next tick, in words the operator reads.
        [notice] = json.loads(Path(self.state.parent, "notify.json").read_text())["pending"]
        self.assertEqual(notice["cause"], "idle-stop")
        self.assertIn("notify: not sent", self.stderr.getvalue())

    def test_without_a_transport_a_notice_is_printed_and_never_queued(self):
        self.run.side_effect = lambda args, **_: subprocess.CompletedProcess(args, 0, stdout={
            "status": "WSL burst on: 3 active slots; operator hold=no; configured slots=3",
            "idle-off": "Slots stopped.\nWSL burst off: no listening runners",
        }[args[-1]])
        state = json.loads(self.state.read_text())
        self.state.write_text(json.dumps({**state, "last": 1080, "idle_since": 0, "last_flip": 0, "seen": "on"}))
        empty = {"total_count": 0, "workflow_runs": []}
        with patch.dict(self.main.__globals__, {"api": {
            **NO_LEGACY, PC_RUNNERS: {"total_count": 3, "runners": [
                {"name": f"wsl-merge-{i}-ab12", "status": "online", "labels": [{"name": "ci-shared"}], "busy": False}
                for i in range(1, 4)
            ]},
            "runs?status=queued&per_page=100": empty, "runs?status=in_progress&per_page=100": empty,
        }.__getitem__, "workflow_catalog": lambda _checkout: {}}):
            self.assertEqual(self.main(), 0)
        self.assertIn("event: idle-stop (0/3)", self.stdout.getvalue())
        self.assertFalse(Path(self.state.parent, "notify.json").exists())

    def test_a_notice_that_cannot_be_queued_never_changes_the_tick(self):
        Path(self.state.parent, "notify.json").mkdir()
        self.assertEqual(self.idle_tick("auto"), ["status", "idle-off"])
        self.assertIn("notify: queue unusable", self.stderr.getvalue())

    def assert_status_waits(self, error, reason):
        original = json.loads(self.state.read_text())
        self.run.side_effect = error
        empty = {"total_count": 0, "workflow_runs": []}
        responses = {
            **NO_LEGACY,
            PC_RUNNERS: {"total_count": 0, "runners": []},
            "runs?status=queued&per_page=100": empty, "runs?status=in_progress&per_page=100": empty,
        }
        with patch.dict(self.main.__globals__, {
            "api": responses.__getitem__, "workflow_catalog": lambda _checkout: {},
        }):
            self.assertEqual(self.main(), 0)
        self.assertEqual(self.stdout.getvalue(), f"wsl unreachable ({reason}); pc-online=0; sampled-run=7; queued-shared=False; "
                                                 "pressure-samples=0; idle-seconds=0; release-active=False; decision=wait; mode=-\n")
        self.assertEqual(self.stderr.getvalue(), "")
        self.assertEqual([call.args[0][-1] for call in self.run.call_args_list], ["status"])
        self.assertEqual(json.loads(self.state.read_text()), {
            **original, "last": 1200, "pressure": 0, "idle_since": None, "waiting_since": None, "short": 0, "lost": 1,
        })

    def test_pc_work_waiting_five_minutes_without_a_pc_runner_is_one_outage(self):
        workflow = ".github/workflows/shared.yml"
        responses = {
            **NO_LEGACY,
            PC_RUNNERS: {"total_count": 0, "runners": []},
            "runs?status=queued&per_page=100": {"total_count": 1, "workflow_runs": [
                {"id": 8, "status": "queued", "path": workflow, **QUALIFICATION},
            ]},
            "runs?status=in_progress&per_page=100": {"total_count": 0, "workflow_runs": []},
            "runs/8/jobs?filter=latest&per_page=100": {"total_count": 1, "jobs": [
                {"status": "queued", "labels": ["self-hosted", "ci-shared"], "runner_group_id": 7, "runner_group_name": "pc-pool"},
            ]},
        }
        # The PC is unreachable (Windows asleep): no start is possible, and the work has waited since 900.
        self.state.write_text(json.dumps({**json.loads(self.state.read_text()), "waiting_since": 900}))
        self.run.side_effect = subprocess.CalledProcessError(255, "ssh", stderr=(
            "debug1: Connecting to wsl.fleet [fd00::1] port 22.\n"
            "ssh: connect to host wsl.fleet port 22: No route to host\n"
        ))
        globals_ = {"api": responses.__getitem__, "workflow_catalog": lambda _checkout: {workflow: {"workflow_dispatch"}}, "trusted": lambda _path, _run: True}
        with patch.dict(self.main.__globals__, globals_):
            self.assertEqual(self.main(), 0)
        self.assertEqual([call.args[0][-1] for call in self.run.call_args_list], ["status"])
        self.assertIn("PC wait outage: work queued for 5 min and no PC runner online (wsl unreachable)", self.stdout.getvalue())
        saved = json.loads(self.state.read_text())
        self.assertEqual((saved["waiting_since"], saved["outage"]), (900, True))
        pending = json.loads(self.state.with_name("pending.json").read_text())
        self.assertEqual((pending["cause"], pending["status"]), ("unreachable", "wsl unreachable"))
        # The next tick of the same outage logs no second outage line; work taken ends it and removes the record.
        self.stdout.truncate(0)
        self.stdout.seek(0)
        with patch.dict(self.main.__globals__, globals_):
            self.assertEqual(self.main(), 0)
        self.assertNotIn("PC wait outage", self.stdout.getvalue())
        responses["runs/8/jobs?filter=latest&per_page=100"] = {"total_count": 0, "jobs": []}
        with patch.dict(self.main.__globals__, globals_):
            self.assertEqual(self.main(), 0)
        self.assertFalse(self.state.with_name("pending.json").exists())
        self.assertNotIn("outage", json.loads(self.state.read_text()))

    def test_receipt_reader_shares_identity_without_verbose_diagnostics(self):
        command = module["ssh_command"]
        status = command("status")
        observed = command("status", diagnostics=True)
        self.assertEqual(observed, (status[0], "-v", *status[1:]))
        self.assertEqual(status[-1], "status")
        self.assertIn("StrictHostKeyChecking=yes", status)
        self.assertIn("IdentitiesOnly=yes", status)
        self.run.return_value = subprocess.CompletedProcess("ssh", 0, stdout="ok")
        self.assertEqual(module["ssh"]("status"), "ok")
        self.assertEqual(self.run.call_args.args[0], observed)
        self.assertEqual(self.run.call_args.kwargs["env"]["LC_ALL"], "C")

    def test_status_tcp_connect_timeout_waits_and_resets_observations(self):
        self.assert_status_waits(subprocess.TimeoutExpired(
            "ssh", 25, stderr=b"debug1: Connecting to wsl.fleet [fd00::1] port 22.\r\n",
        ), "no answer within the deadline")

    def test_status_connect_error_waits_and_resets_observations(self):
        self.assert_status_waits(subprocess.CalledProcessError(
            255, "ssh", stderr=(
                "debug1: Connecting to wsl.fleet [fd00::1] port 22.\n"
                "ssh: connect to host wsl.fleet port 22: No route to host\n"
            ),
        ), "no route to host")

    def test_each_connect_failure_is_named_apart_from_a_refusal_by_sshd(self):
        # A refusal is an answer from the PC with sshd closed; a timeout says the overlay carried nothing.
        for phrase in ("Connection timed out", "Connection refused", "Network is unreachable", "Host is down", "Network is down"):
            with self.subTest(phrase=phrase):
                self.stdout.truncate(0)
                self.stdout.seek(0)
                self.state.with_name("armed").unlink(missing_ok=True)
                self.run.side_effect = subprocess.CalledProcessError(255, "ssh", stderr=(
                    "debug1: Connecting to wsl.fleet [fd00::1] port 22.\n"
                    f"ssh: connect to host wsl.fleet port 22: {phrase}\n"
                ))
                self.assertEqual(self.main(), 0)
                self.assertEqual(self.stdout.getvalue(), f"wsl unreachable ({phrase.lower()}); decision=status-only (waiting for operator attestation)\n")
                self.assertEqual(self.stderr.getvalue(), "")

    def test_status_timeout_after_tcp_connect_fails(self):
        self.run.side_effect = subprocess.TimeoutExpired(
            "ssh", 25, stderr=(
                b"debug1: Connecting to wsl.fleet [fd00::1] port 22.\r\n"
                b"debug1: Connection established.\r\n"
                b"debug1: Entering interactive session.\r\n"
            ),
        )
        self.assertEqual(self.main(), 1)
        self.assertNotIn("wsl unreachable", self.stdout.getvalue())

    def test_a_pc_runner_left_at_the_repository_fails_the_tick_before_any_wake(self):
        self.run.return_value = subprocess.CompletedProcess(
            "ssh", 0, stdout="WSL burst off: 0 active slots; operator hold=no; configured slots=1",
        )
        legacy = {"total_count": 2, "runners": [{"name": "ci-01-1-1"}, {"name": "wsl-merge-1-" + "0" * 36}]}
        responses = {REPOSITORY_RUNNERS: legacy, PC_RUNNERS: {"total_count": 0, "runners": []}}
        with patch.dict(self.main.__globals__, {
            "api": responses.__getitem__, "workflow_catalog": lambda _checkout: self.fail("read past the residue"),
        }):
            self.assertEqual(self.main(), 1)
        self.assertIn("still registered at the repository", self.stderr.getvalue())
        self.assertEqual([call.args[0][-1] for call in self.run.call_args_list], ["status"])

    def test_status_timeout_without_connect_evidence_fails(self):
        self.run.side_effect = subprocess.TimeoutExpired("ssh", 25)
        self.assertEqual(self.main(), 1)
        self.assertNotIn("wsl unreachable", self.stdout.getvalue())

    def test_other_status_errors_are_failures(self):
        for error in (
            subprocess.CalledProcessError(255, "ssh", stderr="Host key verification failed.\n"),
            subprocess.CalledProcessError(255, "ssh", stderr="wsl-ci-toggle@wsl.fleet: Permission denied (publickey).\n"),
        ):
            with self.subTest(error=error.stderr):
                self.run.side_effect = error
                self.assertEqual(self.main(), 1)
                self.assertNotIn("wsl unreachable", self.stdout.getvalue())

    def test_malformed_status_is_a_failure(self):
        self.run.return_value = subprocess.CompletedProcess("ssh", 0, stdout="unexpected status")
        self.assertEqual(self.main(), 1)
        self.assertIn("WSL status is unavailable", self.stderr.getvalue())

    def quiet_tick(self, status, *, at, answers=None):
        """One tick through main() with nothing queued and no PC runner, at monotonic `at`; the notices it sends."""
        self.run.reset_mock()
        self.run.side_effect = lambda args, **_: (
            (answers or {}).get(args[-1]) or subprocess.CompletedProcess(args, 0, stdout=status))
        empty = {"total_count": 0, "workflow_runs": []}
        responses = {**NO_LEGACY, PC_RUNNERS: {"total_count": 0, "runners": []},
                     "runs?status=queued&per_page=100": empty, "runs?status=in_progress&per_page=100": empty}
        sent = []

        def capture(item, stamp):
            sent.append(item)
            return stamp + 1, "1"
        with patch.object(module["time"], "monotonic", return_value=at), patch.dict(self.main.__globals__, {
            "api": responses.__getitem__, "workflow_catalog": lambda _checkout: {},
        }):
            self.main(send=capture)
        return sent

    def test_an_unanswered_on_toggle_is_never_told_as_refused_and_the_next_tick_tells_how_it_ended(self):
        # A timeout and OpenSSH's own exit 255 both lose the PC's answer: the next tick tells how the start ended.
        boot = Path("/proc/sys/kernel/random/boot_id").read_text().strip()
        for lost in (subprocess.TimeoutExpired("ssh", 900),
                     subprocess.CalledProcessError(255, "ssh", stderr="Connection to wsl.fleet closed by remote host.\n")):
            for after, told in (
                ("WSL burst on: 3 active slots; operator hold=no; configured slots=3", "auto-start-confirmed"),
                ("WSL burst off: 0 active slots; operator hold=no; configured slots=3", "start-no-effect"),
            ):
                with self.subTest(lost=type(lost).__name__, after=after):
                    self.state.write_text(json.dumps({"boot": boot, "last": 1080, "last_flip": 120, "pressure": 2,
                                                      "idle_since": 900, "sampled_run": 7, "seen": "off"}))
                    self.run.reset_mock()
                    self.run.side_effect = (
                        subprocess.CompletedProcess(
                            "ssh", 0, stdout="WSL burst off: 0 active slots; operator hold=no; configured slots=1",
                        ),
                        lost,
                    )
                    workflow = ".github/workflows/shared.yml"
                    responses = {
                        **NO_LEGACY, PC_RUNNERS: {"total_count": 4, "runners": [
                            {"name": f"ci-01-{i}-1", "status": "online", "labels": [{"name": "ci-shared"}], "busy": True}
                            for i in range(1, 5)
                        ]},
                        "runs?status=queued&per_page=100": {"total_count": 1, "workflow_runs": [
                            {"id": 8, "status": "queued", "path": workflow, **QUALIFICATION},
                        ]},
                        "runs?status=in_progress&per_page=100": {"total_count": 0, "workflow_runs": []},
                        "runs/8/jobs?filter=latest&per_page=100": {"total_count": 1, "jobs": [
                            {"status": "queued", "labels": ["ci-shared"], "runner_group_id": 0, "runner_group_name": ""},
                        ]},
                    }
                    sent = []

                    def capture(item, stamp):
                        sent.append(item)
                        return stamp + 1, "1"
                    with patch.dict(self.main.__globals__, {
                        "api": responses.__getitem__, "workflow_catalog": lambda _checkout: {workflow: {"workflow_dispatch"}}, "trusted": lambda _path, _run: True,
                    }):
                        self.assertEqual(self.main(send=capture), 1)
                    self.assertEqual([call.args[0][-1] for call in self.run.call_args_list], ["status", "auto-on"])
                    self.assertNotIn("wsl unreachable", self.stdout.getvalue())
                    saved = json.loads(self.state.read_text())
                    self.assertEqual((saved["last_flip"], saved["starting"]), (1200, True))
                    self.assertEqual(sent, [])

                    # The next tick, through main() as the unit runs it: one notice, in true words, then nothing.
                    self.assertEqual([e["cause"] for e in self.quiet_tick(after, at=1320)], [told])
                    self.assertEqual(self.quiet_tick(after, at=1440), [])

    def test_an_unanswered_idle_stop_is_told_as_the_idle_stop_it_was(self):
        self.state.write_text(json.dumps({**json.loads(self.state.read_text()), "last": 1080, "last_flip": 0,
                                          "idle_since": 1200 - 25 * 60, "seen": "on", "mode": "auto", "lost": 0}))
        runners = {"total_count": 3, "runners": [
            {"name": f"wsl-merge-{i}-ab12", "status": "online", "labels": [{"name": "ci-shared"}], "busy": False}
            for i in range(1, 4)
        ]}
        empty = {"total_count": 0, "workflow_runs": []}
        self.run.side_effect = lambda args, **_: (
            subprocess.CompletedProcess(args, 0, stdout="WSL burst on: 3 active slots; operator hold=no; configured slots=3")
            if args[-1] == "status" else (_ for _ in ()).throw(subprocess.TimeoutExpired("ssh", 900)))
        with patch.dict(self.main.__globals__, {"api": {
            **NO_LEGACY, PC_RUNNERS: runners, "runs?status=queued&per_page=100": empty,
            "runs?status=in_progress&per_page=100": empty,
        }.__getitem__, "workflow_catalog": lambda _checkout: {}}):
            self.assertEqual(self.main(send=lambda item, stamp: self.fail(f"told before the outcome: {item}")), 1)
        self.assertTrue(json.loads(self.state.read_text())["stopping"])
        self.assertEqual(
            [e["cause"] for e in self.quiet_tick(
                "WSL burst off: 0 active slots; operator hold=no; configured slots=3", at=1320)],
            ["idle-stop-confirmed"])

    def test_slots_that_stay_missing_are_told_once_per_shortage(self):
        self.state.write_text(json.dumps({**json.loads(self.state.read_text()), "last": 1080, "last_flip": 0,
                                          "seen": "on", "mode": "auto", "lost": 0}))
        short = "WSL burst on: 2 active slots; operator hold=no; configured slots=3"
        full = "WSL burst on: 3 active slots; operator hold=no; configured slots=3"
        retried = {"auto-on": subprocess.CompletedProcess("ssh", 0, stdout=short)}
        titles, starts, at = [], 0, 1200
        for _ in range(45):  # 90 min, one tick every 2 min
            titles += [e["cause"] for e in self.quiet_tick(short, at=at, answers=retried)]
            starts += [call.args[0][-1] for call in self.run.call_args_list].count("auto-on")
            at += 120
        self.assertGreater(starts, 1)
        self.assertEqual(titles, ["slots-missing"])
        # Whole again, then short again: a new shortage, told again.
        self.assertEqual(self.quiet_tick(full, at=at), [])
        for _ in range(7):
            at += 120
            titles += [e["cause"] for e in self.quiet_tick(short, at=at, answers=retried)]
        self.assertEqual(titles, ["slots-missing"] * 2)

    def test_inventory_over_one_page_is_read_whole_and_a_jobless_run_is_skipped(self):
        self.run.side_effect = (
            subprocess.CompletedProcess(
                "ssh", 0, stdout="WSL burst off: 0 active slots; operator hold=no; configured slots=0",
            ),
            subprocess.CompletedProcess("ssh", 0, stdout="WSL burst on: 3 active slots; operator hold=no; configured slots=3"),
        )
        workflow = ".github/workflows/shared.yml"
        queued = [{"id": 100 + i, "status": "queued", "path": workflow, **QUALIFICATION} for i in range(100)]
        responses = {
            **NO_LEGACY,
            PC_RUNNERS: {"total_count": 4, "runners": [
                {"name": f"ci-01-{i}-1", "status": "online", "labels": [{"name": "ci-shared"}], "busy": True}
                for i in range(1, 5)
            ]},
            # 101 queued runs: the second page holds the last one.
            "runs?status=queued&per_page=100": {"total_count": 101, "workflow_runs": queued},
            "runs?status=queued&per_page=100&page=2": {"total_count": 101, "workflow_runs": [
                {"id": 8, "status": "queued", "path": workflow, **QUALIFICATION},
            ]},
            "runs?status=in_progress&per_page=100": {"total_count": 0, "workflow_runs": []},
            # Run 8, left queued by GitHub, never published a job; run 100 waits for a shared runner.
            "runs/8/jobs?filter=latest&per_page=100": {"total_count": 0, "jobs": []},
            "runs/100/jobs?filter=latest&per_page=100": {"total_count": 1, "jobs": [
                {"status": "queued", "labels": ["ci-shared"], "runner_group_id": 0, "runner_group_name": ""},
            ]},
        }
        with patch.dict(self.main.__globals__, {
            "api": responses.__getitem__, "workflow_catalog": lambda _checkout: {workflow: {"workflow_dispatch"}}, "trusted": lambda _path, _run: True,
        }):
            self.assertEqual(self.main(), 0)
        self.assertEqual([call.args[0][-1] for call in self.run.call_args_list], ["status", "auto-on"])
        self.assertIn("sampled-run=100; queued-shared=True", self.stdout.getvalue())

    def test_the_first_sighting_of_a_queued_release_check_starts_the_pc_and_a_push_to_main_needs_two(self):
        workflow = ".github/workflows/check.yml"
        responses = {
            **NO_LEGACY,
            PC_RUNNERS: {"total_count": 0, "runners": []},
            "runs?status=queued&per_page=100": {"total_count": 1, "workflow_runs": [{"id": 100, "status": "queued", "path": workflow, "name": "check full qualification (suite shards: 4)", **QUALIFICATION}]},
            "runs?status=in_progress&per_page=100": {"total_count": 0, "workflow_runs": []},
            "runs/100/jobs?filter=latest&per_page=100": {"total_count": 1, "jobs": [
                {"status": "queued", "labels": ["ci-shared"], "runner_group_id": 0, "runner_group_name": ""},
            ]},
        }
        boot = Path("/proc/sys/kernel/random/boot_id").read_text().strip()
        for event, branch, verbs in (("workflow_dispatch", f"release-check/{SHA}", ["status", "auto-on"]), ("push", "main", ["status"])):
            with self.subTest(event=event):
                self.state.write_text(json.dumps({"boot": boot, "last": 1080, "last_flip": 120, "pressure": 0, "sampled_run": 7}))
                self.run.reset_mock()
                self.run.side_effect = (
                    subprocess.CompletedProcess("ssh", 0, stdout="WSL burst off: 0 active slots; operator hold=no; configured slots=0"),
                    subprocess.CompletedProcess("ssh", 0, stdout="WSL burst on: 3 active slots; operator hold=no; configured slots=3"),
                )
                run = {**responses["runs?status=queued&per_page=100"]["workflow_runs"][0], "event": event, "head_branch": branch}
                shown = {**responses, "runs?status=queued&per_page=100": {"total_count": 1, "workflow_runs": [run]}}
                sent = []

                def capture(item, stamp):
                    sent.append(item)
                    return stamp + 1, "1"
                with patch.dict(self.main.__globals__, {
                    "api": shown.__getitem__, "workflow_catalog": lambda _checkout: {workflow: {"workflow_dispatch", "push"}},
                    "trusted": lambda _path, _run: True,
                }):
                    self.assertEqual(self.main(send=capture), 0)
                self.assertEqual([call.args[0][-1] for call in self.run.call_args_list], verbs)
                # A start is one notice, naming the run that waits for the PC; no start, no notice.
                self.assertEqual([(e["cause"], e["run"]) for e in sent],
                                 [("auto-start-release", 100)] if "auto-on" in verbs else [])

    def test_a_listing_that_moves_between_pages_is_not_complete(self):
        api_all = self.main.__globals__["api_all"]
        first = [{"id": i} for i in range(100)]
        for second in (
            # One run finished between the reads: the count moved.
            {"total_count": 100, "workflow_runs": [{"id": 100}]},
            # One run started and another finished: the count held, but page two repeats the last item of page one.
            {"total_count": 101, "workflow_runs": [{"id": 99}]},
        ):
            pages = {"runs?per_page=100": {"total_count": 101, "workflow_runs": first}, "runs?per_page=100&page=2": second}
            with self.subTest(second=second), patch.dict(self.main.__globals__, {"api": pages.__getitem__}):
                with self.assertRaises(ValueError):
                    api_all("runs?per_page=100", "workflow_runs")

    def test_a_listing_ends_at_its_first_short_page_whatever_total_count_says(self):
        api_all = self.main.__globals__["api_all"]
        # 9 December 11:53: GitHub counted 12 queued runs and listed 11; asking page two would only report 13 and nothing.
        listed = [{"id": i} for i in range(11)]
        pages = {"runs?status=queued&per_page=100": {"total_count": 12, "workflow_runs": listed}}
        with patch.dict(self.main.__globals__, {"api": pages.__getitem__}):
            self.assertEqual(api_all("runs?status=queued&per_page=100", "workflow_runs")["workflow_runs"], listed)
        full = {f"runs?per_page=1{'' if page == 1 else f'&page={page}'}": {"total_count": 99, "workflow_runs": [{"id": page}]}
                for page in range(1, 11)}
        with patch.dict(self.main.__globals__, {"api": full.__getitem__}):
            with self.assertRaises(ValueError):
                api_all("runs?per_page=1", "workflow_runs")


class ButtonTest(unittest.TestCase):
    """The operator's button: a request the admin hands over reaches the PC only while it still holds, and the PC is
    handed the epoch of the state the button was offered for and the deadline, to check again at its transition."""
    NOW = 1796764410  # 8 December 2026 21:13:30 UTC
    REQUEST = {"id": "4", "want": "on", "generation": "7", "expiresAt": "2026-12-08T21:18:30.000Z"}
    # The PC's boot ID and cut count, as `ci-burst epoch` prints them.
    EPOCH = "0b6f2a1c-3d4e-4f50-8a6b-7c8d9e0f1a2b.12"
    SENT = f"{EPOCH} 1796764710\n"

    def setUp(self):
        directory = self.enterContext(tempfile.TemporaryDirectory())
        self.state = Path(directory, "decision.json")
        self.state.write_text(json.dumps({"boot": "b", "last": 4900, "seen": "off", "mode": None, "last_flip": 0}))
        self.queue = Path(directory, "notify.json")
        self.queue.write_text(json.dumps({"pending": [], "stamp": 3, "generation": "7", "epoch": self.EPOCH, "told": 0}))
        self.state.with_name("armed").touch()
        self.enterContext(patch.object(module["time"], "monotonic", return_value=5000))
        self.enterContext(patch.object(module["time"], "time", return_value=self.NOW))
        self.enterContext(redirect_stdout(StringIO()))

    def press(self, request, pool="off", answer="Slots started.\nWSL burst on: 3 slots", eligible=True):
        """One claim: the admin hands `request`, `ssh status` shows `pool` (an exception: raised), and the PC's verb
        prints `answer` (an exception: raised). The results reported, the PC verbs run (with what they read on
        standard input), the notices, the claims."""
        verbs, reported, claims, news = [], [], [], []

        def ssh(verb, deadline=25, stdin=None):
            verbs.append(verb if stdin is None else (verb, stdin))
            reply = pool if verb == "status" else answer
            if isinstance(reply, Exception):
                raise reply
            if verb == "status":
                return f"WSL burst {pool}: {3 if pool == 'on' else 0} active slots; operator hold=no; configured slots=3"
            return reply

        def claim(route, payload, stamp):
            (claims if route == "claim" else reported).append(payload)
            return stamp + 1, {"request": request} if route == "claim" else {"recorded": True}
        with patch.dict(module["press"].__globals__, {"ssh": ssh}):
            module["press"](self.state, claim, news, eligible)
        return ([r["outcome"] for r in reported], verbs, [(e["cause"], e["active"], e["epoch"]) for e in news],
                claims)

    def test_a_request_that_still_holds_hands_the_pc_its_epoch_and_deadline_once(self):
        self.assertEqual(self.press(self.REQUEST)[:3], (
            ["done"], ["status", ("button-on", self.SENT)], [("button-start", 3, self.EPOCH)]))
        saved = json.loads(self.state.read_text())
        # The PC records it as the operator's start: no idle stop, and the autoscaler's cooldown starts now.
        self.assertEqual((saved["seen"], saved["mode"], saved["last_flip"], saved["boot"]), ("on", "manual", 5000, "b"))
        self.assertNotIn("running", json.loads(self.state.with_name("button.json").read_text()))
        # A button stop's own cut moves the epoch: the PC's new one goes with the stop it reports.
        stopped = "0b6f2a1c-3d4e-4f50-8a6b-7c8d9e0f1a2b.13"
        self.assertEqual(self.press({**self.REQUEST, "want": "off"}, pool="on", answer=f"WSL burst epoch: {stopped}\nStopped")[:3],
                         (["done"], ["status", ("button-off", self.SENT)], [("button-stop", 0, stopped)]))

    def test_a_request_that_no_longer_holds_is_reported_and_never_run(self):
        unreachable = subprocess.CalledProcessError(
            255, "ssh", stderr="ssh: connect to host wsl.fleet port 22: Connection timed out\n")
        for name, request, pool, outcome, verbs in (
            ("a newer state was reported", {**self.REQUEST, "generation": "6"}, "off", "superseded", []),
            ("the pool is already in the wanted state", self.REQUEST, "on", "superseded", ["status"]),
            ("its absolute expiry passed", {**self.REQUEST, "expiresAt": "2026-12-08T21:13:30.000Z"}, "off",
             "expired", ["status"]),
            ("WSL does not answer", self.REQUEST, unreachable, "refused-unreachable", ["status"]),
        ):
            with self.subTest(name):
                self.assertEqual(self.press(request, pool=pool)[:3], ([outcome], verbs, []))
                self.assertEqual(json.loads(self.state.read_text())["seen"], "off")
        # The state's epoch was refused with its report: no button for it can act.
        self.queue.write_text(json.dumps({"pending": [], "stamp": 3, "generation": "7", "epoch": None}))
        self.assertEqual(self.press(self.REQUEST)[:3], (["superseded"], [], []))

    def test_the_pc_judges_again_at_its_transition(self):
        # A console stop then start since dev-01's reading (a new epoch), or the deadline passed by the time the PC
        # holds its lock: the PC refuses, and the request is reported as such.
        for words, outcome in (("button request is stale", "superseded"), ("button request expired", "expired")):
            with self.subTest(outcome):
                refused = subprocess.CalledProcessError(1, "ssh", stderr=f"ci-burst: {words}\n")
                self.assertEqual(self.press(self.REQUEST, answer=refused)[:3],
                                 ([outcome], ["status", ("button-on", self.SENT)], []))
                self.assertEqual(json.loads(self.state.read_text())["seen"], "off")

    def test_nothing_is_claimed_unless_every_report_of_the_tick_went_through(self):
        self.assertEqual(self.press(self.REQUEST, eligible=False), ([], [], [], []))

    def test_a_request_whose_expiry_is_not_a_time_is_refused_as_malformed_and_never_run(self):
        # ValueError is what the unit's caller catches: the tick's own result stands, and nothing reaches the PC.
        for expiry in (1796764710, None, "tomorrow"):
            with self.subTest(expiry=expiry), self.assertRaises(ValueError):
                self.press({**self.REQUEST, "expiresAt": expiry})

    def test_a_unit_disarmed_after_the_claim_hands_the_pc_nothing(self):
        self.state.with_name("armed").unlink()
        self.assertEqual(self.press(self.REQUEST)[:3], (["superseded"], ["status"], []))

    def test_a_refusal_is_reported_as_its_cause_and_changes_nothing(self):
        hold = subprocess.CalledProcessError(1, "ssh", stderr="operator hold is set; run ci-burst release")
        self.assertEqual(self.press(self.REQUEST, answer=hold)[:3],
                         (["refused-hold"], ["status", ("button-on", self.SENT)], []))
        self.assertEqual(json.loads(self.state.read_text())["last_flip"], 0)

    def test_a_command_whose_answer_was_lost_is_unknown_and_never_run_again(self):
        lost = subprocess.TimeoutExpired("ssh", 900)
        self.assertEqual(self.press(self.REQUEST, answer=lost)[:3],
                         (["unknown"], ["status", ("button-on", self.SENT)], []))
        # The next tick tells how it ended, as the operator's.
        self.assertEqual(json.loads(self.state.read_text())["pressed"], "on")
        # A tick that ended while the command ran: the next one reports it unknown and runs nothing for it.
        self.state.with_name("button.json").write_text(json.dumps({"stamp": 9, "running": "5"}))
        reported, verbs, news, claims = self.press(None)
        self.assertEqual((reported, verbs, news, len(claims)), (["unknown"], [], [], 1))

    def test_a_tick_whose_reports_are_not_all_saved_is_not_eligible(self):
        deliver, event = module["deliver"], module["event"]
        directory = self.state.parent
        self.assertTrue(deliver(directory, [event("console-start", 3, 3, epoch="b.14")],
                                lambda item, stamp: (stamp + 1, "8"), 1))
        saved = json.loads(self.queue.read_text())
        self.assertEqual((saved["generation"], saved["epoch"], saved["pending"]), ("8", "b.14", []))
        self.enterContext(redirect_stderr(StringIO()))
        self.assertFalse(deliver(directory, [event("idle-stop")], lambda item, stamp: (_ for _ in ()).throw(
            OSError("offline")), 2))

    def test_a_report_owed_but_never_queued_disables_the_button_until_a_new_one_goes_through(self):
        deliver, event = module["deliver"], module["event"]
        directory = self.state.parent
        self.enterContext(redirect_stderr(StringIO()))
        posted = []

        def offline(item, stamp):
            raise OSError("offline")

        def sent(item, stamp):
            posted.append(item["cause"])
            return stamp + 1, "9"
        # Tick 1: `console-start` (told=1) is queued but the admin cannot be reached: it waits in notify.json, whose
        # generation is still 7.
        self.assertFalse(deliver(directory, [event("console-start", 3, 3, epoch=self.EPOCH)], offline, 1))
        # Tick 2: the witness (saved, told=2) owes `slots-missing`, and neither the admin nor the queue can be reached.
        self.queue.with_suffix(".tmp").mkdir()
        self.assertFalse(deliver(directory, [event("slots-missing", 2, 3, epoch=self.EPOCH)], offline, 2))
        self.queue.with_suffix(".tmp").rmdir()
        self.assertEqual([e["cause"] for e in json.loads(self.queue.read_text())["pending"]], ["console-start"])
        # Tick 3: nothing new, everything is back. The lost report is seen: the older one still queued is not sent
        # (it names a state that is gone), and no button may act.
        self.assertTrue(deliver(directory, [], sent, 2))
        saved = json.loads(self.queue.read_text())
        self.assertEqual((posted, saved["generation"], saved["epoch"], saved["told"], saved["pending"]),
                         ([], None, None, 2, []))
        self.assertEqual(self.press(self.REQUEST)[:3], (["superseded"], [], []))
        # The next report observed and sent names the state again.
        self.assertTrue(deliver(directory, [event("reachable-on", 3, 3, epoch=self.EPOCH)], sent, 3))
        self.assertEqual((posted, json.loads(self.queue.read_text())["generation"]), (["reachable-on"], "9"))


RESET = 1796764410  # 8 December 2026 21:13:30 UTC
STATUS_OFF = "WSL burst off: 0 active slots; operator hold=no; configured slots=0"


def gh(code, headers=(), body="", stderr=""):
    """What `gh api --include` prints: gh exits 1 on any status outside 2xx, 304 included."""
    head = "\r\n".join((f"HTTP/2.0 {code} Status", *(f"{name}: {value}" for name, value in headers)))
    return subprocess.CompletedProcess("gh", 0 if 200 <= code < 300 else 1, stdout=f"{head}\r\n\r\n{body}", stderr=stderr)


class GitHubReadTest(unittest.TestCase):
    def setUp(self):
        self.run = self.enterContext(patch.object(subprocess, "run"))
        self.enterContext(patch.object(module["time"], "time", return_value=RESET - 300))
        self.enterContext(patch.dict(module["etags"], clear=True))
        self.enterContext(patch.dict(module["seen"], clear=True))

    def read(self, answer):
        self.run.side_effect = (answer,)
        return module["api"](PC_RUNNERS)

    def assert_transient(self, answer, until):
        with self.assertRaises(module["GitHubUnavailable"]) as raised:
            self.read(answer)
        self.assertEqual(raised.exception.until, until)

    def assert_real(self, answer):
        with self.assertRaises(subprocess.SubprocessError) as raised:
            self.read(answer)
        self.assertNotIsInstance(raised.exception, module["GitHubUnavailable"])

    def test_exhausted_quota_waits_for_the_announced_reset(self):
        self.assert_transient(gh(403, (
            ("X-Ratelimit-Remaining", "0"), ("X-Ratelimit-Reset", str(RESET)),
        ), '{"message": "API rate limit exceeded for user ID 1."}'), RESET)

    def test_throttling_waits_for_retry_after_or_a_minute(self):
        self.assert_transient(gh(429, (("Retry-After", "30"),)), RESET - 270)
        self.assert_transient(gh(403, (), '{"message": "You have exceeded a secondary rate limit."}'), RESET - 240)
        # A retry sooner than the quota reset would still find the quota empty.
        self.assert_transient(gh(403, (
            ("Retry-After", "60"), ("X-Ratelimit-Remaining", "0"), ("X-Ratelimit-Reset", str(RESET)),
        ), '{"message": "API rate limit exceeded"}'), RESET)
        # The body was cut off: the headers alone tell a limit.
        self.assert_transient(gh(403, (("Retry-After", "60"),), '{"mess'), RESET - 240)
        self.assert_transient(gh(403, (("Retry-After", "60"),),
                                 '{"message": "You have triggered an abuse detection mechanism."}'), RESET - 240)

    def test_server_errors_and_network_failures_are_transient(self):
        self.assert_transient(gh(502, (), "<html>Bad gateway</html>"), None)
        self.assert_transient(gh(408), None)
        self.assert_transient(gh(503, (("Retry-After", "120"),)), RESET - 180)
        self.assert_transient(gh(503, (("Retry-After", "Tue, 08 Dec 2026 21:13:30 GMT"),)), RESET)
        for stderr in (
            'Get "https://api.github.com/repos": dial tcp: lookup api.github.com: no such host\n',
            'Get "https://api.github.com/repos": EOF\n',
            'Get "https://api.github.com/repos": write tcp [fd00::2]:50000->[2606:50c0::6]:443: write: broken pipe\n',
        ):
            self.assert_transient(subprocess.CompletedProcess("gh", 1, stdout="", stderr=stderr), None)
        # The connection dropped in the middle of a successful answer.
        truncated = gh(200, (), '{"total_count": 4, "run')
        self.assert_transient(subprocess.CompletedProcess("gh", 1, stdout=truncated.stdout, stderr="unexpected EOF\n"), None)
        self.assert_transient(subprocess.CompletedProcess("gh", 1, stdout=truncated.stdout, stderr=(
            "stream error: stream ID 1; INTERNAL_ERROR; received from peer\n"
        )), None)
        self.assert_transient(subprocess.TimeoutExpired("gh", 25), None)

    def test_revoked_auth_lost_permission_and_unknown_failures_are_real(self):
        self.assert_real(gh(401, (), '{"message": "Bad credentials"}'))
        # The request that spends the last of the quota still names a refused permission as such.
        self.assert_real(gh(403, (("X-Ratelimit-Remaining", "0"), ("X-Ratelimit-Reset", str(RESET))),
                             '{"message": "Resource not accessible by integration"}'))
        # Nor with quota to spare.
        self.assert_real(gh(403, (("X-Ratelimit-Remaining", "4999"),), '{"message": "Resource not accessible by integration"}'))
        self.assert_real(gh(404, (), '{"message": "Not Found"}'))
        self.assert_real(subprocess.CompletedProcess("gh", 4, stdout="", stderr="To get started with GitHub CLI, run: gh auth login\n"))
        self.assert_real(subprocess.CompletedProcess("gh", 1, stdout=gh(200, (), "{}").stdout, stderr="write /dev/stdout: broken pipe\n"))

    def test_unparseable_answer_is_real(self):
        with self.assertRaises(ValueError):
            self.read(gh(200, (), "{truncated"))

    def test_unchanged_answer_is_a_free_conditional_read(self):
        document = {"total_count": 0, "runners": []}
        self.assertEqual(self.read(gh(200, (("ETag", 'W/"a1"'),), json.dumps(document))), document)
        self.assertNotIn("If-None-Match", " ".join(self.run.call_args.args[0]))
        module["etags"].update(module["seen"])
        module["seen"].clear()
        self.assertEqual(self.read(gh(304, (("ETag", 'W/"a1"'),))), document)
        self.assertIn('If-None-Match: W/"a1"', self.run.call_args.args[0])
        self.assertEqual(module["seen"], {PC_RUNNERS: ['W/"a1"', document]})


class GitHubOutageTickTest(unittest.TestCase):
    def setUp(self):
        directory = self.enterContext(tempfile.TemporaryDirectory())
        self.enterContext(patch.dict(os.environ, {"STATE_DIRECTORY": directory}))
        self.stdout = self.enterContext(redirect_stdout(StringIO()))
        self.stderr = self.enterContext(redirect_stderr(StringIO()))
        self.state = Path(directory, "decision.json")
        self.burst = {
            "boot": Path("/proc/sys/kernel/random/boot_id").read_text().strip(),
            "last": 1080, "last_flip": 120, "pressure": 2, "idle_since": None, "sampled_run": 7,
            # The pool as last seen (`witness`): unchanged by these ticks.
            "seen": "off", "mode": None, "lost": 0, "starting": False, "stopping": False, "pressed": None,
        }
        self.state.write_text(json.dumps(self.burst))
        self.state.with_name("armed").touch()
        self.enterContext(patch.object(module["time"], "monotonic", return_value=1200))
        self.wall = self.enterContext(patch.object(module["time"], "time", return_value=RESET - 600))
        self.run = self.enterContext(patch.object(subprocess, "run"))
        self.answers = []
        self.run.side_effect = lambda args, **_: (
            subprocess.CompletedProcess("ssh", 0, stdout=STATUS_OFF) if args[0] == "ssh" else self.answers.pop(0)
        )

    def tick(self):
        self.stdout.truncate(0)
        self.stdout.seek(0)
        self.run.reset_mock()
        return module["main"]()

    def gh_calls(self):
        return [call.args[0] for call in self.run.call_args_list if call.args[0][0] == "gh"]

    def test_exhausted_quota_waits_without_polling_until_reset_then_resumes(self):
        self.answers = [gh(403, (("X-Ratelimit-Remaining", "0"), ("X-Ratelimit-Reset", str(RESET))),
                           '{"message": "API rate limit exceeded"}')]
        self.assertEqual(self.tick(), 0)
        self.assertEqual(self.stdout.getvalue(),
                         "decision=wait; github unavailable (rate limited, HTTP 403; retry after 21:13:30Z)\n")
        self.assertEqual(self.stderr.getvalue(), "")
        outage = {"since": RESET - 600, "until": RESET, "reason": "rate limited, HTTP 403"}
        # The burst state stays as the last real observation left it.
        self.assertEqual(json.loads(self.state.read_text()), {**self.burst, "github": outage})

        self.wall.return_value = RESET - 120
        self.assertEqual(self.tick(), 0)
        self.assertEqual(self.gh_calls(), [])
        self.assertIn("github unavailable (rate limited, HTTP 403; retry after 21:13:30Z)", self.stdout.getvalue())
        self.assertEqual(json.loads(self.state.read_text())["github"], outage)

        self.wall.return_value = RESET + 1
        empty = gh(200, (), json.dumps({"total_count": 0, "workflow_runs": []}))
        no_runners = gh(200, (), json.dumps({"total_count": 0, "runners": []}))
        self.answers = [no_runners, no_runners, empty, empty]
        with patch.dict(module["main"].__globals__, {"workflow_catalog": lambda _checkout: {}}):
            self.assertEqual(self.tick(), 0)
        self.assertEqual(len(self.gh_calls()), 4)
        self.assertIn("decision=wait", self.stdout.getvalue())
        self.assertNotIn("github", json.loads(self.state.read_text()))

    def test_outage_past_the_grace_fails_the_unit(self):
        self.answers = [gh(502), gh(502), gh(502)]
        self.assertEqual(self.tick(), 0)
        self.assertEqual(self.stdout.getvalue(), "decision=wait; github unavailable (HTTP 502)\n")
        self.wall.return_value += 29 * 60
        self.assertEqual(self.tick(), 0)
        self.wall.return_value += 60
        self.assertEqual(self.tick(), 1)
        self.assertEqual(self.stderr.getvalue(), "decision=wait; github unavailable for 30 min (HTTP 502)\n")
        self.assertEqual(len(self.gh_calls()), 1)

    def test_ticks_that_do_not_read_github_keep_waiting_for_the_announced_reset(self):
        outage = {"since": RESET - 900, "until": RESET, "reason": "rate limited, HTTP 403"}
        # A reboot, then a failed WSL status: neither read GitHub, so neither ends the outage.
        self.state.write_text(json.dumps({**self.burst, "boot": "before-reboot", "github": outage}))
        self.assertEqual(self.tick(), 0)
        self.assertEqual(self.gh_calls(), [])
        self.assertEqual(json.loads(self.state.read_text())["github"], outage)
        self.run.side_effect = subprocess.CalledProcessError(255, "ssh", stderr="Host key verification failed.\n")
        self.assertEqual(self.tick(), 1)
        self.assertEqual(json.loads(self.state.read_text())["github"], outage)

    def test_an_answer_from_github_ends_the_outage(self):
        outage = {"since": RESET - 3600, "until": None, "reason": "HTTP 502"}
        self.state.write_text(json.dumps({**self.burst, "github": outage}))
        self.answers = [gh(200, (), json.dumps({"total_count": 0, "runners": []}))] * 2

        def checkout_unreadable(_checkout):
            raise subprocess.CalledProcessError(128, "git")
        with patch.dict(module["main"].__globals__, {"workflow_catalog": checkout_unreadable}):
            self.assertEqual(self.tick(), 1)
        self.assertNotIn("github", json.loads(self.state.read_text()))

    def test_revoked_auth_fails_at_once_and_ends_the_outage(self):
        self.answers = [gh(502), gh(401, (), '{"message": "Bad credentials"}'), gh(502)]
        self.assertEqual(self.tick(), 0)
        self.wall.return_value += 28 * 60
        self.assertEqual(self.tick(), 1)
        self.assertIn("GitHub answered HTTP 401: Bad credentials", self.stderr.getvalue())
        self.assertNotIn("github", json.loads(self.state.read_text()))
        # The next outage starts its own grace instead of inheriting the first one's.
        self.wall.return_value += 2 * 60
        self.assertEqual(self.tick(), 0)


class HeartbeatTest(unittest.TestCase):
    """The admin's live view: one heartbeat per tick, whatever the tick decides, that changes nothing else."""

    def setUp(self):
        directory = self.enterContext(tempfile.TemporaryDirectory())
        self.enterContext(patch.dict(os.environ, {"STATE_DIRECTORY": directory}))
        self.enterContext(redirect_stdout(StringIO()))
        self.stderr = self.enterContext(redirect_stderr(StringIO()))
        self.state = Path(directory, "decision.json")
        self.record = self.state.with_name("heartbeat.json")
        self.state.write_text(json.dumps({"boot": Path("/proc/sys/kernel/random/boot_id").read_text().strip(),
                                          "seen": "off", "lost": 0}))
        self.enterContext(patch.object(module["time"], "monotonic", return_value=1200))
        # A frozen clock: only the saved timestamp keeps heartbeats strictly increasing.
        self.enterContext(patch.object(module["time"], "time", return_value=RESET))
        self.status = subprocess.CompletedProcess("ssh", 0, stdout=STATUS_OFF)
        self.enterContext(patch.object(subprocess, "run", side_effect=lambda args, **_: (
            self.status(args) if callable(self.status) else self.status)))
        self.beats = []

    def beat(self, payload, stamp):
        # Saved before it is sent: a lost answer never makes the next heartbeat a replay.
        self.assertEqual(json.loads(self.record.read_text())["stamp"], stamp)
        self.beats.append((payload, stamp))

    def tick(self, beat=None, claim=None):
        return module["main"](claim=claim, beat=beat or self.beat)

    def test_a_status_only_tick_reports_the_pool_disarmed_and_touches_nothing_else(self):
        before = self.state.read_text()
        self.assertEqual(self.tick(), 0)
        self.assertEqual(self.beats, [({"schema": 1, "armed": False, "state": "off", "active": 0, "configured": 0,
                                        "held": False}, RESET)])
        self.assertFalse(self.state.with_name("armed").exists())
        self.assertFalse(self.state.with_name("notify.json").exists())
        self.assertFalse(self.state.with_name("button.json").exists())
        # The decision state is the one a tick without heartbeat saves.
        after = self.state.read_text()
        self.state.write_text(before)
        self.assertEqual(module["main"](), 0)
        self.assertEqual(self.state.read_text(), after)

    def test_armed_needs_the_armed_file_and_the_claim_transport(self):
        self.state.with_name("armed").touch()
        self.status = subprocess.CompletedProcess(
            "ssh", 0, stdout="WSL burst draining: 2 active slots; operator hold=yes; configured slots=3")
        outage = {"since": RESET - 60, "until": RESET + 600, "reason": "HTTP 502"}
        self.state.write_text(json.dumps({**json.loads(self.state.read_text()), "github": outage}))
        self.assertEqual(self.tick(claim=lambda *_: self.fail("claimed with reports unsent")), 0)
        self.assertEqual(self.tick(), 0)
        self.assertEqual([payload for payload, _ in self.beats], [
            {"schema": 1, "armed": armed, "state": "draining", "active": 2, "configured": 3, "held": True}
            for armed in (True, False)])

    def test_unreachable_and_unreadable_status_report_no_counts(self):
        self.status = subprocess.CalledProcessError(
            255, "ssh", stderr="ssh: connect to host wsl.fleet port 22: Connection timed out\n")

        def fail(_args):
            raise self.failure
        self.failure, self.status = self.status, fail
        self.assertEqual(self.tick(), 0)
        self.failure = subprocess.CalledProcessError(255, "ssh", stderr="Host key verification failed.\n")
        self.assertEqual(self.tick(), 1)
        for stdout in ("WSL burst on: 3 active slots", "WSL burst on: 4 active slots; operator hold=no; configured slots=4"):
            self.status = subprocess.CompletedProcess("ssh", 0, stdout=stdout)
            self.assertEqual(self.tick(), 1)
        self.state.write_text("{")
        self.assertEqual(self.tick(), 1)
        nothing = {"active": None, "configured": None, "held": None}
        self.assertEqual([payload for payload, _ in self.beats], [
            {"schema": 1, "armed": False, "state": state, **nothing}
            for state in ("unreachable", "unknown", "unknown", "unknown", "unknown")])
        self.assertEqual([stamp for _, stamp in self.beats], list(range(RESET, RESET + 5)))

    def test_a_failing_route_is_logged_once_and_changes_nothing(self):
        def absent(payload, stamp):
            self.beat(payload, stamp)
            # What urllib's HTTPError carries for this report: its type and status.
            error = OSError("Not Found")
            error.code = 404
            raise error
        self.assertEqual(self.tick(beat=absent), 0)
        self.assertEqual(self.tick(beat=absent), 0)
        self.assertEqual(self.tick(), 0)
        self.assertEqual(self.stderr.getvalue(), "heartbeat: not sent (OSError 404)\nheartbeat: sent again\n")
        self.assertEqual([stamp for _, stamp in self.beats], [RESET, RESET + 1, RESET + 2])
        # An unreadable record only restarts the timestamps from the clock.
        self.record.write_text("[")
        self.assertEqual(self.tick(), 0)
        self.assertEqual(self.beats[-1][1], RESET)

    def test_a_broken_answer_still_lets_the_notices_go(self):
        import http.client

        def cut(_payload, _stamp):
            raise http.client.IncompleteRead(b"")
        notices = []
        self.status = subprocess.CompletedProcess(
            "ssh", 0, stdout="WSL burst on: 3 active slots; operator hold=no; configured slots=3")
        self.assertEqual(module["main"](send=lambda item, stamp: notices.append(item["cause"]) or (stamp + 1, "1"),
                                        beat=cut), 0)
        self.assertEqual(notices, ["console-start"])
        self.assertEqual(self.stderr.getvalue(), "heartbeat: not sent (IncompleteRead)\n")

    def test_the_heartbeat_is_signed_with_the_event_key_for_its_own_route(self):
        from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
        from cryptography.hazmat.primitives.serialization import Encoding, NoEncryption, PrivateFormat
        key = Ed25519PrivateKey.generate()
        der = key.private_bytes(Encoding.DER, PrivateFormat.PKCS8, NoEncryption())
        credentials = self.state.with_name("event.env")
        credentials.write_text("TYRODE_NOTIFY_URL=https://admin.invalid/api/pc-ci/event\nTYRODE_NOTIFY_KEY_ID=pc-ci\n"
                               f"TYRODE_NOTIFY_PRIVATE_KEY={base64.b64encode(der).decode()}\n")
        sent = []

        class Answer(StringIO):
            def __exit__(self, *_):
                return False

        def urlopen(request, timeout):
            sent.append(request)
            return Answer('{"recorded": true}')
        payload = {"schema": 1, "armed": True, "state": "on", "active": 3, "configured": 3, "held": False}
        with patch.object(urllib.request, "urlopen", urlopen):
            module["signed_beater"](credentials)(payload, RESET + 7)
        [request] = sent
        url = "https://admin.invalid/api/pc-ci/heartbeat"
        self.assertEqual((request.full_url, request.get_method(), json.loads(request.data)), (url, "POST", payload))
        headers = {name.lower(): value for name, value in request.header_items()}
        self.assertEqual((headers["x-socle-key"], headers["x-socle-timestamp"], headers["content-length"]),
                         ("pc-ci", str(RESET + 7), str(len(request.data))))
        key.public_key().verify(base64.b64decode(headers["x-socle-signature"]),
                                f"socle.ingest/v1\n{url}\npc-ci\n{RESET + 7}\n".encode() + request.data)


if __name__ == "__main__":
    unittest.main()
