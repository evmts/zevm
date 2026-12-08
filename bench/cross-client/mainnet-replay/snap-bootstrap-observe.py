#!/usr/bin/env python3
"""Read-only Linux sampler for the two loopback snapshot peers. Emits sanitized JSONL."""
import argparse
import collections
import datetime as dt
import json
import os
import re
import subprocess
import time
from pathlib import Path
from urllib.error import URLError
from urllib.request import urlopen

HEALTH = ("headBlock", "highestBlock", "peers", "snapPeers", "clTargetActive", "snapPhase",
          "snapPivotBlock", "snapAccountsSynced", "snapStorageSlotsSynced", "snapBytecodesSynced",
          "snapHealNodes", "snapRepivots", "residentMemoryBytes")
WORK = ("headBlock", "snapPhase", "snapPivotBlock", "snapAccountsSynced", "snapStorageSlotsSynced",
        "snapBytecodesSynced", "snapHealNodes")
STAGES = {"accounts", "storage_and_code", "healing", "trie_build", "trie_verify"}
COUNTS = ("pivot", "accts", "slots", "codes", "heal", "repivots", "hashed_accts", "checked_accts",
          "contracts", "leaves", "frontier", "pending_storage", "pending_codes")
WINDOW = 256 * 1024


def read_log(path, previous):
    """Bound reads even on first attach and when the producer outpaces the observer."""
    with path.open("rb") as stream:
        stat = os.fstat(stream.fileno())
        pos = previous[1] if previous and previous[0] == stat.st_ino and previous[1] <= stat.st_size else 0
        start = max(pos, stat.st_size - WINDOW)
        stream.seek(start)
        if start > pos:
            stream.readline(WINDOW)
        last = stream.tell()
        latest, counts = {}, collections.Counter()
        for line in stream.read(WINDOW).splitlines(keepends=True):
            if not line.endswith(b"\n"):
                break
            last += len(line)
            if b'"snap_' not in line:
                continue
            try:
                row = json.loads(line)
            except (UnicodeError, ValueError):
                continue
            event = row.get("event")
            if event == "snap_progress" and row.get("stage") in STAGES:
                item = {k: row[k] for k in COUNTS if type(row.get(k)) is int}
                shards = row.get("shards_done")
                if isinstance(shards, str) and re.fullmatch(r"(?:[0-9]|1[0-6])/16", shards):
                    item["shards_done"] = int(shards.split("/")[0])
                latest[row["stage"]] = item
            elif event == "snap_stream_retry":
                error = row.get("error")
                counts["retry." + (error if isinstance(error, str) and re.fullmatch(r"[A-Za-z]{1,64}", error) else "unknown")] += 1
            elif event in ("snap_repivot", "snap_peer_root_cooldown", "snap_stream_started", "snap_stream_complete", "snap_trie_resumed"):
                counts[event] += 1
    return (stat.st_ino, last), latest, dict(counts), max(0, start-pos)


def transports(ports):
    expression = "( " + " or ".join(f"sport = :{port}" for port in ports) + " )"
    rows = subprocess.check_output(["ss", "-tineHO", "state", "established", expression],
                                   text=True, timeout=5).splitlines()
    sockets = {}
    for line in rows:
        fields = dict(re.findall(r"\b(ino|bytes_acked|bytes_received):(\d+)", line))
        if "ino" in fields:
            sockets[int(fields["ino"])] = (int(fields.get("bytes_acked", 0)), int(fields.get("bytes_received", 0)))
    return sockets


