"""Join sampled Linux thread states and wait channels to canonical, measured native stages."""

import argparse
from bisect import bisect_left
from collections import Counter
import json
from pathlib import Path

import paired_trace


def add_interval(totals, previous, current):
    # Both complete procfs observations are inside this single native span.
    totals["pairs"] += 1
    totals["observedNs"] += current["monotonicNs"] - previous["monotonicNs"]
    for key in ("processCpuTicks", "storageReadBytes", "storageWriteBytes"):
        delta = current[key] - previous[key]
        if delta < 0:
            raise ValueError(f"process counter decreased: {key}")
        totals[key] += delta
    for resource, values in current["pressureTotalUs"].items():
        for kind, value in values.items():
            before = previous["pressureTotalUs"].get(resource, {}).get(kind)
            if before is not None:
                if value < before:
                    raise ValueError(f"pressure counter decreased: {resource}/{kind}")
                totals["cgroupPressureUs"][f"{resource}/{kind}"] += value - before


def measure(blocks, client, samples):
    starts = [s["monotonicNs"] for s in samples]
    if any(b <= a for a, b in zip(starts, starts[1:])) or any(s["readDurationNs"] < 0 for s in samples):
        raise ValueError("invalid scheduler observation timestamps")
    stages = {}
    key = "nativeStages" if client == "zevm" else "nativeSpans"
    for block in blocks:
        for span in block[client][key]:
            name = span["method"] + "/" + span["stage"]
            row = stages.setdefault(name, {
                "spans": 0, "spanSamples": 0, "sampledHeights": set(),
                "processThreadStates": Counter(), "processSleepSites": Counter(),
                "callerStates": Counter(), "callerSleepSites": Counter(), "absentCaller": 0,
                "withinSpan": dict(pairs=0, observedNs=0, processCpuTicks=0, storageReadBytes=0,
                                   storageWriteBytes=0, cgroupPressureUs=Counter()),
            })
            row["spans"] += 1
            start = span["start_monotonic_ns"]
            end = start + span["wall_ns"]
            prev_index = None
            for i in range(bisect_left(starts, start), bisect_left(starts, end)):
                snap = samples[i]
                if starts[i] + snap["readDurationNs"] > end:
                    continue
                if prev_index is not None and prev_index + 1 == i:
                    add_interval(row["withinSpan"], samples[prev_index], snap)
                prev_index = i
                row["spanSamples"] += 1
                row["sampledHeights"].add(block["height"])
                found = False
                for thread in snap["threads"]:
                    state = thread["state"]
                    row["processThreadStates"][state] += 1
                    if state in ("S", "D"):
                        site = state + "/" + thread.get("wchan", "<unrecorded>")
                        row["processSleepSites"][site] += 1
                    if thread["tid"] == span.get("tid"):
                        found = True
                        row["callerStates"][state] += 1
                        if state in ("S", "D"):
                            row["callerSleepSites"][site] += 1
                if client == "zevm" and not found:
                    row["absentCaller"] += 1
    for row in stages.values():
        row["sampledHeights"] = len(row["sampledHeights"])
        if client == "nethermind":
            # The pinned CLR patch reports managed IDs, not Linux TIDs.
            for k in ("callerStates", "callerSleepSites", "absentCaller"):
                del row[k]
    return stages


def analyze(index, folder):
    if index["blocksSha256"] != paired_trace.projection_digest(index["blocks"]):
        raise ValueError("canonical block index digest differs")
    client = paired_trace.read(folder / "settings.json")["client"]
    _, verified, _ = paired_trace.round_data(folder, client, index)
    blocks = [dict(height=b["height"], hash=b["hash"], **{client: {}}) for b in index["blocks"][verified["warmup"]:]]
    if client == "zevm":
        paired_trace.join_stages(folder / "zevm-stages.jsonl", client, blocks)
    elif client == "nethermind":
        paired_trace.join_nethermind_spans(folder / "nethermind-spans.jsonl", blocks)
    else:
        raise ValueError("unknown client")
    with (folder / "scheduler.jsonl").open() as stream:
        header = json.loads(next(stream))
        stages = measure(blocks, client, list(map(json.loads, stream)))
    return {"client": client, "canonical": verified["canonical"], "measuredBlocks": len(blocks),
            "sampleIntervalSeconds": header["intervalSeconds"], "sleepSiteSource": header.get("sleepSiteSource"),
            "stages": stages}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("index", type=Path)
    parser.add_argument("round", type=Path)
    args = parser.parse_args()
    print(json.dumps(analyze(paired_trace.read(args.index), args.round), indent=2))
