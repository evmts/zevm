"""Verify pinned mainnet input against an independent execution RPC and snapshot metadata."""

import argparse
import hashlib
import json
import urllib.request
from pathlib import Path

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("inputs", type=Path)
parser.add_argument("--rpc", default="https://ethereum-rpc.publicnode.com")
args = parser.parse_args()
root = args.inputs


def header(number):
    req = {"jsonrpc": "2.0", "id": 1, "method": "eth_getBlockByNumber", "params": [hex(number), False]}
    request = urllib.request.Request(args.rpc, json.dumps(req).encode(), {"Content-Type": "application/json"})
    with urllib.request.urlopen(request, timeout=30) as response:
        return json.load(response)["result"]


def digest(path):
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


first, last = 26032571, 26032698
snapshot = json.loads((root / "nethermind-snapshot.json").read_text())
parent = header(first - 1)
if snapshot["headBlock"] != first - 1 or snapshot["headBlockHash"] != parent["hash"]:
    raise ValueError("snapshot head differs from canonical parent")
previous = parent["hash"]
count = gas = transactions = 0
with (root / "payloads.jsonl").open() as payloads, (root / "fcus.jsonl").open() as fcus:
    for number, (payload, choice) in enumerate(zip(payloads, fcus, strict=True), first):
        p, f = json.loads(payload), json.loads(choice)
        block, fc = p["params"][0], f["params"][0]
        if (p["id"], f["id"], int(block["blockNumber"], 16)) != (number,) * 3:
            raise ValueError(f"unexpected payload order at {number}")
        if (
            block["parentHash"] != previous
            or fc["finalizedBlockHash"] != previous
            or fc["headBlockHash"] != block["blockHash"]
        ):
            raise ValueError(f"broken parent/forkchoice at {number}")
        previous = block["blockHash"]
        count += 1
        gas += int(block["gasUsed"], 16)
        transactions += len(block["transactions"])
if count != last - first + 1:
    raise ValueError("unexpected range length")
terminal = header(last)
if (previous, block["stateRoot"], block["receiptsRoot"]) != (
    terminal["hash"],
    terminal["stateRoot"],
    terminal["receiptsRoot"],
):
    raise ValueError("terminal hash or roots differ from canonical header")
manifest = {
    "expbCommit": "880f4dc7523224b011a8d5526b0cc77d259bde94",
    "first": first,
    "last": last,
    "parent": parent["hash"],
    "parentStateRoot": parent["stateRoot"],
    "lastHash": previous,
    "lastStateRoot": block["stateRoot"],
    "lastReceiptsRoot": block["receiptsRoot"],
    "transactions": transactions,
    "gas": gas,
    "sha256": {name: digest(root / name) for name in ("payloads.jsonl", "fcus.jsonl")},
}
print(json.dumps(manifest, indent=2))
