"""Plan physical CPU placement and score six verified EXPB rounds on one Linux host."""
import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import subprocess

from paired_trace import projection_digest, read, round_data
from summarize import summarize

HERE = Path(__file__).resolve().parent


def physical(cpu):
    root = Path(f"/sys/devices/system/cpu/cpu{cpu}/topology")
    return tuple(int((root / key).read_text()) for key in ("physical_package_id", "core_id"))


def plan(topology):
    sockets = {}
    for cpu, (socket, core) in sorted(topology.items()):
        sockets.setdefault(socket, {}).setdefault(core, cpu)
    for cores in sockets.values():
        if len(cores) >= 8:
            cpus = list(cores.values())
            return cpus[:6], cpus[6:8]
    raise ValueError("need eight available physical cores on one socket")


def validate_placement(client, driver):
    rows = [*client, *driver]
    if (len(client) != 6 or len(driver) != 2 or len({r[0] for r in rows}) != 8
            or len({(r[1], r[2]) for r in rows}) != 8 or len({r[1] for r in rows}) != 1):
        raise ValueError("need six client and two driver CPUs on distinct physical cores of one socket")


def host_settings(pid, parent):
    def layout(cpus):
        return [[cpu, *physical(cpu)] for cpu in sorted(cpus)]

    group = next(line[3:] for line in Path(f"/proc/{pid}/cgroup").read_text().splitlines()
                 if line.startswith("0::"))
    cgroups = Path("/sys/fs/cgroup")
    leaf = cgroups / group.lstrip("/")
    bounds = []
    for path in [leaf, *leaf.parents]:
        if path == cgroups:
            break
        limit = (path / "memory.max").read_text().strip()
        if limit != "max":
            bounds.append(int(limit))

    return {
        "architecture": os.uname().machine,
        "cpuModel": next((line.partition(":")[2].strip() for line in Path("/proc/cpuinfo").read_text().splitlines()
                          if line.startswith("model name") and ":" in line), os.uname().machine),
        "bootSha256": hashlib.sha256(Path("/proc/sys/kernel/random/boot_id").read_bytes()).hexdigest(),
        "filesystemUUID": subprocess.check_output(["findmnt", "-n", "-o", "UUID", "-T", parent], text=True).strip(),
        "clientPlacement": layout(os.sched_getaffinity(pid)),
        "driverPlacement": layout(os.sched_getaffinity(0)),
        "effectiveMemoryMaxBytes": min(bounds) if bounds else None,
    }


def score(directory, index):
    manifest = read(HERE / "manifest.json")
    if index["manifest"] != manifest or projection_digest(index["blocks"]) != index["blocksSha256"]:
        raise ValueError("canonical index does not match the pinned EXPB fixture")
    result = summarize(directory)
    experiment_host = None
    for client in ("zevm", "nethermind"):
        for trial in range(1, 4):
            folder = directory / f"{client}-{trial}"
            settings, verified, timings = round_data(folder, client, index)
            host = settings.get("benchmarkHost")
            if not host or not host["bootSha256"] or not host["filesystemUUID"]:
                raise ValueError(f"missing same-host evidence at {folder}")
            validate_placement(host["clientPlacement"], host["driverPlacement"])
            if (settings["allowedCpus"] != [r[0] for r in host["clientPlacement"]]
                    or host["effectiveMemoryMaxBytes"] != 48 * 1024**3
                    or not settings["resetPageCacheBeforeStart"] or verified["warmup"] != 16
                    or not settings["diagnostics"] or any(settings["diagnostics"].values())):
                raise ValueError(f"expected uninstrumented cold-cache six-core / 48 GiB trial at {folder}")
            if experiment_host is not None and host != experiment_host:
                raise ValueError(f"host, disk, memory or physical CPU placement differs at {folder}")
            experiment_host = host
            calculated = verified["metrics"]["measuredGas"] / (1000 * math.fsum(row["iterationMs"] for row in timings))
            if not math.isclose(calculated, verified["metrics"]["iterationMGasPerSecond"], rel_tol=1e-10):
                raise ValueError(f"raw timestamps and reported throughput disagree at {folder}")
    medians = {k: v["median"]["MGasPerSecond"] for k, v in result["clients"].items()}
    result.update(benchmarkHost=experiment_host, zevmToNethermind=medians["zevm"] / medians["nethermind"],
                  reachedParity=medians["zevm"] >= medians["nethermind"])
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    actions = parser.add_subparsers(dest="action", required=True)
    actions.add_parser("plan")
    check = actions.add_parser("score")
    check.add_argument("rounds", type=Path)
    check.add_argument("index", type=Path)
    args = parser.parse_args()
    if args.action == "plan":
        client, driver = plan({cpu: physical(cpu) for cpu in os.sched_getaffinity(0)})
        print(json.dumps({"clientCpus": client, "driverCpus": driver}))
    else:
        print(json.dumps(score(args.rounds, read(args.index)), indent=2))
