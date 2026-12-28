ZEVM's full-node storage engine (`--storage-engine flat_lsm`) is modeled on **Nethermind FlatDB** and **HalfPath**, built in pure Zig over injectable platform seams so core state, trie, and chain logic stay OS-free, compile for both native servers and browser/WASM hosts, and add **0 bytes** to `zevm-light.wasm`.

![ZEVM Nethermind-Inspired flat_lsm Storage Architecture](/docs/diagrams/flat-lsm-storage.svg)

## Clean Layering

- **Voltaire** owns reusable Ethereum primitives (`StateBackend` vtable, `JournaledState` overlay/tombstones/read-cache, `Dao` fork constants). Its `-Dstate-backend=false` build option removes all backend fields from `zevm-light.wasm` at compile time.
- **Guillotine** is the default high-performance 64-bit native EVM backend; `guillotine-mini` stays default for 32-bit/WASM and opcode-level inspector tracing (`debug_trace*`).
- **ZEVM** composes Voltaire + Guillotine with pure OS-free `src/flat/`, `src/pathtrie/`, `src/chainstore/`, `src/prewarm/`, `src/era/`, and `src/snapsync/` subsystems enforced by `zig build arch-purity-check`.

## 12-Column Key Layout (`NativeFlatKv`)

Inspired by Nethermind FlatDB's isolated RocksDB column families, `platform.KvBackend` separates 12 logical columns (`src/platform/kv.zig`) under `<datadir>/kv/<column>/NNNNNNNNNNNN.sst` behind a single atomic cross-column `<datadir>/kv/wal.log` and `<datadir>/kv/MANIFEST` so cold storage lookups, trie updates, and history prunes never thrash each other's caches:

| Column | Key | Value |
| --- | --- | --- |
| `accounts` | `keccak256(address)` (32 B) | `snap/1` slim RLP account record |
| `storage` | `keccak256(address) \|\| keccak256(slot)` (64 B) | Minimal big-endian non-zero `u256` |
| `code` | `code_hash` (32 B) | Raw contract bytecode |
| `trie_accounts` | `packed_nibbles \|\| len:u8` (1..33 B) | Canonical MPT node RLP (in-place path key) |
| `trie_storage` | `keccak256(address) \|\| packed_nibbles \|\| len:u8` | Per-contract storage MPT node RLP |
| `headers` | `'h'\|num\|hash`, `'n'\|hash`, `'c'\|num`, `'t'\|num\|hash` | Header RLP, hash index, canonical hash, TD |
| `bodies` | `num_be8 \|\| hash` | Block body RLP |
| `receipts` | `num_be8 \|\| hash` | Compact receipts |
| `tx_index` | `tx_hash` (32 B) | `num_be8 \|\| tx_index_be4` |
| `log_blooms` | `num_be8` | 256-byte logs bloom |
| `history` | `'d'\|num\|kind\|subject_hash`, `'i'\|kind\|subject_hash\|num` | Hashed reverse state pre-images |
| `meta` | ASCII keys | Schema version, persisted marker, head/safe/finalized, snap/heal checkpoints (`snap:trie_built`, `snap:hst:`, `snap:hcd:`) |

### Why Hashed Flat Keys

1. **Direct flat reads:** EVM `SLOAD` and account lookups go straight to `accounts`/`storage` without walking the Merkle Patricia Trie (`33.3 ns` read-cache hit, `336 ns` SSTable hit).
2. **Zero-preimage-gap `snap/1` adoption:** `snap/1` delivers hashed account and storage ranges. `FlatSnapSink` (`src/snapsync/`) streams verified ranges directly into `accounts`, `storage`, and `code`, builds `PathTrie` nodes, heals the pivot root, and atomically adopts the pivot (`adoptSnapPivot`) without needing raw address preimages.
3. **In-place trie updates:** `PathTrie` (`src/pathtrie/`) addresses every node by its nibble path (`packed_nibbles || len`), overwriting nodes in place on disk so there is no orphan trie garbage and no separate trie-pruning pass.

## Layered Snapshots, Prewarming & Reverse-Diff History

When a full node validates an Engine payload, it builds a `BlockLayer` to compute the state root. After validation, the node stages that same layer with the block and its receipts. The in-memory Engine path keeps a separate journal diff so it can replay pending blocks at forkchoice.

The staging thread reuses account and slot hashes from the flat database read cache. Large storage groups still use parallel hashing. The workers operate on separate slices and leave the shared cache to the staging thread.

- **`LayerTree` (`src/flat/layer_tree.zig`):** Unfinalized blocks above `meta.persisted` sit in a parent-linked in-memory tree of per-block diffs (`BlockLayer`). Side branches and reorgs within that tree cost `O(diff)` with zero disk rewrites, while a forkchoice reorg that forks below an unfinalized persisted head rewinds persisted state, never below the finalized block; `engine_newPayloadV*` builds the `BlockLayer` once during state-root verification and hands it straight to `commitPreparedLayer` without double merkleization; `flushTo()` merges canonical ancestors into one atomic cross-column batch.
- **Reverse-Diff Historical State (`src/flat/history.zig`):** Controlled by `--history-retention <blocks|all>` (default `10064` blocks, ~33 hours; `0` disables; `all` retains full archive pre-images). Every canonical block records compact hashed pre-images in the `history` column so historical `eth_call`, `eth_getBalance`, `eth_getStorageAt`, `eth_estimateGas`, `eth_createAccessList`, and `debug_trace*` reconstruct past state in `O(log N)` directly from disk without replaying from genesis (`884.6 ns` at 64 blocks back).
- **Restart after an unclean stop (`src/node/runtime_full_rewind.zig`):** Forkchoice pointers and state reach `wal.log` in separate batches. Startup re-executes up to 128 finalized blocks above `meta.persisted` from the stored bodies and refuses a longer gap with `FinalizedGapTooLarge`. When one `engine_forkchoiceUpdatedV*` finalizes more blocks than that, for example after a long peer backfill, the node writes the new head, then the state of the finalized block, then the finalized pointer, so a crash or a full disk between two batches still leaves a datadir that opens. A datadir that an earlier build already left with a longer gap is still refused, and startup does not modify it: keep it for diagnosis and sync into a new directory.
- **Parallel Merkleization & Prewarming (`src/pathtrie/parallel.zig`, `src/prewarm/`):** Dirty contract storage tries hash concurrently through `platform.Executor.runBatch`, while `Prewarmer` prefetches transaction accounts and slots into the thread-safe sharded block cache via `platform.Executor.spawnAdvisory` (a deterministic no-op on `InlineExecutor` / WASM).

