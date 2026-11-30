import runpy
import sys
import unittest

module = runpy.run_path(sys.argv.pop())
decide = module["decide"]
occupancy = module["occupancy"]
eligible_events = module["eligible_events"]
has_backlog = module["has_backlog"]


class AutoscalerTest(unittest.TestCase):
    def test_three_consecutive_pressure_observations(self):
        pressure = {"saturated": True, "queued": True}
        state, action = decide({}, 120, **pressure)
        self.assertIsNone(action)
        state, action = decide(state, 240, **pressure)
        self.assertIsNone(action)
        self.assertEqual(decide(state, 360, **pressure)[1], "on")
        self.assertIsNone(decide(state, 360, saturated=True, queued=False)[1])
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
        runs = {"workflow_runs": [
            {"path": ".github/workflows/ci-runner-image.yml", "event": "pull_request", "status": "queued"},
            {"path": ".github/workflows/check.yml", "event": "workflow_dispatch", "status": "queued"},
            {"path": ".github/workflows/check.yml", "event": "merge_group", "status": "completed"},
        ]}
        self.assertFalse(has_backlog(runs, catalog))
        runs["workflow_runs"].append(
            {"path": ".github/workflows/check.yml@refs/pull/1/merge",
             "event": "pull_request", "status": "in_progress"},
        )
        self.assertTrue(has_backlog(runs, catalog))



if __name__ == "__main__":
    unittest.main()
