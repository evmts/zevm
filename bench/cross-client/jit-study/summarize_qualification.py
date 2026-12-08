"""Summarize repeated clean-database qualification rounds with identical Engine inputs and roots."""

import argparse
import hashlib
import json
import statistics
from pathlib import Path


def summarize(trials, oracle):
    if not oracle["afterColdReopen"]:
        raise ValueError("the independent oracle must verify after a clean reopen")
    canonical = oracle["canonical"]
    if canonical["verifiedHeaders"] != 32 or oracle["inputsSha256"] != {
        "payloads.jsonl": "34f1014b742a15c67eca87fefd135e59d6b31c3d3caab34eaf1da546beeb4e5a",
        "fcus.jsonl": "62aa8160540734eaa390b685d63c27e185eef1f602c9157094b8d58a9f7098ba",
    }:
        raise ValueError("the oracle is for a different synthetic chain")
    runs = {}
    settings = None
    seen = set()
    for path in trials:
        raw = path.read_bytes()
        receipt = json.loads(raw)
        label = receipt["series"]
        if label in seen:
            raise ValueError(f"repeated trial {label}")
        seen.add(label)
        if receipt.get("diagnosticLedger", False):
            raise ValueError(f"timing trial {label} enabled ledger diagnostics")
        if (receipt["canonical"] != canonical or
                receipt["inputSha256"] != oracle["inputsSha256"] or
                receipt["coldReopenVerifiedHeaders"] != canonical["verifiedHeaders"]):
            raise ValueError(f"independent canonical verification differs for {label}")
        this = {k: receipt[k] for k in ("clientCpus", "driverCpus", "warmupBlocks", "speculative")}
        if settings is not None and settings != this:
            raise ValueError(f"resource or warmup configuration differs for {label}")
        settings = this
        cpu = receipt["cpuIncludingWarmup"]
        if cpu["clockTicksPerSecond"] <= 0 or not 0 < receipt["newPayloadSeconds"] <= receipt["iterationSeconds"]:
            raise ValueError(f"invalid timing in {label}")
        group = runs.setdefault(receipt["binarySha256"], [])
        group.append({
            "trial": label,
            "receiptSha256": hashlib.sha256(raw).hexdigest(),
            "newPayloadMs": round(receipt["newPayloadSeconds"] * 1000, 3),
            "iterationMs": round(receipt["iterationSeconds"] * 1000, 3),
            "mgasPerSecond": round(receipt["throughput"], 3),
            "processCpuSecondsIncludingWarmup": round(cpu["userCpuSeconds"] + cpu["systemCpuSeconds"], 3),
            "processCpuClockTicksPerSecond": cpu["clockTicksPerSecond"],
        })
    if not runs:
        raise ValueError("no rounds specified")
    groups = {}
    for executable, rows in runs.items():
        groups[executable] = {
            "trials": rows,
            "medianMgasPerSecond": statistics.median(r["mgasPerSecond"] for r in rows),
            "medianNewPayloadMs": statistics.median(r["newPayloadMs"] for r in rows),
        }
    return {
        "workload": "Synthetic WETH9 deposit and balanceOf, 48 senders in each of 32 Cancun blocks",
        "qualification": "Each fresh client store and the independent Nethermind store verify every block after reopen. Host page caches are retained.",
        "measuredBlocks": canonical["verifiedHeaders"] - settings["warmupBlocks"],
        "settings": settings,
        "canonical": canonical,
        "inputsSha256": oracle["inputsSha256"],
        "byClientExecutableSha256": groups,
    }


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("nethermind_oracle", type=Path)
    cli.add_argument("receipts", nargs="+", type=Path)
    args = cli.parse_args()
    print(json.dumps(summarize(args.receipts, json.loads(args.nethermind_oracle.read_bytes())), indent=2))
