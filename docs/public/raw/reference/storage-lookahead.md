`--storage-lookahead` makes a `flat_lsm` full node read, ahead of execution, the storage slots that upcoming transactions in the block being imported are predicted to touch. It is off by default. It changes when slots are read from disk and nothing else: gas, warm and cold access, receipts, state roots and errors are the same with the flag on or off.

```bash
zevm --network mainnet --storage-engine flat_lsm --storage-lookahead
```

JSON config key: `mode.trusted.storageLookahead` (boolean).

The feature is compiled in only when the pinned Guillotine exports `storage_plan`. A binary built against an older Guillotine accepts the flag, logs `storage_lookahead_unavailable` and runs without it.

## How it works

```
engine_newPayload
  decode transactions, recover senders
  existing prewarmer: senders, recipients, access lists      (unchanged)
  lookahead.beginBlock(to, caller, value, calldata prefix)   (new)
        |
        |  workers, at most 2, at most 48 transactions ahead of execution
        v
  account -> code hash -> plan cache --miss--> Guillotine extracts a plan from the bytecode
  plan + calldata + caller -> slot numbers -> KvBackend.get (warms the LSM block cache)
        ^
        |  storage-read hook: "slot S of account A returned V"
  execute transactions in order                               (unchanged)
  lookahead.finishBlock(): cancel workers, wait for them
```

1. **Plans come from Guillotine.** `guillotine.storage_plan_extract` walks a contract's runtime bytecode once and records, per function selector, the slots it may read or write as expressions over calldata words, the caller, constants, `keccak256` (Solidity mappings and array bases) and the value of an earlier read. Each predicted slot keeps whether `SLOAD`, `SSTORE` or both reach it. A predicted write is prefetched because `SSTORE` metering reads the slot's current value; it is never evidence that a write happened or committed.
2. **ZEVM owns scheduling and I/O.** Plans are cached by code hash. For each upcoming transaction a worker resolves the plan against that transaction's calldata and sender and reads each new slot with `KvBackend.get`. The only effect of that read is to load the table block into the LSM block cache.
3. **Dependent reads.** When a slot's value selects further slots (`i = cursor; a[i]; b[i]`), the worker uses the value it read from the database. When execution later reads the index slot and gets a different value, for example because an earlier transaction in the block wrote it, the storage-read hook passes the authoritative value to a worker, which fetches the slots that value selects.
4. **Storage context.** A transaction to a forwarding proxy (`calldatacopy` of the whole calldata, then `delegatecall`) or to an EIP-7702 delegated account is resolved with the implementation's plan and the proxy's or account's own storage. Other calls between contracts are not followed.

## Guarantees

| Property | How it holds |
| --- | --- |
| No speculative writes | Workers call only `KvBackend.get`. They never touch `StateManager`, `FlatDb` layers or its read cache. |
| Same gas, warmth, receipts, roots, errors | Execution reads state through the same path as before. The hook runs after a read has returned its value and cannot change it. |
| Cold or unsupported code runs immediately | Execution never waits for a plan or a prefetch. Code without a plan runs with no advice. |
| Reverted transactions | The lookahead keeps no state derived from a transaction's outcome. |
| Code changes | Plans are keyed by code hash, so an account with new code gets a different plan. |
| Constrained hosts | With one executor thread, without the Guillotine backend, on `legacy_disk`, in memory or on WASM the lookahead does nothing. |

## Bounds

| Resource | Bound |
| --- | --- |
| Workers | 2 planning workers, 4 runtime re-resolutions, all on the existing executor pool |
| Lookahead | 48 transactions ahead of the executing one; 2,048 transactions per block |
| I/O | 24 slots per transaction; 8,192 table entries per block; one read per account and slot per block |
| CPU | 64 plan extractions per block; each extraction capped at 400,000 instructions |
| Memory | Allocated once at start, about 6 MiB: 256 cached plans, the per-block table, 196 calldata bytes per transaction, two extraction workspaces |
| Backpressure | A full table, a spent budget or busy runtime workers drop the hint and count it |

## Limits of the prediction

- Workers read the persisted state. Blocks not yet flushed to the LSM are not consulted, so a contract deployed in them has no plan until they are, and a slot they changed may resolve dependent reads to a stale index until execution reads it.
- Calldata words past the first 196 bytes, dynamic arrays in calldata, storage reached through `CALL` or `STATICCALL` to another contract, and contracts with more than 96 selectors per plan are not predicted.
- A prediction can name a slot the transaction never touches. That costs one read.

## Finality and what the workers can see

Workers read the LSM, which holds state up to the last flushed block. `forkchoiceUpdated` flushes block layers up to the finalized block.

| Finalized block the consensus client reports | Persisted state lags the head by | Effect on the lookahead |
| --- | --- | --- |
| The parent of each new block (what the stock `expb generate-payloads` requests do) | about one block | Nearly every predicted slot is read from the LSM by execution too, so a prefetch can save that read. Best case. |
| Two epochs back (live mainnet) | 64 or more blocks | Slots written in the unflushed window are answered from in-memory layers during execution. Prefetching them from the LSM is wasted I/O, and an index read there may be stale until execution reads it. |

A benchmark replayed with the stock generator therefore measures the favorable case. Report the finalized-hash policy with any number.

## Diagnostics

`zevm_storageStats` and `GET /debug/storage` include a `storageLookahead` object when the flag is on, and `null` otherwise. Counters are cumulative since start.

| Field | Meaning |
| --- | --- |
| `issued.<source>` | Slots workers read, by source: `fixed`, `input`, `hashed`, `dependent`, `runtime` |
| `io_miss.<source>` | Of those, reads that loaded a table block no cache held |
| `ready.<source>` | Hinted slots whose prefetch had finished when execution read them |
| `ready_miss.<source>` | Of those, slots whose prefetch was a real miss. This is the work the lookahead moved off the execution path |
| `late.<source>` | Hinted slots execution read while the prefetch was still running |
| `demand_reads`, `demand_unhinted` | Distinct slots execution read per block, and how many no hint had named |
| `write_only_hints`, `read_write_hints` | Hints for slots the plan writes |
| `runtime_requests`, `runtime_dropped` | Dependent reads re-resolved from an executing read, and requests dropped under load |
| `analysis_ns`, `io_ns`, `worker_ns` | Worker time in plan extraction, in database reads, and in total |
| `hook_ns`, `begin_ns`, `drain_wait_ns` | Importer-thread time: in the read hook, in starting a block, and waiting for workers at the end of a block |
| `deduped`, `table_full`, `tx_budget_hits`, `plan_skips` | Hints dropped by deduplication or by a bound |

Wasted reads are `issued` minus `ready` minus `late`. Execution wait is `hook_ns + begin_ns + drain_wait_ns`.
