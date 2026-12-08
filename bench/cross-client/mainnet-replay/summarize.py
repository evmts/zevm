"""Summarize verified, matched EXPB rounds, preserving per-round measurements."""

import argparse
import hashlib
import json
from pathlib import Path
from statistics import median


CLIENTS = {"nethermind": "nethermind", "zevm": "zevm"}
ZEVM_SERIES = {name: "zevm" for name in (
    "zevm-baseline", "zevm", "zevm-jit-conservative", "zevm-jit-aggressive",
)}


def summarize(directory, *, zevm_policies=False):
    result = {}
    workload = limits = None
    parents = {}
    for series, client in (ZEVM_SERIES if zevm_policies else CLIENTS).items():
        rows = []
        executable = parent = None
        for index in range(1, 4):
            folder = directory / f"{series}-{index}"
            settings = json.loads((folder / "settings.json").read_text())
            verified = (folder / "expb/verified.json").read_bytes()
            complete = json.loads((folder / "round-complete.json").read_text())
            if (
                complete["verifiedSha256"] != hashlib.sha256(verified).hexdigest()
                or len(complete["exits"]) != 2
            ):
                raise ValueError(f"incomplete or modified round at {folder}")
            data = json.loads(verified)
            metrics = data["metrics"]
            config = [
                settings[k] for k in ("kernel", "allowedCpus", "memoryMax", "resetPageCacheBeforeStart")
            ]
            identity = [data[k] for k in ("first", "last", "warmup", "inputsSha256")]
            canonical = data["canonical"]
            if canonical["verifiedHeaders"] != data["last"] - data["first"] + 1:
                raise ValueError(f"incomplete header verification at {folder}")
            identity.extend((metrics["measuredGas"], metrics["iteration"]["samples"], canonical))
            if identity[5] != canonical["verifiedHeaders"] - data["warmup"]:
                raise ValueError(f"mismatched timed range at {folder}")
            if settings["client"] != client or data["client"] != client:
                raise ValueError(f"client label mismatch at {folder}")
            if zevm_policies:
                if "diagnostics" not in settings or any(settings["diagnostics"].values()):
                    raise ValueError(f"policy scoring requires a verified uninstrumented run at {folder}")
                if parents.setdefault(client, settings["parentSubvolume"]) != settings["parentSubvolume"]:
                    raise ValueError(f"policy series used different parent databases at {folder}")
            if workload is not None and (workload != identity or limits != config):
                raise ValueError(f"workload or machine settings changed at {folder}")
            if executable is not None and (
                executable != settings["clientExecutableSha256"] or parent != settings["parentSubvolume"]
            ):
                raise ValueError(f"client binary or parent changed at {folder}")
            workload, limits = identity, config
            executable, parent = settings["clientExecutableSha256"], settings["parentSubvolume"]
            cpu = data["clientProcess"]
            rows.append(
                {
                    "round": index,
                    "MGasPerSecond": metrics["iterationMGasPerSecond"],
                    "measuredReplaySeconds": metrics["iteration"]["sumMs"] / 1000,
                    "newPayloadP99Ms": metrics["newPayload"]["p99Ms"],
                    "forkchoiceUpdatedP99Ms": metrics["forkchoiceUpdated"]["p99Ms"],
                    "throughCleanExitSeconds": data["cleanRestart"]["k6ThroughCleanExitSeconds"],
                    "processCpuSecondsIncludingWarmup": cpu["userCpuSeconds"] + cpu["systemCpuSeconds"],
                    "kernelReadBytesIncludingWarmup": cpu["storageReadBytes"],
                    "kernelWriteBytesIncludingWarmup": cpu["storageWriteBytes"],
                    "peakRssSinceStartKiB": cpu["peakRssSinceClientStartKiB"],
                }
            )
            if "roundWallSeconds" in complete:
                rows[-1]["roundWallSeconds"] = complete["roundWallSeconds"]
        result[series] = {
            "executableSha256": executable,
            "parentSubvolume": parent,
            "rounds": rows,
            "median": {
                k: median(row[k] for row in rows)
                for k in rows[0]
                if k != "round" and all(k in row for row in rows)
            },
        }
    if zevm_policies and len({entry["executableSha256"] for entry in result.values()}) != len(result):
        raise ValueError("policy series reused an executable from another configuration")
    return {
        "first": workload[0],
        "last": workload[1],
        "warmupBlocks": workload[2],
        "inputsSha256": workload[3],
        "measuredGas": workload[4],
        "measuredBlocks": workload[5],
        "kernel": limits[0],
        "allowedCpus": limits[1],
        "memoryMax": limits[2],
        "resetPageCacheBeforeStart": limits[3],
        "canonical": workload[6],
        ("series" if zevm_policies else "clients"): result,
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("rounds", type=Path)
    parser.add_argument("--zevm-policies", action="store_true", help="compare the original ZEVM baseline, reviewed build, and both contract JIT policies")
    args = parser.parse_args()
    print(json.dumps(summarize(args.rounds, zevm_policies=args.zevm_policies), indent=2))
