"""Join verified EXPB RPC timings to the exact payload hash in two completed rounds."""

import argparse
from collections import defaultdict
from datetime import datetime
import hashlib
import json
import math
from pathlib import Path
from statistics import median
import re


CLIENTS = ("zevm", "nethermind")
PHASES = ("newPayload", "forkchoiceUpdated", "iteration")
MATCH_SETTINGS = ("allowedCpus", "memoryMax", "kernel", "resetPageCacheBeforeStart", "warmupBlocks")
HASH = re.compile(r"0x[0-9a-f]{64}")


def read(path):
    return json.loads(path.read_bytes())


def make_index(inputs):
    """A portable header-only projection of the exact SHA-256-checked input files."""
    manifest = read(inputs / "manifest.json")
    rows = []
    parent = manifest["parent"]
    payload_hash, fcu_hash = hashlib.sha256(), hashlib.sha256()
    with (inputs / "payloads.jsonl").open("rb") as payloads, (inputs / "fcus.jsonl").open("rb") as fcus:
        for height, (p, f) in enumerate(zip(payloads, fcus, strict=True), manifest["first"]):
            payload_hash.update(p)
            fcu_hash.update(f)
            req, fc = json.loads(p), json.loads(f)
            block = req["params"][0]
            digest = block["blockHash"]
            if (
                not HASH.fullmatch(digest)
                or req["id"] != height
                or fc["id"] != height
                or int(block["blockNumber"], 16) != height
                or block["parentHash"] != parent
                or fc["params"][0]["headBlockHash"] != digest
                or not re.fullmatch(r"engine_newPayloadV[1-9][0-9]*", req["method"])
                or not re.fullmatch(r"engine_forkchoiceUpdatedV[1-9][0-9]*", fc["method"])
            ):
                raise ValueError(f"unexpected RPC method, ID, hash or parent at {height}")
            rows.append(
                dict(
                    height=height,
                    hash=digest,
                    gas=int(block["gasUsed"], 16),
                    transactions=len(block["transactions"]),
                    methods=[req["method"], fc["method"]],
                )
            )
            parent = digest
    if (
        {"payloads.jsonl": payload_hash.hexdigest(), "fcus.jsonl": fcu_hash.hexdigest()} != manifest["sha256"]
        or not rows
        or rows[-1]["height"] != manifest["last"]
        or parent != manifest["lastHash"]
        or block["stateRoot"] != manifest["lastStateRoot"]
        or block["receiptsRoot"] != manifest["lastReceiptsRoot"]
        or len({row["hash"] for row in rows}) != len(rows)
        or sum(row["gas"] for row in rows) != manifest["gas"]
        or sum(row["transactions"] for row in rows) != manifest["transactions"]
    ):
        raise ValueError("input checksums, range, hashes or workload differ from manifest")
    return {"manifest": manifest, "blocks": rows, "blocksSha256": projection_digest(rows)}


def projection_digest(rows):
    encoded = json.dumps(rows, sort_keys=True, separators=(",", ":")).encode()
    return hashlib.sha256(encoded).hexdigest()


def nanoseconds(stamp):
    # k6's RFC3339Nano output has variable fractional precision. Preserve all nine digits.
    if not stamp.endswith("Z"):
        raise ValueError(f"expected UTC k6 timestamp, got {stamp}")
    seconds, _, fraction = stamp[:-1].partition(".")
    if fraction and (not fraction.isdigit() or len(fraction) > 9):
        raise ValueError(f"bad k6 fractional timestamp: {stamp}")
    base = datetime.fromisoformat(seconds + "+00:00")
    return int(base.timestamp()) * 10**9 + int(fraction.ljust(9, "0"))


def collect_points(samples, client):
    events = []
    for record in map(json.loads, samples):
        if record["type"] != "Point":
            continue
        data = record["data"]
        tags = data.get("tags", {})
        if tags.get("scenario") != "replay":
            continue
        metric = record["metric"]
        if metric == "checks" and data["value"] != 1:
            raise ValueError(f"failed k6 check: {tags.get('check')}")
        if metric == "http_req_duration" and tags.get("kind") in PHASES[:2]:
            kind = tags["kind"]
            if tags.get("status") != "200":
                raise ValueError(f"{kind} HTTP status {tags.get('status')}")
        elif metric in ("expb_slowest_payloads", "expb_slowest_processing", "iteration_duration"):
            kind = metric
        else:
            continue
        value = data["value"]
        if tags.get("client_type") != client or not math.isfinite(value) or value < 0:
            raise ValueError(f"bad {client} sample: {kind}")
        events.append((nanoseconds(data["time"]), kind, value, tags))
    # The k6 JSON output writer can buffer different metrics. Use k6's own completion timestamps.
    return sorted(events, key=lambda sample: sample[0])


