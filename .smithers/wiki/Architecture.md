---
title: Architecture & Dependency Boundaries
tags: [architecture, zig, voltaire, guillotine-mini]
---

# Architecture & Dependency Boundaries

Back to [[Overview]].

ZEVM keeps a strict separation between Ethereum primitives, EVM bytecode execution, and node orchestration so upstream bugs are always fixed at their source rather than worked around locally.

```mermaid
flowchart TD
  CLI["ZEVM CLI (src/main.zig)"] --> Runtime["NodeRuntime (src/node/runtime.zig)"]
  CABI["C ABI (include/zevm.h + src/c_bindings.zig)"] --> Runtime
  NAPI["Node-API (npm/zevm/native/zevm_napi.c)"] --> CABI
  WASM["Browser WASM (src/browser.zig)"] --> Runtime
  Runtime --> RPC["JSON-RPC + Engine API (src/rpc/)"]
  Runtime --> Builder["BlockBuilder + TxProcessor (src/block_builder.zig, src/tx_processor.zig)"]
  Runtime --> ExEx["ExEx + Rebase Fork (src/exex.zig, src/rebase_fork.zig)"]
  Runtime --> Light["Beacon Light Client (src/consensus_sync.zig, src/consensus_verifier.zig)"]
  Builder --> Seam["Pluggable EVM Seam (src/evm_backend.zig)"]
  Seam --> G["Guillotine (.deps/guillotine, 64-bit native default)"]
  Seam --> GM["Guillotine Mini (.deps/guillotine-mini, WASM & tracing)"]
  Builder --> Vol["Voltaire Primitives & Crypto (.deps/voltaire)"]
  Light --> Vol
```

## Pinned Native Dependencies

- `build.zig.zon` resolves `.deps/voltaire` and `.deps/guillotine-mini` by local path, and `build.zig` resolves `.deps/guillotine` by default on 64-bit native targets; `.deps/` is ZEVM-owned and untracked.
- `native-dependencies.json` pins all three repositories (`voltaire`, `guillotine`, `guillotine-mini`) to immutable 40-hex commit SHAs.
- `tools/checkout-native.sh` fetches all three into `.deps/` at their exact pins, refuses to move a fetched checkout that has local edits, and never modifies a maintainer checkout linked with `--link <name>=<path>`.
- `tools/native_deps_digest.mjs` hashes all native dependency sources into `.native-deps.digest` so every Zig target in `PACKAGE.ts` invalidates cleanly whenever a dependency changes.

## Pluggable EVM Backend Seam

`src/evm_backend.zig` abstracts EVM execution behind a typed backend interface, defaulting to the full **Guillotine** performance EVM (`.deps/guillotine`) on 64-bit native targets and `guillotine_mini` on WASM/32-bit targets. This seam enables differential verification against reference interpreters and keeps `src/tx_processor.zig` decoupled from interpreter internals. See [[Execution-Engine]] and [[Formal-Verification-and-Fuzzing]].

## Zig 0.15.2 Ownership Rules

- Explicit `std.mem.Allocator` parameters on every allocating function (`CLAUDE.md`).
- Owning structs release all resources in `deinit` and guard partial initialization with `errdefer`.
- Zero leaks enforced under `std.testing.allocator` across unit and fuzz suites.
- No private top-level imported-symbol aliases (enforced by Uphill `style/no-private-import-aliases`).

## Full-Node FlatDB Storage & Platform Seams

Full-node runs (`--network mainnet|sepolia|holesky|hoodi`, `--era1-dir`, or `StorageEngine.flat_lsm`) default to an on-disk datadir (`~/.zevm/<network>`) backed by a Nethermind-inspired, platform-injectable storage stack whose core modules are pure OS-free Zig (enforced by `zig build arch-purity-check`) and comptime-excluded from `zevm-light.wasm` (enforced by `tools/wasm_light_guard.mjs`):

- **Platform seams (`src/platform/kv.zig`, `src/platform/executor.zig`):** 12-column `KvBackend` vtable (`accounts`, `storage`, `code`, `trie_accounts`, `trie_storage`, `headers`, `bodies`, `receipts`, `tx_index`, `log_blooms`, `history`, `meta`) and `Executor` vtable (`NativeExecutor` over `std.Thread.Pool`, `InlineExecutor` for browser/WASM).
- **Multi-column pure-Zig LSM (`src/lsm/native_flat_kv.zig`):** 10-bit per-table Bloom filters, restart-point binary-searchable SSTable v2 blocks, 16-shard thread-safe byte-bounded LRU block cache, shared atomic cross-column WAL with crash-safe recovery, and leveled compaction.
- **Hashed FlatDB (`src/flat/`):** hashed state (`keccak256(address)`, `keccak256(address) || keccak256(slot)`), `LayerTree` of unpersisted per-block diffs for instant O(1) reorgs, byte-bounded `ReadCache`, and reverse history for bounded historical reads.
- **Finalized-layer persistence (`src/flat/flush_job.zig`, `src/flat/persist_policy.zig`, `src/fullnode/persister.zig`, `src/node/persist_worker.zig`):** `--persistence sync` flushes inside `forkchoiceUpdated`; `fixed` and `adaptive` hand one atomic batch at a time to a single background writer after an fsync ack barrier, publish on the engine thread, bound lag (96 blocks) and RAM with backpressure, and replay to the finalized pointer on reopen (`src/node/runtime_full_persist.zig`).
- **HalfPath on-disk `PathTrie` (`src/pathtrie/`):** incremental dirty-path merkleization with lock-free parallel per-contract storage trie updates via `platform.Executor`.
- **DiskChainStore, Prewarmer, Era1, & Snap Adoption (`src/chainstore/`, `src/prewarm/`, `src/era/`, `src/snapsync/`, `src/fullnode/`):** O(1) cold restart with zero RAM state hydration via Voltaire's `StateBackend` (`StateManager.attachBackend`), advisory read prefetching, Snappy-framed pre-Merge `era1` import with EIP-779 DAO transition & PoW difficulty/ommer rules, and zero-preimage-gap `FlatSnapSink` pivot adoption.
- **Storage lookahead (`src/prewarm/storage_lookahead.zig`, off by default, `--storage-lookahead`):** during `flat_lsm` block import, workers resolve Guillotine storage-address plans (`guillotine.storage_plan`, cached by code hash in `src/prewarm/plan_cache.zig`) against upcoming transactions and read the predicted slots through `KvBackend.get`, deduplicated per account and slot in `src/prewarm/hint_table.zig`. Guillotine supplies plans only; ZEVM owns scheduling, bounds and I/O. `HostAdapter.storage_observer` reports executing reads so a value that selects further slots is resolved again with the authoritative value. Advisory only: no state writes, no change to gas, warmth, receipts or roots.
- **Legacy dev `--datadir` (`src/database/disk_store.zig`, `src/node/runtime_disk.zig`):** preserved for backwards compatibility with existing dev-mode `--datadir` workflows and historical tests.
