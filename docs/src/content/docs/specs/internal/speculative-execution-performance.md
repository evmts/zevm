---
title: "ZEVM Internal Support: Storage Lookahead And Selective Speculative Execution"
---

# ZEVM Internal Support: Storage Lookahead And Selective Speculative Execution

Last updated: 2026-12-07

This page is non-normative support for:

- `docs/specs/prd.md`
- `docs/specs/json-rpc-contract.md`

This page is intentionally non-normative. It records the performance design for block import on the native
`flat_lsm` Engine API path. Neither feature changes a JSON-RPC result, a receipt, a state root, or gas.

Sections 2 to 4 are separate on purpose: what the code does, what is proposed, and what is not yet measured.

## 1. Summary

Two opt-in features shorten `engine_newPayload` on a disk-backed node. Both run transactions or reads early on
spare cores. They differ in what the early work is allowed to decide.

| | Storage lookahead (hints) | Selective speculative execution (results) |
| --- | --- | --- |
| Early work | Read predicted accounts and slots into caches | Run a whole transaction on an isolated view |
| Output | Warm cache entries | Read set, write set, receipt, deferred fee |
| Can be wrong | Yes, at no cost to correctness | Yes; a wrong result is detected and discarded |
| Decides validity | Never | Only after ordered validation against the real prefix |
| Removes | I/O wait | I/O wait and execution time of accepted transactions |
| Workspace | `zevm-storage-lookahead`, `guillotine-storage-lookahead` | `zevm-selective-execution` |

A hint is a guess about an address. A read or write is a fact recorded during a real execution. Only facts take
part in validation. Section 7 states the rule.

## 2. Implemented behavior

### 2.1 ZEVM serial import (unchanged default)

`NodeRuntime.importEnginePayloadBlock` calls `materializeImportedBlock` (`src/node/runtime.zig`). It recovers
senders in parallel, then runs every transaction in order through `tx_processor.processTransactionWithOptions`
on one Voltaire `StateManager` attached to `FlatStateBackend`. Reads fall through
`LayerTree -> ReadCache -> KvBackend`.

```
newPayload
  decode + recover senders (parallel)
  prewarm: beneficiary, senders, recipients, access lists, withdrawals   (advisory, src/prewarm)
  for tx in order:  tx_processor -> EVM backend -> StateManager -> FlatDb   (one thread)
  withdrawals, requests, receipts root, state root, commit layer
```

The existing prewarmer (`src/prewarm/prewarmer.zig`) reads only keys named by the block itself. It does not run
code, so it cannot find a slot whose address is computed at run time.

### 2.2 Selective speculative execution (this change, off by default)

`src/speculation/` adds result reuse to the same loop through `src/node/import_speculation.zig`. Section 6 gives
the design. With the feature off, `materializeImportedBlock` runs the code path of section 2.1 with one null
check per transaction. Setting `ZEVM_SPECULATIVE_EXECUTION=1` turns it on for a `flat_lsm` node at attach.

### 2.3 Guillotine Block-STM (exists upstream, not used by ZEVM)

