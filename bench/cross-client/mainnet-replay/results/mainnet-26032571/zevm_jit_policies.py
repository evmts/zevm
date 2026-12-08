"""Validate mainnet policy scores and calculate measured compiler CPU in the measured block window."""

import argparse
import hashlib
import json
import math
import sys
from pathlib import Path
from statistics import median, median_low

HERE = Path(__file__).resolve().parent
LABELS = {
    "zevm": "Reviewed production",
    "zevm-jit-conservative": "Reviewed conservative JIT",
    "zevm-jit-aggressive": "Reviewed aggressive JIT",
    "zevm-baseline": "Original ZEVM",
}
ROLE = {
    "zevm": "stock",
    "zevm-jit-conservative": "conservative",
    "zevm-jit-aggressive": "aggressive",
}


def load(path):
    return json.loads(path.read_bytes())


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def intersection(windows):
    intervals = sorted((a, b) for a, b in windows if a < b)
    merged = []
    for a, b in intervals:
        if merged and a <= merged[-1][1]:
            merged[-1] = (merged[-1][0], max(merged[-1][1], b))
        else:
            merged.append((a, b))
    return merged


def active_time_and_peak(windows):
    boundaries = sorted(
        (stamp, inc) for a, b in windows if a < b for stamp, inc in ((a, 1), (b, -1))
    )
    active = peak = overlap = 0
    previous = None
    for stamp, inc in boundaries:
        if previous is not None and active >= 2:
            overlap += stamp - previous
        active += inc
        peak = max(peak, active)
        previous = stamp
    return {
        "unionNs": sum(b - a for a, b in intersection(windows)),
        "twoOrMoreNs": overlap,
        "peakConcurrentCalls": peak,
    }


def summarize_calls(compilation, rows, snapshots):
    events = compilation.get("intervals", [])
    if (
        len(events) != compilation["count"]
        or sum(e["cpuNs"] for e in events) != compilation["cpuNs"]
    ):
        raise ValueError("incomplete timed native-codegen records")
    offsets = [s["unixNs"] - s["monotonicNs"] for s in snapshots]
    offset = median_low(offsets)
    error = max(abs(o - offset) for o in offsets)
    if error > 1_000_000:
        raise ValueError("unreliable clock calibration")
    first = rows[0]["iterationEndUnixNs"] - round(rows[0]["iterationMs"] * 1e6) - offset
    last = rows[-1]["iterationEndUnixNs"] - offset
    rpc = {
        p: [
            (
                r[p + "EndUnixNs"] - round(r[p + "Ms"] * 1e6) - offset,
                r[p + "EndUnixNs"] - offset,
            )
            for r in rows
        ]
        for p in ("newPayload", "forkchoiceUpdated")
    }
    if last <= first:
        raise ValueError("invalid measured interval")
    signatures = set()
    byslot = {}
    contains = []
    possible = []
    for event in events:
        a, b, tid, ns = (
            event["startMonotonicNs"],
            event["endMonotonicNs"],
            event["tid"],
            event["cpuNs"],
        )
        if (tid, a, b) in signatures or a > b or ns < 0 or event["codeBytes"] < 0:
            raise ValueError("corrupt compilation record")
        signatures.add((tid, a, b))
        byslot.setdefault(tid, []).append((a, b))
        if first + error <= a and b <= last - error:
            contains.append(event)
        if a <= last + error and b >= first - error:
            possible.append(event)
    for on_thread in byslot.values():
        on_thread.sort()
        if any(b > c for (_, b), (c, _) in zip(on_thread, on_thread[1:])):
            raise ValueError("overlapping native compilation intervals on one thread")
    cpu = [sum(e["cpuNs"] for e in items) / 1e9 for items in (contains, possible)]
    bytebounds = [sum(e["codeBytes"] for e in items) for items in (contains, possible)]
    activity = []
    overlap = {p: [] for p in rpc}
    for lo, hi, delta in (
        (first + error, last - error, error),
        (first - error, last + error, -error),
    ):
        active = [
            (max(lo, e["startMonotonicNs"]), min(hi, e["endMonotonicNs"]))
            for e in possible
        ]
        activity.append(active_time_and_peak(active))
        union = intersection(active)
        for phase, ranges in rpc.items():
            bounds = intersection((a + delta, b - delta) for a, b in ranges)
            overlap[phase].append(
                sum(
                    max(0, min(b, end) - max(a, start))
                    for a, b in union
                    for start, end in bounds
                )
                / 1e9
            )
    return {
        "clockResidualNs": error,
        "measuredMonotonicNs": [first, last],
        "observedCodegenCpuSeconds": cpu,
        "observedCallCounts": [len(contains), len(possible)],
        "observedCompilerThreads": [
            len({e["tid"] for e in items}) for items in (contains, possible)
        ],
        "observedInputBytecodeBytes": bytebounds,
        "compilerActiveWallSeconds": [v["unionNs"] / 1e9 for v in activity],
        "concurrentCompilerWallSeconds": [v["twoOrMoreNs"] / 1e9 for v in activity],
        "peakConcurrentCompilerCalls": [v["peakConcurrentCalls"] for v in activity],
        "overlapWithRpcWallSeconds": overlap,
    }


