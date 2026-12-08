"""Measure observed fsync/fdatasync overlap with same-host k6 RPC intervals."""

from bisect import bisect_left, bisect_right
import json


def join(folder, blocks, client):
    summary = json.loads((folder / "sync-summary.json").read_bytes())
    with (folder / "scheduler.jsonl").open() as stream:
        samples = [row for row in map(json.loads, stream) if "unixNs" in row]
    if summary["clock"] != "CLOCK_MONOTONIC" or len(samples) < 2:
        raise ValueError(f"{client} requires paired realtime and monotonic clocks")
    offsets = [s["unixNs"] - s["monotonicNs"] for s in samples]
    ordered = sorted(offsets)
    offset = (ordered[(len(ordered) - 1) // 2] + ordered[len(ordered) // 2]) // 2
    residual = max(abs(ns - offset) for ns in offsets)
    if residual > 1_000_000:
        raise ValueError(f"{client} sampled wall/monotonic offsets differ by more than 1 ms")
    coverage = samples[0]["unixNs"], samples[-1]["unixNs"]
    if any(
        a["unixNs"] >= b["unixNs"] or a["monotonicNs"] >= b["monotonicNs"]
        for a, b in zip(samples, samples[1:])
    ):
        raise ValueError(f"{client} scheduler clocks went backwards")
    intervals = []
    with (folder / "sync-intervals.jsonl").open() as stream:
        for record in map(json.loads, stream):
            start, end = record["startNs"], record["endNs"]
            if end < start or record["call"] not in ("fsync", "fdatasync"):
                raise ValueError(f"invalid syscall interval in {folder}")
            intervals.append((start + offset, end + offset))
    if len(intervals) != summary["pairs"]:
        raise ValueError(f"incomplete syscall pairs in {folder}")
    intervals = sorted((a, b) for a, b in intervals if b > a)
    starts = [a for a, _ in intervals]
    ends = sorted(b for _, b in intervals)
    # Integrate the union of all threads' intervals rather than double counting parallel syncs.
    union = []
    for a, b in intervals:
        if union and a <= union[-1][1]:
            union[-1] = union[-1][0], max(b, union[-1][1])
        else:
            union.append((a, b))
    boundaries = [a for a, _ in union]
    accumulated = [0]
    for a, b in union:
        accumulated.append(accumulated[-1] + b - a)
    if accumulated[-1] != summary["anyThreadInSyncNs"]:
        raise ValueError(f"syscall overlap differs from source summary in {folder}")

    def integral(t):
        idx = bisect_right(boundaries, t) - 1
        if idx < 0:
            return 0
        a, b = union[idx]
        return accumulated[idx] + min(t, b) - a

    totals = {}
    for phase in ("newPayload", "forkchoiceUpdated"):
        elapsed = covered = 0
        for block in blocks:
            row = block[client]
            end = row[phase + "EndUnixNs"]
            start = end - round(row[phase + "Ms"] * 1e6)
            if start < coverage[0] or end > coverage[1]:
                continue
            overlap = integral(end) - integral(start)
            row[phase + "SyncOverlap"] = {
                "overlapMs": overlap / 1e6,
                "overlappingCalls": bisect_left(starts, end) - bisect_right(ends, start),
            }
            elapsed += overlap
            covered += 1
        totals[phase] = {"coveredBlocks": covered, "anyThreadInSyncMs": elapsed / 1e6}
    return {
        "phases": totals,
        "clockSamples": len(samples),
        "medianRealtimeMinusMonotonicNs": offset,
        "maxObservedClockResidualNs": residual,
        "unmatchedEntries": summary["unmatchedEntries"],
        "unmatchedExits": summary["unmatchedExits"],
        "meaning": "Observed overlap with a completed fsync/fdatasync on any client thread. "
        "Overlap does not establish that the RPC thread was blocked.",
    }
