"""Rank native user-mode CPU stacks during long ZEVM foreground memtable maintenance."""

import argparse
from collections import Counter, defaultdict
import gzip
import json
from pathlib import Path
import re


HEADER = re.compile(r"^\s*(\d+)\s+(\d+)\.(\d{9}): cpu-clock:u:")
FRAME = re.compile(r"^\s*[0-9a-f]+ (.+) \((?:inlined|/[^\n]*|\[unknown\])\)\s*$")
MAINTAIN = "lsm.native_flat_kv.NativeFlatKv.maintain"


def samples(path, tids):
    rows = defaultdict(list)
    open_file = gzip.open if path.suffix == ".gz" else open
    tid, timestamp, stack = None, 0, []
    with open_file(path, "rt") as file:
        for line in file:
            event = HEADER.match(line)
            if event:
                if tid in tids and stack:
                    rows[tid].append((timestamp, stack))
                tid, timestamp, stack = int(event[1]), int(event[2]) * 10**9 + int(event[3]), []
            elif tid in tids and (frame := FRAME.match(line)):
                stack.append(frame[1])
        if tid in tids and stack:
            rows[tid].append((timestamp, stack))
    for entries in rows.values():
        entries.sort(key=lambda pair: pair[0])
    return rows


def rank(rows):
    leaves = Counter(stack[0] for _, stack in rows)
    paths = Counter()
    for _, stack in rows:
        if MAINTAIN in stack:
            paths[tuple(stack[: stack.index(MAINTAIN) + 1])] += 1
    return {
        "samples": len(rows),
        "crc32cLeafSamples": sum(
            count for name, count in leaves.items() if name.startswith("hash.crc.") and "517762881" in name
        ),
        "leaf": leaves.most_common(10),
        "leafToMaintenance": paths.most_common(3),
    }


def profile(paired, perf, attributes, minimum):
    events = defaultdict(list)
    with paired.open() as file:
        for block in map(json.loads, file):
            for native in block["zevm"].get("nativeStorage", []):
                if (
                    native["event"] != "lsm_maintenance"
                    or not native["sameThread"]
                    or native["wall_ns"] < minimum * 1e6
                ):
                    continue
                key = native["method"] + "Ms"
                events[native["tid"]].append(
                    {
                        **native,
                        "height": block["height"],
                        "hash": block["hash"],
                        "zevmRpcMs": block["zevm"][key],
                        "nethermindRpcMs": block["nethermind"][key],
                    }
                )
    entry = next(line for line in attributes.read_text().splitlines() if line.startswith("cpu-clock:u:"))
    explicit = bool(re.search(r"\buse_clockid: 1\b", entry))
    if explicit and not re.search(r"\bclockid: (?:1\b|CLOCK_MONOTONIC\b)", entry):
        raise ValueError("CPU perf record explicitly selected a clock other than CLOCK_MONOTONIC")
    cpu = samples(perf, events.keys())
    matches = []
    bounds = {}
    for tid, windows in events.items():
        windows.sort(key=lambda s: s["start_monotonic_ns"])
        longest = max(s["wall_ns"] for s in windows)
        clusters = []
        for timestamp, stack in cpu[tid]:
            if MAINTAIN not in stack:
                continue
            if not clusters or timestamp - clusters[-1][-1][0] > longest:
                clusters.append([])
            clusters[-1].append((timestamp, stack))
        if len(clusters) != len(windows):
            raise ValueError(f"{tid}: ambiguous ordinal match for native maintenance and perf stack clusters")
        # The outer maintain function also formats its log after the interval clock stops.
        # A frame in its measured flushColumn child is a strictly interior clock anchor.
        anchors = [
            [t for t, stack in group if "lsm.native_flat_kv.NativeFlatKv.flushColumn" in stack]
            for group in clusters
        ]
        if not all(anchors):
            raise ValueError(f"{tid}: missing interior column-flush samples for clock qualification")
        lo = max(w["start_monotonic_ns"] - points[0] for w, points in zip(windows, anchors))
        hi = min(w["start_monotonic_ns"] + w["wall_ns"] - points[-1] for w, points in zip(windows, anchors))
        if lo > hi or (explicit and not lo <= 0 <= hi):
            raise ValueError(f"{tid}: maintenance stacks disagree with native windows and perf clock")
        bounds[tid] = {"observedLowerNs": lo, "observedUpperNs": hi}
        if explicit:
            lo = hi = 0
        for window, stack_cluster in zip(windows, clusters):
            start = window["start_monotonic_ns"]
            end = start + window["wall_ns"]
            certain = [(t, s) for t, s in cpu[tid] if t + lo >= start and t + hi < end]
            possible = sum(t + hi >= start and t + lo < end for t, _ in cpu[tid])
            matches.append(
                {
                    **window,
                    "directMaintenanceStacks": rank(
                        [(t, s) for t, s in stack_cluster if start <= t < end] if explicit else stack_cluster
                    ),
                    "windowStacks": rank(certain),
                    "excludedBoundarySamples": possible - len(certain),
                }
            )
    if not matches:
        raise ValueError("no qualifying same-thread maintenance")
    return {
        "clock": "CLOCK_MONOTONIC" if explicit else "perf default",
        "nativeMinusPerfNs": bounds,
        "windowDefinition": "For an unlabelled clock, window ranks exclude edges ambiguous under any "
        "constant per-TID offset compatible with every directly observed interior column-flush stack. "
        "Direct stack ranks use symbolized CPU stacks containing NativeFlatKv.maintain.",
        "events": sorted(matches, key=lambda e: e["height"]),
    }


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("paired", type=Path, help="paired trace per-block JSONL with native storage events")
    cli.add_argument(
        "perf", type=Path, help="perf script --ns -F tid,time,event,ip,sym,dso output, optionally gzip"
    )
    cli.add_argument("attributes", type=Path, help="perf evlist -v -i perf.data output from that record")
    cli.add_argument("--minimum-ms", type=float, default=200)
    args = cli.parse_args()
    print(json.dumps(profile(args.paired, args.perf, args.attributes, args.minimum_ms), indent=2))