## Pure-Zig Multi-Column LSM (`src/lsm/`)

`NativeFlatKv` implements `platform.KvBackend` directly in Zig with zero C++/RocksDB dependencies:

- **SSTable v2 format:** 10-bit/key Bloom filters (`< 1%` false-positive rate, `22.8 ns` probe), restart-point binary-search data/index blocks (`336.2 ns` hit), and chunked `deleteRange`.
- **16-shard thread-safe LRU block cache:** Memory-capped via `--cache-mb` (default `2048 MiB`, recommended `8192 MiB` for Mainnet) and observable live via `/debug/storage` and Prometheus `zevm_lsm_block_cache_*`.
- **Lock-free reader snapshots (`pin()`):** Readers pin immutable memtable + `Version` pointers under a brief shared lock and never block on compaction or disk flushes; `state_lock` is taken exclusively only for pointer swaps.
- **Lock-free background compaction (`src/lsm/compaction.zig`):** A dedicated compactor thread picks the most overfull level (`L0` 4 MiB / 4 tables → `L1` 16 MiB → `L2` 64 MiB → `L3` 256 MiB → `L4` 1 GiB+ with 64 MiB tables), writes merged sorted SSTables without holding store locks, atomically installs the new `Version` + `MANIFEST`, and cancels immediately on `SIGTERM` (`compactor_stop_atomic`).
- **16-way zero-compaction L4 `BulkShardWriter`:** During `snap/1` `trie_build`, `resetColumnForBulk` + 16 parallel `BulkShardWriter` workers stream non-overlapping sorted 64 MiB SSTables directly into `L4` for `.trie_accounts` and `.trie_storage`, completely eliminating WAL writes and `L0`→`L3` write amplification.
- **Automatic POSIX `RLIMIT_NOFILE`:** On startup (`src/main.zig`), ZEVM automatically raises its soft file-descriptor limit up to `262,144` (clamped to the OS hard limit, with a `10,240` fallback) so hundreds of Mainnet SSTables and 80+ P2P sockets never hit `EMFILE`.

## Measured Subsystem & Full-Node Performance

Zig `ReleaseFast` microbenchmarks (`bench/{flat-db,pathtrie,lsm,fullnode}`, x86_64 Linux, 25 samples each):

| Subsystem | Benchmark | p50 | Throughput |
| --- | --- | ---: | ---: |
| `FlatDB` | `read_cache_account_hit` / `codec_account_roundtrip` | **33.3 ns** / **37.7 ns** | 30.0M / 26.6M ops/s |
| `FlatDB` | `layer_read_depth_8` / `history_account_at_64blk` | **458.6 ns** / **884.6 ns** | 2.18M / 1.13M ops/s |
| `PathTrie` | `eip1186_prove_and_verify_1k` / `parallel_16_storage_tries_x16` | **5.50 µs** / **275.1 µs** | 181.9k / 3.63k ops/s |
| `NativeFlatKv` | `bloom_probe_hit_and_miss` / `kv_get_sstable_hit` | **22.8 ns** / **336.2 ns** | 43.9M / 2.97M ops/s |
| `NativeFlatKv` | `kv_write_batch_64_ops` | **43.7 µs** | 22.9k batches/s (111.7 MiB/s) |
| `FullNode` | `cold_reopen_o1` / `commit_block_64_dirty_accts` | **694.9 ns** / **1.31 ms** | 1.44M opens/s / 763 blk/s |

On the 12-workload 20k-prestate + Warm-OS Restart on-disk Engine API suite (`bench/cross-client/results/2026-12-07-v0.2.0/disk-cold-r3.json`, `--network host`, 3-round medians), `--storage-engine flat_lsm` reaches **566.6 MGas/s geomean** (**1.27×** Nethermind v2.3.0, **1.10×** Geth v1.17.12; Reth leads at 903.7 with parallel prewarming + precompile cache), stops gracefully in **103.9 ms**, reopens to RPC readiness in **212.2 ms** with **0 blocks lost** (**29.6× faster** than Nethermind's 6.27 s, `pageCacheDropped: false`), and executes post-restart `cold_accounts_1000tx` at **639.1 MGas/s** (`1.78×` Nethermind, `1.31×` Geth).

## Light-Mode Isolation Guarantee

Every full-node subsystem is comptime-excluded when `light_only_wasm` is set, and `tools/wasm_light_guard.mjs` enforces exact byte/SHA-256 identity of `zevm-light.wasm`.

## Related Pages

- [Full Node Architecture](./full-node)
- [Run A Full Node](../quickstart/run-full-node)
- [P2P Sync](./p2p-sync)
- [Full-Node Configuration](../reference/configuration/full-node)
- [Benchmarks](../reference/benchmarks)
- [Database Library Reference](../reference/library/database)
