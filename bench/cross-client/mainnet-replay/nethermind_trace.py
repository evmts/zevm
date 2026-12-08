"""Nethermind 2.3.0 diagnostics for a separate, instrumented EXPB round."""

import collections
from contextlib import contextmanager, nullcontext
import json
import math
import os
from pathlib import Path
import re
import socket
import struct
import time
import urllib.request

from run import verify_engine_pid

PORT = 16061
ANSI = re.compile(rb"\x1b\[[0-9;]*m")
PREFIX = b'{"level":"warn","msg":"Slow block",'
STAGES = (
    "total_ms", "execution_ms", "evm_ms", "commit_ms", "blooms_ms",
    "receipts_root_ms", "storage_merkle_ms", "state_root_ms", "state_hash_ms",
)
COUNTERS = {
    "nethermind_db_reads", "nethermind_db_writes", "dotnet_collection_count_total",
    "nethermind_prewarm_handoffs", "nethermind_prewarm_handoffs_rejected",
    "nethermind_prewarm_handoffs_missing", "nethermind_prewarm_handoff_failures",
    "nethermind_prewarm_refreshes", "nethermind_prewarm_refreshes_taken_over",
    "nethermind_prewarm_mempool_runs_taken_over", "nethermind_prewarm_in_flight_started",
    "nethermind_prewarm_in_flight_late_misses", "nethermind_trie_node_log_flushed_bytes",
}


def _counters(path):
    values = {}
    for line in path.read_text().splitlines():
        name = line.partition("{")[0]
        if name not in COUNTERS:
            continue
        series, value = line.rsplit(" ", 1)
        # Keep dimensions such as database and generation. All common labels
        # (including binary commit) must match before a series can be differenced.
        values[series] = float(value)
    return values


def service_properties(runtime_hook=None, engine_stages=False):
    settings = {
        "BLOCKSCONFIG_SLOWBLOCKTHRESHOLDMS": "0",
        "METRICSCONFIG_ENABLED": "true",
        "METRICSCONFIG_EXPOSEHOST": "127.0.0.1",
        "METRICSCONFIG_EXPOSEPORT": str(PORT),
        "METRICSCONFIG_INTERVALSECONDS": "1",
        "METRICSCONFIG_ENABLEDETAILEDMETRIC": "true",
    }
    args = [arg for key, value in settings.items() for arg in ("-p", f"Environment=NETHERMIND_{key}={value}")]
    args.extend(("-p", "Environment=DOTNET_PerfMapEnabled=3"))
    if engine_stages:
        args.extend(("-p", "Environment=EXPB_NETHERMIND_STAGE_TRACE=1"))
    if runtime_hook is not None:
        hook = Path(runtime_hook).resolve(strict=True)
        args.extend(("-p", f"Environment=DOTNET_STARTUP_HOOKS={hook}"))
    return args


def _runtime_sample(pid):
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
        client.settimeout(3)
        client.connect(f"/tmp/nethermind-expb-{pid}.sock")
        credentials = client.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i"))
        if struct.unpack("3i", credentials)[0] != pid:
            raise ValueError("unexpected .NET counter socket owner")
        with client.makefile() as stream:
            sample = json.load(stream)
    if sample["pid"] != pid or sample["frequency"] <= 0:
        raise ValueError("invalid .NET runtime counter snapshot")
    return sample


@contextmanager
def runtime_window(output, pid, profiler=None):
    """Compose with run.run's profiler context to sample the CLR around the k6 process."""
    _runtime_sample(pid)  # Warm the hook's serializer before the interval.
    with profiler if profiler is not None else nullcontext():
        before = _runtime_sample(pid)
        yield
        after = _runtime_sample(pid)
    counters = (
        "jitCompilationTicks100ns", "jitCompiledMethods", "jitIlBytes", "gcPauseTicks100ns",
        "gcAllocatedBytes", "gcGen0Collections", "gcGen1Collections", "gcGen2Collections", "poolCompleted",
    )
    changes = {k: after[k] - before[k] for k in counters}
    if min(changes.values()) < 0 or after["timestamp"] <= before["timestamp"] or before["frequency"] != after["frequency"]:
        raise ValueError("invalid managed runtime counter progression")
    data = {
        "scope": "k6 including warmup; process-wide CLR JIT aggregate duration across threads; compilation duration is not CPU time",
        "gcCountScope": "CLR generation counters include no-GC region entries; compare lastCompletedGcIndex and gcPauseTicks100ns",
        "before": before, "after": after, "delta": changes,
        "elapsedSeconds": (after["timestamp"] - before["timestamp"]) / before["frequency"],
    }
    (output / "nethermind-runtime.json").write_text(json.dumps(data, indent=2) + "\n")


def _threads(proc):
    rows = {}
    for task in (proc / "task").iterdir():
        try:
            stat = (task / "stat").read_text()
        except FileNotFoundError:
            continue  # A worker may legitimately exit between listdir and read.
        name, fields = stat[stat.index("(") + 1:].rsplit(")", 1)
        values = fields.split()
        rows[task.name] = {
            "name": name, "startTicks": int(values[19]),
            "userTicks": int(values[11]), "systemTicks": int(values[12]),
        }
    return rows


