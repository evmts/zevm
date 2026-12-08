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

- **`LayerTree` (`src/flat/layer_tree.zig`):** Unfinalized blocks sit in a parent-linked in-memory tree of per-block diffs (`BlockLayer`) above `meta.persisted`. Side branches and unfinalized reorgs cost `O(diff)` with zero disk rewrites; `engine_newPayloadV*` builds the `BlockLayer` once during state-root verification and hands it straight to `commitPreparedLayer` without double merkleization; `flushTo()` merges canonical ancestors into one atomic cross-column batch.
- **Reverse-Diff Historical State (`src/flat/history.zig`):** Controlled by `--history-retention <blocks|all>` (default `10064` blocks, ~33 hours; `0` disables; `all` retains full archive pre-images). Every canonical block records compact hashed pre-images in the `history` column so historical `eth_call`, `eth_getBalance`, `eth_getStorageAt`, `eth_estimateGas`, `eth_createAccessList`, and `debug_trace*` reconstruct past state in `O(log N)` directly from disk without replaying from genesis (`884.6 ns` at 64 blocks back).
- **Parallel Merkleization & Prewarming (`src/pathtrie/parallel.zig`, `src/prewarm/`):** Dirty contract storage tries hash concurrently through `platform.Executor.runBatch`, while `Prewarmer` prefetches transaction accounts and slots into the thread-safe sharded block cache via `platform.Executor.spawnAdvisory` (a deterministic no-op on `InlineExecutor` / WASM).

## Finalized-Layer Persistence

`engine_forkchoiceUpdated` makes the finalized block's state durable. `--persistence` selects when that work runs. All three modes write the same bytes for the same batch boundaries and end at the same `meta.persisted` marker and history floor.

```text
mode      forkchoiceUpdated does                      state at finalized F after power loss
sync      stage + write + fsync the batch (default)   read from disk
fixed     fsync the log, hand 32 blocks to the writer replayed from logged blocks on reopen
adaptive  fsync the log, hand a stall-bounded batch   replayed from logged blocks on reopen
```

How the background modes stay safe (`src/flat/flush_job.zig`, `src/fullnode/persister.zig`, `src/node/persist_worker.zig`, `src/node/runtime_full_persist.zig`):

- **One writer, one atomic batch.** A flush is planned on the engine thread, which pins the layers. One background thread stages the reverse pre-images and writes a single `KvBackend` batch that carries state, history, `meta.history_floor` and `meta.persisted`. A crash leaves the store at the old marker or the new one.
- **Atomic publication.** Only the engine thread adopts a finished batch: history floor, read-cache invalidation and layer release happen in one step. Until then `FlatDb` keeps the old marker and every layer. A read at the batch target or above is correct before and after the batch lands, because the layers shadow every key the batch writes. A read below the target, a historical read under it, a rewind, a snap adoption or a shutdown first waits for the batch (bounded by one batch).
- **Acknowledgement.** Before `forkchoiceUpdated` returns, the background modes fsync the log, so every block and the head, safe and finalized pointers are durable. On reopen `recoverFinalizedState` replays the canonical blocks between the persisted marker and the finalized pointer before the node serves. The replay is bounded by `max_lag_blocks` (96).
- **Backpressure.** Lag is finalized blocks that are not durable yet. At 96 blocks or 512 MiB of unpersisted layers the forkchoice call blocks on the writer, then flushes synchronously if the bound still holds. The 128-layer window flush of `FullNode` stays as the last backstop.
- **Failure handling.** A failed batch changes nothing and is retried on the next call. After three failures in a row the flush runs synchronously and reports its error.

`adaptive` (`src/flat/persist_policy.zig`) decides with integer arithmetic on values it already has:

| Input | Effect |
| --- | --- |
| Repeated vs unique committed keys (two-generation bitmap sketch) | High overlap raises the wanted batch size toward 64 blocks; disjoint writes flush at once when the disk is idle |
| Writer time per block and publish time per block (moving averages) | Caps each batch so the writer lock is held for about 25 ms |
| Forkchoice interval | The cap grows to one eighth of the interval, up to 1 s: an idle node writes larger, better coalesced batches |
| Foreground KV reads per millisecond | Under read pressure the wanted batch grows by half |
| Batch age (4 s) and unpersisted RAM (128 MiB soft cap) | Force a flush, so a batch cannot starve |

