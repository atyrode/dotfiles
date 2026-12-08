from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import unittest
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

    def assert_status_waits(self, error):
        original = json.loads(self.state.read_text())
        self.run.side_effect = error
        self.assertEqual(self.main(), 0)
        self.assertEqual(self.stdout.getvalue(), "wsl unreachable; decision=wait\n")
        self.assertEqual(self.stderr.getvalue(), "")
        self.assertEqual([call.args[0][-1] for call in self.run.call_args_list], ["status"])
        self.assertEqual(json.loads(self.state.read_text()), {
            **original, "last": 1200, "pressure": 0, "idle_since": None,
        })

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
        ))

    def test_status_connect_error_waits_and_resets_observations(self):
        self.assert_status_waits(subprocess.CalledProcessError(
            255, "ssh", stderr=(
                "debug1: Connecting to wsl.fleet [fd00::1] port 22.\n"
                "ssh: connect to host wsl.fleet port 22: No route to host\n"
            ),
        ))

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

    def test_failed_on_toggle_is_a_failure_and_starts_cooldown(self):
        self.run.side_effect = (
            subprocess.CompletedProcess(
                "ssh", 0, stdout="WSL burst off: 0 active slots; operator hold=no; configured slots=1",
            ),
            subprocess.TimeoutExpired("ssh", 900),
        )
        workflow = ".github/workflows/shared.yml"
        responses = {
            "runners?per_page=100": {"total_count": 4, "runners": [
                {"name": f"ci-01-{i}-1", "status": "online", "labels": [{"name": "ci-shared"}], "busy": True}
                for i in range(1, 5)
            ]},
            "runs?status=queued&per_page=100": {"total_count": 1, "workflow_runs": [
                {"id": 8, "status": "queued", "event": "pull_request", "path": workflow},
            ]},
            "runs?status=in_progress&per_page=100": {"total_count": 0, "workflow_runs": []},
            "runs/8/jobs?filter=latest&per_page=100": {"total_count": 1, "jobs": [
                {"status": "queued", "labels": ["ci-shared"], "runner_group_id": 0, "runner_group_name": ""},
            ]},
        }
        with patch.dict(self.main.__globals__, {
            "api": responses.__getitem__, "workflow_catalog": lambda _checkout: {workflow: {"pull_request"}},
        }):
            self.assertEqual(self.main(), 1)
        self.assertEqual([call.args[0][-1] for call in self.run.call_args_list], ["status", "on"])
        self.assertNotIn("wsl unreachable", self.stdout.getvalue())
        self.assertEqual(json.loads(self.state.read_text())["last_flip"], 1200)

    def test_inventory_over_one_page_is_read_whole_and_a_jobless_run_is_skipped(self):
        self.run.side_effect = (
            subprocess.CompletedProcess(
                "ssh", 0, stdout="WSL burst off: 0 active slots; operator hold=no; configured slots=0",
            ),
            subprocess.CompletedProcess("ssh", 0, stdout="WSL burst on: 3 active slots; operator hold=no; configured slots=3"),
        )
        workflow = ".github/workflows/shared.yml"
        queued = [{"id": 100 + i, "status": "queued", "event": "pull_request", "path": workflow} for i in range(100)]
        responses = {
            "runners?per_page=100": {"total_count": 4, "runners": [
                {"name": f"ci-01-{i}-1", "status": "online", "labels": [{"name": "ci-shared"}], "busy": True}
                for i in range(1, 5)
            ]},
            # 101 queued runs: the second page holds the last one.
            "runs?status=queued&per_page=100": {"total_count": 101, "workflow_runs": queued},
            "runs?status=queued&per_page=100&page=2": {"total_count": 101, "workflow_runs": [
                {"id": 8, "status": "queued", "event": "pull_request", "path": workflow},
            ]},
            "runs?status=in_progress&per_page=100": {"total_count": 0, "workflow_runs": []},
            # Run 8, left queued by GitHub, never published a job; run 100 waits for a shared runner.
            "runs/8/jobs?filter=latest&per_page=100": {"total_count": 0, "jobs": []},
            "runs/100/jobs?filter=latest&per_page=100": {"total_count": 1, "jobs": [
                {"status": "queued", "labels": ["ci-shared"], "runner_group_id": 0, "runner_group_name": ""},
            ]},
        }
        with patch.dict(self.main.__globals__, {
            "api": responses.__getitem__, "workflow_catalog": lambda _checkout: {workflow: {"pull_request"}},
        }):
            self.assertEqual(self.main(), 0)
        self.assertEqual([call.args[0][-1] for call in self.run.call_args_list], ["status", "on"])
        self.assertIn("sampled-run=100; queued-shared=True", self.stdout.getvalue())

    def test_a_listing_that_moves_between_pages_is_not_complete(self):
        api_all = self.main.__globals__["api_all"]
        first = [{"id": i} for i in range(100)]
        for second in (
            # One run finished between the reads: the count moved.
            {"total_count": 100, "workflow_runs": [{"id": 100}]},
            # One run started and another finished: the count held, but page two repeats the last item of page one.
            {"total_count": 101, "workflow_runs": [{"id": 99}]},
        ):
            pages = {"runs?x": {"total_count": 101, "workflow_runs": first}, "runs?x&page=2": second}
            with self.subTest(second=second), patch.dict(self.main.__globals__, {"api": pages.__getitem__}):
                with self.assertRaises(ValueError):
                    api_all("runs?x", "workflow_runs")


if __name__ == "__main__":
    unittest.main()
