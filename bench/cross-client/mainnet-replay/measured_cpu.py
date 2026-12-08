"""CPU counter bounds for the measured EXPB iterations, excluding warmup."""

import argparse
import json
from pathlib import Path
from statistics import median_low

import paired_trace


def analyze(snapshots, start, end, ticks, compiler):
    if len(snapshots) < 2 or ticks <= 0 or start >= end:
        raise ValueError("invalid CPU sampling window")
    offsets = [s["unixNs"] - s["monotonicNs"] for s in snapshots]
    offset = median_low(offsets)
    drift = max(abs(x - offset) for x in offsets)
    if drift > 1_000_000:
        raise ValueError("wall and monotonic clocks varied by more than 1 ms")
    for a, b in zip(snapshots, snapshots[1:]):
        if a["unixNs"] + a["readDurationNs"] >= b["unixNs"] or a["monotonicNs"] >= b["monotonicNs"]:
            raise ValueError("scheduler snapshot clocks overlap or reverse")

    # A procfs read can fall anywhere inside the recorded sample duration.
    before = [s for s in snapshots if s["unixNs"] + s["readDurationNs"] + drift <= start]
    inside = [s for s in snapshots if s["unixNs"] - drift >= start and s["unixNs"] + s["readDurationNs"] + drift <= end]
    after = [s for s in snapshots if s["unixNs"] - drift >= end]
    if not before or len(inside) < 2 or not after:
        raise ValueError("scheduler samples do not bracket the measured iterations")
    edges = [before[-1], inside[0], inside[-1], after[0]]

    def bounds(values, scale):
        if any(a > b for a, b in zip(values, values[1:])):
            raise ValueError("CPU counter went backwards")
        return {"minimumSeconds": (values[2] - values[1]) / scale, "maximumSeconds": (values[3] - values[0]) / scale}

    report = {"measuredWallSeconds": (end - start) / 1e9, "insideSamples": len(inside), "clockResidualNs": drift}
    if all("processCpuTicks" in s for s in edges):
        report["processCpu"] = bounds([s["processCpuTicks"] for s in edges], ticks)
        report["processClockTicksPerSecond"] = ticks
    # Track one stable OS-thread identity. A renamed or replaced worker needs a separate attribution.
    workers = [[t for t in s["threads"] if t["name"] == ".NET Tiered JIT"] for s in edges]
    if all(len(group) == 1 for group in workers):
        ids = {(group[0]["tid"], group[0]["startTicks"]) for group in workers}
        if len(ids) == 1:
            report["dedicatedClrTieredJitThreadCpu"] = bounds([group[0]["cpuNs"] for group in workers], 1e9)
    if compiler is not None:
        events = compiler.get("intervals", [])
        if len(events) == compiler["count"] and sum(e["cpuNs"] for e in events) == compiler["cpuNs"]:
            low = high = 0
            for event in events:
                left = event["startMonotonicNs"] + offset
                right = event["endMonotonicNs"] + offset
                if right < left or event["cpuNs"] < 0:
                    raise ValueError("invalid native code generation interval")
                if left - drift >= start and right + drift <= end:
                    low += event["cpuNs"]
                if left - drift <= end and right + drift >= start:
                    high += event["cpuNs"]
            report["observedCompletedEvmCodegenCpu"] = {"minimumSeconds": low / 1e9, "maximumSeconds": high / 1e9}
    return report


def measure(index, folder):
    if index["blocksSha256"] != paired_trace.projection_digest(index["blocks"]):
        raise ValueError("block index digest differs")
    client = paired_trace.read(folder / "settings.json")["client"]
    _, verified, rows = paired_trace.round_data(folder, client, index)
    start = rows[0]["iterationEndUnixNs"] - round(rows[0]["iterationMs"] * 1e6)
    end = rows[-1]["iterationEndUnixNs"]
    with (folder / "scheduler.jsonl").open() as stream:
        meta = json.loads(next(stream))
        report = analyze(list(map(json.loads, stream)), start, end, meta["clockTicksPerSecond"], verified.get("completedNativeCodegen"))
    return {"client": client, "measuredBlocks": len(rows), **report}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("index", type=Path)
    parser.add_argument("round", type=Path)
    args = parser.parse_args()
    print(json.dumps(measure(paired_trace.read(args.index), args.round), indent=2))
