"""Reduce complete perf syscall pairs to durability-wait intervals on CLOCK_MONOTONIC."""

from collections import Counter
import json
import subprocess


def reduce_events(lines):
    active = {}
    intervals = []
    unpaired = Counter()
    for line in lines:
        if not line.strip():
            continue
        tid, stamp, event = line.split()
        if not event.startswith("syscalls:sys_"):
            raise ValueError(f"unexpected perf event: {line.strip()}")
        edge, name = event.removeprefix("syscalls:sys_").rstrip(":").split("_")
        sec, ns = stamp.rstrip(":").split(".")
        if name not in ("fsync", "fdatasync") or len(ns) != 9:
            raise ValueError(f"unexpected syscall or timestamp: {line.strip()}")
        now = int(sec) * 1_000_000_000 + int(ns)
        key = (int(tid), name)
        if edge == "enter":
            if key in active:
                raise ValueError(f"missing syscall exit for {key}")
            active[key] = now
        elif edge == "exit":
            start = active.pop(key, None)
            if start is None:
                unpaired["exit"] += 1
            elif now < start:
                raise ValueError("negative syscall duration")
            else:
                intervals.append({"tid": key[0], "call": name, "startNs": start, "endNs": now})
        else:
            raise ValueError(edge)
    intervals.sort(key=lambda hit: hit["startNs"])
    total = union = end = 0
    for hit in intervals:
        total += hit["endNs"] - hit["startNs"]
        union += max(0, hit["endNs"] - max(end, hit["startNs"]))
        end = max(end, hit["endNs"])
    return intervals, {
        "clock": "CLOCK_MONOTONIC",
        "pairs": len(intervals),
        "bySyscall": dict(Counter(h["call"] for h in intervals)),
        "sumThreadWallNs": total,
        "anyThreadInSyncNs": union,
        "unmatchedEntries": len(active),
        "unmatchedExits": unpaired["exit"],
    }


def report(output):
    data = subprocess.check_output(
        ["sudo", "-n", "perf", "script", "-i", output / "sync.data", "--ns", "--show-lost-events", "-F", "tid,time,event"],
        text=True,
    )
    intervals, summary = reduce_events(data.splitlines())
    with (output / "sync-intervals.jsonl").open("w") as out:
        for row in intervals:
            out.write(json.dumps(row, separators=(",", ":")) + "\n")
    (output / "sync-summary.json").write_text(json.dumps(summary, indent=2) + "\n")
