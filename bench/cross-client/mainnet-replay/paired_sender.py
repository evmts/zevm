"""Measure sender recovery overlap inside hash-joined source-patched Engine spans."""

import argparse
import json
from collections import Counter, defaultdict
from math import isclose
from pathlib import Path


def window(span):
    start = span["start_monotonic_ns"]
    return start, start + span["wall_ns"]


def overlap(left, right):
    return max(0, min(left[1], right[1]) - max(left[0], right[0]))


def summarize(rows, report):
    overlaps = Counter()
    boundaries = Counter()
    stages = Counter()
    gaps = defaultdict(list)
    expected_heights = range(report["firstMeasured"], report["lastMeasured"] + 1)
    if [row["height"] for row in rows] != list(expected_heights):
        raise ValueError("measured block sequence disagrees with paired summary")
    for client in ("zevm", "nethermind"):
        for method in ("newPayload", "forkchoiceUpdated"):
            elapsed = sum(row[client][method + "Ms"] for row in rows) / 1000
            if not isclose(
                elapsed, report["elapsedSeconds"][client][method], rel_tol=0, abs_tol=1e-9
            ):
                raise ValueError(f"{client} {method} elapsed time disagrees with paired summary")
    for row in rows:
        records = row["nethermind"]["nativeSpans"]
        native = {span["stage"]: window(span) for span in records}
        if len(native) != len(records):
            raise ValueError(f"multiple spans of the same stage at height {row['height']}")
        sender = native.get("sender_recovery_parallel")
        for stage, interval in native.items():
            stages[stage] += 1
            if sender is None:
                continue
            if stage in {
                "new_payload_handler",
                "prepare_block_and_tx_root",
                "validate_suggested_block",
                "suggest_and_await_verdict",
                "wait_for_validation_verdict",
                "decode_and_start_sender_recovery",
                "sender_recovery_parallel",
                "sender_recovery_queue",
            }:
                overlaps[stage] += overlap(sender, interval)
            if stage in {
                "prepare_block_and_tx_root",
                "validate_suggested_block",
                "wait_for_validation_verdict",
                "new_payload_handler",
            }:
                for name, edge in zip(("start", "end"), interval):
                    boundaries[(stage, name, "ended")] += sender[1] <= edge
                    boundaries[(stage, name, "active")] += sender[0] <= edge < sender[1]
                    boundaries[(stage, name, "pending")] += edge < sender[0]
        for client, diagnostics in (("nethermind", records), ("zevm", row["zevm"]["nativeStages"])):
            offset = report["syncOverlap"][client]["medianRealtimeMinusMonotonicNs"]
            for method in ("newPayload", "forkchoiceUpdated"):
                if row[client].get(method + "SyncOverlap") is None:
                    continue
                selected = [window(span) for span in diagnostics if span["method"] == method]
                if client == "nethermind":
                    selected = [
                        native[
                            "new_payload_handler"
                            if method == "newPayload"
                            else "forkchoice_handler"
                        ]
                    ]
                rpc_end = row[client][method + "EndUnixNs"]
                rpc_start = rpc_end - round(row[client][method + "Ms"] * 1_000_000)
                gaps[(client, method, "afterHttpStart")].append(
                    min(i[0] for i in selected) + offset - rpc_start
                )
                gaps[(client, method, "beforeHttpEnd")].append(
                    rpc_end - max(i[1] for i in selected) - offset
                )
    if len(rows) != report["elapsedSeconds"]["blocks"]:
        raise ValueError("measured block count disagrees with paired summary")
    return {
        "blocks": len(rows),
        "sourceRounds": report["rounds"],
        "stages": stages,
        "senderRecoveryFallbackBlocks": stages["sender_recovery_fallback"],
        "blocksWithoutParallelRecovery": len(rows) - stages["sender_recovery_parallel"],
        "senderRecoveryWallOverlapMs": {k: ns / 1_000_000 for k, ns in overlaps.items()},
        "senderRecoveryAtBoundary": {"/".join(key): n for key, n in boundaries.items()},
        "nativeEnvelopesRelativeToHttp": {
            "/".join(key): {
                "clockBracketedBlocks": len(values),
                "minMarginUs": min(values) / 1000,
                "maxMarginUs": max(values) / 1000,
                "outsideHttpCount": sum(n < 0 for n in values),
                "maxObservedClockResidualNs": report["syncOverlap"][key[0]][
                    "maxObservedClockResidualNs"
                ],
            }
            for key, values in gaps.items()
        },
        "meaning": "Sender recovery is a worker wall interval. It can overlap several nested handler stages. The verdict wait includes all processing needed to return a verdict. Each native HTTP envelope uses its own round's scheduler calibration.",
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("blocks", type=Path)
    parser.add_argument("summary", type=Path)
    args = parser.parse_args()
    with args.blocks.open() as stream:
        rows = [json.loads(line) for line in stream]
    print(json.dumps(summarize(rows, json.loads(args.summary.read_text())), indent=2))
