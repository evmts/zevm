"""Run Nethermind's upstream EXPB k6 workload against a running local Engine API."""

import argparse
import hashlib
import json
import math
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request
from contextlib import ExitStack
from pathlib import Path
from urllib.parse import urlsplit

from expb.clients import Client
from expb.payloads.executor.services.k6 import build_k6_script_config, get_k6_script_content
from expb.payloads.executor.services.payload_server import get_payload_server_script


def rpc(url, method, params):
    data = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    req = urllib.request.Request(url, data, {"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=15) as response:
        return json.load(response)["result"]


def check_head(url, number, block_hash, state_root):
    block = rpc(url, "eth_getBlockByNumber", ["latest", False])
    if (int(block["number"], 16), block["hash"], block["stateRoot"]) != (number, block_hash, state_root):
        raise ValueError(
            f"unexpected starting or ending head: {block['number']} {block['hash']} {block['stateRoot']}"
        )


def verify_engine_pid(proc, port):
    # The endpoint under test must be a listener owned by the measured process.
    listen = set()
    for name in ("tcp", "tcp6"):
        table = proc / "net" / name
        if table.is_file():
            for line in table.read_text().splitlines()[1:]:
                fields = line.split()
                if fields[3] == "0A" and int(fields[1].split(":")[1], 16) == port:
                    listen.add("socket:[" + fields[9] + "]")
    for fd in (proc / "fd").iterdir():
        try:
            if os.readlink(fd) in listen:
                return
        except FileNotFoundError:
            continue  # A live client may close a descriptor during enumeration.
    raise ValueError(f"{proc.name} does not own the Engine API listener on port {port}")


def process_sample(proc):
    # stat fields 14, 15, and 22 follow pid and the parenthesized process name.
    fields = (proc / "stat").read_text().rsplit(")", 1)[1].split()
    io = dict(line.split(": ") for line in (proc / "io").read_text().splitlines())
    # VmHWM is the lifetime peak of this fresh client, including startup.
    status = (proc / "status").read_text().splitlines()
    peak_kib = int(next(line for line in status if line.startswith("VmHWM:")).split()[1])
    return (
        int(fields[19]),
        int(fields[11]),
        int(fields[12]),
        int(io["read_bytes"]),
        int(io["write_bytes"]),
        time.monotonic_ns(),
        peak_kib,
    )


def process_usage(first, last):
    if first[0] != last[0]:
        raise RuntimeError("client process changed during replay")
    ticks = os.sysconf("SC_CLK_TCK")
    return {
        "interval": "k6 invocation including warmup and RPC delivery",
        "userCpuSeconds": (last[1] - first[1]) / ticks,
        "systemCpuSeconds": (last[2] - first[2]) / ticks,
        "storageReadBytes": last[3] - first[3],
        "storageWriteBytes": last[4] - first[4],
        "elapsedSeconds": (last[5] - first[5]) / 1e9,
        "clockTicksPerSecond": ticks,
        "peakRssSinceClientStartKiB": last[6],
    }


def completed_codegen(lines):
    marker = b"ZEVM_BENCH_CODEGEN "
    cpu_ns = count = 0
    threads, boundaries, intervals = set(), [], []
    for line in lines:
        if marker not in line:
            continue
        fields = dict(item.split(b"=", 1) for item in line.split(marker, 1)[1].split())
        if not all(value.isdigit() for value in fields.values()):
            raise ValueError("malformed compiler measurement in client log")
        cpu_ns += int(fields[b"user_and_kernel_cpu_ns"])
        int(fields[b"code_bytes"])
        if b"tid" in fields:
            start, end = int(fields[b"start_ns"]), int(fields[b"end_ns"])
            if end < start:
                raise ValueError("compiler wall time went backwards")
            tid = int(fields[b"tid"])
            threads.add(tid)
            intervals.append({
                "tid": tid, "startMonotonicNs": start, "endMonotonicNs": end,
                "cpuNs": int(fields[b"user_and_kernel_cpu_ns"]), "codeBytes": int(fields[b"code_bytes"]),
            })
            if start < end:
                boundaries.extend(((start, 1), (end, -1)))
        count += 1
    result = {"count": count, "cpuNs": cpu_ns}
    if threads:
        active = peak = 0
        for _, delta in sorted(boundaries):
            active += delta
            peak = max(active, peak)
        result.update(threadsWithCompletions=len(threads), peakOverlappingCompilerCalls=peak, intervals=intervals)
    return result


def replay_metrics(samples, expected, gas):
    durations = {"newPayload": [], "forkchoiceUpdated": [], "iteration": []}
    with samples.open() as stream:
        for line in stream:
            row = json.loads(line)
            if row["type"] != "Point":
                continue
            data = row["data"]
            if row["metric"] == "checks" and data["value"] != 1:
                raise ValueError(f"failed upstream k6 check: {data['tags'].get('check')}")
            if data.get("tags", {}).get("scenario") != "replay":
                continue
            if row["metric"] == "iteration_duration":
                durations["iteration"].append(data["value"])
            if row["metric"] == "http_req_duration" and data["tags"].get("kind") in (
                "newPayload",
                "forkchoiceUpdated",
            ):
                durations[data["tags"]["kind"]].append(data["value"])
    metrics = {}
    for name, values in durations.items():
        if len(values) != expected or any(v < 0 or not math.isfinite(v) for v in values):
            raise ValueError(f"expected {expected} valid {name} latency samples, found {len(values)}")
        values.sort()
        metrics[name] = {"samples": expected, "sumMs": sum(values)}
        for label, quantile in (("p50Ms", 0.50), ("p99Ms", 0.99)):
            position = (expected - 1) * quantile
            lo = math.floor(position)
            hi = math.ceil(position)
            metrics[name][label] = values[lo] + (values[hi] - values[lo]) * (position - lo)
    metrics["measuredGas"] = gas
    metrics["iterationMGasPerSecond"] = gas / (metrics["iteration"]["sumMs"] * 1000)
    return metrics


def run(args, after_replay=None, compiler_log=None, profiler=None):
    for endpoint in (args.rpc, args.engine):
        url = urlsplit(endpoint)
        if url.scheme != "http" or url.hostname not in ("127.0.0.1", "::1", "localhost"):
            raise ValueError("use a loopback RPC endpoint on the benchmark host")
    proc = None
    if args.client_pid is not None:
        if args.client_pid <= 0 or sys.platform != "linux":
            raise ValueError("--client-pid requires a positive Linux process ID")
        proc = Path("/proc") / str(args.client_pid)
        verify_engine_pid(proc, urlsplit(args.engine).port or 80)
    fixture = json.loads((args.inputs / "manifest.json").read_text())
    for name in ("payloads.jsonl", "fcus.jsonl"):
        with (args.inputs / name).open("rb") as src:
            if hashlib.file_digest(src, "sha256").hexdigest() != fixture["sha256"][name]:
                raise ValueError(f"input differs from manifest: {name}")
    total = fixture["last"] - fixture["first"] + 1
    if not 0 <= args.warmup < total:
        raise ValueError("warmup must leave at least one measured block")
    check_head(args.rpc, fixture["first"] - 1, fixture["parent"], fixture["parentStateRoot"])
    args.out.mkdir(parents=True, exist_ok=False)
    # EXPB uses the client enum only to label its k6 scenario. ZEVM is an external engine.
    config = build_k6_script_config(args.client, "replay", Client.NETHERMIND, total - args.warmup)
    config["options"]["scenarios"]["replay"]["tags"]["client_type"] = args.client
    script = args.out / "k6.js"
    hashes = []
    with (args.inputs / "fcus.jsonl").open() as choices:
        hashes.extend(json.loads(line)["params"][0]["headBlockHash"] for line in choices)
    if len(hashes) != total:
        raise ValueError("forkchoice count differs from manifest")
    upstream = get_k6_script_content()
    guard = "      if (payloadStatus !== 'VALID') {"
    if upstream.count(guard) != 1:
        raise ValueError("unexpected upstream Engine response check")
    extra = """      const status = kind === 'newPayload' ? body.result : body.result.payloadStatus;
      if (!status || status.latestValidHash !== expectedHashes[idx]) {
        valid = false;
        diagnostic = 'wrong latestValidHash';
      }
"""
    script.write_text(
        "const expectedHashes = " + json.dumps(hashes) + ";\n" + upstream.replace(guard, extra + guard)
    )
    cfg = args.out / "k6-config.json"
    cfg.write_text(json.dumps(config, indent=2))
    serving = get_payload_server_script()
    bind = 'ThreadingHTTPServer(("0.0.0.0", PORT), RequestHandler)'
    if serving.count(bind) != 1:
        raise ValueError("unexpected upstream payload-server bind")
    server_script = args.out / "serve.py"
    server_script.write_text(serving.replace(bind, bind.replace("0.0.0.0", "127.0.0.1")))
    server_url = f"http://127.0.0.1:{args.port}"
    # Drop inherited EXPB settings such as pre-block cache eviction for reproducibility.
    env = {key: val for key, val in os.environ.items() if not key.startswith("EXPB_")}
    env.update(
        EXPB_SERVER_PORT=str(args.port),
        EXPB_TOTAL=str(total),
        EXPB_PAYLOADS_FILE=str((args.inputs / "payloads.jsonl").resolve()),
        EXPB_FCUS_FILE=str((args.inputs / "fcus.jsonl").resolve()),
        EXPB_PAYLOAD_SERVER_URL=server_url,
        EXPB_ENGINE_ENDPOINT=args.engine,
        EXPB_CONFIG_FILE_PATH=str(cfg.resolve()),
        EXPB_JWTSECRET_FILE_PATH=str(args.jwt.resolve()),
        EXPB_PAYLOADS_WARMUP=str(args.warmup),
        EXPB_PER_PAYLOAD_METRICS="1",
        K6_NO_USAGE_REPORT="true",
    )
    runinfo = {
        "client": args.client,
        "clientVersion": rpc(args.rpc, "web3_clientVersion", []),
        "first": fixture["first"],
        "last": fixture["last"],
        "warmup": args.warmup,
    }
    with ExitStack() as stack:
        logs = stack.enter_context((args.out / "server.log").open("w"))
        server = subprocess.Popen([sys.executable, server_script], env=env, stdout=logs, stderr=logs)
        try:
            for attempt in range(100):
                if server.poll() is not None:
                    raise RuntimeError("EXPB payload server exited during startup")
                try:
                    with urllib.request.urlopen(server_url + "/ready", timeout=1) as ready:
                        if ready.status == 200:
                            break
                except urllib.error.URLError:
                    pass
                time.sleep(0.1)
            else:
                raise TimeoutError("EXPB payload server did not become ready")
            log = stack.enter_context((args.out / "k6.log").open("w"))
            with ExitStack() as measurement:
                if profiler is not None:
                    measurement.enter_context(profiler)
                if compiler_log is not None:
                    compiler_offset = compiler_log.stat().st_size
                if proc is not None:
                    before = process_sample(proc)
                replay_started = time.monotonic()
                subprocess.run(
                    [args.k6, "run", "--out", f"json={args.out / 'samples.jsonl'}", str(script)],
                    env=env,
                    stdout=log,
                    stderr=log,
                    check=True,
                )
                if proc is not None:
                    runinfo["clientProcess"] = process_usage(before, process_sample(proc))
                if compiler_log is not None:
                    with compiler_log.open("rb") as log_bytes:
                        log_bytes.seek(compiler_offset)
                        compiler = completed_codegen(log_bytes)
                    cpu = runinfo["clientProcess"]
                    client_cpu_seconds = cpu["userCpuSeconds"] + cpu["systemCpuSeconds"]
                    compiler["fractionOfClientCpu"] = (
                        compiler["cpuNs"] / (client_cpu_seconds * 1e9) if client_cpu_seconds else None
                    )
                    runinfo["completedNativeCodegen"] = compiler
            if after_replay is not None:
                runinfo["cleanRestart"] = after_replay(replay_started)
        finally:
            server.terminate()
            server.wait(timeout=10)
    check_head(args.rpc, fixture["last"], fixture["lastHash"], fixture["lastStateRoot"])
    with (args.inputs / "payloads.jsonl").open() as src:
        measured_gas = 0
        for index, line in enumerate(src):
            block = json.loads(line)["params"][0]
            if index >= args.warmup:
                measured_gas += int(block["gasUsed"], 16)
            canonical = rpc(args.rpc, "eth_getBlockByNumber", [block["blockNumber"], False])
            if (
                any(canonical[key] != block[key] for key in ("stateRoot", "receiptsRoot"))
                or canonical["hash"] != block["blockHash"]
            ):
                raise ValueError(f"post-run canonical header mismatch at {block['blockNumber']}")
    runinfo["metrics"] = replay_metrics(args.out / "samples.jsonl", total - args.warmup, measured_gas)
    runinfo["canonical"] = {
        "parent": fixture["parent"],
        "parentStateRoot": fixture["parentStateRoot"],
        "tip": canonical["hash"],
        "tipStateRoot": canonical["stateRoot"],
        "tipReceiptsRoot": canonical["receiptsRoot"],
        "verifiedHeaders": total,
    }
    runinfo["inputsSha256"] = fixture["sha256"]
    (args.out / "verified.json").write_text(json.dumps(runinfo, indent=2) + "\n")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--inputs", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--client", choices=("zevm", "nethermind"), required=True)
    parser.add_argument(
        "--client-pid", type=int, help="Linux PID owning the Engine listener, to measure all client threads"
    )
    parser.add_argument("--jwt", required=True, type=Path)
    parser.add_argument("--rpc", default="http://127.0.0.1:8545")
    parser.add_argument("--engine", default="http://127.0.0.1:8551")
    parser.add_argument("--port", type=int, default=17657)
    parser.add_argument("--k6", default="k6")
    parser.add_argument("--warmup", type=int, default=16)
    run(parser.parse_args())
