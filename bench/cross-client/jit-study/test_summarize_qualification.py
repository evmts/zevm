import json
import tempfile
import unittest
from pathlib import Path

from summarize_qualification import summarize


class TimingQualification(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.path = Path(folder.name) / "receipt.json"
        self.canonical = {"verifiedHeaders": 32, "tip": "expected"}
        self.inputs = {
            "payloads.jsonl": "34f1014b742a15c67eca87fefd135e59d6b31c3d3caab34eaf1da546beeb4e5a",
            "fcus.jsonl": "62aa8160540734eaa390b685d63c27e185eef1f602c9157094b8d58a9f7098ba",
        }
        self.oracle = {"afterColdReopen": True, "canonical": self.canonical, "inputsSha256": self.inputs}
        self.trial = {
            "series": "example-q1", "binarySha256": "exe",
            "canonical": self.canonical, "inputSha256": self.inputs, "coldReopenVerifiedHeaders": 32,
            "driverCpus": [30, 31], "clientCpus": [24, 25], "warmupBlocks": 4, "speculative": "1",
            "throughput": 100, "newPayloadSeconds": 0.1, "iterationSeconds": 0.2,
            "cpuIncludingWarmup": {"userCpuSeconds": .2, "systemCpuSeconds": .1, "clockTicksPerSecond": 100},
        }

    def test_valid_round_retains_time_and_cpu_scopes(self):
        self.path.write_text(json.dumps(self.trial))
        result = summarize([self.path], self.oracle)
        row = result["byClientExecutableSha256"]["exe"]["trials"][0]
        self.assertEqual(28, result["measuredBlocks"])
        self.assertEqual(100, row["newPayloadMs"])
        self.assertEqual(.3, row["processCpuSecondsIncludingWarmup"])

    def test_detect_mismatched_or_duplicate_rounds(self):
        for patch in ({"canonical": {}}, {"diagnosticLedger": True}, {"inputSha256": {}}):
            with self.subTest(patch=patch):
                self.path.write_text(json.dumps(self.trial | patch))
                with self.assertRaises(ValueError):
                    summarize([self.path], self.oracle)
        self.path.write_text(json.dumps(self.trial))
        with self.assertRaises(ValueError):
            summarize([self.path, self.path], self.oracle)


if __name__ == "__main__":
    unittest.main()
