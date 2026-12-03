import runpy
import os
from pathlib import Path
import sys
import unittest
import tempfile
from unittest.mock import patch

module = runpy.run_path(sys.argv.pop())
decide = module["decide"]
occupancy = module["occupancy"]
eligible_events = module["eligible_events"]
eligible_runs = module["eligible_runs"]
has_queued_job = module["has_queued_job"]


class AutoscalerTest(unittest.TestCase):
    def test_three_consecutive_pressure_observations(self):
        pressure = {"saturated": True, "queued": True}
        state, action = decide({}, 120, **pressure)
        self.assertIsNone(action)
        state, action = decide(state, 240, **pressure)
        self.assertIsNone(action)
        self.assertEqual(decide(state, 360, **pressure)[1], "on")
        self.assertIsNone(decide(state, 360, saturated=True, queued=False)[1])
        no_match, action = decide(state, 360, saturated=True)
        self.assertIsNone(action)
        self.assertEqual(decide(no_match, 480, **pressure)[1], "on")
        self.assertIsNone(decide(state, 360, saturated=False, queued=True)[1])
        self.assertIsNone(decide(state, 360, held=True, **pressure)[1])
        self.assertIsNone(decide(state, 360, slots=1, **pressure)[1])
        self.assertIsNone(decide(state, 600, **pressure)[1])

    def test_twenty_minutes_idle_and_busy_resets(self):
        state = {}
        for now in range(120, 1320, 120):
            state, action = decide(state, now, pool_on=True, idle=True)
            self.assertIsNone(action)
        self.assertEqual(decide(state, 1320, pool_on=True, idle=True)[1], "off")
        busy, action = decide(state, 1320, pool_on=True, idle=False)
        self.assertIsNone(action)
        self.assertIsNone(decide(busy, 1440, pool_on=True, idle=True)[1])

    def test_error_clears_observations_but_retains_flip_cooldown(self):
        pressure = {"saturated": True, "queued": True}
        state, action = decide({"last": 200, "pressure": 2, "last_flip": 100},
                               300, observed=False, **pressure)
        self.assertIsNone(action)
        self.assertEqual(state["pressure"], 0)
        self.assertIsNone(state["idle_since"])
        self.assertEqual(state["last_flip"], 100)
        for now in (400, 520, 640, 760, 880, 999):
            state, action = decide(state, now, **pressure)
            self.assertIsNone(action)
        self.assertEqual(decide(state, 1000, **pressure)[1], "on")

    def test_only_online_shared_runners_count(self):
        def runner(name, busy, label="ci-shared", status="online"):
            return {"name": name, "busy": busy, "labels": [{"name": label}], "status": status}

        runners = [runner(f"ci-01-{slot}-1000", True) for slot in range(1, 5)]
        runners += [runner("wsl-merge-1-a1b2", False), runner("ci-01-5-1000", False, "ci-01-light")]
        snapshot = {"total_count": len(runners), "runners": runners}
        self.assertEqual(occupancy(snapshot, 1), (True, True))
        self.assertEqual(occupancy(snapshot, 2), (True, False))
        self.assertEqual(occupancy(snapshot, 0), (True, False))
        runners[0]["busy"] = False
        self.assertEqual(occupancy(snapshot, 1), (False, True))
        runners[4]["busy"] = True
        self.assertEqual(occupancy(snapshot, 1), (False, False))
        runners[4]["status"] = "offline"
        self.assertEqual(occupancy(snapshot, 1), (False, False))
        runners.append(runner("ci-01-1-1001", True))
        with self.assertRaises(ValueError):
            occupancy(snapshot, 1)
        with self.assertRaises(ValueError):
            occupancy({**snapshot, "total_count": len(runners)}, 1)

    def test_trusted_route_and_event_filter(self):
        shared = {"runs-on": ["self-hosted", "ci-shared"], "permissions": {"contents": "read"}}
        host = {"runs-on": ["self-hosted", "ci-01-host"], "permissions": {"issues": "write"}}
        mixed = {"on": ["pull_request", "merge_group", "workflow_dispatch"],
                 "jobs": {"typecheck": shared, "report": host}}
        self.assertEqual(eligible_events(mixed), {"pull_request", "merge_group"})
        self.assertEqual(eligible_events({
            "on": "workflow_dispatch", "jobs": {"capture": shared},
        }), {"workflow_dispatch"})
        for job in (host, {**shared, "environment": "protected"},
                    {**shared, "env": {"BOT": "${{ secrets.CI_BOT }}"}},
                    {**shared, "permissions": {"contents": "write"}}):
            self.assertEqual(eligible_events({"on": "pull_request", "jobs": {"job": job}}), set())

        catalog = {".github/workflows/check.yml": eligible_events(mixed)}
        runs = {"total_count": 4, "workflow_runs": [
            {"id": 1, "path": ".github/workflows/ci-runner-image.yml", "event": "pull_request", "status": "queued"},
            {"id": 2, "path": ".github/workflows/check.yml", "event": "workflow_dispatch", "status": "queued"},
            {"id": 3, "path": ".github/workflows/check.yml", "event": "merge_group", "status": "completed"},
            {"id": 4, "path": ".github/workflows/check.yml@refs/pull/1/merge",
             "event": "pull_request", "status": "in_progress"},
        ]}
        self.assertEqual(eligible_runs(runs, catalog), [4])
        with self.assertRaises(ValueError):
            eligible_runs({**runs, "total_count": 5}, catalog)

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
        jobs["jobs"][-1]["runner_group_id"] = 0
        jobs["jobs"][-1]["status"] = "queued"
        self.assertTrue(has_queued_job(jobs))
        jobs["jobs"][-1]["runner_group_id"] = None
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



if __name__ == "__main__":
    unittest.main()