def match_points(events, blocks):
    expected = (
        "newPayload",
        "expb_slowest_payloads",
        "expb_slowest_processing",
        "forkchoiceUpdated",
        "iteration_duration",
    )
    if len(events) != len(blocks) * len(expected):
        raise ValueError("missing or extra k6 samples")
    rows = []
    previous_end = None
    for index, block in enumerate(blocks):
        stages = events[index * 5 : index * 5 + 5]
        if tuple(stage[1] for stage in stages) != expected:
            raise ValueError(f"unexpected phase order at {block['height']}")
        payload, gauge, waiting, fcu, iteration = stages
        for point in (gauge, waiting):
            tags = point[3]
            if (
                int(tags["jrpc_id"]) != block["height"]
                or int(tags["gas_used"]) != block["gas"]
                or tags["kind"] != "newPayload"
                or tags["jrpc_method"] != block["methods"][0]
            ):
                raise ValueError(f"RPC ID, gas or method mismatch at block {block['height']}")
        if (
            payload[2] != gauge[2]
            or waiting[2] > payload[2] + 1e-6
            or [payload[3]["jrpc_method"], fcu[3]["jrpc_method"]] != block["methods"]
        ):
            raise ValueError(f"inconsistent HTTP timing or method at {block['height']}")
        # A second active VU or unexpected ordering invalidates the untagged forkchoice join.
        payload_start = payload[0] - round(payload[2] * 1e6)
        fcu_start = fcu[0] - round(fcu[2] * 1e6)
        if (
            (previous_end is not None and payload_start < previous_end)
            or fcu_start < waiting[0]
            or iteration[2] + 1e-6 < payload[2] + fcu[2]
        ):
            raise ValueError(f"overlapping or out-of-iteration requests at {block['height']}")
        rows.append(
            dict(
                newPayloadMs=payload[2],
                newPayloadTtfbMs=waiting[2],
                forkchoiceUpdatedMs=fcu[2],
                iterationMs=iteration[2],
                newPayloadEndUnixNs=payload[0],
                forkchoiceUpdatedEndUnixNs=fcu[0],
                iterationEndUnixNs=iteration[0],
            )
        )
        previous_end = iteration[0]
    return rows


def round_data(folder, client, index):
    verified_bytes = (folder / "expb/verified.json").read_bytes()
    verified = json.loads(verified_bytes)
    complete = read(folder / "round-complete.json")
    settings = read(folder / "settings.json")
    manifest = index["manifest"]
    header_count = len(index["blocks"])
    canonical = verified["canonical"]
    if (
        complete["verifiedSha256"] != hashlib.sha256(verified_bytes).hexdigest()
        or len(complete["exits"]) != 2
        or client != verified["client"]
        or client != settings["client"]
        or verified["inputsSha256"] != manifest["sha256"]
        or verified["first"] != manifest["first"]
        or verified["last"] != manifest["last"]
        or settings["warmupBlocks"] != verified["warmup"]
        or canonical
        != dict(
            parent=manifest["parent"],
            parentStateRoot=manifest["parentStateRoot"],
            tip=manifest["lastHash"],
            tipStateRoot=manifest["lastStateRoot"],
            tipReceiptsRoot=manifest["lastReceiptsRoot"],
            verifiedHeaders=header_count,
        )
    ):
        raise ValueError(f"incomplete round or wrong client, inputs, or canonical header: {folder}")
    if not 0 <= verified["warmup"] < header_count:
        raise ValueError("warmup leaves no measured blocks")
    measured = index["blocks"][verified["warmup"] :]
    with (folder / "expb/samples.jsonl").open() as samples:
        rows = match_points(collect_points(samples, client), measured)
    for phase in PHASES:
        summary = verified["metrics"][phase]
        if summary["samples"] != len(rows) or not math.isclose(
            math.fsum(row[phase + "Ms"] for row in rows), summary["sumMs"], rel_tol=1e-10
        ):
            raise ValueError(f"{phase} samples differ from verified timings in {folder}")
    if sum(block["gas"] for block in measured) != verified["metrics"]["measuredGas"]:
        raise ValueError(f"measured gas differs in {folder}")
    return settings, verified, rows