def gather(evidence, harness, attestation_path):
    sys.path.insert(0, str(harness))
    import measured_cpu
    import paired_trace

    idx = load(evidence / "mainnet-block-index.json")
    manifest = idx["manifest"]
    if paired_trace.projection_digest(idx["blocks"]) != idx["blocksSha256"]:
        raise ValueError("canonical index hash mismatch")
    proof = load(HERE / "candidate7-launcher-processes.json")
    build = load(attestation_path)
    source = load(HERE / "source-provenance.json")["variants"]
    if build["aggressiveProfileRuntimeSha256"] != source["aggressive"][
        "sourceIndexSha256"
    ] or build["changedRelativeToConservativeProfile"] != [
        "src/guillotine_backend.zig"
    ]:
        raise ValueError("aggressive profile differs from attested policy sources")
    if (
        build["aggressiveStockSha256"] != proof["aggressive"]["processSha256"]
        or build["conservativeProfileSha256"] != proof["profile"]["processSha256"]
        or build["policyIdentity"]
        != {"field": "async_ski_mult_x10", "conservative": 30, "aggressive": 2}
    ):
        raise ValueError(
            "admission configuration or stock binary does not match the published attestation"
        )
    series = {}
    block_trials = {}
    identity = None
    rounds = evidence / "rounds"

    def read_round(name):
        folder = rounds / name
        settings, v, rows = paired_trace.round_data(folder, "zevm", idx)
        receipt = load(folder / "round-complete.json")
        if receipt["exits"] != ["EXPB_UNIT_EXIT success exited 0"] * 2:
            raise ValueError(f"unclean ZEVM exit in {name}")
        nonlocal identity
        conditions = (
            settings["kernel"],
            tuple(settings["allowedCpus"]),
            settings["memoryMax"],
            settings["resetPageCacheBeforeStart"],
            settings["parentSubvolume"],
            v["warmup"],
            v["metrics"]["measuredGas"],
        )
        if identity is None:
            identity = conditions
        elif conditions != identity:
            raise ValueError(f"conditions changed in {name}")
        return folder, settings, v, rows, receipt["verifiedSha256"]

    for key in LABELS:
        rec = []
        block_trials[key] = []
        expected = proof[ROLE[key]]["processSha256"] if key in ROLE else None
        for i in range(1, 4):
            name = f"{key}-{i}"
            folder, cfg, v, blocks, sha = read_round(name)
            block_trials[key].append(blocks)
            if any(cfg["diagnostics"].values()):
                raise ValueError(f"trace run in scored series: {name}")
            if expected is None:
                expected = cfg["clientExecutableSha256"]
            elif cfg["clientExecutableSha256"] != expected:
                raise ValueError(f"unexpected executable in {name}")
            metric = v["metrics"]
            rec.append(
                {
                    "trial": i,
                    "round": name,
                    "verifiedSha256": sha,
                    "iterationMGasPerSecond": metric["iterationMGasPerSecond"],
                    "iterationSeconds": metric["iteration"]["sumMs"] / 1000,
                    "newPayloadSeconds": metric["newPayload"]["sumMs"] / 1000,
                    "forkchoiceSeconds": metric["forkchoiceUpdated"]["sumMs"] / 1000,
                    "newPayloadP99Ms": metric["newPayload"]["p99Ms"],
                    "forkchoiceP99Ms": metric["forkchoiceUpdated"]["p99Ms"],
                }
            )
        series[key] = {
            "label": LABELS[key],
            "executableSha256": expected,
            "trials": rec,
            "medianMGasPerSecond": median(x["iterationMGasPerSecond"] for x in rec),
        }
    if len({v["executableSha256"] for v in series.values()}) != len(series):
        raise ValueError("expected four distinct policy executables")
    for k in ROLE:
        series[k]["throughputVsReviewedPct"] = 100 * (
            series[k]["medianMGasPerSecond"] / series["zevm"]["medianMGasPerSecond"] - 1
        )
    for key in ("zevm-jit-conservative", "zevm-jit-aggressive"):
        phases = {}
        for phase in ("newPayloadMs", "forkchoiceUpdatedMs", "iterationMs"):
            controls = zip(*block_trials["zevm"], strict=True)
            sampled = zip(*block_trials[key], strict=True)
            differences = []
            for reference, experiment in zip(controls, sampled, strict=True):
                differences.append(
                    median(row[phase] for row in experiment)
                    - median(row[phase] for row in reference)
                )
            phases[phase] = {
                "fasterBlocks": sum(d < 0 for d in differences),
                "slowerBlocks": sum(d > 0 for d in differences),
                "tiedBlocks": sum(d == 0 for d in differences),
                "medianBlockDeltaMs": median(differences),
                "sumBlockMedianDeltaMs": sum(differences),
            }
        series[key]["blockMedianDeltasVsReviewed"] = phases
    diagnostics = {}
    profiles = {
        "zevm-trace": proof["symbols"]["processSha256"],
        "zevm-jit-profile": proof["profile"]["processSha256"],
        "zevm-jit-aggressive-profile": build["executableSha256"],
    }
    for name, expected in profiles.items():
        folder, cfg, v, rows, sha = read_round(name)
        flags = cfg["diagnostics"]
        instrumented = name != "zevm-trace"
        if (
            cfg["clientExecutableSha256"] != expected
            or not flags["perfCpuSamplesPerSecond"]
            or bool(flags["nativeCodegen"]) != instrumented
        ):
            raise ValueError(f"wrong diagnostic executable/settings in {name}")
        measurement = measured_cpu.measure(idx, folder)
        proc = measurement["processCpu"]
        cpu = [proc["minimumSeconds"], proc["maximumSeconds"]]
        d = {
            "executableSha256": expected,
            "verifiedSha256": sha,
            "schedulerSha256": digest(folder / "scheduler.jsonl"),
            "processCpuSeconds": cpu,
            "measuredWallSeconds": measurement["measuredWallSeconds"],
            "measuredBlocks": len(rows),
        }
        if instrumented:
            with (folder / "scheduler.jsonl").open() as f:
                next(f)
                s = list(map(json.loads, f))
            calls = summarize_calls(v["completedNativeCodegen"], rows, s)
            bounds = measurement["observedCompletedEvmCodegenCpu"]
            lo, hi = calls["observedCodegenCpuSeconds"]
            if (
                not math.isclose(lo, bounds["minimumSeconds"], abs_tol=1e-9)
                or not math.isclose(hi, bounds["maximumSeconds"], abs_tol=1e-9)
                or hi > cpu[1]
            ):
                raise ValueError("measured compiler/profile accounting mismatch")
            d.update(
                calls,
                remainingProcessCpuSeconds=[max(0, cpu[0] - hi), cpu[1] - lo],
                observedCodegenCpuSharePct=[100 * lo / cpu[1], 100 * hi / cpu[0]],
            )
        diagnostics[name] = d
    return {
        "source": "Ethereum mainnet, independent full-client EXPB rounds",
        "aggressiveProfileBuildAttestationSha256": digest(attestation_path),
        "admissionPolicy": build["policyIdentity"],
        "compilerScope": "Separate conservative and aggressive diagnostics time completed buildX86_64 calls on the compiler thread, including calls returning null or errors. Admission, frontend, installation and calls unfinished at the capture boundary remain in other process CPU.",
        "firstMeasured": idx["blocks"][identity[5]]["height"],
        "lastMeasured": manifest["last"],
        "warmup": identity[5],
        "blocks": len(idx["blocks"]) - identity[5],
        "measuredGas": identity[6],
        "cpuIds": identity[1],
        "memoryLimit": identity[2],
        "canonicalBlocksSha256": idx["blocksSha256"],
        "inputSha256": manifest["sha256"],
        "series": series,
        "diagnostics": diagnostics,
    }


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--evidence", type=Path, required=True)
    ap.add_argument(
        "--harness",
        type=Path,
        default=HERE.parents[1],
    )
    ap.add_argument(
        "--output", type=Path, default=HERE / "zevm-mainnet-jit-attribution.json"
    )
    ap.add_argument(
        "--aggressive-profile-attestation",
        type=Path,
        default=HERE / "aggressive-jit-build.json",
    )
    args = ap.parse_args()
    result = gather(args.evidence, args.harness, args.aggressive_profile_attestation)
    pending = args.output.with_suffix(".pending")
    pending.write_text(json.dumps(result, indent=2, allow_nan=False) + "\n")
    pending.replace(args.output)