Guillotine at the pinned revision has a Block-STM executor:
[`src/block/README.md`](https://github.com/evmts/guillotine/blob/840f87e62085cdc1489a619b142b399d15ebc988/src/block/README.md),
[`parallel_executor.zig`](https://github.com/evmts/guillotine/blob/840f87e62085cdc1489a619b142b399d15ebc988/src/block/parallel_executor.zig),
[`speculative_db.zig`](https://github.com/evmts/guillotine/blob/840f87e62085cdc1489a619b142b399d15ebc988/src/block/speculative_db.zig).
ZEVM cannot call it on the import path today, for three checked reasons:

| Constraint | Evidence at `840f87e6` |
| --- | --- |
| Its base state is Guillotine's in-memory `Database`, not a host interface | `SpeculativeDb.base: *const Database`; `runWithPool(pool, base: *Database, ...)` |
| Its pool and scheduler use `std.Io` futexes and timestamps (Zig 0.17 std) | `scheduler.zig` `self.io.futexWake`, `std.Io.Timestamp.now`. ZEVM builds with Zig 0.15.2 (`mise.toml`) from a text-adapted copy of the Guillotine sources (`stageGuillotineZig015` in `build.zig`), and that adapter does not cover `src/block/` |
| It runs whole transactions inside Guillotine | `ctx.execute(worker, db, index)`; ZEVM's nonce, fee, EIP-7702, receipt and EIP-161 rules live in `src/tx_processor.zig` |

ZEVM therefore reuses its own executor on isolated views and adopts Block-STM's rules: a recorded read set,
validation in transaction order, a deferred beneficiary tip, and serial installation. It adds no EVM and no
second transaction processor. Section 9 lists what would let ZEVM call the upstream executor directly.

### 2.4 Nethermind 2.3.0

Source: tag `2.3.0`, commit
[`8b187c8c`](https://github.com/NethermindEth/nethermind/tree/8b187c8ce01590ea60cfae0aa6cc0665bb70c74e).
The Nethermind binary in `bench/cross-client/results/2026-12-07-77116d32/report.md` reports this commit.

Nethermind does more than cache warming. Its prewarmer has four parts:

| Part | What it does | Source |
| --- | --- | --- |
| Warm pass | Workers run the block's transactions on the parent state with validation skipped. Jobs are sender groups, so one sender's nonces run in order. `PreWarmStateConcurrency` defaults to logical processors minus one. | [`BlockCachePreWarmer.cs#L1505`](https://github.com/NethermindEth/nethermind/blob/8b187c8ce01590ea60cfae0aa6cc0665bb70c74e/src/Nethermind/Nethermind.Consensus/Processing/BlockCachePreWarmer.cs#L1505), [`IBlocksConfig.cs#L48-L60`](https://github.com/NethermindEth/nethermind/blob/8b187c8ce01590ea60cfae0aa6cc0665bb70c74e/src/Nethermind/Nethermind.Config/IBlocksConfig.cs#L48-L60) |
| Storage discovery | For large calls, capture runs return a placeholder for a cold slot instead of waiting, to find the reads behind it. Bounded: 16 candidates, 6 rounds, 8,192 cells, gas above 10M. A warm that hits 24 cold reads hands its transaction to discovery. Block processing gets its own read-ahead after 32 cold reads in one transaction. | [`BlockCachePreWarmer.cs#L69-L80`](https://github.com/NethermindEth/nethermind/blob/8b187c8ce01590ea60cfae0aa6cc0665bb70c74e/src/Nethermind/Nethermind.Consensus/Processing/BlockCachePreWarmer.cs#L69-L80), [`#L356-L357`](https://github.com/NethermindEth/nethermind/blob/8b187c8ce01590ea60cfae0aa6cc0665bb70c74e/src/Nethermind/Nethermind.Consensus/Processing/BlockCachePreWarmer.cs#L356-L357), [`#L398-L399`](https://github.com/NethermindEth/nethermind/blob/8b187c8ce01590ea60cfae0aa6cc0665bb70c74e/src/Nethermind/Nethermind.Consensus/Processing/BlockCachePreWarmer.cs#L398-L399) |
| Dynamic footprints | Each warm run records a `TransactionFootprint`: account preconditions per field, slot preconditions by value, an ordered effect list, the receipt, and the block-context fields read. `BlockFootprints` indexes reads and writes by slot. When an earlier transaction writes a slot a later footprint read at another value, that footprint is invalidated and refreshed: run again on the values the earlier footprints leave. At most 128 refreshes per block. | [`TransactionFootprint.cs#L76`](https://github.com/NethermindEth/nethermind/blob/8b187c8ce01590ea60cfae0aa6cc0665bb70c74e/src/Nethermind/Nethermind.Consensus/Processing/TransactionFootprint.cs#L76), [`#L134`](https://github.com/NethermindEth/nethermind/blob/8b187c8ce01590ea60cfae0aa6cc0665bb70c74e/src/Nethermind/Nethermind.Consensus/Processing/TransactionFootprint.cs#L134), [`BlockFootprints.cs#L18-L34`](https://github.com/NethermindEth/nethermind/blob/8b187c8ce01590ea60cfae0aa6cc0665bb70c74e/src/Nethermind/Nethermind.Consensus/Processing/BlockFootprints.cs#L18-L34) |
| Ordered handoff | Block processing, in order, asks for the footprint of the transaction it is about to run. If the sender matches and every precondition holds on the real state, it replays the effects and takes the receipt instead of executing. Otherwise it executes and reports its real writes back, which replace what the footprint predicted. `PreWarmHandoff` defaults to true. | [`PrewarmerTxAdapter.cs#L38-L55`](https://github.com/NethermindEth/nethermind/blob/8b187c8ce01590ea60cfae0aa6cc0665bb70c74e/src/Nethermind/Nethermind.Consensus/Processing/PrewarmerTxAdapter.cs#L38-L55), [`#L86-L140`](https://github.com/NethermindEth/nethermind/blob/8b187c8ce01590ea60cfae0aa6cc0665bb70c74e/src/Nethermind/Nethermind.Consensus/Processing/PrewarmerTxAdapter.cs#L86-L140), [`IBlocksConfig.cs#L74-L80`](https://github.com/NethermindEth/nethermind/blob/8b187c8ce01590ea60cfae0aa6cc0665bb70c74e/src/Nethermind/Nethermind.Config/IBlocksConfig.cs#L74-L80) |

Three details matter for a fair comparison:

- Handoff applies only with EIP-658 receipts, before EIP-8037, and to blocks without a block access list
  ([`BlockFootprints.cs#L70`](https://github.com/NethermindEth/nethermind/blob/8b187c8ce01590ea60cfae0aa6cc0665bb70c74e/src/Nethermind/Nethermind.Consensus/Processing/BlockFootprints.cs#L70)).
- Balance changes replay as additions and subtractions, so they need no balance precondition. This is why a
  fee recipient credited by every transaction does not invalidate every footprint.
- `PreWarming` defaults to `BlockAndMempool`: the gap between blocks is used to run mempool transactions, and a
  block transaction can adopt a mempool run by hash. A payload replay benchmark has no mempool, so this part
  is idle there.

## 3. Proposed work

| Item | Owner | State |
| --- | --- | --- |
| Storage-address plans from Guillotine bytecode analysis; ZEVM schedules the reads | Storage-lookahead lane | In progress in `zevm-storage-lookahead` and `guillotine-storage-lookahead` |
| Selective speculative result reuse on the import loop | This lane | Section 6 |
| Hints seed the speculation schedule | Both | Interface in section 8; waits on the lookahead plan type |
| Field-level account preconditions and balance deltas (Nethermind's granularity) | This lane | Proposed only if `conflict_account` dominates discards on real replay |
| Forwarding results between unfinished transactions | Nobody yet | Experiment, section 10 |
| Receipts-root overlap with execution | Separate lane | Out of scope here |

## 4. Open evidence

Nothing below is measured for ZEVM on real blocks yet.

| Claim that needs a number | Required measurement |
| --- | --- |
| Hints reduce import time | `hints` vs `baseline`, section 11 |
| Result reuse reduces import time | `results` vs `baseline`, section 11 |
| The two combine | `combined` vs each alone |
| Acceptance rate on mainnet | `accepted / candidates` and discards by kind per block range |
| Where discards come from | Counters `conflict_account`, `conflict_storage`, `conflict_probe`, `not_ready`, `failed` |
| ZEVM vs Nethermind 2.3.0 on real payloads | Same payloads, parent roots, hardware and core count |

The two existing benchmarks answer different questions and neither settles the ones above:

| Benchmark | What it runs | What it cannot show |
| --- | --- | --- |
| ZEVM cross-client, commit [`77116d32`](https://github.com/evmts/zevm/blob/77116d32f5c51184ced227516c0a25e4eb13e5fd/bench/cross-client/results/2026-12-07-77116d32/report.md) | Full nodes over the Engine API on a synthetic chain: 1,000 generated blocks, 10,000-account prestate | Mainnet access patterns, cold state larger than cache, real conflict rates |
| Guillotine `bench/blocks` (Tevm EVM-only replay) at [`840f87e6`](https://github.com/evmts/guillotine/blob/840f87e62085cdc1489a619b142b399d15ebc988/README.md) | 100 real mainnet blocks, EVM only, pre-state in memory, no disk, no state root | Anything about I/O, caches, tries, or a full node |

Trust note: the `77116d32` report was measured on host `nyc-01`, which was later reported compromised. Its
numbers are untrusted until the run is repeated on trusted hardware. This page uses that report only to say what
kind of benchmark it is.

An earlier estimate used 100 µs per cold read. That number was an illustration to size the argument. It is not
a measurement of `flat_lsm` and must not appear as one.

## 5. Why more speculation is not automatically faster

A CPU core gives the vocabulary.

| CPU mechanism | What it does | Block import analogue |
| --- | --- | --- |
| Runahead | On a cache miss, keep executing with a poisoned value to find the next misses; discard results | Storage lookahead; Nethermind's placeholder capture runs |
| Out-of-order window and wakeup | Run an instruction when its inputs are ready; wake dependents when a result is produced | Speculative execution with dependency tracking; the main loop wakes on a finished result |
| Register renaming (versioned inputs) | Every value has a version, so a reader names the exact producer | Block-STM multi-version memory; ZEVM phase 1 has two versions only: parent state and "written in this block" |
| Branch prediction | Guess the control flow; squash on a miss | Optional: guess a value (a reserve, a nonce) to run early; squash on a miss |
| Ordered retirement | Commit in program order whatever the execution order was | Ordered validation and install |

The cost side is the same as in a CPU:

```
gain  = execution time of accepted results + I/O wait hidden
cost  = CPU of discarded runs + validation + install
      + cache and memory-bus contention with the serial thread
      + dependency bookkeeping (a graph costs time before it saves any)
```

- A dependency graph is exact only after execution. Building one from hints costs CPU up front and is wrong
  wherever a hint is wrong. Phase 1 builds no graph: scheduling uses cheap, coarse rules and validation
  finds the real dependencies.
- A discarded run is not free. It competes for memory bandwidth and the KV block cache with the thread that
  sets the import time.
- Speculating deeper raises the conflict rate, because the view is older. The window is bounded for that reason.
- A serial fraction remains: validation, install, withdrawals, roots and commit run in order.

Coarse scheduling and correctness are separate layers. The scheduler may be wrong in either direction. It may
skip a transaction that would have validated, or run one that will be discarded. Both cost time only.
Validation never consults the scheduler.

## 6. Design of selective speculative execution

### 6.1 Flow

```
main thread (ordered)                         workers (bounded, isolated)
---------------------                         ---------------------------
pre-block system calls
policy.select(txs) -> candidates  ---------->  claim candidate k
tx 0: slot idle  -> execute serially            view = fresh StateManager
tx 1: slot done  -> validate(read set)                 -> RecordingBackend -> parent FlatDb
        valid    -> install writes, settle fee          run tx_processor (same code)
        conflict -> discard, execute serially           record reads, probes, deferred fee
tx 2: slot running -> wait for that worker     publish Result{reads, writes, receipt}
...
finish: cancel, drain workers
withdrawals, requests, roots, commit
```

One rule gives the safety argument: a transaction's result is a function of the values it read. If every read
would return the same value on the ordered prefix state, the serial run is the same run.

### 6.2 Isolated view and recorded dependencies

A worker owns a fresh `StateManager` whose backend is `RecordingBackend`. Every backend miss is a dependency.

| Recorded dependency | Recorded when | Covers |
| --- | --- | --- |
| `account(address)` | Backend account lookup | Balance, nonce, code hash, existence. Code bytes follow from the code hash. |
| `storage(address, slot)` | Backend slot lookup | `SLOAD`, and the old value `SSTORE` needs for gas and refunds |
| `has_storage(address)` | EIP-7610 check | Create-collision rule |
| `probe(address)` | `tx_processor` checks overlay presence directly | EIP-161 touch deletion, EIP-7702 authority existence |

Nested calls, `DELEGATECALL` and `STATICCALL` read through the same host, so their reads are recorded with the
storage account they actually used. Reads made by a frame that later reverts stay in the read set: a reverted
frame still decided gas and control flow.

Writes are the worker's final overlay: accounts, slots, code, cleared storage and deleted accounts. A write
inside a reverted frame is not in the overlay, so it is never installed. A predicted write is never evidence
that a write happened.

Transaction and block context are inputs, not reads. Workers get the same block context as the main thread. The
two checks that depend on the prefix, remaining block gas and remaining blob gas, are repeated at acceptance.

### 6.3 Validation in phase 1: version, not value

A read is valid when no transaction in the ordered prefix wrote the thing read. The prefix writes are exactly
the main `StateManager` overlay, which starts empty on the `flat_lsm` path.

| Dependency | Conflict when the main overlay has |
| --- | --- |
| `account(a)` | an account, code, delete or storage-clear entry for `a` |
| `storage(a, s)` | a slot entry for `(a, s)`, or a delete or storage-clear entry for `a` |
| `has_storage(a)`, `probe(a)` | any entry for `a`, including any slot |

This is conservative. A slot rewritten to its old value counts as a conflict, and a balance change on a contract
conflicts with a later call that only needed its code. Conservative means a discarded result and a serial run.
It never means a different result. Nethermind validates by value and per account field, which accepts more.
ZEVM moves there only if the discard counters say it pays.

### 6.4 Fee recipient and block accounting

Every transaction credits the beneficiary. If workers wrote that balance, every result after the first would
conflict. Workers skip settlement and return the amount. At acceptance the main thread runs the same
`settleBeneficiary` function the serial path runs, on the real state, after installing the writes. A
transaction that itself reads or writes the beneficiary records `account(beneficiary)` like any other read and
is validated like any other read. No balance is assumed.

Cumulative gas, blob gas, log indexes and receipt positions are computed by the unchanged ordered loop from the
accepted or executed receipt.

### 6.5 Acceptance is atomic

```
checkpoint main state
  install deletes, clears, slots, accounts, code
  settleBeneficiary
commit            on any error: revert, discard result, execute serially
```

A discarded result leaves no trace in the main state. Worker memory is freed when the block's session ends.

An `INVALID` verdict never rests on a speculative result. If a payload fails validation after any run was accepted
for it, the node executes the payload again serially and reports that second result. The retry is counted in
`zevm_speculation_serial_retries_total`. If the retry validates, an accepted run was wrong: the node logs
`speculation_divergence` and counts it in `zevm_speculation_divergences_total`, which must stay zero. This is
how conservative fallback (a discard counter) is told apart from incorrect acceptance (a divergence).

Cancellation is cooperative. A run in flight stops at its next state read. A run inside pure computation cannot
be interrupted and runs to the end of its gas, so the maximum candidate gas limit bounds two waits: the ordered
thread waiting for a run a worker already started, and a block that fails early waiting for runs in flight.
Interrupting the interpreter needs a hook in Guillotine and is not implemented.

### 6.6 Bounds and eligibility

| Bound | Default |
| --- | --- |
| Feature | Off (`ZEVM_SPECULATIVE_EXECUTION=1` turns it on) |
| Workers | `min(4, executor parallelism - 1)` |
| Candidates per block | 256 |
| Lookahead window past the main cursor | 64 transactions |
| Minimum gas limit of a candidate | 30,000 (skips plain transfers) |
| Maximum gas limit of a candidate | 16,777,216 (the EIP-7825 cap) |
| Recorded dependencies per result | 4,096; a larger run is abandoned |

A block or transaction that is not eligible runs serially with no speculation:

| Not eligible | Reason |
| --- | --- |
| Not the full-node `flat_lsm` import state | Phase 1 validates against an overlay that starts empty |
| Fork before Byzantium | Receipts carry a state root per transaction |
| Tracing, inspectors, an external EVM backend | Not safe or not meaningful off-thread |
| Inline executor (WASM, single thread) | No workers |
| Contract creation, EIP-7702 and blob transactions | Excluded by policy until measured; they stay correct serially |
| A sender with an earlier transaction in the block | Its nonce read would conflict |
| The first transaction; the beneficiary as sender or recipient | The ordered loop starts the first at once; every earlier transaction writes the beneficiary |
| A block with an undecodable transaction or unrecoverable signature | The block is invalid; the ordered loop reports the error |

## 7. Hints versus reads and writes

```
hint:   "tx 7 will probably touch (pool, slot 8)"        advisory, may be missing or wrong
read:   "tx 7 read (pool, slot 8) and got v"             recorded during a real run
write:  "tx 7's surviving frames stored w at (pool, 8)"  recorded during a real run
```

- A hint may start a prefetch or change which transaction a worker picks. It never marks a result valid.
- A missing hint is normal. Validation uses the recorded read set, so an access the predictor missed is still
  checked.
- Both `SLOAD` and `SSTORE` targets are hints for prefetch, because `SSTORE` reads the old value for gas.
- A hinted write that later reverts wrote nothing. Only the overlay counts.

### 7.1 Address formulas the lookahead lane extracts

| Shape | Formula | Known before execution |
| --- | --- | --- |
| Fixed slot | `slot = c` | Yes |
| Mapping | `slot = keccak256(pad32(key) ++ pad32(p))`, key from calldata or caller | Yes, once calldata is known |
| Nested mapping | `keccak256(pad32(k2) ++ keccak256(pad32(k1) ++ pad32(p)))` | Yes |
| Dynamic array element | `slot = keccak256(pad32(p)) + index * width` | Only when `index` is known |
| Data-dependent | index or key comes from another `SLOAD` | No: needs the first value |

Account and code dependencies are hints too: the callee address, a `DELEGATECALL` target read from a slot, and
the storage context, which is the caller's account under `DELEGATECALL`.

### 7.2 Example: array index

```
i = sload(HEAD)                 // one read; its value is not in calldata
a = sload(keccak(ARR) + i)      // address depends on i
b = sload(keccak(ARR) + i + 1)  // address depends on i; independent of a
```

```
serial:     HEAD ----> a ----> b            3 cold reads in sequence
lookahead:  HEAD ----> a                    2 reads deep: once i resolves, a and b
                  \--> b                    are fetched side by side
```

The fan-out is data-dependent. A static plan knows the formula but not `i`. If an earlier transaction in the
block changes `HEAD`, a prefetch from the parent state fetches the wrong two slots. That wastes two reads and
changes nothing else. A speculative result for the same transaction recorded `storage(c, HEAD)`, so the write
to `HEAD` in the prefix discards it.

### 7.3 Example: two swaps

```
tx A: swap on pool P     reads P.reserves, writes P.reserves
tx B: swap on pool P     reads P.reserves, writes P.reserves
tx C: swap on pool Q     reads Q.reserves, writes Q.reserves
```

| Pair | Hints say | Truth | Lookahead | Speculative result |
| --- | --- | --- | --- | --- |
| A then B | Same slots | B reads what A wrote | Useful: both need `P.reserves` warm | B's early result used the old reserves. Discarded, B runs serially. |
| A then C | Different slots | Independent | Useful | C's result validates and is installed |

Predicting that A and B touch the same pool does not make B's early result usable. It only tells the scheduler
that running B early is probably wasted. Getting B's result early would need A's unfinished output as B's input
(section 10).

## 8. Interface between the two lanes

Speculation consumes hints through one narrow, optional seam in `src/speculation/policy.zig`:

```zig
pub const Hints = struct {
    ctx: *anyopaque,
    /// A lower transaction index this one probably depends on, or null.
    dependsOn: *const fn (ctx: *anyopaque, tx_index: u32) ?u32,
};
```

`policy.select` skips a candidate whose hint names an earlier transaction. With no `Hints`, policy uses only
block-local facts: repeated senders, the beneficiary as sender or recipient, the transaction kind and the gas
limit. The lookahead lane owns address
extraction and the plan cache. This lane does not extract addresses.

Outstanding dependency: the lookahead plan type and its per-transaction address sets are not on `main` yet.
Until they are, `Hints` is fed only by the built-in policy and by tests.

Both features share the `platform.Executor` advisory pool and the KV block cache. A speculative run warms the
block cache as a side effect, so the `results` configuration in section 11 already contains some prefetch
effect. That is why the matrix has four cells.

## 9. Traceability

| Requirement | Spec section | Code | Test |
| --- | --- | --- | --- |
| Hints never establish validity | 7 | `src/speculation/validation.zig` takes a read set and the ordered state only | `speculation: a missed prediction is still validated` |
| Real dependencies recorded | 6.2 | `src/speculation/read_set.zig`, `tx_processor.SpeculativeCapture` | `RecordingBackend records account, storage and has-storage lookups ...` |
| Nested calls, reverted writes | 6.2 | `src/speculation/worker.zig` | `speculation: a nested call's reads conflict ...`, `speculation: a write that reverts is not installed ...` |
| Ordered validation | 6.3 | `src/speculation/validation.zig` | `firstConflict ...` (4 tests), `speculation: two swaps on one pool conflict ...` |
| Atomic install, failure cleanup | 6.5 | `src/speculation/install.zig`, `src/speculation/commit.zig` | `installWrites ...` (3 tests), `speculation: allocation failure during acceptance leaves the ordered state unchanged` |
| Fee recipient without shortcuts | 6.4 | `tx_processor.settleBeneficiary` | `speculation: beneficiary balance read after an earlier tip is a conflict ...`, `speculation: zero-fee transactions settle the beneficiary touch ...` |
| Block gas accounting | 6.2, 6.4 | `commit.fitsBlock` | `speculation: a transaction that no longer fits the block is left to the ordered loop` |
| Bounds and on/off | 6.6 | `src/speculation/policy.zig` | `policy ...` (3 tests), `speculation: a run that exceeds its dependency bound is abandoned`, `speculation: disabled options and an inline executor run the serial path` |
| Scheduler separate from validity | 5, 8 | `policy.zig` and `validation.zig` do not import each other | `speculation: a second transaction of one sender fails its run and executes serially` (policy bypassed) |
| Concurrency | 6.1 | `src/speculation/session.zig` | `speculation: random conflicting blocks on worker threads equal serial execution`, `speculation: a block that fails early cancels runs in flight and frees them` |
| Real import path, on and off | 2.2 | `src/node/import_speculation.zig`, `materializeImportedBlock` | `src/node/import_speculation_test.zig` (3 tests: VALID with accepted runs, worker threads, INVALID payload) |
| Telemetry | 11 | `src/speculation/stats.zig`, `NodeRuntime.speculation_totals` | `stats: totals accumulate blocks and every candidate has one outcome` |
| Storage lookahead plans, SLOAD and SSTORE, reverted writes | 7.1 | `zevm-storage-lookahead`, `guillotine-storage-lookahead` | owned by that lane |

The differential tests compare receipts and every overlay entry against serial execution. On the import path,
`engine_newPayload` returns `VALID` only when the computed state root, receipts root, logs bloom and gas equal
the header, so a `VALID` import with accepted runs is a parity check against the execution that built the block.

Workspaces: this page and `src/speculation/` are written in `zevm-selective-execution`. The lookahead lane's
progress is in `zevm-storage-lookahead-run/progress.md` next to its workspaces. Each lane lands on `main`
through person review; neither edits the other's tree.

To call Guillotine's Block-STM directly, three upstream changes are needed: a base-state interface instead of a
concrete `Database`, a pool that does not require `std.Io`, and a transaction context hook for ZEVM's
transaction rules. None is started.

## 10. Forwarding between unfinished transactions (not implemented)

Forwarding gives transaction B the unvalidated output of transaction A as input, so a dependent chain runs
early. It needs multi-version state, estimate markers and cascading aborts, which is the rest of Block-STM.

It is an experiment, contingent on one measurement: the share of import time the main thread spends executing
transactions that were discarded only because an unfinished or just-finished earlier transaction wrote their
input. If that share is small, forwarding adds bookkeeping for nothing.

## 11. Measurement plan

Target: [`NethermindEth/execution-payloads-benchmarks`](https://github.com/NethermindEth/execution-payloads-benchmarks/tree/880f4dc7523224b011a8d5526b0cc77d259bde94),
which replays historical mainnet `engine_newPayload` and `engine_forkchoiceUpdated` requests against a client
started from a state snapshot.

Finality note: the stock generator sets `safeBlockHash` and `finalizedBlockHash` to the payload's parent on
every forkchoice update
([`generator.py#L218-L220`](https://github.com/NethermindEth/execution-payloads-benchmarks/blob/880f4dc7523224b011a8d5526b0cc77d259bde94/src/expb/payloads/generator.py#L218-L220)).
Mainnet finalizes about two epochs behind the head. With the stock files every client may persist and prune one
block behind the head, which changes flush and reorg-window work. Record which files were used.

| Configuration | Lookahead | Speculation | Answers |
| --- | --- | --- | --- |
| `baseline` | off | off | Reference |
| `hints` | on | off | I/O wait removed by prediction |
| `results` | off | on | Execution removed, plus the warming a real run does |
| `combined` | on | on | Whether the two overlap or add |
| `oracle` | exact access list from a prior run | off | Diagnostic only: the ceiling for perfect prefetch. Not a product mode and not a result to publish as one. |

Hold fixed across configurations and clients: payload files, parent state root, hardware, core count
(`taskset` or cgroup; the worker count is part of the configuration), OS page cache state (drop caches or
restart before each run, and say which), client cache sizes, disk, and durability (`fsync` policy).
Time `newPayload` and `forkchoiceUpdated` separately and include all work in the timed window.

Primary results:

1. Parity: every payload `VALID`, and the same block hash, state root and receipts root as `baseline`.
2. End-to-end elapsed import time for the range.

Secondary, to explain the primary: candidates, accepted, discards by kind, `not_ready`, speculative CPU time,
validation and install time, and time the main thread waited on a running worker. `src/speculation/stats.zig`
defines these counters. The metrics endpoint serves them as `zevm_speculation_<counter>_total`, and each block
logs one `speculation_block` line at debug level.

No statement that ZEVM is faster than Nethermind is supported until both run this replay under these controls.

## 12. Cold fallback and hot paths

- Cold or unsupported bytecode, a missing plan, a full queue or a disabled flag all mean the same thing: the
  transaction executes normally, immediately, on the serial path.
- Analysis that produces hints is cached per code hash, so hot contracts pay for it once. A cache miss on the
  plan never delays execution.
- A speculative result that is not finished when the main thread arrives is either waited for, if a worker is
  already running it, or ignored, if no worker has started it.
