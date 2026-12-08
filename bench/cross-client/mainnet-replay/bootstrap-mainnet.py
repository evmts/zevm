"""Establish and verify isolated full-client parents on the temporary GCE volume."""

import contextlib
import json
import os
from pathlib import Path
import subprocess
import sys
import time
import urllib.error
import urllib.request

import client_exit
from expb.payloads.utils.jwt import JWTProvider

ROOT = Path("/mnt/zevm-expb")
TOOLS = ROOT / "tools"
INPUTS = TOOLS / "inputs"
PARENT = json.loads((INPUTS / "manifest.json").read_text())
HEIGHT = PARENT["first"] - 1
JWT = JWTProvider(TOOLS / "jwt.hex")
LOG = ROOT / "bootstrap.jsonl"


def record(event, **fields):
    row = dict(time=time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), event=event, **fields)
    with LOG.open("a") as stream:
        stream.write(json.dumps(row) + "\n")
    print(json.dumps(row), flush=True)


def rpc(port, method, params, timeout=25):
    headers = {"Content-Type": "application/json"}
    if method.startswith("engine_"):
        headers["Authorization"] = "Bearer " + JWT.get_jwt(expiration_seconds=60)
    request = urllib.request.Request(
        f"http://127.0.0.1:{port}",
        json.dumps(dict(jsonrpc="2.0", id=1, method=method, params=params)).encode(),
        headers,
    )
    result = json.load(urllib.request.urlopen(request, timeout=timeout))
    if "error" in result:
        raise RuntimeError((method, result["error"]))
    return result["result"]


def latest(port):
    return rpc(port, "eth_getBlockByNumber", ["latest", False])


def check_parent(block):
    if (int(block["number"], 16), block["hash"], block["stateRoot"]) != (
        HEIGHT,
        PARENT["parent"],
        PARENT["parentStateRoot"],
    ):
        raise ValueError(("parent mismatch", block["number"], block["hash"], block["stateRoot"]))


def state(unit):
    return subprocess.run(
        ["systemctl", "show", "-p", "ActiveState", "--value", unit], capture_output=True, text=True
    ).stdout.strip()


@contextlib.contextmanager
def service(name, launcher, db, port, extra=()):
    unit = "expb-" + name
    client = "nethermind" if port == 18545 else "zevm"
    data = ROOT / (name + "-run")
    data.mkdir(exist_ok=True)
    log = data / "process.log"
    if state(unit) in ("active", "activating"):
        raise RuntimeError(f"unit already active: {unit}")
    subprocess.run(
        [
            "sudo",
            "-n",
            "systemd-run",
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
            "KillSignal=SIGINT",
            "-p",
            "TimeoutStopSec=240",
            "-p",
            "LimitNOFILE=262144",
            "-p",
            "WorkingDirectory=" + str(data),
            *client_exit.stop_properties(client),
            "-p",
            "StandardOutput=append:" + str(log),
            "-p",
            "StandardError=append:" + str(log),
            *extra,
            "/usr/bin/bash",
            launcher,
            db,
            data,
        ],
        check=True,
    )
    try:
        startup_deadline = time.monotonic() + (1800 if client == "nethermind" else 900)
        while time.monotonic() < startup_deadline:
            if state(unit) not in ("active", "activating"):
                raise RuntimeError(f"{unit} exited, see {log}")
            try:
                if rpc(port, "eth_blockNumber", []):
                    break
            except (OSError, RuntimeError):
                pass
            time.sleep(1)
        else:
            raise TimeoutError(f"{unit} RPC did not open before its startup deadline; see {log}")
        yield data
    finally:
        if state(unit) in ("active", "activating"):
            client_exit.stop(unit, log, client)


def recovery_payloads():
    directory = TOOLS / "recovery-inputs"
    blocks = {}
    previous = None
    for p, f in zip(
        (directory / "payloads.jsonl").read_text().splitlines(),
        (directory / "fcus.jsonl").read_text().splitlines(),
        strict=True,
    ):
        payload, fc = json.loads(p), json.loads(f)
        block = payload["params"][0]
        number = int(block["blockNumber"], 16)
        if (previous is not None and block["parentHash"] != previous) or fc["params"][0][
            "headBlockHash"
        ] != block["blockHash"]:
            raise ValueError(f"recovery input discontinuity at {number}")
        previous = block["blockHash"]
        blocks[number] = (payload, fc)
    check_parent({**block, "number": block["blockNumber"], "hash": block["blockHash"]})
    if sorted(blocks) != list(range(26032430, HEIGHT + 1)):
        raise ValueError("unexpected recovery range")
    return blocks


