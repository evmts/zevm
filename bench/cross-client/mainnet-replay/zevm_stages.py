"""Extract Linux ZEVM diagnostic stages for exactly the post-warmup EXPB blocks."""

import argparse
import json
import os
import re
import tempfile
from bisect import bisect_right
from collections import defaultdict
from pathlib import Path

NP = ("np_preflight", "np_parent_state", "np_materialize", "np_stage_block")
MATERIALIZE = (
    "prepare_transactions", "join_planner_senders", "schedule_prewarm", "start_speculation",
    "ordered_transactions", "drain_helpers", "post_execution", "finish_receipts",
    "compute_state_root", "validate_commitments", "capture_indexes",
)
FC = ("fc_prepare_head", "fc_validate_ancestry", "fc_apply_head", "fc_finalize")
FIELDS = ("event", "method", "stage", "block_number", "block_hash", "start_monotonic_ns", "wall_ns", "thread_cpu_ns", "tid")
COMMON = ("event", "start_monotonic_ns", "wall_ns", "thread_cpu_ns", "tid")
LSM = ("memtable_bytes", "threshold_bytes", "sequence", "background_compaction", "foreground_compactions",
       "flush_columns_ns", "version_lock_ns", "compact_ns", "publish_manifest_ns", "truncate_wal_ns", "l0_backpressure_ns")


def end(row):
    return row["start_monotonic_ns"] + row["wall_ns"]


def interval(rows, names):
    stages = [rows[name] for name in names]
    for first, second in zip(stages, stages[1:]):
        if first["tid"] != second["tid"] or end(first) != second["start_monotonic_ns"]:
            raise ValueError(f"discontinuous caller stages at {second['block_number']}:{second['stage']}")
    return stages[0]["start_monotonic_ns"], end(stages[-1]), stages[0]["tid"]


def clocks(row):
    for key in ("start_monotonic_ns", "wall_ns", "tid", "thread_cpu_ns"):
        value = row[key]
        if key == "thread_cpu_ns" and value is None:
            continue
        if type(value) is not int or value < 0 or (key == "tid" and value == 0):
            raise ValueError(f"invalid {key} in {row['event']}")


def publish(path, records):
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as temp:
        try:
            for row in records:
                temp.write(json.dumps(row, separators=(",", ":")) + "\n")
        except BaseException:
            os.unlink(temp.name)
            raise
    os.replace(temp.name, path)


def extract(log, payloads, warmup, output, storage):
    chain = {}
    with payloads.open() as stream:
        for line in stream:
            block = json.loads(line)["params"][0]
            n, h = int(block["blockNumber"], 16), block["blockHash"]
            if not re.fullmatch(r"0x[0-9a-fA-F]{64}", h):
                raise ValueError(f"invalid payload hash at {n}")
            if chain and (n != previous + 1 or block["parentHash"].lower() != chain[previous]):
                raise ValueError(f"discontinuous input chain at {n}")
            chain[n] = h.lower()
            previous = n
    if not 0 <= warmup < len(chain):
        raise ValueError("warmup must leave at least one measured block")
    measured = dict(list(chain.items())[warmup:])
    grouped = defaultdict(dict)
    disk = []
    with log.open() as stream:
        for line in stream:
            if not line.startswith("{") or not any('"' + event + '"' in line for event in (
                "engine_stage_timing", "lsm_maintenance", "lsm_writer_wait"
            )):
                continue
            row = json.loads(line)
            event = row.get("event")
            if event in ("lsm_maintenance", "lsm_writer_wait"):
                clocks(row)
                extra = LSM if event == "lsm_maintenance" else ("operation",)
                clean = {key: row[key] for key in COMMON + extra}
                if event == "lsm_maintenance":
                    for k in LSM:
                        if k == "background_compaction":
                            if type(clean[k]) is not bool:
                                raise ValueError("invalid background compaction flag")
                        elif type(clean[k]) is not int or clean[k] < 0:
                            raise ValueError(f"invalid LSM metric {k}")
                    if sum(clean[k] for k in LSM if k.endswith("_ns")) != clean["wall_ns"]:
                        raise ValueError("LSM subintervals do not cover maintenance")
                elif clean["operation"] not in ("flush", "write", "delete_range"):
                    raise ValueError(f"unexpected writer operation {clean['operation']}")
                disk.append(clean)
                continue
            if event != "engine_stage_timing" or row["method"] not in ("newPayload", "forkchoiceUpdated"):
                continue
            number = row["block_number"]
            if number not in measured:
                continue
            if row["block_hash"].lower() != measured[number]:
                raise ValueError(f"different block hash at measured height {number}")
            clocks(row)
            group = grouped[number, row["method"]]
            if row["stage"] in group:
                raise ValueError(f"duplicate stage {number}:{row['stage']}")
            group[row["stage"]] = {k: row[k] for k in FIELDS}

    bounds = []
    records = []
    for n, h in measured.items():
        for method, outer, parent in (("newPayload", NP, "np_materialize"), ("forkchoiceUpdated", FC, "fc_finalize")):
            rows = grouped[n, method]
            inner = MATERIALIZE if method == "newPayload" else (
                "fc_write_durable_pointers" if "fc_write_durable_pointers" in rows else "fc_write_pointers",
                "fc_persist_policy" if "fc_persist_policy" in rows else "fc_drain_fallback",
            )
            if set(rows) != set(outer + inner):
                raise ValueError(f"stage coverage mismatch {n}:{method}, missing={set(outer + inner) - set(rows)}, unexpected={set(rows) - set(outer + inner)}")
            start, stop, tid = interval(rows, outer)
            sub_start, sub_end, sub_tid = interval(rows, inner)
            if not (tid == sub_tid and rows[parent]["start_monotonic_ns"] <= sub_start <= sub_end <= end(rows[parent])):
                raise ValueError(f"nested timing escaped its parent at {n}:{method}")
            if bounds and start < bounds[-1][1]:
                raise ValueError(f"overlapping Engine requests on the sequential workload at {n}:{method}")
            bounds.append((start, stop, n, h, method, tid))
            records.extend(rows[stage] for stage in outer + inner)
    stops = [entry[1] for entry in bounds]
    storage_rows = []
    for row in sorted(disk, key=lambda item: item["start_monotonic_ns"]):
        start, stop = row["start_monotonic_ns"], end(row)
        if stop <= bounds[0][0] or start >= stops[-1]:
            continue
        intersections = []
        for i in range(bisect_right(stops, start), len(bounds)):
            begin, finish, n, h, method, tid = bounds[i]
            if begin >= stop:
                break
            intersections.append({"block_number": n, "block_hash": h, "method": method,
                                  "same_thread": tid == row["tid"], "overlap_ns": min(stop, finish) - max(start, begin)})
        storage_rows.append(dict(row, overlapping_intervals=intersections))
    publish(output, records)
    publish(storage, storage_rows)
    return len(measured), len(records), len(storage_rows)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--process-log", required=True, type=Path)
    parser.add_argument("--payloads", required=True, type=Path)
    parser.add_argument("--warmup", required=True, type=int)
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--storage-out", type=Path)
    args = parser.parse_args()
    counts = extract(args.process_log, args.payloads, args.warmup, args.out,
                     args.storage_out or args.out.with_name("zevm-storage-stages.jsonl"))
    print(f"Verified {counts[0]} blocks, {counts[1]} Engine intervals and {counts[2]} storage records")
