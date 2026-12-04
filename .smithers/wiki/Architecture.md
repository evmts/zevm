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
  Seam --> GM["Guillotine Mini (.deps/guillotine-mini)"]
  Builder --> Vol["Voltaire Primitives & Crypto (.deps/voltaire)"]
  Light --> Vol
```

## Pinned Native Dependencies

- `build.zig.zon` resolves `.deps/voltaire` and `.deps/guillotine-mini` by local path; `.deps/` is ZEVM-owned and untracked.
- `native-dependencies.json` pins both repositories to immutable 40-hex commit SHAs.
- `tools/checkout-native.sh` fetches both into `.deps/` at their exact pins, refuses to move a fetched checkout that has local edits, and never modifies a maintainer checkout linked with `--link <name>=<path>`.
- `tools/native_deps_digest.mjs` hashes all native dependency sources into `.native-deps.digest` so every Zig target in `PACKAGE.ts` invalidates cleanly whenever a dependency changes.

## Pluggable EVM Backend Seam

`src/evm_backend.zig` abstracts EVM execution behind a typed backend interface (defaulting to `guillotine_mini` with support for external runners). This seam enables differential verification against reference interpreters and keeps `src/tx_processor.zig` decoupled from interpreter internals. See [[Execution-Engine]] and [[Formal-Verification-and-Fuzzing]].

## Zig 0.15.2 Ownership Rules

- Explicit `std.mem.Allocator` parameters on every allocating function (`CLAUDE.md`).
- Owning structs release all resources in `deinit` and guard partial initialization with `errdefer`.
- Zero leaks enforced under `std.testing.allocator` across unit and fuzz suites.
- No private top-level imported-symbol aliases (enforced by Uphill `style/no-private-import-aliases`).

## Datadir Storage & History

`--datadir` keeps world state, canonical blocks, receipts and head metadata in one ordered key-value store under `<datadir>/kv/`.

- `src/database/kv/db.zig` is a pure-Zig LSM tree: a write-ahead log, a skip-list memtable (`src/database/kv/memtable.zig`), immutable sorted tables (`src/database/kv/sstable.zig`), a manifest (`src/database/kv/manifest.zig`) and a byte-bounded block cache (`src/database/kv/block_cache.zig`). Memory is bounded by the memtable and cache budgets, not by the amount of state on disk.
- `src/database/disk_store.zig` commits state writes, chain changes, history records and head metadata as one fsynced batch, so a crash leaves all of a commit or none of it. `src/database/keys.zig` defines the key schema. `src/database/disk_legacy.zig` converts the earlier WAL-plus-snapshot layout and archives its files under `legacy-v1/` without deleting them; `src/database/disk_meta.zig` carries the explicit layout version.
- `src/database/history_store.zig` records the previous value of every account and slot a commit changes, plus an index from subject to changing blocks. `src/node/history_index.zig` answers past-block reads and simulations (`eth_call`, `eth_estimateGas`, `eth_createAccessList`, `eth_simulateV1`) from those records and falls back to block replay outside the `--history-retention` window.
- `src/node/runtime_disk.zig` stages only what changed since the last sync, using `src/database/dirty_tracker.zig` (a storage observer plus per-account fingerprints).
- The live state still lives in the in-memory Voltaire `StateManager`; a state larger than RAM needs a disk-backed state backend there.