def catch_up(port, engine, blocks):
    head = latest(port)
    for n in range(int(head["number"], 16) + 1, HEIGHT + 1):
        payload, fc = blocks[n]
        b = payload["params"][0]
        if head["hash"] != b["parentHash"]:
            raise ValueError(("recovery parent mismatch", n))
        for call in (payload, fc):
            result = rpc(engine, call["method"], call["params"], timeout=90)
            status = result.get("payloadStatus", result)
            if status["status"] != "VALID" or status["latestValidHash"] != b["blockHash"]:
                raise ValueError(("recovery response", n, status))
        head = latest(port)
        if (head["hash"], head["stateRoot"], head["receiptsRoot"]) != (
            b["blockHash"],
            b["stateRoot"],
            b["receiptsRoot"],
        ):
            raise ValueError(("recovery root mismatch", n))
    check_parent(head)


def seal(src, dest):
    subprocess.run(["btrfs", "subvolume", "snapshot", "-r", src, dest], check=True)


def qualify_nethermind(blocks):
    dest = ROOT / "nethermind-parent"
    if dest.exists():
        return
    with service("nm-restore", TOOLS / "start-nethermind.sh", ROOT / "nethermind-original", 18545):
        last = None
        still = time.monotonic()
        deadline = time.monotonic() + 1800
        while time.monotonic() < deadline:
            block = latest(18545)
            if block is None:
                time.sleep(2)
                continue
            height = int(block["number"], 16)
            if height != last:
                record("nethermind-restoring", height=height)
                last, still = height, time.monotonic()
            if height == HEIGHT:
                check_parent(block)
                break
            if height > HEIGHT:
                raise ValueError(("restore overshot pinned head", height))
            if height + 1 in blocks and time.monotonic() - still > 120:
                catch_up(18545, 18551, blocks)
                break
            time.sleep(4)
        else:
            raise TimeoutError("Nethermind archive did not reach parent")
    seal(ROOT / "nethermind-original", dest)
    record("nethermind-parent-sealed", height=HEIGHT, hash=PARENT["parent"])


def round(client, label, launcher, options=()):
    out = ROOT / "rounds" / label
    if (out / "round-complete.json").is_file():
        return
    if out.exists():
        raise FileExistsError(f"incomplete round at {out}")
    port, engine = (18545, 18551) if client == "nethermind" else (18546, 18552)
    subprocess.run(
        [
            "taskset",
            "-c",
            "6,7",
            sys.executable,
            TOOLS / "gce-round.py",
            "--parent",
            ROOT / (client + "-parent"),
            "--out",
            out,
            "--start",
            launcher,
            "--client",
            client,
            "--inputs",
            INPUTS,
            "--jwt",
            TOOLS / "jwt.hex",
            "--k6",
            TOOLS / "bin/k6",
            "--rpc",
            f"http://127.0.0.1:{port}",
            "--engine",
            f"http://127.0.0.1:{engine}",
            "--reset-page-cache",
            "--release-clone",
            *options,
        ],
        check=True,
    )
    v = json.loads((out / "expb/verified.json").read_text())
    record("verified-round", label=label, metrics=v["metrics"], restart=v["cleanRestart"])


def seed_zevm(blocks):
    target = ROOT / "zevm-parent"
    if target.exists():
        return
    peer = ROOT / "nethermind-peer"
    if not peer.exists():
        subprocess.run(["btrfs", "subvolume", "snapshot", ROOT / "nethermind-parent", peer], check=True)
    dest = ROOT / "zevm-original"
    if not dest.exists():
        subprocess.run(["btrfs", "subvolume", "create", dest], check=True)
    with service("nm-peer", TOOLS / "start-nethermind.sh", peer, 18545, ["--setenv=EXPB_SERVE_PEER=1"]):
        check_parent(latest(18545))
        enode = rpc(18545, "admin_nodeInfo", [])["enode"]
        if "@127.0.0.1:30304" not in enode:
            raise RuntimeError("unexpected Nethermind peer address")
        with service(
            "zevm-sync", TOOLS / "start-zevm.sh", dest, 18546, ["--setenv=EXPB_PEER_ENODE=" + enode]
        ) as run_directory:
            log = run_directory / "process.log"
            with log.open() as stream:
                nodes = [json.loads(x) for x in stream if x.startswith("{") and '"p2p_started"' in x]
            if not nodes:
                raise RuntimeError(f"ZEVM did not publish its peer identity; see {log}")
            remote = nodes[-1]["enode"].split("@")[0] + "@127.0.0.1:30305"
            rpc(18545, "admin_addPeer", [remote, True])
            fc = blocks[HEIGHT][1]
            result = rpc(18552, fc["method"], fc["params"])
            record("zevm-sync-requested", status=result["payloadStatus"]["status"])
            last_response = time.monotonic()
            while True:
                if state("expb-zevm-sync") != "active":
                    raise RuntimeError("ZEVM sync process exited")
                pid = subprocess.check_output(
                    ["systemctl", "show", "-p", "MainPID", "--value", "expb-zevm-sync"], text=True
                ).strip()
                proc = Path("/proc") / pid
                io = dict(row.split(": ", 1) for row in (proc / "io").read_text().splitlines())
                work = {
                    "pid": int(pid),
                    "kernelReadBytes": int(io["read_bytes"]),
                    "kernelWriteBytes": int(io["write_bytes"]),
                }
                try:
                    with urllib.request.urlopen("http://127.0.0.1:16060/healthz", timeout=30) as response:
                        health = json.load(response)
                    block = latest(18546)
                except OSError as err:
                    silent = time.monotonic() - last_response
                    record("zevm-health-unavailable", seconds=int(silent), error=type(err).__name__, **work)
                    if silent >= 1800:
                        raise TimeoutError(f"ZEVM health unavailable for 30 minutes; see {log}") from err
                    time.sleep(15)
                    continue
                last_response = time.monotonic()
                height = int(block["number"], 16)
                record(
                    "zevm-sync-progress",
                    height=height,
                    **work,
                    **{
                        k: health.get(k)
                        for k in [
                            "snapPhase",
                            "snapPeers",
                            "snapPivotBlock",
                            "snapAccountsSynced",
                            "snapStorageSlotsSynced",
                            "snapBytecodesSynced",
                            "snapHealNodes",
                            "snapRepivots",
                            "residentMemoryBytes",
                        ]
                    },
                )
                if height == HEIGHT:
                    check_parent(block)
                    break
                if height > HEIGHT:
                    raise ValueError(("ZEVM overshot parent", height))
                if height + 1 in blocks and health.get("snapPhase") == "synced":
                    catch_up(18546, 18552, blocks)
                    break
                time.sleep(60)
    with service("zevm-reopen", TOOLS / "start-zevm.sh", dest, 18546):
        check_parent(latest(18546))
    seal(dest, target)
    record("zevm-parent-sealed", height=HEIGHT, hash=PARENT["parent"])