def snapshot(output, phase, pid):
    """Save same-process Prometheus samples and worker-thread CPU ticks outside k6."""
    if phase not in ("before", "after"):
        raise ValueError(f"unknown metrics boundary {phase}")
    proc = Path("/proc") / str(pid)
    verify_engine_pid(proc, PORT)
    started = time.monotonic_ns()
    if phase == "after":
        threads = _threads(proc)
        sampled = time.monotonic_ns()
        # Most Nethermind gauges publish on a 1 s timer; DB gauges have their
        # own, slower cadence. Keep this wait outside the replay interval.
        time.sleep(1.1)
    url = f"http://127.0.0.1:{PORT}/metrics"
    with urllib.request.urlopen(url, timeout=5) as response:
        samples = response.read()
    required = (b"nethermind_prewarm_handoffs{", b"nethermind_db_reads{", b"dotnet_collection_count_total{")
    if not all(key in samples for key in required):
        raise ValueError("Nethermind metric families missing from endpoint")
    verify_engine_pid(proc, PORT)
    (output / f"nethermind-{phase}.prom").write_bytes(samples)
    if phase == "before":
        threads = _threads(proc)
        sampled = time.monotonic_ns()
    data = {
        "pid": pid, "clockTicksPerSecond": os.sysconf("SC_CLK_TCK"),
        "logOffset": (output / "process.log").stat().st_size,
        "threads": threads, "threadSampleNs": sampled, "snapshotStartNs": started, "snapshotEndNs": time.monotonic_ns(),
    }
    (output / f"nethermind-{phase}.json").write_text(json.dumps(data, indent=2) + "\n")


def extract(log, inputs, output, warmup, engine_stages=False):
    """Validate all measured and warmup blocks, with each client stage left in its own time domain."""
    manifest = json.loads((inputs / "manifest.json").read_text())
    first, last = manifest["first"], manifest["last"]
    expected = {}
    with (inputs / "payloads.jsonl").open() as stream:
        for line in stream:
            payload = json.loads(line)["params"][0]
            n = int(payload["blockNumber"], 16)
            if n in expected:
                raise ValueError(f"duplicate fixture height {n}")
            expected[n] = (payload["blockHash"], int(payload["gasUsed"], 16), len(payload["transactions"]))
    if list(expected) != list(range(first, last + 1)) or not 0 <= warmup < len(expected):
        raise ValueError("invalid diagnostic payload range or warmup")
    before, after = [json.loads((output / f"nethermind-{phase}.json").read_text()) for phase in ("before", "after")]
    if before["pid"] != after["pid"] or before["logOffset"] > after["logOffset"]:
        raise ValueError("diagnostic process or log changed across replay")
    if engine_stages:
        import nethermind_spans
        nethermind_spans.extract(log, output, expected, warmup, before["logOffset"], after["logOffset"])
    rows = {}
    with log.open("rb") as stream:
        stream.seek(before["logOffset"])
        while stream.tell() < after["logOffset"]:
            line = stream.readline()
            if not line or stream.tell() > after["logOffset"]:
                raise ValueError("diagnostic log length changed")
            if PREFIX not in line:
                continue
            clean = ANSI.sub(b"", line)
            entry = json.loads(clean[clean.index(PREFIX):])
            block = entry["block"]
            n = block["number"]
            if n not in expected:
                continue
            if n in rows or (block["hash"], block["gas_used"], block["tx_count"]) != expected[n]:
                raise ValueError(f"duplicate or divergent Nethermind trace at block {n}")
            if not all(math.isfinite(entry["timing"][stage]) and entry["timing"][stage] >= 0 for stage in STAGES):
                raise ValueError(f"invalid stage duration at block {n}")
            entry["warmup"] = n < first + warmup
            rows[n] = entry
    if rows.keys() != expected.keys():
        raise ValueError(f"missing Nethermind traces for blocks {sorted(expected.keys() - rows.keys())[:10]}")
    with (output / "nethermind-blocks.jsonl").open("w") as stream:
        for n in expected:
            stream.write(json.dumps(rows[n], separators=(",", ":")) + "\n")

    cpu = collections.Counter()
    surviving = 0
    for tid, end in after["threads"].items():
        initial = before["threads"].get(tid)
        if initial is None or initial["startTicks"] != end["startTicks"]:
            continue
        ticks = sum(end[k] - initial[k] for k in ("userTicks", "systemTicks"))
        if ticks < 0:
            raise ValueError("thread CPU accounting went backwards")
        cpu[end["name"]] += ticks
        surviving += 1
    pre = _counters(output / "nethermind-before.prom")
    post = _counters(output / "nethermind-after.prom")
    summary = {
        "blocks": len(rows), "warmup": warmup, "measuredBlocks": len(rows) - warmup,
        "measuredSumMs": {key: sum(e["timing"][key] for e in rows.values() if not e["warmup"]) for key in STAGES},
        "threadCpuSecondsByName": {name: ticks / after["clockTicksPerSecond"] for name, ticks in cpu.most_common()},
        "threadsSeenAtBothBoundaries": surviving,
        "threadCpuScope": (
            "Surviving threads between the initial scrape and the post-replay head check, including warmup"
            if "threadSampleNs" in after else
            "Surviving threads across both scrapes, including warmup and post-replay metrics wait"
        ),
        "publishedCounterChanges": {series: post[series] - pre[series] for series in sorted(pre.keys() & post.keys())},
        "counterScope": "Includes warmup; exporter gauges refresh asynchronously and database statistics have a separate cadence",
        "stageScope": "Block processor total; execution_ms and evm_ms are residuals; storage and state roots overlap state_hash_ms.",
    }
    (output / "nethermind-stage-summary.json").write_text(json.dumps(summary, indent=2) + "\n")
