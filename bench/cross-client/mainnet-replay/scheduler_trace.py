"""Sample both clients' Linux scheduler and cgroup counters during diagnostic replay."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import json
import os
from pathlib import Path
from statistics import median
import threading
import time


def sleep_site(task):
    # CONFIG_KALLSYMS and ptrace permissions vary by host. Preserve the CPU
    # sample when the optional site is hidden, or the thread just woke up.
    try:
        symbol = (task / "wchan").read_text().strip()
    except PermissionError:
        return "<denied>"
    except FileNotFoundError:
        return "<unavailable>"
    return symbol if symbol and symbol != "0" else "<unresolved>"


def task_counters(task):
    stat = (task / "stat").read_text()
    name, fields = stat.rsplit(")", 1)
    fields = fields.split()
    cpu, queue, slices = map(int, (task / "schedstat").read_text().split())
    row = {
        "tid": int(task.name),
        "startTicks": int(fields[19]),
        "name": name.split("(", 1)[1],
        "state": fields[0],
        "cpuNs": cpu,
        "runnableWaitNs": queue,
        "timeSlices": slices,
    }
    if fields[0] in ("S", "D"):
        row["wchan"] = sleep_site(task)
    return row


def sample(proc, cgroup):
    started = time.monotonic_ns()
    wall = time.time_ns()
    threads = []
    vanished = 0
    for task in (proc / "task").iterdir():
        try:
            threads.append(task_counters(task))
        except (FileNotFoundError, ProcessLookupError):
            vanished += 1
    process = (proc / "stat").read_text().rsplit(")", 1)[1].split()
    io = dict(line.split(": ") for line in (proc / "io").read_text().splitlines())
    pressure = {}
    for resource in ("cpu", "io", "memory"):
        source = cgroup / (resource + ".pressure")
        if source.exists():
            pressure[resource] = {
                row.split()[0]: int(row.split("total=")[1]) for row in source.read_text().splitlines()
            }
    return {
        "unixNs": wall,
        "monotonicNs": started,
        "readDurationNs": time.monotonic_ns() - started,
        "threads": threads,
        "processCpuTicks": int(process[11]) + int(process[12]),
        "vanishedThreads": vanished,
        "pressureTotalUs": pressure,
        "storageReadBytes": int(io["read_bytes"]),
        "storageWriteBytes": int(io["write_bytes"]),
    }


@contextmanager
def record(pid, output, interval=0.2):
    proc = Path("/proc") / str(pid)
    unified = next(row[3:] for row in (proc / "cgroup").read_text().splitlines() if row.startswith("0::"))
    cgroup = Path("/sys/fs/cgroup") / unified.lstrip("/")
    enabled = Path("/proc/sys/kernel/sched_schedstats")
    stop = threading.Event()

    def collect(stream):
        while not stop.wait(interval):
            stream.write(json.dumps(sample(proc, cgroup), separators=(",", ":")) + "\n")

    with (output / "scheduler.jsonl").open("x") as stream:
        stream.write(json.dumps({
            "pid": pid,
            "intervalSeconds": interval,
            "sleepSiteSource": "/proc/PID/task/TID/wchan for S and D observations",
            "clockTicksPerSecond": os.sysconf("SC_CLK_TCK"),
            "schedStatsEnabled": int(enabled.read_text()) if enabled.exists() else None,
            "cgroup": unified,
        }) + "\n")
        stream.write(json.dumps(sample(proc, cgroup), separators=(",", ":")) + "\n")
        with ThreadPoolExecutor(max_workers=1) as pool:
            future = pool.submit(collect, stream)
            try:
                yield
            finally:
                stop.set()
                future.result()
                stream.write(json.dumps(sample(proc, cgroup), separators=(",", ":")) + "\n")


def report(output):
    totals = {}
    with (output / "scheduler.jsonl").open() as stream:
        header = json.loads(next(stream))
        snapshots = [json.loads(line) for line in stream]
    for left, right in zip(snapshots, snapshots[1:]):
        previous = {(t["tid"], t["startTicks"]): t for t in left["threads"]}
        for t in right["threads"]:
            key = (t["tid"], t["startTicks"])
            if key not in previous:
                continue
            total = totals.setdefault(key, {"tid": key[0], "startTicks": key[1], "name": t["name"], "cpuNs": 0, "runnableWaitNs": 0})
            for field in ("cpuNs", "runnableWaitNs"):
                delta = t[field] - previous[key][field]
                if delta < 0:
                    raise ValueError(f"scheduler counter went backwards for {key}")
                total[field] += delta
    first, last = snapshots[0], snapshots[-1]
    ranked = sorted(totals.values(), key=lambda t: t["cpuNs"], reverse=True)
    if not header["schedStatsEnabled"]:
        for row in ranked:
            row["runnableWaitNs"] = None
    summary = {
        "observations": len(snapshots),
        "spanSeconds": (last["monotonicNs"] - first["monotonicNs"]) / 1e9,
        "medianSampleReadMs": median(row["readDurationNs"] for row in snapshots) / 1e6,
        "maxSampleReadMs": max(row["readDurationNs"] for row in snapshots) / 1e6,
        "pressureUs": {
            r: {kind: value - first["pressureTotalUs"][r][kind] for kind, value in values.items()}
            for r, values in last["pressureTotalUs"].items()
        },
        "observedThreads": ranked,
        "shortLivedThreadPolicy": "Deltas require observations of the same TID and start tick in adjacent samples.",
    }
    (output / "scheduler-summary.json").write_text(json.dumps(summary, indent=2) + "\n")