Metrics: `zevm_persist_mode`, `zevm_persist_batches_total`, `zevm_persist_blocks_flushed_total`, `zevm_persist_sync_flushes_total`, `zevm_persist_failures_total`, `zevm_persist_backpressure_waits_total`, `zevm_persist_settle_waits_total`, `zevm_persist_pending_bytes`, `zevm_persist_in_flight`, `zevm_persist_overlap_permille`, `zevm_persist_controller_ns_total`, `zevm_persist_writer_bytes_per_ms`.

### Measured: sync vs fixed vs adaptive

`tools/persistence_bench.zig` (`zig build bench-persistence -Doptimize=ReleaseFast`) drives the real `FullNodeHost` (LSM with fsync, `FlatDb`, `PathTrie`, chain store, writer thread) with seeded blocks on private copies of one prestate (400,000 accounts, 600,000 slots), and stops the clock only after every mode has drained to the same durable block. Every run ended at the same durable block and state root. Numbers are medians of three rounds on a shared GCE `c3-highcpu-88` (persistent disk, 4 KiB fsync about 1 ms), 512 blocks of 300 synthetic transactions with a mainnet-like mix of hot and new keys. They are not mainnet payload replays.

Replay cadence (`finalized = head` on every call):

| Mode | Forkchoice p50 / p99 | Block import p99 | Wall time incl. drain | Bytes written | Peak RSS |
| --- | --- | --- | --- | --- | --- |
| `sync` | 22.6 / 41.2 ms | 256 ms | 27.4 s | 2,094 MiB | 882 MiB |
| `fixed`, 1-block batches | 3.6 / 7.3 ms | 245 ms | 19.7 s | 2,095 MiB | 909 MiB |
| `fixed`, 32-block batches | 2.4 / 57.0 ms | 629 ms | 18.9 s | 1,182 MiB | 1,007 MiB |
| `adaptive` | 3.7 / 8.3 ms | 267 ms | 20.6 s | 2,095 MiB | 790 MiB |

Epoch cadence (32 blocks finalize at once, two epochs behind the head):

| Mode | Forkchoice p99 | Block import p99 | Bytes written |
| --- | --- | --- | --- |
| `sync` | 430 ms | 326 ms | 1,018 MiB |
| `fixed`, 32-block batches | 32 ms | 600 ms | 1,020 MiB |
| `adaptive`, back-to-back blocks | 4.9 ms | 229 ms | 1,813 MiB |
| `adaptive`, 2 s between blocks (one round) | 12.7 ms | 57 ms | 467 MiB (`sync`: 461 MiB) |

What the numbers say:

- The LSM serializes writers, so a block or pointer write waits for the batch in flight, and publishing a batch costs about 4 us per touched key on the engine thread. A large fixed batch therefore writes 44% fewer bytes but makes forkchoice p99 worse than `sync` (57 ms vs 41 ms) and stalls block import (629 ms).
- `adaptive` sizes each batch so the writer lock is held for about 25 ms. Under back-to-back blocks it settles on one or two blocks per batch: forkchoice p99 drops 5x (replay) to 88x (epoch), wall time drops 25%, and bytes written match `sync` in replay but are 78% above the coalesced 32-block batch in the epoch case. With idle time between blocks it grows to 32-block batches and writes the coalesced volume.
- On a workload that rewrites the same keys every block, `adaptive` grows to 26-block batches and writes 57% fewer bytes than `sync` (244 vs 574 MiB) in 38% less time.
- Controller cost: 43 us per forkchoice call in replay (about 1% of the call), 0.8 us for `fixed`.
- One memtable flush per 64 MiB of writes runs under the LSM writer lock in every mode; a forkchoice call that arrives then waits about 250 ms. It does not move p99.
- Without the ack barrier (`ack_barrier = false`, not exposed on the CLI) `adaptive` forkchoice p99 is 2.2 ms, but blocks acknowledged since the last fsync would be lost on power failure.

`sync` stays the default. `adaptive` is the mode to use when background persistence is wanted; `fixed` exists as the comparison baseline.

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
