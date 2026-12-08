import json
import tempfile
import unittest
from pathlib import Path

import zevm_stages as stages


class StageExtraction(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.hash = "0x" + "ab" * 32
        self.payloads = self.root / "payloads.jsonl"
        self.payloads.write_text(json.dumps({"params": [{"blockNumber": "0x1", "blockHash": self.hash}]}))
        self.rows = []
        for method, names, times in (
            ("newPayload", stages.NP, [1, 2, 3, 30, 35]),
            ("newPayload", stages.MATERIALIZE, range(5, 17)),
            ("forkchoiceUpdated", stages.FC, [40, 41, 42, 43, 60]),
            ("forkchoiceUpdated", ("fc_write_durable_pointers", "fc_persist_policy"), [44, 46, 48]),
        ):
            for stage, start, stop in zip(names, times, times[1:]):
                self.rows.append({"event": "engine_stage_timing", "method": method, "stage": stage,
                                  "block_number": 1, "block_hash": self.hash, "start_monotonic_ns": start,
                                  "wall_ns": stop - start, "thread_cpu_ns": 1, "tid": 9, "unrelated": "private"})
        self.rows.append({"event": "lsm_writer_wait", "start_monotonic_ns": 32,
                          "wall_ns": 10, "thread_cpu_ns": 0, "tid": 5, "operation": "write"})

    def run_extractor(self):
        log = self.root / "process.log"
        log.write_text("\n".join(map(json.dumps, self.rows)))
        return stages.extract(log, self.payloads, 0, self.root / "stages", self.root / "storage")

    def test_cross_request_storage_work_and_allowlist(self):
        self.assertEqual(self.run_extractor(), (1, 21, 1))
        output = json.loads((self.root / "storage").read_text())
        self.assertEqual([i["overlap_ns"] for i in output["overlapping_intervals"]], [3, 2])
        self.assertFalse(any(i["same_thread"] for i in output["overlapping_intervals"]))
        self.assertNotIn("private", (self.root / "stages").read_text())

    def test_mismatched_hash_fails_before_publication(self):
        self.rows[0]["block_hash"] = "0x" + "cd" * 32
        with self.assertRaisesRegex(ValueError, "different block hash"):
            self.run_extractor()
        self.assertFalse((self.root / "stages").exists())

    def test_duplicate_or_missing_or_discontinuous_stages_fail(self):
        self.rows.append(self.rows[0])
        with self.assertRaisesRegex(ValueError, "duplicate"):
            self.run_extractor()
        self.rows.pop()
        first = self.rows.pop(0)
        with self.assertRaisesRegex(ValueError, "coverage mismatch"):
            self.run_extractor()
        first["wall_ns"] += 1
        self.rows.insert(0, first)
        with self.assertRaisesRegex(ValueError, "discontinuous caller"):
            self.run_extractor()


if __name__ == "__main__":
    unittest.main()
