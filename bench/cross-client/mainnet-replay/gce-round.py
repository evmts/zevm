"""Replay a Btrfs parent clone and verify every header after a clean node restart."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import time
import urllib.request
import uuid

import run
import client_exit
import perf_profile
import parity


def call(*args):
    return subprocess.check_output(args, text=True).strip()


def main(args):
    round_started = time.monotonic()
    if args.nethermind_diagnostics:
        import nethermind_trace
    parent = args.parent.resolve(strict=True)
    result = args.out.resolve()
    if call("btrfs", "property", "get", "-ts", parent, "ro") != "ro=true":
        raise ValueError(f"expected a read-only parent subvolume: {parent}")
    result.mkdir(parents=True, exist_ok=False)
    db, directory = result / "db", result / "node"
    directory.mkdir()
    # node stdout/stderr and its binary share the same executable and config across restart.
    log = result / "process.log"
    binary = args.start.resolve(strict=True)
    unit = "expb-round-" + uuid.uuid4().hex[:12]
    os_type = call("uname", "-srmo")
    args.out = result / "expb"
    if args.reset_page_cache and call("findmnt", "-n", "-o", "LABEL", "-T", parent) != "zevm-expb":
        raise ValueError("cold-page-cache runs require the dedicated zevm-expb filesystem")
    subprocess.run(["btrfs", "subvolume", "snapshot", parent, db], check=True)
    if args.reset_page_cache:
        subprocess.run(["sync"], check=True)
        subprocess.run(
            ["sudo", "-n", "tee", "/proc/sys/vm/drop_caches"],
            input=b"3\n",
            stdout=subprocess.DEVNULL,
            check=True,
        )

    fixture = json.loads((args.inputs / "manifest.json").read_text())

    exits = []

    def start(expected_height):
        subprocess.run(
            [
                "sudo",
                "-n",
                "systemd-run",
                "--quiet",
                "--collect",
                "--unit",
                unit,
                "--uid",
                str(os.getuid()),
                "-p",
                "IPAddressDeny=any",
                "-p",
                "IPAddressAllow=localhost",
                "-p",
                "LimitNOFILE=262144",
                "-p",
                "KillSignal=SIGINT",
                "-p",
                "TimeoutStopSec=180",
                "-p",
                "AllowedCPUs=" + args.cpus,
                "-p",
                "MemoryMax=" + args.memory,
                "-p",
                "WorkingDirectory=" + str(directory),
                *client_exit.stop_properties(args.client),
                *(["--setenv=ZEVM_PROFILE=log", "--setenv=ZEVM_LOG_LEVEL=info"] if args.zevm_stages else []),
                *(nethermind_trace.service_properties(args.nethermind_runtime_hook, args.nethermind_engine_stages) if args.nethermind_diagnostics else ()),
                "-p",
                "StandardOutput=append:" + str(log),
                "-p",
                "StandardError=append:" + str(log),
                "/usr/bin/bash",
                binary,
                db,
                directory,
            ],
            check=True,
        )
        deadline = time.monotonic() + 600
        height = None
        while time.monotonic() < deadline:
            state = call("systemctl", "show", unit, "-p", "ActiveState", "--value")
            if state not in ("active", "activating"):
                raise RuntimeError(f"client exited during startup ({state}), see {log}")
            try:
                height = int(run.rpc(args.rpc, "eth_blockNumber", []), 16)
                if height == expected_height:
                    return int(call("systemctl", "show", unit, "-p", "MainPID", "--value"))
            except (OSError, KeyError, ValueError):
                pass
            if height is not None and height > expected_height:
                raise ValueError(f"client opened at {height}, beyond expected {expected_height}")
            time.sleep(0.5)
        raise TimeoutError(f"expected client height {expected_height}, last seen {height}, see {log}")

    def stop():
        exits.append(client_exit.stop(unit, log, args.client))

    def restart(replay_started):
        confirming = time.monotonic()
        try:
            run.check_head(args.rpc, fixture["last"], fixture["lastHash"], fixture["lastStateRoot"])
        except ValueError as err:
            raise RuntimeError(f"client missed the expected end before shutdown, see {args.out / 'k6.log'}") from err
        scrape_started = time.monotonic()
        if args.zevm_diagnostics:
            for route, filename in (("/metrics", "metrics.prom"), ("/debug/storage", "storage.json")):
                with urllib.request.urlopen("http://127.0.0.1:16060" + route, timeout=15) as response:
                    (result / filename).write_bytes(response.read())
        if args.nethermind_diagnostics:
            nethermind_trace.snapshot(result, "after", args.client_pid)
        closing = time.monotonic()
        stop()
        stopped = time.monotonic()
        start(fixture["last"])
        return {
            "preStopHeadCheckSeconds": scrape_started - confirming,
            "postReplayDiagnosticsSeconds": closing - scrape_started if args.zevm_diagnostics or args.nethermind_diagnostics else 0,
            "processExit": exits[-1],
            "stopSeconds": stopped - closing,
            "k6ThroughCleanExitSeconds": stopped - replay_started,
            "restartToRpcSeconds": time.monotonic() - stopped,
        }

    try:
        args.client_pid = start(fixture["first"] - 1)
        exe = Path("/proc") / str(args.client_pid) / "exe"
        settings = {
            "benchmarkHost": parity.host_settings(args.client_pid, parent),
            "clientExecutable": os.readlink(exe),
            "kernel": os_type,
            "client": args.client,
            "allowedCpus": sorted(os.sched_getaffinity(args.client_pid)),
            "memoryMax": args.memory,
            "resetPageCacheBeforeStart": args.reset_page_cache,
            "parentSubvolume": str(parent),
            "launcher": str(binary),
            "warmupBlocks": args.warmup,
            "launcherSha256": hashlib.sha256(binary.read_bytes()).hexdigest(),
            "diagnostics": {
                "perfCpuSamplesPerSecond": 499 if args.perf_profile else 0,
                "schedulerSampleIntervalSeconds": 0.2 if args.perf_profile else None,
                "fileSyncTracepoints": args.trace_sync,
                "zevmNativeStages": args.zevm_stages,
                "zevmMetrics": args.zevm_diagnostics,
                "nativeCodegen": args.jit_profile,
                "nethermindNativeStagesAndMetrics": args.nethermind_diagnostics,
                "nethermindEngineStages": args.nethermind_engine_stages,
            },
        }
        profiler = perf_profile.sample_client(args.client_pid, result, trace_sync=args.trace_sync) if args.perf_profile else None
        if args.nethermind_runtime_hook:
            hook = args.nethermind_runtime_hook.resolve(strict=True)
            settings["diagnostics"]["nethermindRuntimeHookSha256"] = hashlib.sha256(hook.read_bytes()).hexdigest()
            profiler = nethermind_trace.runtime_window(result, args.client_pid, profiler)
        # Pin the actual executable inode. Reading it here would warm its code
        # pages during a cold-cache benchmark, so hash only after the replay.
        with exe.open("rb") as stream:
            if args.nethermind_diagnostics:
                nethermind_trace.snapshot(result, "before", args.client_pid)
            run.run(
                args, after_replay=restart, compiler_log=log if args.jit_profile else None, profiler=profiler
            )
            settings["clientExecutableSha256"] = hashlib.file_digest(stream, "sha256").hexdigest()
        (result / "settings.json").write_text(json.dumps(settings, indent=2) + "\n")
        if args.perf_profile:
            perf_profile.report_client(result)
    finally:
        state = call("systemctl", "show", unit, "-p", "ActiveState", "--value")
        if state in ("active", "activating"):
            stop()

    verified = args.out / "verified.json"
    if len(exits) != 2:
        raise RuntimeError(f"expected two clean exits, observed {exits}")
    if args.nethermind_diagnostics:
        nethermind_trace.extract(log, args.inputs, result, args.warmup, engine_stages=args.nethermind_engine_stages)
    if args.zevm_stages:
        subprocess.run(
            [sys.executable, Path(__file__).with_name("zevm_stages.py"), "--process-log", log,
             "--payloads", args.inputs / "payloads.jsonl", "--warmup", str(args.warmup),
             "--out", result / "zevm-stages.jsonl"], check=True,
        )
    if args.release_clone:
        # Only this round's new writable clone is eligible. Wait for its COW
        # extent cleanup before the next client starts its timed run.
        subprocess.run(["sudo", "-n", "btrfs", "subvolume", "delete", "--commit-after", db], check=True)
        subprocess.run(["sudo", "-n", "btrfs", "subvolume", "sync", result], check=True)
    marker = result / "round-complete.json"
    pending = marker.with_suffix(".tmp")
    with verified.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    completion = {
        "verifiedSha256": digest,
        "exits": exits,
        "roundWallSeconds": time.monotonic() - round_started,
    }
    pending.write_text(json.dumps(completion, indent=2) + "\n")
    pending.replace(marker)


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--parent", type=Path, required=True)
    p.add_argument("--out", type=Path, required=True)
    p.add_argument(
        "--start",
        type=Path,
        required=True,
        help="Bash launcher accepting database and node working directories",
    )
    p.add_argument("--client", choices=["zevm", "nethermind"], required=True)
    p.add_argument("--inputs", type=Path, required=True)
    p.add_argument("--jwt", type=Path, required=True)
    p.add_argument("--k6", required=True)
    p.add_argument("--rpc", required=True)
    p.add_argument("--engine", required=True)
    p.add_argument("--cpus", default="0-5")
    p.add_argument("--memory", default="48G")
    p.add_argument("--port", type=int, default=17657)
    p.add_argument("--warmup", type=int, default=16)
    p.add_argument(
        "--perf-profile", action="store_true", help="record a separate user-mode CPU profile with Linux perf"
    )
    p.add_argument("--trace-sync", action="store_true", help="also record fsync/fdatasync entry and exit with --perf-profile")
    p.add_argument("--nethermind-diagnostics", action="store_true", help="log and verify Nethermind per-block stage timings and record before/after metrics")
    p.add_argument("--nethermind-runtime-hook", type=Path, help="measure process-wide CLR compilation, GC and thread-pool counters with the diagnostic StartupHook")
    p.add_argument("--nethermind-engine-stages", action="store_true", help="verify Engine, sender-recovery and head-commit spans from the instrumented Nethermind build")
    p.add_argument("--zevm-stages", action="store_true", help="record and verify hash-keyed native ZEVM stage and storage windows")
    p.add_argument(
        "--zevm-diagnostics", action="store_true", help="save ZEVM metrics after a diagnostic round"
    )
    p.add_argument(
        "--jit-profile",
        action="store_true",
        help="collect completion records from the instrumented ZEVM executable",
    )
    p.add_argument("--release-clone", action="store_true", help="release this round’s verified writable clone after restart")
    p.add_argument("--reset-page-cache", action="store_true")
    args = p.parse_args()
    if args.trace_sync and not args.perf_profile:
        p.error("--trace-sync requires --perf-profile")
    if args.nethermind_diagnostics and args.client != "nethermind":
        p.error("--nethermind-diagnostics requires --client nethermind")
    if (args.nethermind_runtime_hook or args.nethermind_engine_stages) and not args.nethermind_diagnostics:
        p.error("Nethermind runtime and Engine tracing require --nethermind-diagnostics")
    if (args.zevm_stages or args.zevm_diagnostics or args.jit_profile) and args.client != "zevm":
        p.error("ZEVM diagnostic flags require --client zevm")
    main(args)
