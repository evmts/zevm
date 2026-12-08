import unittest

import compiler_threads


class CompilerThreadTests(unittest.TestCase):
    def test_window_and_thread_identity(self):
        windows = [(10, 30), (40, 60)]
        calls = [
            {"tid": tid, "startMonotonicNs": a, "endMonotonicNs": b, "cpuNs": 2}
            for tid, a, b in [
                (4, 1, 3), (4, 12, 20), (4, 42, 50),
                (5, 13, 21), (6, 29, 31), (7, 64, 66), (8, 75, 77),
            ]
        ]
        report = compiler_threads.group(calls, windows, (8, 70), 1)
        self.assertEqual(report["alsoSeenBeforeMeasurement"], 1)
        self.assertEqual(report["observedCompilerTids"], 2)
        self.assertEqual(report["unassignedEventsInWindow"], 2)
        self.assertEqual(report["byNumberOfMeasuredBlocks"][2]["codegenCpuNs"], 4)
        self.assertEqual(report["byNumberOfMeasuredBlocks"][1]["codegenCalls"], 1)

    def test_ambiguous_overlapping_payloads_are_rejected(self):
        with self.assertRaisesRegex(ValueError, "overlap"):
            compiler_threads.group(
                [{"tid": 1, "startMonotonicNs": 12, "endMonotonicNs": 15, "cpuNs": 2}],
                [(0, 17), (10, 20)], (0, 25), 1,
            )
