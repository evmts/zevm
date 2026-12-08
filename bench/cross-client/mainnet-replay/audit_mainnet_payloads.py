"""Rebuild Osaka mainnet headers and describe the pinned EXPB block and forkchoice workload."""

import argparse
from collections import Counter
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path

from eth_hash.auto import keccak
import rlp
from trie import HexaryTrie


def raw(value):
    return bytes.fromhex(value.removeprefix("0x"))


def indexed_root(values):
    trie = HexaryTrie({})
    for index, value in enumerate(values):
        trie[rlp.encode(index)] = value
    return trie.root_hash


def audit(inputs, warmup):
    manifest = json.loads((inputs / "manifest.json").read_bytes())
    payloads_sha, fcus_sha = hashlib.sha256(), hashlib.sha256()
    parent = manifest["parent"]
    if not 0 <= warmup < manifest["last"] - manifest["first"] + 1:
        raise ValueError("warmup must leave a measured payload")
    counts = Counter()
    tx_types = Counter()
    request_counts = Counter()
    times = []
    with (inputs / "payloads.jsonl").open("rb") as payloads, (inputs / "fcus.jsonl").open("rb") as fcus:
        for height, (p, f) in enumerate(zip(payloads, fcus, strict=True), manifest["first"]):
            payloads_sha.update(p)
            fcus_sha.update(f)
            new, choice = json.loads(p), json.loads(f)
            if new["method"] != "engine_newPayloadV4" or choice["method"] != "engine_forkchoiceUpdatedV3":
                raise ValueError(f"unexpected Osaka Engine methods at {height}")
            block, blob_ids, beacon_parent, requests = new["params"]
            if len(choice["params"]) != 1:
                raise ValueError(f"unexpected FCU argument count at {height}")
            fc = choice["params"][0]
            forkchoice = {
                "headBlockHash": block["blockHash"],
                "safeBlockHash": parent,
                "finalizedBlockHash": parent,
            }
            if (
                fc != forkchoice
                or new["id"] != height
                or choice["id"] != height
                or int(block["blockNumber"], 16) != height
                or block["parentHash"] != parent
            ):
                raise ValueError(f"unexpected Engine ID, parent or forkchoice at {height}")
            ts = int(block["timestamp"], 16)
            # Upstream MAINNET NetworkConfig uses Unix seconds, a 12 s slot, and Osaka at this timestamp.
            if ts < 1764798551 or (ts - 1606824023) % 12 or (times and ts <= times[-1]):
                raise ValueError(f"unexpected Osaka mainnet slot timestamp at {height}")
            times.append(ts)
            transactions = [raw(tx) for tx in block["transactions"]]
            withdrawals = [
                rlp.encode(
                    [
                        int(w["index"], 16),
                        int(w["validatorIndex"], 16),
                        raw(w["address"]),
                        int(w["amount"], 16),
                    ]
                )
                for w in block["withdrawals"]
            ]
            blobs = [version for tx in transactions if tx[0] == 3 for version in rlp.decode(tx[1:])[10]]
            if (
                [raw(h) for h in blob_ids] != blobs
                or any(len(h) != 32 or h[0] != 1 for h in blobs)
                or int(block["blobGasUsed"], 16) != 131072 * len(blobs)
            ):
                raise ValueError(f"blob gas or versioned-hash mismatch at {height}")
            encoded = [raw(req) for req in requests]
            kinds = [req[0] for req in encoded if req]
            sizes = {0: 192, 1: 76, 2: 116}
            if (
                len(kinds) != len(encoded)
                or sorted(set(kinds)) != kinds
                or any(
                    req[0] not in sizes or len(req) == 1 or (len(req) - 1) % sizes[req[0]] for req in encoded
                )
            ):
                raise ValueError(f"malformed Osaka execution requests at {height}")
            for req in encoded:
                request_counts[req[0]] += (len(req) - 1) // sizes[req[0]]
            requests_hash = hashlib.sha256(b"".join(hashlib.sha256(req).digest() for req in encoded)).digest()
            header = [
                raw(parent),
                keccak(rlp.encode([])),
                raw(block["feeRecipient"]),
                raw(block["stateRoot"]),
                indexed_root(transactions),
                raw(block["receiptsRoot"]),
                raw(block["logsBloom"]),
                0,
                height,
                int(block["gasLimit"], 16),
                int(block["gasUsed"], 16),
                ts,
                raw(block["extraData"]),
                raw(block["prevRandao"]),
                bytes(8),
                int(block["baseFeePerGas"], 16),
                indexed_root(withdrawals),
                int(block["blobGasUsed"], 16),
                int(block["excessBlobGas"], 16),
                raw(beacon_parent),
                requests_hash,
            ]
            digest = "0x" + keccak(rlp.encode(header)).hex()
            if digest != block["blockHash"]:
                raise ValueError(f"reconstructed header hash disagrees at {height}")
            parent = digest
            counts["verifiedHeaders"] += 1
            counts["transactions"] += len(transactions)
            counts["gas"] += int(block["gasUsed"], 16)
            counts["withdrawals"] += len(withdrawals)
            counts["blobHashes"] += len(blobs)
            counts["blocksWithExecutionRequests"] += bool(requests)
            if height >= manifest["first"] + warmup:
                counts["measuredBlocks"] += 1
                counts["measuredTransactions"] += len(transactions)
                counts["measuredGas"] += int(block["gasUsed"], 16)
            tx_types.update("legacy" if tx[0] >= 192 else hex(tx[0]) for tx in transactions)
    digests = {"payloads.jsonl": payloads_sha.hexdigest(), "fcus.jsonl": fcus_sha.hexdigest()}
    if (
        digests != manifest["sha256"]
        or parent != manifest["lastHash"]
        or counts["verifiedHeaders"] != manifest["last"] - manifest["first"] + 1
        or counts["gas"] != manifest["gas"]
        or counts["transactions"] != manifest["transactions"]
        or block["stateRoot"] != manifest["lastStateRoot"]
        or block["receiptsRoot"] != manifest["lastReceiptsRoot"]
    ):
        raise ValueError(
            "inputs disagree with the manifest's range, header roots, gas, transactions or digests"
        )
    first_slot, last_slot = [(ts - 1606824023) // 12 for ts in (times[0], times[-1])]
    return {
        "first": manifest["first"],
        "last": manifest["last"],
        "warmupBlocks": warmup,
        "inputsSha256": digests,
        "fork": "Osaka",
        "newPayload": "engine_newPayloadV4",
        "forkchoice": "engine_forkchoiceUpdatedV3",
        "forkchoicePolicy": "safe and finalized both equal each immediate execution parent, attributes omitted",
        "parent": manifest["parent"],
        "tip": parent,
        "tipStateRoot": block["stateRoot"],
        "tipReceiptsRoot": block["receiptsRoot"],
        **counts,
        "transactionTypes": tx_types,
        "executionRequestsByType": request_counts,
        "firstUtc": datetime.fromtimestamp(times[0], timezone.utc).isoformat(),
        "lastUtc": datetime.fromtimestamp(times[-1], timezone.utc).isoformat(),
        "firstBeaconSlot": first_slot,
        "lastBeaconSlot": last_slot,
        "skippedSlots": last_slot - first_slot + 1 - len(times),
        "crossedEpochBoundaries": last_slot // 32 - first_slot // 32,
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("inputs", type=Path)
    parser.add_argument("--warmup", type=int, default=16)
    args = parser.parse_args()
    print(json.dumps(audit(args.inputs, args.warmup), indent=2))