def join_stages(path, client, blocks):
    """Accept only explicitly hash-keyed trace events. Ignore warmup and non-stage log records."""
    indexed = {b["height"]: b for b in blocks}
    seen = set()
    with path.open() as stream:
        for line in stream:
            if not line.strip() or line.startswith("EXPB_UNIT_EXIT "):
                continue
            event = json.loads(line)
            if client == "nethermind" and event.get("msg") == "Slow block":
                height, digest = event["block"]["number"], event["block"]["hash"]
                if height in seen:
                    raise ValueError(f"duplicate Nethermind stage record at {height}")
                seen.add(height)
                native = {
                    k: event[k]
                    for k in ("timing", "cache", "state_reads", "state_writes", "evm")
                    if k in event
                }
                if any(not math.isfinite(ms) or ms < 0 for ms in event["timing"].values()):
                    raise ValueError(f"invalid Nethermind stage timing at {height}")
            elif client == "zevm" and event.get("event") == "engine_stage_timing":
                height, digest = event["block_number"], event["block_hash"]
                native = {
                    key: event[key]
                    for key in ("method", "stage", "start_monotonic_ns", "wall_ns", "thread_cpu_ns", "tid")
                }
                if (
                    native["method"] not in ("newPayload", "forkchoiceUpdated")
                    or native["wall_ns"] < 0
                    or (native["thread_cpu_ns"] is not None and native["thread_cpu_ns"] < 0)
                ):
                    raise ValueError(f"invalid ZEVM stage timing at {height}")
            else:
                continue
            if height not in indexed:
                continue
            b = indexed[height]
            if digest != b["hash"]:
                raise ValueError(f"{client} stage hash mismatch at {height}")
            b[client].setdefault("nativeStages", []).append(native)
    count = sum("nativeStages" in b[client] for b in blocks)
    if not count:
        raise ValueError(f"{path} contains no matching {client} stage records")
    observations = defaultdict(list)
    for b in blocks:
        for record in b[client].get("nativeStages", []):
            if client == "nethermind":
                for name, value in record["timing"].items():
                    observations[name].append((b["height"], value, None))
            else:
                name = record["method"] + "/" + record["stage"]
                cpu = record["thread_cpu_ns"]
                observations[name].append(
                    (b["height"], record["wall_ns"] / 1e6, cpu / 1e6 if cpu is not None else None)
                )
    return report_stages(count, observations)


def report_stages(count, observations):
    result = {}
    for name, obs in observations.items():
        times = sorted(value for _, value, _ in obs)
        result[name] = {
            "records": len(obs),
            "blocks": len({height for height, _, _ in obs}),
            "wallSumMs": math.fsum(times),
            "wallMedianMs": median(times),
            "wallMaxMs": times[-1],
            "maxHeight": max(obs, key=lambda row: row[1])[0],
        }
        if all(cpu is not None for _, _, cpu in obs):
            result[name]["callingThreadCpuSumMs"] = math.fsum(cpu for _, _, cpu in obs)
    return {"coveredBlocks": count, "stage": result}


def join_nethermind_spans(path, blocks):
    """Read the pinned diagnostic patch's inclusive spans. Managed thread IDs are CLR-local."""
    by_height = {b["height"]: b for b in blocks}
    observed = defaultdict(list)
    heights = set()
    with path.open() as stream:
        for record in map(json.loads, stream):
            if record["event"] != "nethermind_stage_timing":
                raise ValueError(f"unexpected Nethermind span event: {record['event']}")
            height = record["block_number"]
            if record["warmup"]:
                if height in by_height:
                    raise ValueError(f"warmup mismatch in span at {height}")
                continue
            if height not in by_height or record["block_hash"] != by_height[height]["hash"]:
                raise ValueError(f"Nethermind span height/hash mismatch at {height}")
            if (
                record["method"] not in PHASES[:2]
                or record["start_monotonic_ns"] < 0
                or record["wall_ns"] < 0
            ):
                raise ValueError(f"invalid Nethermind span at {height}")
            span = {
                k: record[k]
                for k in (
                    "method",
                    "stage",
                    "start_monotonic_ns",
                    "wall_ns",
                    "start_managed_thread",
                    "end_managed_thread",
                )
            }
            by_height[height]["nethermind"].setdefault("nativeSpans", []).append(span)
            observed[span["method"] + "/" + span["stage"]].append((height, span["wall_ns"] / 1e6, None))
            heights.add(height)
    if not heights:
        raise ValueError(f"no measured Nethermind spans in {path}")
    return report_stages(len(heights), observed)