if __name__ == "__main__":
    while not (ROOT / "milestones").exists() or "snapshot-extracted" not in (ROOT / "milestones").read_text():
        if state("expb-restore") not in ("active", "activating"):
            raise RuntimeError("restore stopped before extraction; see restore.log")
        time.sleep(60)
    blocks = recovery_payloads()
    record("pinned-recovery-inputs-verified", blocks=len(blocks))
    qualify_nethermind(blocks)
    # Re-open and time the first client before running a long isolated peer sync.
    round("nethermind", "nethermind-1", TOOLS / "start-nethermind.sh")
    archive = ROOT / "download/mainnet-archive-flat-history-26032570.tar.zst"
    if archive.exists() and (ROOT / "rounds/nethermind-1/round-complete.json").is_file():
        archive.unlink()
        record("released-verified-download")
    # Establish a replicated single-client reference while the dedicated disk is
    # idle. The paired series below still alternates client order after sync.
    for label in ("nethermind-reference-2", "nethermind-reference-3"):
        round("nethermind", label, TOOLS / "start-nethermind.sh")
    nm_options = ["--nethermind-diagnostics", "--perf-profile", "--trace-sync"]
    hook = TOOLS / "nethermind-runtime-gc/RuntimeSampler.dll"
    if not hook.is_file():
        hook = TOOLS / "RuntimeSampler.dll"
    if hook.is_file():
        nm_options.extend(("--nethermind-runtime-hook", str(hook)))
    round("nethermind", "nethermind-trace", TOOLS / "start-nethermind.sh", nm_options)
    nm_stages = TOOLS / "nethermind-trace.sh"
    if nm_stages.is_file():
        round("nethermind", "nethermind-engine-stages", nm_stages, [*nm_options, "--nethermind-engine-stages"])
    seed_zevm(blocks)
    for client, label in [
        ("zevm", "zevm-1"),
        ("zevm", "zevm-2"),
        ("nethermind", "nethermind-2"),
        ("nethermind", "nethermind-3"),
        ("zevm", "zevm-3"),
    ]:
        round(client, label, TOOLS / ("start-" + client + ".sh"))
    record("matched-replay-complete")
    timing = TOOLS / "zevm-trace.sh"
    if timing.is_file():
        round("zevm", "zevm-trace", timing,
              ("--zevm-stages", "--zevm-diagnostics", "--perf-profile", "--trace-sync"))
    # Rotate the optional policy runs so a single flavour does not always run last.
    policies = ["zevm-baseline", "zevm-jit-conservative", "zevm-jit-aggressive"]
    available = [label for label in policies if (TOOLS / (label + ".sh")).is_file()]
    for index in range(3):
        offset = index % len(available) if available else 0
        for label in available[offset:] + available[:offset]:
            round("zevm", f"{label}-{index + 1}", TOOLS / (label + ".sh"))
    profile = TOOLS / "zevm-jit-profile.sh"
    if profile.is_file():
        round("zevm", "zevm-jit-profile", profile, ("--jit-profile", "--zevm-diagnostics", "--perf-profile", "--trace-sync"))
    record("benchmark-finished")
