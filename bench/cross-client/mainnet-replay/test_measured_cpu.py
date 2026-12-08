import unittest
from measured_cpu import analyze


class MeasuredCpuTest(unittest.TestCase):
    def test_uncertain_edges_account_for_reads_and_partial_compiles(self):
        samples = [{"unixNs": i * 20, "monotonicNs": i * 20, "readDurationNs": 2,
                    "processCpuTicks": i * 2, "threads": []} for i in range(5)]
        events = [{"startMonotonicNs": a, "endMonotonicNs": b, "cpuNs": cpu}
                  for a, b, cpu in [(4, 10, 1), (12, 24, 7), (30, 49, 10), (58, 73, 9)]]
        compiler = {"count": 4, "cpuNs": 27, "intervals": events}
        result = analyze(samples, 15, 65, 100, compiler)
        self.assertEqual(result["processCpu"], {"minimumSeconds": 0.04, "maximumSeconds": 0.08})
        self.assertEqual(result["observedCompletedEvmCodegenCpu"], {"minimumSeconds": 10e-9, "maximumSeconds": 26e-9})
        with self.assertRaisesRegex(ValueError, "bracket"):
            analyze(samples, 1, 65, 100, compiler)
