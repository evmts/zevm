"""Classify recorded ZEVM CPU stacks inside the verified mainnet measurement by time, TID and block hash."""

import argparse
from bisect import bisect_right
from collections import Counter, defaultdict
from functools import lru_cache
import gzip
import hashlib
import json
from pathlib import Path
import re
from statistics import median_low
import sys

HEADER = re.compile(
    r"^\s*(\d+)\s+(\d+)\.(\d{9}):\s*(?:(\d+)\s+)?cpu-clock:u:(?:\s*(\d+))?\s*$"
)
FRAME = re.compile(r"^\s*[a-fA-F0-9]+\s+(.+)\s+\(([^\n]*)\)\s*$")
PARENTS = {"np_materialize", "fc_finalize"}


def read(path):
    return json.loads(path.read_bytes())


def sha(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def jsonl(path):
    with path.open() as f:
        return [json.loads(line) for line in f]


def stacks(path):
    with gzip.open(path, "rt") as f:
        event, frames = None, []
        for line in f:
            if not line.strip() or line.startswith("#"):
                continue
            entry = HEADER.fullmatch(line.rstrip())
            if entry:
                if event:
                    yield (*event, frames)
                tid, seconds, nanos, weight1, weight2 = entry.groups()
                event = (
                    int(tid),
                    int(seconds) * 10**9 + int(nanos),
                    int(weight1 or weight2 or 0),
                )
                frames = []
                continue
            frame = FRAME.fullmatch(line.rstrip())
            if not frame or not event:
                raise ValueError("Unexpected perf line " + line[:100])
            frames.append(frame.group(1))
        if event:
            yield (*event, frames)


@lru_cache(maxsize=32768)
def compact(s):
    # Elide Zig type parameters for presentation. All classification uses the unmodified frame.
    while True:
        p = s.find("(")
        if p < 0:
            break
        depth = 1
        end = p + 1
        while end < len(s) and depth:
            depth += (s[end] == "(") - (s[end] == ")")
            end += 1
        if depth:
            return s[:p] + "(…)"
        s = s[:p] + "⟨…⟩" + s[end:]
    return re.sub(r"__anon_\d+", "", s)


def family(frames):
    """Most specific known workload from the full inline call chain, mutually exclusive."""
    chain = "\n".join(frames)
    if re.search(
        r"guillotine_precompiles_shim\.|native_precompiles\.|bn254_|blst_|c_kzg_|modexp256\.",
        chain,
    ):
        return "EVM precompiles"
    if re.search(r"transaction_encoding\.recover|node\.sender_recovery\.", chain):
        return "Transaction sender recovery"
    if re.search(r"lsm\.native_flat_kv\.NativeFlatKv\.(maintain|flushColumn)\b", chain):
        return "Foreground LSM maintenance"
    if re.search(
        r"lsm\.compaction\.|[Cc]ompactionWorker|NativeFlatKv\.(runCompaction|compactColumn|compactBackgroundStep|compactorLoop|compactionThread)",
        chain,
    ):
        return "LSM compaction"
    if re.search(
        r"jit\.(?:x86|native|compiler|regalloc|async_compiler|codegen)|\.compileProgram\b",
        chain,
    ):
        return "JIT compiler path"
    if re.search(
        r"NativeFlatKv\.(?:get|read|multiGet|lookup)|lsm\.(?:sstable\.Table\.(?:get|lookup|read)|sstable\.readBlock|bloom\.|block_cache\.)",
        chain,
    ):
        return "LSM read path"
    if re.search(r"lsm\.", chain):
        return "Other LSM path"
    if re.search(
        r"pathtrie\.|ordered_trie\.|receipt_root_stream\.|TrieHash\.|stack_trie\.|flat_codec\.",
        chain,
    ):
        return "Trie and state commitments"
    if re.search(
        r"instructions\.handlers|BaselineInterpreter|\bevm\.Evm|guillotine_backend\.|tco_tier0\.",
        chain,
    ):
        return "EVM execution and host"
    if re.search(r"prewarm\.|node\.prewarm|speculation\.", chain):
        return "Prefetch and speculation"
    if re.search(r"crypto\.|__Keccak|keccak_arm64|secp256k1|bls12_381", chain):
        return "Other cryptography"
    return "Other or unresolved"


def actor(frames):
    s = "\n".join(frames)
    if re.search(
        r"compactorLoop|compactBackgroundStep|compactionThread|[Cc]ompactionWorker|lsm\.compaction\.",
        s,
    ):
        return "Compaction path"
    if "node.persist_worker.PersistWorker." in s:
        return "Background persistence"
    if "node.sender_recovery." in s:
        return "Sender recovery"
    if re.search(r"speculation\.(?:worker|read_set|flat_view)\.|import_speculation\.", s):
        return "Speculative transaction path"
    if "prewarm." in s:
        return "Prefetch path"
    if re.search(
        r"pathtrie\.parallel\.(?:RootSubtreeJob|Storage)|TransactionsRootJob\.run", s
    ):
        return "Trie calculation"
    if "helperMain" in s:
        return "Other executor helper"
    return "Other thread"


SIGNATURES = {
    "LSM CRC32C": re.compile(
        r"lsm\.(?:block\.crc|wal\.saltedCrc)|hash\.crc\..*517762881"
    ),
    "LSM Bloom lookup": re.compile(r"lsm\.bloom\.(?:mayContain|Probes)"),
    "LSM merge key comparison": re.compile(
        r"lsm\.block\.order|lsm\.version\.MergeIterator\.next"
    ),
    "SLOAD or SSTORE handler": re.compile(r"instructions\.handlers_storage\."),
    "Keccak permutation": re.compile(r"__KeccakF1600|crypto\.keccak_p\.KeccakF"),
    "Sender signatures": re.compile(
        r"transaction_encoding\.recover|node\.sender_recovery\."
    ),
    "ECRECOVER precompile": re.compile(r"guillotine_precompiles_shim\.ecrecover"),
    "BN254 precompile": re.compile(r"bn254_|bn254\."),
    "ModExp precompile": re.compile(r"modexp256\.|executeModexp"),
    "Speculative transaction worker": re.compile(r"speculation\.worker\."),
}


def totals():
    return dict(samples=0, periodNs=0)


def inc(d, key, period):
    e = d.setdefault(key, totals())
    e["samples"] += 1
    e["periodNs"] += period


def rank(d):
    return dict(sorted(d.items(), key=lambda x: -x[1]["samples"]))


def process_io(snapshots, start, end, drift):
    # Each procfs read is an interval. The interior pair supplies a lower bound
    # and the enclosing pair supplies an upper bound, independently per counter.
    before = [
        v for v in snapshots if v["monotonicNs"] + v["readDurationNs"] + drift <= start
    ]
    inside = [
        v
        for v in snapshots
        if v["monotonicNs"] - drift >= start
        and v["monotonicNs"] + v["readDurationNs"] + drift <= end
    ]
    after = [v for v in snapshots if v["monotonicNs"] - drift >= end]
    if not before or not after:
        raise ValueError("unbracketed process accounting interval")
    fields = {
        k: (lambda v, k=k: v[k]) for k in ("storageReadBytes", "storageWriteBytes")
    }
    for resource in ("cpu", "io", "memory"):
        for kind in ("some", "full"):
            fields[resource + "Pressure" + kind.capitalize() + "Us"] = (
                lambda v, r=resource, k=kind: v["pressureTotalUs"][r][k]
            )
    result = {}
    for key, get in fields.items():
        lo = get(inside[-1]) - get(inside[0]) if len(inside) >= 2 else 0
        hi = get(after[0]) - get(before[-1])
        if lo < 0 or hi < lo:
            raise ValueError("non-monotonic procfs counter " + key)
        result[key] = dict(minimum=lo, maximum=hi)
    return result


def main(args):
    sys.path.insert(0, str(args.harness))
    import paired_trace, measured_cpu

    e = args.evidence
    f = e / "rounds/zevm-trace"
    reports = e / "mainnet-reports"
    receipt = read(f / "perf-symbols-receipt.json")
    index = read(e / "mainnet-block-index.json")
    cfg, verified, points = paired_trace.round_data(f, "zevm", index)
    if paired_trace.projection_digest(index["blocks"]) != index["blocksSha256"]:
        raise ValueError("index integrity")
    hashed = index["blocks"][verified["warmup"] :]
    if (
        len(hashed) != 112
        or len(points) != 112
        or not cfg["diagnostics"]["zevmNativeStages"]
    ):
        raise ValueError("unexpected measured set")
    symbols = f / "perf-symbols-weighted.txt.gz"
    digest = sha(symbols)
    attrs = (f / "perf-attributes.txt").read_text()
    if not all(
        k in attrs
        for k in (
            "cpu-clock:u:",
            "exclude_kernel: 1",
            "use_clockid: 1",
            "clockid: 1",
            "PERIOD",
        )
    ):
        raise ValueError("incompatible perf clock")
    lost = re.search(
        r"Total Lost Samples:\s*([\d,]+)", (f / "perf-self.txt").read_text()
    )
    if not lost or lost[1] != "0":
        raise ValueError("missing zero-lost receipt")
    # Diagnostic symbol export is independently digested. Fail closed if present digests disagree.
    recordings = read(reports / "zevm-trace-recordings.json")
    if (
        digest != receipt["weightedSymbolizedGzipSha256"]
        or sha(f / "perf-attributes.txt") != receipt["clockAttributesSha256"]
        or receipt["sourcePerfSha256"]
        != recordings["files"]["mnt/zevm-expb/rounds/zevm-trace/perf.data"]
        or cfg["clientExecutableSha256"] != receipt["executableSha256"]
    ):
        raise ValueError("symbol or binary digest differs")
    measured = measured_cpu.measure(index, f)
    sched = jsonl(f / "scheduler.jsonl")[1:]
    offsets = [s["unixNs"] - s["monotonicNs"] for s in sched]
    offset = median_low(offsets)
    drift = max(abs(val - offset) for val in offsets)
    starts = []
    ends = []
    blocks = {}
    for block, pt in zip(hashed, points):
        start = pt["iterationEndUnixNs"] - round(pt["iterationMs"] * 1e6) - offset
        end = pt["iterationEndUnixNs"] - offset
        starts.append(start)
        ends.append(end)
        blocks[block["height"]] = dict(
            height=block["height"],
            hash=block["hash"],
            newPayloadMs=pt["newPayloadMs"],
            iterationMs=pt["iterationMs"],
            samples={},
            callerCategories={},
            otherCategories={},
            stages={},
            syncMs=0.0,
        )
    if drift > 1_000_000 or any(a > b for a, b in zip(ends, starts[1:])):
        raise ValueError("iteration overlap or clock drift")
    st = jsonl(f / "zevm-stages.jsonl")
    storage = jsonl(f / "zevm-storage-stages.jsonl")
    sync = jsonl(f / "sync-intervals.jsonl")
    io = process_io(sched, starts[0], ends[-1], drift)
    for n, left, right in zip(blocks, starts, ends):
        blocks[n]["coincidentProcessIoBounds"] = process_io(sched, left, right, drift)
    expected = {b["height"]: b["hash"] for b in hashed}
    byblock = defaultdict(list)
    stages = {}
    for s in st:
        n = s["block_number"]
        if (
            s["block_hash"] != expected.get(n)
            or s["thread_cpu_ns"] < 0
            or s["wall_ns"] < 0
        ):
            raise ValueError("invalid stage or foreign hash")
        byblock[n].append(s)
        z = blocks[n]["stages"]
        name = s["stage"]
        if name in z:
            raise ValueError("duplicate stage")
        a = s["start_monotonic_ns"]
        b = a + s["wall_ns"]
        z[name] = dict(
            wallNs=s["wall_ns"],
            callerCpuNs=s["thread_cpu_ns"],
            callerCounts={},
            otherCounts={},
            callerSyncNs=0,
        )
        row = z[name]
        windows = sorted(
            (max(a, c["startNs"]), min(b, c["endNs"]))
            for c in sync
            if c["tid"] == s["tid"] and c["endNs"] > a and c["startNs"] < b
        )
        right = a
        for l, r in windows:
            row["callerSyncNs"] += max(0, r - max(right, l))
            right = max(right, r)
        t = stages.setdefault(
            name,
            dict(
                wallNs=0, callerCpuNs=0, callerSyncNs=0, callerCounts={}, otherCounts={}
            ),
        )
        for k in ("wallNs", "callerCpuNs", "callerSyncNs"):
            t[k] += row[k]
    if any(len(v["stages"]) != 21 for v in blocks.values()):
        raise ValueError("incomplete stages")
    for n, bb in blocks.items():
        bb["syncMs"] = (
            sum(x["callerSyncNs"] for k, x in bb["stages"].items() if k not in PARENTS)
            / 1e6
        )
    allfamilies = {}
    allactors = {}
    roleFamilies = defaultdict(dict)
    leaves = Counter()
    rawleaves = Counter()
    paths = defaultdict(Counter)
    ordered = defaultdict(Counter)
    signatures = defaultdict(dict)
    innerStats = {}
    allTids = {}
    total = 0
    before = after = boundary = no_iteration = 0
    callerStageSamples = Counter()
    callerStageExamples = defaultdict(Counter)
    maintWindows = [
        (r["start_monotonic_ns"], r["start_monotonic_ns"] + r["wall_ns"], r)
        for r in storage
        if r["event"] == "lsm_maintenance"
    ]
    maintenance = []
    for a, b, r in maintWindows:
        maintenance.append(
            dict(
                startNs=a,
                endNs=b,
                tid=r["tid"],
                sameThreadCalls=[
                    v for v in r["overlapping_intervals"] if v["same_thread"]
                ],
                row={
                    k: v
                    for k, v in r.items()
                    if k not in ("overlapping_intervals", "event")
                },
                leaf=Counter(),
                samples=0,
                crcLeafSamples=0,
            )
        )
    for tid, t, p, fr in stacks(symbols):
        if p < 1:
            raise ValueError("missing or invalid recorded CPU period")
        if t < starts[0]:
            before += 1
            continue
        if t >= ends[-1]:
            after += 1
            continue
        total += 1
        if min(t - starts[0], ends[-1] - t) <= drift:
            boundary += 1
        if not fr:
            fr = ["[unresolved]"]
        cat = family(fr)
        chain_for_signature = chr(10).join(fr)
        for tag, rule in SIGNATURES.items():
            if rule.search(chain_for_signature):
                inc(signatures[tag], cat, p)
        short = [compact(x) for x in fr]
        leaf = short[0]
        chain = " → ".join(dict.fromkeys(short[:6]))
        inc(allfamilies, cat, p)
        inc(allTids, tid, p)
        leaves[leaf] += 1
        rawleaves[fr[0]] += 1
        paths[cat][chain] += 1
        for m in maintenance:
            if m["tid"] == tid and m["startNs"] <= t < m["endNs"]:
                m["samples"] += 1
                m["leaf"][leaf] += 1
                if fr[0].startswith("hash.crc.") or re.search("crc32", fr[0], re.I):
                    m["crcLeafSamples"] += 1
        i = bisect_right(starts, t) - 1
        if t >= ends[i]:
            no_iteration += 1
            inc(allactors, "Between measured iterations", p)
            inc(roleFamilies["Between measured iterations"], cat, p)
            continue
        b = hashed[i]
        n = b["height"]
        bb = blocks[n]
        inc(bb["samples"], cat, p)
        active = sorted(
            (
                s
                for s in byblock[n]
                if s["start_monotonic_ns"] <= t < s["start_monotonic_ns"] + s["wall_ns"]
            ),
            key=lambda s: s["wall_ns"],
        )
        if not active:
            inc(allactors, "Outside instrumented Engine stages", p)
            inc(roleFamilies["Outside instrumented Engine stages"], cat, p)
            continue
        caller = tid == active[0]["tid"]
        role = "Calling thread" if caller else actor(fr)
        inc(allactors, role, p)
        inc(roleFamilies[role], cat, p)
        target = "callerCounts" if caller else "otherCounts"
        inc(bb["callerCategories" if caller else "otherCategories"], cat, p)
        winner = active[0]["stage"]
        inc(innerStats, winner + " / " + role, p)
        for s in active:
            tag = s["stage"]
            inc(stages[tag][target], cat, p)
            inc(bb["stages"][tag][target], cat, p)
        if caller:
            callerStageSamples[winner] += 1
            callerStageExamples[winner][chain] += 1
            if winner == "ordered_transactions":
                ordered[cat][chain] += 1
    if total + before + after != receipt["sampleHeaders"]:
        raise ValueError("missing exported samples")
    if not total or total != sum(v["samples"] for v in allactors.values()):
        raise ValueError("incomplete CPU ownership")
    for r in maintenance:
        r["leaf"] = r["leaf"].most_common(6)
    out = dict(
        scope="112 measured mainnet blocks of the instrumented ZEVM replay. Kernel-mode CPU and blocked time do not generate cpu-clock:u samples.",
        canonical=verified["canonical"],
        sourceExecutable=cfg["clientExecutableSha256"],
        sourceDigest=receipt,
        measurement=measured,
        measuredProcessIoBounds=io,
        timeMonotonicNs=[starts[0], ends[-1]],
        warmupOrSetupSamplesExcluded=before,
        postMeasurementSamplesExcluded=after,
        edgeUncertaintyNs=drift,
        edgeUncertainSamples=boundary,
        betweenIterationSamples=no_iteration,
        measuredSamples=total,
        sourceClassifications="Family is the first known subsystem in the ordered full-stack classifier (see family); caller identity is the OS TID in the active native interval; other actors require matching native stack frames. Unrelated background CPU can overlap a request.",
        sampleUnit="Recorded cpu-clock:u sample counts and kernel-reported user CPU sample periods in ns. A sample is assigned to the interval containing its timestamp.",
        categories=rank(allfamilies),
        inclusiveStackSignatures={k: rank(v) for k, v in signatures.items()},
        roles=rank(allactors),
        roleCategories={k: rank(v) for k, v in roleFamilies.items()},
        nativeStageRoles=rank(innerStats),
        osThreads=rank(allTids),
        topLeaves=leaves.most_common(25),
        topInnermostFramesExact=rawleaves.most_common(30),
        categoryChains={k: v.most_common(4) for k, v in paths.items()},
        orderedCallerChains={k: v.most_common(3) for k, v in ordered.items()},
        stageCallerChains={k: v.most_common(4) for k, v in callerStageExamples.items()},
        stages=stages,
        worst=sorted(blocks.values(), key=lambda b: -b["newPayloadMs"])[:5],
        storageMaintenance=maintenance,
        storageRecords=Counter(r["event"] for r in storage),
        sourceFilesSha256={
            s: sha(f / s)
            for s in [
                "perf-symbols-weighted.txt.gz",
                "perf-attributes.txt",
                "perf-self.txt",
                "zevm-stages.jsonl",
                "zevm-storage-stages.jsonl",
                "sync-intervals.jsonl",
                "scheduler.jsonl",
                "expb/samples.jsonl",
                "expb/verified.json",
                "round-complete.json",
            ]
        },
    )
    (reports / "zevm-mainnet-native.json").write_text(json.dumps(out, indent=2) + "\n")
    (reports / "zevm-mainnet-native.blocks.jsonl").write_text(
        "".join(json.dumps(b) + "\n" for b in blocks.values())
    )
    print(
        "Verified",
        len(blocks),
        "blocks",
        total,
        "samples",
        len(maintenance),
        "maintenance records",
    )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--evidence", type=Path, required=True)
    parser.add_argument(
        "--harness",
        type=Path,
        default=Path(__file__).resolve().parents[2],
    )
    main(parser.parse_args())