def process(unit):
    properties = subprocess.check_output(
        ["systemctl", "show", "--property=MainPID,ActiveState", unit], text=True, timeout=5
    )
    props = dict(x.split("=", 1) for x in properties.splitlines() if "=" in x)
    pid = int(props.get("MainPID", "0"))
    out = {"unit": props.get("ActiveState"), "pid": pid}
    if pid:
        proc = Path("/proc") / str(pid)
        stat = (proc/"stat").read_text().rsplit(")", 1)[1].split()
        io = dict(x.split(": ") for x in (proc/"io").read_text().splitlines())
        out.update(startTicks=int(stat[19]), cpuSeconds=(int(stat[11])+int(stat[12])) / os.sysconf("SC_CLK_TCK"),
                   threads=int(stat[17]), kernelReadBytes=int(io["read_bytes"]), kernelWriteBytes=int(io["write_bytes"]))
    return out


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--log", type=Path, default=Path("/mnt/zevm-expb/zevm-sync-run/process.log"))
    parser.add_argument("--port", type=int, default=16060)
    parser.add_argument("--p2p-ports", nargs=2, type=int, default=[30304, 30305], metavar=("NM", "ZEVM"))
    parser.add_argument("--zevm-unit", default="expb-zevm-sync")
    parser.add_argument("--nm-unit", default="expb-nm-peer")
    parser.add_argument("--interval", type=float, default=60)
    parser.add_argument("--samples", type=int, default=0, help="0 means follow until interrupted")
    args = parser.parse_args()
    if args.interval <= 0 or args.samples < 0 or not all(1 <= port <= 65535 for port in [args.port, *args.p2p_ports]):
        parser.error("interval, sample count, or port out of range")
    offset = last_time = last_progress = last_signature = None
    last_clients, stages = {}, {}
    last_sockets = None
    i = 0
    while not args.samples or i < args.samples:
        now = time.monotonic()
        row = {"timeUtc": dt.datetime.now(dt.timezone.utc).isoformat(), "clients": {}}
        try:
            sockets = transports(args.p2p_ports)
            acked = sum(x for x, _ in sockets.values())
            received = sum(y for _, y in sockets.values())
            net = {"connections": len(sockets), "ackedBytes": acked, "receivedBytes": received}
            if last_sockets is not None and last_time is not None and sockets.keys() == last_sockets.keys():
                prev = sum(x+y for x, y in last_sockets.values())
                net["socketBytesPerSecond"] = round((acked + received - prev) / (now-last_time), 3)
            row["p2pTcp"] = net
            last_sockets = sockets
        except (OSError, subprocess.SubprocessError) as err:
            row["p2pTcp"] = {"sampleError": type(err).__name__}
            last_sockets = None
        for label, unit in (("zevm", args.zevm_unit), ("nethermind", args.nm_unit)):
            try:
                cur = process(unit)
                prev = last_clients.get(label, {})
                if last_time is not None and cur.get("startTicks") and cur.get("startTicks") == prev.get("startTicks"):
                    for dest, src in (("cpuCores", "cpuSeconds"), ("kernelReadBytesPerSecond", "kernelReadBytes"),
                                      ("kernelWriteBytesPerSecond", "kernelWriteBytes")):
                        cur[dest] = round((cur[src] - prev[src]) / (now - last_time), 3)
                elif label == "zevm":
                    stages = {}
                last_clients[label] = cur
                row["clients"][label] = cur
            except (OSError, ValueError, subprocess.SubprocessError) as err:
                row["clients"][label] = {"sampleError": type(err).__name__}
        try:
            offset, updates, events, skipped = read_log(args.log, offset)
            stages.update(updates)
            row.update(stageProgress=stages, eventsSinceSample=events, logBytesSkipped=skipped)
        except OSError as err:
            row["logError"] = type(err).__name__
        try:
            with urlopen("http://127.0.0.1:%d/healthz" % args.port, timeout=5) as response:
                health = json.load(response)
            row["health"] = {k: health[k] for k in HEALTH if k in health}
            signature = json.dumps(([health.get(k) for k in WORK], stages), sort_keys=True)
            if signature != last_signature:
                last_progress, last_signature = now, signature
            row["secondsSinceObservedProgress"] = round(now - last_progress, 1)
        except (OSError, URLError, ValueError) as err:
            row["healthError"] = type(err).__name__
        print(json.dumps(row, separators=(",", ":")), flush=True)
        last_time = now
        i += 1
        if not args.samples or i < args.samples:
            time.sleep(args.interval)


if __name__ == "__main__":
    main()
