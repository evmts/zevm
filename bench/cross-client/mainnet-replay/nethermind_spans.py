"""Normalize wall-clock spans emitted by the pinned diagnostic Nethermind patch."""

import collections
import json
import re

MARKER = b"EXPB_NM_STAGE "
ANSI = re.compile(rb"\x1b\[[0-9;]*m")
PAYLOAD = {
    "new_payload_handler", "decode_and_start_sender_recovery", "prepare_block_and_tx_root",
    "validate_suggested_block", "suggest_and_await_verdict", "wait_for_validation_verdict",
    "sender_recovery_queue", "sender_recovery_parallel", "sender_recovery_fallback",
}
FORKCHOICE = {
    "forkchoice_handler", "find_head_header", "wait_for_head_commit", "apply_forkchoice",
    "update_main_chain", "notify_pos_switcher", "apply_finalized_safe_heads",
}


def extract(log, output, expected, warmup, start, end):
    heights = {digest: n for n, (digest, _, _) in expected.items()}
    measured = min(expected) + warmup
    rows = []
    handlers = collections.Counter()
    totals = collections.defaultdict(list)
    with log.open("rb") as stream:
        stream.seek(start)
        while stream.tell() < end:
            line = stream.readline()
            if not line or stream.tell() > end:
                raise ValueError("truncated Nethermind source trace")
            if MARKER not in line:
                continue
            clean = ANSI.sub(b"", line)
            fields = clean.split(MARKER, 1)[1].decode().split()
            if len(fields) != 6:
                raise ValueError("invalid Nethermind source trace record")
            digest, stage, stamp, wall, starting_thread, ending_thread = fields
            if digest not in heights or stage not in PAYLOAD | FORKCHOICE:
                raise ValueError(f"unknown hash or stage in Nethermind trace: {digest} {stage}")
            stamp, wall, starting_thread, ending_thread = map(int, (stamp, wall, starting_thread, ending_thread))
            if stamp <= 0 or wall < 0 or min(starting_thread, ending_thread) <= 0:
                raise ValueError("invalid interval in Nethermind source trace")
            n = heights[digest]
            row = {
                "event": "nethermind_stage_timing", "block_number": n, "block_hash": digest,
                "warmup": n < measured,
                "method": "newPayload" if stage in PAYLOAD else "forkchoiceUpdated", "stage": stage,
                "start_monotonic_ns": stamp, "wall_ns": wall,
                "start_managed_thread": starting_thread, "end_managed_thread": ending_thread,
            }
            rows.append(row)
            if stage in ("new_payload_handler", "forkchoice_handler"):
                handlers[n, stage] += 1
            if not row["warmup"]:
                totals[stage].append(wall)
    if any(handlers[n, stage] != 1 for n in expected for stage in ("new_payload_handler", "forkchoice_handler")):
        raise ValueError("expected exactly one newPayload and one forkchoice handler span per input hash")
    with (output / "nethermind-spans.jsonl").open("w") as dest:
        for row in sorted(rows, key=lambda row: (row["block_number"], row["start_monotonic_ns"])):
            dest.write(json.dumps(row, separators=(",", ":")) + "\n")
    report = {
        "clock": "Linux CLOCK_MONOTONIC through Stopwatch.GetTimestamp()",
        "scope": "Inclusive wall intervals. Parallel sender recovery can overlap the Engine handler. Managed thread IDs are distinct from kernel TIDs.",
        "blocks": len(expected), "warmup": warmup,
        "measuredStages": {stage: {"samples": len(values), "sumWallMs": sum(values) / 1e6}
                           for stage, values in sorted(totals.items())},
    }
    (output / "nethermind-span-summary.json").write_text(json.dumps(report, indent=2) + "\n")
