import json
from pathlib import Path
import tempfile
import unittest

import scheduler_trace
import stage_waits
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

    def test_sleep_site_handles_kernel_visibility(self):
        with tempfile.TemporaryDirectory() as directory:
            task = Path(directory)
            self.assertEqual(scheduler_trace.sleep_site(task), "<unavailable>")
            for value, expected in (("0", "<unresolved>"), ("", "<unresolved>"), ("io_schedule", "io_schedule")):
                (task / "wchan").write_text(value)
                self.assertEqual(scheduler_trace.sleep_site(task), expected)

    def test_scheduler_join_excludes_boundary_reads_and_clr_managed_thread_ids(self):
        span = dict(method="newPayload", stage="validating", start_monotonic_ns=100, wall_ns=100)
        threads = [dict(tid=7, state="S", wchan="futex_wait"), dict(tid=9, state="D")]
        samples = [dict(monotonicNs=start, readDurationNs=3, threads=threads, processCpuTicks=start,
                        storageReadBytes=start*2, storageWriteBytes=start*3,
                        pressureTotalUs={"io": {"full": start*4}}) for start in (98, 100, 196, 199, 200)]
        block = dict(height=1, zevm={"nativeStages": [dict(span, tid=7)]},
                     nethermind={"nativeSpans": [dict(span, start_managed_thread=7)]})
        for client in ("zevm", "nethermind"):
            row = stage_waits.measure([block], client, samples)["newPayload/validating"]
            self.assertEqual(row["spanSamples"], 2)
            self.assertEqual(row["sampledHeights"], 1)
            self.assertEqual(row["withinSpan"], dict(pairs=1, observedNs=96, processCpuTicks=96,
                                                     storageReadBytes=192, storageWriteBytes=288,
                                                     cgroupPressureUs={"io/full": 384}))
            self.assertEqual(row["processSleepSites"], {"S/futex_wait": 2, "D/<unrecorded>": 2})
            if client == "zevm":
                self.assertEqual(row["callerSleepSites"], {"S/futex_wait": 2})
            else:
                self.assertNotIn("callerSleepSites", row)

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
