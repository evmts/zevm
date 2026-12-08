import copy
import io
import hashlib
import json
from pathlib import Path
import tempfile
import unittest

import maintenance_profile
import paired_sender
import paired_sync
import paired_trace as trace


class SenderOverlapTests(unittest.TestCase):
    def test_intersections_exclude_queue_and_worker_tail(self):
        worker = (100, 250)
        self.assertEqual(paired_sender.overlap(worker, (25, 100)), 0)
        self.assertEqual(paired_sender.overlap(worker, (80, 180)), 80)
        self.assertEqual(paired_sender.overlap(worker, (200, 230)), 30)
        self.assertEqual(paired_sender.overlap(worker, (250, 300)), 0)

    def test_rejects_mismatched_blocks_or_summary(self):
        with self.assertRaisesRegex(ValueError, "sequence"):
            paired_sender.summarize([{"height": 3}], {"firstMeasured": 1, "lastMeasured": 1})
        with self.assertRaisesRegex(ValueError, "elapsed"):
            paired_sender.summarize(
                [{"height": 1, "zevm": {"newPayloadMs": 1}}],
                {
                    "firstMeasured": 1,
                    "lastMeasured": 1,
                    "elapsedSeconds": {"zevm": {"newPayload": 2}},
                },
            )


class PerBlockTimingTests(unittest.TestCase):
    def setUp(self):
        self.block = {
            "height": 41,
            "hash": "0x" + "a" * 64,
            "gas": 42000,
            "methods": ["engine_newPayloadV3", "engine_forkchoiceUpdatedV3"],
        }
        payload = {"kind": "newPayload", "jrpc_method": "engine_newPayloadV3"}
        tagged = {**payload, "jrpc_id": "41", "gas_used": "42000"}
        self.events = [
            (10_000_000, "newPayload", 2.0, payload),
            (10_300_000, "expb_slowest_payloads", 2.0, tagged),
            (10_400_000, "expb_slowest_processing", 1.8, tagged),
            (
                12_000_000,
                "forkchoiceUpdated",
                1.0,
                {"kind": "forkchoiceUpdated", "jrpc_method": "engine_forkchoiceUpdatedV3"},
            ),
            (12_100_000, "iteration_duration", 5.0, {}),
        ]

    def test_matches_height_gas_and_request_time(self):
        rows = trace.match_points(self.events, [self.block])
        self.assertEqual(
            (rows[0]["newPayloadMs"], rows[0]["newPayloadTtfbMs"], rows[0]["forkchoiceUpdatedMs"]),
            (2.0, 1.8, 1.0),
        )
        self.assertEqual(
            trace.nanoseconds("2026-01-02T03:04:05.000123Z")
            - trace.nanoseconds("2026-01-02T03:04:05.000122999Z"),
            1,
        )

    def test_refuses_changed_id_gas_missing_or_swapped_phase(self):
        for mutation in ("id", "gas", "missing", "swapped", "overlap", "duration"):
            with self.subTest(mutation=mutation):
                events = copy.deepcopy(self.events)
                if mutation == "id":
                    events[1][3]["jrpc_id"] = "40"
                if mutation == "gas":
                    events[1][3]["gas_used"] = "41999"
                if mutation == "missing":
                    del events[3]
                if mutation == "swapped":
                    events[3], events[4] = events[4], events[3]
                if mutation == "overlap":
                    events[3] = (11_000_000, *events[3][1:])
                if mutation == "duration":
                    events[0] = (events[0][0], events[0][1], 1.9, events[0][3])
                with self.assertRaises(ValueError):
                    trace.match_points(events, [self.block])

    def test_rejects_wrong_client_or_failed_check(self):
        for metric, tags, value in [
            (
                "http_req_duration",
                {"kind": "newPayload", "client_type": "nethermind", "status": "200"},
                1,
            ),
            ("checks", {"client_type": "zevm", "check": "payload_status_valid"}, 0),
        ]:
            with self.subTest(metric=metric):
                row = {
                    "metric": metric,
                    "type": "Point",
                    "data": {
                        "tags": {"scenario": "replay", **tags},
                        "value": value,
                        "time": "2026-01-01T00:00:00Z",
                    },
                }
                with self.assertRaises(ValueError):
                    trace.collect_points(io.StringIO(json.dumps(row)), "zevm")

    def test_native_joins_require_matching_hash_and_expose_partial_coverage(self):
        rows = [
            {**self.block, "nethermind": {}, "zevm": {}},
            {**self.block, "height": 42, "nethermind": {}, "zevm": {}},
        ]
        ev = {
            "msg": "Slow block",
            "block": {"number": 41, "hash": self.block["hash"]},
            "timing": {"total_ms": 3.1, "execution_ms": 2.2},
        }
        with tempfile.TemporaryDirectory() as directory:
            p = Path(directory) / "stages"
            p.write_text(json.dumps(ev))
            summary = trace.join_stages(p, "nethermind", rows)
            self.assertEqual(summary["coveredBlocks"], 1)
            self.assertEqual(summary["stage"]["total_ms"]["wallSumMs"], 3.1)
            self.assertEqual(summary["stage"]["execution_ms"]["wallSumMs"], 2.2)
            ev["block"]["hash"] = "0x" + "b" * 64
            p.write_text(json.dumps(ev))
            with self.assertRaises(ValueError):
                trace.join_stages(p, "nethermind", rows)
            event = {
                "event": "engine_stage_timing",
                "block_number": 41,
                "block_hash": self.block["hash"],
                "method": "forkchoiceUpdated",
                "stage": "fc_finalize",
                "start_monotonic_ns": 100,
                "wall_ns": 1000000,
                "thread_cpu_ns": None,
                "tid": 21,
            }
            p.write_text(json.dumps(event) + "\nEXPB_UNIT_EXIT success exited 0\n")
            stages = trace.join_stages(p, "zevm", rows)["stage"]["forkchoiceUpdated/fc_finalize"]
            self.assertEqual(stages["wallSumMs"], 1)
            self.assertNotIn("callingThreadCpuSumMs", stages)

    def test_sync_overlap_unions_threads_and_rejects_clock_steps(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            (folder / "sync-summary.json").write_text(
                json.dumps(
                    {
                        "clock": "CLOCK_MONOTONIC",
                        "pairs": 2,
                        "anyThreadInSyncNs": 9_000_000,
                        "unmatchedEntries": 0,
                        "unmatchedExits": 0,
                    }
                )
            )
            (folder / "sync-intervals.jsonl").write_text(
                "\n".join(
                    json.dumps({"startNs": a, "endNs": b, "call": "fsync"})
                    for a, b in [(1_000_000, 6_000_000), (5_000_000, 10_000_000)]
                )
            )
            sched = folder / "scheduler.jsonl"
            sched.write_text(
                '{"monotonicNs":0,"unixNs":10000000}\n{"monotonicNs":20000000,"unixNs":30000000}\n'
            )
            rpc = {
                "newPayloadEndUnixNs": 21_000_000,
                "newPayloadMs": 9.0,
                "forkchoiceUpdatedEndUnixNs": 31_000_000,
                "forkchoiceUpdatedMs": 1.0,
            }
            blocks = [{"zevm": rpc}]
            result = paired_sync.join(folder, blocks, "zevm")
            self.assertEqual(rpc["newPayloadSyncOverlap"], {"overlapMs": 8, "overlappingCalls": 2})
            self.assertEqual(result["phases"]["forkchoiceUpdated"]["coveredBlocks"], 0)
            sched.write_text(
                '{"monotonicNs":0,"unixNs":10000000}\n{"monotonicNs":20000000,"unixNs":40000000}\n'
            )
            with self.assertRaisesRegex(ValueError, "1 ms"):
                paired_sync.join(folder, blocks, "zevm")

    def test_managed_spans_use_block_identity_and_exclude_warmup(self):
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / "nethermind-spans.jsonl"
            record = {
                "event": "nethermind_stage_timing",
                "warmup": False,
                "block_number": 41,
                "block_hash": self.block["hash"],
                "stage": "wait_for_head_commit",
                "method": "forkchoiceUpdated",
                "wall_ns": 2_000_000,
                "start_monotonic_ns": 100,
                "start_managed_thread": 3,
                "end_managed_thread": 6,
            }
            src.write_text(
                json.dumps({**record, "block_number": 40, "warmup": True})
                + "\n"
                + json.dumps(record)
            )
            blocks = [{**self.block, "nethermind": {}}]
            result = trace.join_nethermind_spans(src, blocks)
            self.assertEqual(result["coveredBlocks"], 1)
            self.assertEqual(
                result["stage"]["forkchoiceUpdated/wait_for_head_commit"]["wallSumMs"], 2.0
            )
            self.assertNotIn(
                "callingThreadCpuSumMs", result["stage"]["forkchoiceUpdated/wait_for_head_commit"]
            )
            src.write_text(json.dumps({**record, "block_hash": "0x" + "c" * 64}))
            with self.assertRaises(ValueError):
                trace.join_nethermind_spans(src, blocks)

    def test_explicit_perf_clock_and_symbolized_stacks_must_agree(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            paired = root / "blocks"
            perf = root / "perf"
            attributes = root / "attributes"
            native = {
                "event": "lsm_maintenance",
                "sameThread": True,
                "wall_ns": 400_000_000,
                "start_monotonic_ns": 1_000_000_000,
                "method": "newPayload",
                "tid": 7,
            }
            paired.write_text(
                json.dumps(
                    {
                        "height": 41,
                        "hash": self.block["hash"],
                        "zevm": {"nativeStorage": [native], "newPayloadMs": 404},
                        "nethermind": {"newPayloadMs": 20},
                    }
                )
            )
            attributes.write_text("cpu-clock:u: type: 1, use_clockid: 1, clockid: 1")
            frames = "        aabb someChecksum (inlined)\n        abcd lsm.native_flat_kv.NativeFlatKv.flushColumn (inlined)\n        ccdd lsm.native_flat_kv.NativeFlatKv.maintain (/zevm)\n"
            perf.write_text("   7  1.100000000: cpu-clock:u: \n" + frames)
            result = maintenance_profile.profile(paired, perf, attributes, 200)
            self.assertEqual(result["clock"], "CLOCK_MONOTONIC")
            self.assertEqual(result["events"][0]["windowStacks"]["samples"], 1)
            perf.write_text("   7  2.100000000: cpu-clock:u: \n" + frames)
            with self.assertRaisesRegex(ValueError, "perf clock"):
                maintenance_profile.profile(paired, perf, attributes, 200)

    def test_parent_chain_and_forkchoice_are_checked_before_indexing(self):
        parent = "0x" + "0" * 64
        hashes = [parent, "0x" + "1" * 64, "0x" + "2" * 64]
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            requests = []
            choices = []
            for n in (1, 2):
                block = {
                    "parentHash": hashes[n - 1],
                    "blockNumber": hex(n),
                    "blockHash": hashes[n],
                    "gasUsed": hex(21000),
                    "transactions": ["0xab"],
                    "stateRoot": hashes[n],
                    "receiptsRoot": hashes[n],
                }
                requests.append({"id": n, "method": "engine_newPayloadV3", "params": [block]})
                choices.append(
                    {
                        "id": n,
                        "method": "engine_forkchoiceUpdatedV3",
                        "params": [{"headBlockHash": hashes[n]}],
                    }
                )
            manifest = {
                "parent": parent,
                "lastHash": hashes[-1],
                "lastStateRoot": hashes[-1],
                "lastReceiptsRoot": hashes[-1],
                "first": 1,
                "last": 2,
                "gas": 42000,
                "transactions": 2,
                "sha256": {},
            }
            for attempt in ("original", "wrong-head", "broken-link"):
                if attempt == "wrong-head":
                    choices[0]["params"][0]["headBlockHash"] = hashes[2]
                if attempt == "broken-link":
                    choices[0]["params"][0]["headBlockHash"] = hashes[1]
                    requests[1]["params"][0]["parentHash"] = parent
                for name, content in [("payloads.jsonl", requests), ("fcus.jsonl", choices)]:
                    file = folder / name
                    file.write_text("\n".join(map(json.dumps, content)) + "\n")
                    manifest["sha256"][name] = hashlib.sha256(file.read_bytes()).hexdigest()
                (folder / "manifest.json").write_text(json.dumps(manifest))
                if attempt == "original":
                    self.assertEqual(
                        [b["hash"] for b in trace.make_index(folder)["blocks"]], hashes[1:]
                    )
                else:
                    with self.assertRaises(ValueError):
                        trace.make_index(folder)

    def test_modified_index_refused_before_reading_results(self):
        with self.assertRaisesRegex(ValueError, "checksum"):
            trace.compare({"blocks": [], "blocksSha256": trace.projection_digest([self.block])}, [])


if __name__ == "__main__":
    unittest.main()
