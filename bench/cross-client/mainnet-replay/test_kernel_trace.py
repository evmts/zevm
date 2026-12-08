import json
from pathlib import Path
import tempfile
import unittest

import scheduler_trace
import sync_trace


class KernelTraceTest(unittest.TestCase):
    def test_concurrent_sync_calls_and_capture_boundaries(self):
        rows = [
            "2 1.000000000: syscalls:sys_exit_fsync:",
            "2 1.000000010: syscalls:sys_enter_fsync:",
            "3 1.000000020: syscalls:sys_enter_fdatasync:",
            "2 1.000000035: syscalls:sys_exit_fsync:",
            "3 1.000000055: syscalls:sys_exit_fdatasync:",
            "3 1.000000060: syscalls:sys_enter_fdatasync:",
        ]
        intervals, result = sync_trace.reduce_events(rows)
        self.assertEqual(len(intervals), 2)
        self.assertEqual(result["sumThreadWallNs"], 60)
        self.assertEqual(result["anyThreadInSyncNs"], 45)
        self.assertEqual(result["unmatchedEntries"], 1)
        self.assertEqual(result["unmatchedExits"], 1)
        with self.assertRaises(ValueError):
            sync_trace.reduce_events([*rows, "PERF_RECORD_LOST"])

    def test_thread_id_reuse_and_disabled_runqueue_accounting(self):
        rows = [{"schedStatsEnabled": 0}]
        for stamp, start, cpu in [(1, 10, 2), (2, 10, 4), (3, 20, 1), (4, 20, 8)]:
            rows.append({
                "monotonicNs": stamp,
                "threads": [{"tid": 7, "startTicks": start, "name": "worker", "cpuNs": cpu, "runnableWaitNs": 0}],
                "pressureTotalUs": {"cpu": {"some": stamp}},
                "readDurationNs": 1,
            })
        with tempfile.TemporaryDirectory() as directory:
            out = Path(directory)
            (out / "scheduler.jsonl").write_text("".join(json.dumps(r) + "\n" for r in rows))
            scheduler_trace.report(out)
            result = json.loads((out / "scheduler-summary.json").read_text())
        self.assertEqual(result["pressureUs"]["cpu"]["some"], 3)
        self.assertEqual([t["cpuNs"] for t in result["observedThreads"]], [7, 2])
        self.assertTrue(all(t["runnableWaitNs"] is None for t in result["observedThreads"]))