def join_storage(path, blocks):
    """Keep native same-thread timing distinct from overlapping work on other threads."""
    by_height = {b["height"]: b for b in blocks}
    counts = defaultdict(int)
    with path.open() as stream:
        for record in map(json.loads, stream):
            kind = record["event"]
            if kind not in ("lsm_maintenance", "lsm_writer_wait"):
                raise ValueError(f"unknown storage event {kind}")
            counts[kind] += 1
            intervals = record.pop("overlapping_intervals")
            for match in intervals:
                block = by_height[match["block_number"]]
                if (
                    block["hash"] != match["block_hash"]
                    or match["method"] not in PHASES[:2]
                    or not 0 <= match["overlap_ns"] <= record["wall_ns"]
                ):
                    raise ValueError(f"invalid storage interval for {block['height']}")
                block["zevm"].setdefault("nativeStorage", []).append(
                    {
                        **record,
                        "method": match["method"],
                        "sameThread": match["same_thread"],
                        "overlapNs": match["overlap_ns"],
                    }
                )
    return dict(counts)


def compare(index, rounds, categories=None, stages=None, top=5):
    if index["blocksSha256"] != projection_digest(index["blocks"]):
        raise ValueError("portable header projection checksum mismatch")
    runs = [round_data(folder, client, index) for client, folder in zip(CLIENTS, rounds, strict=True)]
    settings, verified, _ = runs[0]
    if any(settings[key] != runs[1][0][key] for key in MATCH_SETTINGS):
        raise ValueError("round resource settings or warmup differ")
    labels = {}
    if categories is not None:
        cats = read(categories)
        for (height, name, txs), block in zip(cats, index["blocks"], strict=True):
            if (height, txs) != (block["height"], block["transactions"]):
                raise ValueError(f"workload categories do not match inputs at {height}")
            labels[height] = name
    blocks = []
    for block, z, n in zip(index["blocks"][verified["warmup"] :], runs[0][2], runs[1][2], strict=True):
        blocks.append({**block, "category": labels.get(block["height"]), "zevm": z, "nethermind": n})
    native = dict(stages or {})
    sync = {}
    for client, folder in zip(CLIENTS, rounds, strict=True):
        standard = folder / ("zevm-stages.jsonl" if client == "zevm" else "nethermind-blocks.jsonl")
        if standard.is_file():
            native.setdefault(client, standard)
        if (folder / "sync-summary.json").is_file():
            from paired_sync import join

            sync[client] = join(folder, blocks, client)
    spans = rounds[1] / "nethermind-spans.jsonl"
    nethermind_spans = join_nethermind_spans(spans, blocks) if spans.is_file() else {}
    storage = rounds[0] / "zevm-storage-stages.jsonl"
    storage_counts = join_storage(storage, blocks) if storage.is_file() else {}
    coverage = {client: join_stages(path, client, blocks) for client, path in native.items()}

    def sums(group):
        result = {c: {k: math.fsum(b[c][k + "Ms"] for b in group) / 1000 for k in PHASES} for c in CLIENTS}
        result["zevmMinusNethermindSeconds"] = {
            k: result["zevm"][k] - result["nethermind"][k] for k in PHASES
        }
        return {"blocks": len(group), **result}

    by_category = defaultdict(list)
    for b in blocks:
        if b["category"] is not None:
            by_category[b["category"]].append(b)

    def compact(b):
        return {k: b[k] for k in ("height", "hash", "category")} | {
            client: {phase + "Ms": b[client][phase + "Ms"] for phase in PHASES} for client in CLIENTS
        }

    def gap(block):
        return block["zevm"]["iterationMs"] - block["nethermind"]["iterationMs"]

    report = {
        "inputsSha256": index["manifest"]["sha256"],
        "warmup": verified["warmup"],
        "firstMeasured": blocks[0]["height"],
        "lastMeasured": blocks[-1]["height"],
        "elapsedSeconds": sums(blocks),
        "categoryElapsedSeconds": {cat: sums(group) for cat, group in by_category.items()},
        "resourcesIncludingWarmup": {
            c: v["clientProcess"] for c, (_, v, _) in zip(CLIENTS, runs, strict=True)
        },
        "clientExecutableSha256": {
            c: s["clientExecutableSha256"] for c, (s, _, _) in zip(CLIENTS, runs, strict=True)
        },
        "settings": {k: settings[k] for k in MATCH_SETTINGS},
        "rounds": {
            c: {
                "directory": str(folder),
                "version": run[1]["clientVersion"],
                "parent": run[0]["parentSubvolume"],
                "launcherSha256": run[0]["launcherSha256"],
                "observedDiagnosticFiles": [
                    p
                    for p in (
                        "scheduler.jsonl",
                        "sync-summary.json",
                        "perf-self.txt",
                        "nethermind-blocks.jsonl",
                        "nethermind-spans.jsonl",
                        "zevm-stages.jsonl",
                        "zevm-storage-stages.jsonl",
                    )
                    if (folder / p).is_file()
                ],
            }
            for c, folder, run in zip(CLIENTS, rounds, runs, strict=True)
        },
        "nativeStages": coverage,
        "nethermindSpans": nethermind_spans,
        "syncOverlap": sync,
        "zevmStorageRecords": storage_counts,
        "largestZevmLag": [
            compact(b) for b in sorted((b for b in blocks if gap(b) > 0), key=gap, reverse=True)[:top]
        ],
        "largestNethermindLag": [
            compact(b) for b in sorted((b for b in blocks if gap(b) < 0), key=gap)[:top]
        ],
        "slowestBlocks": {
            c: [compact(b) for b in sorted(blocks, key=lambda b: b[c]["iterationMs"], reverse=True)[:top]]
            for c in CLIENTS
        },
        "timing": "k6 client-side wall milliseconds. Each tagged newPayload ID/gas validates its ordered "
        "HTTP/forkchoice/iteration sequence. Cross-client rows join on height and hash. "
        "Client timestamps are from separate runs. Native stages may overlap or nest. "
        "Kernel CPU/I/O counters cover the entire k6 interval including warmup. "
        "ZEVM CPU is calling-thread CPU. Nethermind execution_ms and evm_ms are residuals, "
        "not opcode time. Child stages can be included in parent totals.",
    }
    return report, blocks


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    sub = cli.add_subparsers(dest="cmd", required=True)
    idx = sub.add_parser("index", help="verify payload and forkchoice files and emit portable header JSON")
    idx.add_argument("inputs", type=Path)
    pair = sub.add_parser("compare", help="compare two verified round directories")
    pair.add_argument("index", type=Path)
    for c in CLIENTS:
        pair.add_argument(c, type=Path, help=f"{c} round")
        pair.add_argument("--" + c + "-stages", type=Path, help="client stage JSONL restricted to this round")
    pair.add_argument("--blocks", type=Path, help="write full per-block JSONL")
    pair.add_argument(
        "--categories", type=Path, help="ordered [height, category, txCount] rows for these inputs"
    )
    pair.add_argument("--top", type=int, default=5)
    args = cli.parse_args()
    if args.cmd == "index":
        result = make_index(args.inputs)
    else:
        if args.top < 0:
            cli.error("--top must be nonnegative")
        stages = {c: path for c in CLIENTS if (path := getattr(args, c + "_stages"))}
        result, blocks = compare(
            read(args.index), [args.zevm, args.nethermind], args.categories, stages, args.top
        )
        if args.blocks is not None:
            with args.blocks.open("w") as out:
                for b in blocks:
                    print(json.dumps(b, separators=(",", ":"), allow_nan=False), file=out)
    print(json.dumps(result, indent=2, allow_nan=False))


if __name__ == "__main__":
    main()
