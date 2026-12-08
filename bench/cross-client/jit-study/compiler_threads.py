"""Join recorded native-codegen events to measured payloads and count active blocks per Linux TID."""

import argparse
import collections
import hashlib
import json
from pathlib import Path
from statistics import median_low
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "mainnet-replay"))
import paired_trace


def group(calls, windows, measurement, uncertainty):
    """Require each classified call to lie wholly inside one RPC across clock uncertainty."""
    observed = collections.defaultdict(lambda: collections.defaultdict(list))
    before = set()
    ambiguous = 0
    for event in calls:
        start, end, tid = event["startMonotonicNs"], event["endMonotonicNs"], event["tid"]
        if start > end or event["cpuNs"] < 0 or tid <= 0:
            raise ValueError("invalid native codegen event")
        if end < measurement[0] - uncertainty:
            before.add(tid)
            continue
        if start > measurement[1] + uncertainty:
            continue
        matched = [
            i for i, (left, right) in enumerate(windows)
            if left + uncertainty <= start and end <= right - uncertainty
        ]
        if len(matched) > 1:
            raise ValueError("payload clock ranges overlap")
        if not matched:
            ambiguous += 1
            continue
        observed[tid][matched[0]].append(event["cpuNs"])

    histogram = {}
    for blocks in observed.values():
        width = len(blocks)
        band = histogram.setdefault(width, {"threads": 0, "codegenCalls": 0, "codegenCpuNs": 0})
        band["threads"] += 1
        band["codegenCalls"] += sum(map(len, blocks.values()))
        band["codegenCpuNs"] += sum(map(sum, blocks.values()))
    return {
        "observedCompilerTids": len(observed),
        "alsoSeenBeforeMeasurement": len(before & observed.keys()),
        "unassignedEventsInWindow": ambiguous,
        "byNumberOfMeasuredBlocks": dict(sorted(histogram.items())),
    }


def measure(index, folder):
    if paired_trace.projection_digest(index["blocks"]) != index["blocksSha256"]:
        raise ValueError("canonical block index digest differs")
    settings, verified, rows = paired_trace.round_data(folder, "zevm", index)
    if not settings["diagnostics"]["nativeCodegen"]:
        raise ValueError("requires an instrumented codegen round")
    with (folder / "scheduler.jsonl").open() as stream:
        next(stream)
        offsets = [s["unixNs"] - s["monotonicNs"] for s in map(json.loads, stream)]
    offset = median_low(offsets)
    drift = max(abs(x - offset) for x in offsets)
    if drift > 1_000_000:
        raise ValueError("wall and monotonic clocks varied by more than 1 ms")
    windows = [
        (r["newPayloadEndUnixNs"] - round(r["newPayloadMs"] * 1e6) - offset,
         r["newPayloadEndUnixNs"] - offset)
        for r in rows
    ]
    compiler = verified["completedNativeCodegen"]
    calls = compiler["intervals"]
    if len(calls) != compiler["count"] or sum(e["cpuNs"] for e in calls) != compiler["cpuNs"]:
        raise ValueError("native compilation totals differ from the recorded intervals")
    measurement = (rows[0]["iterationEndUnixNs"] - round(rows[0]["iterationMs"] * 1e6) - offset,
                   rows[-1]["iterationEndUnixNs"] - offset)
    result = group(calls, windows, measurement, drift)
    return {
        "measuredBlocks": len(rows),
        "canonical": verified["canonical"],
        "verifiedSha256": hashlib.sha256((folder / "expb/verified.json").read_bytes()).hexdigest(),
        "binarySha256": settings["clientExecutableSha256"],
        "clockResidualNs": drift,
        **result,
    }


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("index", type=Path)
    cli.add_argument("rounds", type=Path, nargs="+")
    args = cli.parse_args()
    index = json.loads(args.index.read_bytes())
    if len({folder.name for folder in args.rounds}) != len(args.rounds):
        cli.error("duplicate round name")
    print(json.dumps({folder.name: measure(index, folder) for folder in args.rounds}, indent=2))
