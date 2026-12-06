ZEVM's full-node storage engine is modeled on **Nethermind FlatDB** and **HalfPath**, built in pure Zig over injectable platform seams so core state, trie, and chain logic stay OS-free and can compile for both native servers and browser/WASM hosts while adding **0 bytes** to the light-client binary (`zevm-light.wasm`).

## Clean Layering

```text
Guillotine (64-bit native default EVM)
   -> HostAdapter -> Voltaire StateManager (per-block journal + read cache + tombstones)
                         | miss: Voltaire StateBackend vtable
                  FlatDb (LayerTree -> Bounded ReadCache -> KvBackend)
                         |
     +-------------------+-------------------+
     |                   |                   |
Flat State           PathTrie          DiskChainStore
(accounts, storage,  (trie_accounts,   (headers, bodies, receipts,
 code, history)       trie_storage)     tx_index, log_blooms)
     |                   |                   |
     +-------------------+-------------------+
                         |
                 platform.KvBackend
         MemKv (pure/WASM) | NativeFlatKv (src/lsm/ on-disk)
```

- **Voltaire** owns reusable Ethereum primitives (`StateBackend` vtable, `JournaledState` overlay/tombstones/read-cache, `Dao` fork constants). Its `-Dstate-backend=false` build option removes all backend fields from `zevm-light.wasm` at compile time.
- **Guillotine** is the default high-performance 64-bit native EVM backend; `guillotine-mini` stays default for 32-bit/WASM and opcode-level inspector tracing.
- **ZEVM** composes Voltaire + Guillotine with pure OS-free `src/flat/`, `src/pathtrie/`, `src/chainstore/`, `src/prewarm/`, `src/era/`, and `src/snapsync/` subsystems enforced by `zig build arch-purity-check`.

## Column-Family Key Layout

Inspired by Nethermind FlatDB's isolated RocksDB column families, `platform.KvBackend` separates 12 logical columns (`src/platform/kv.zig`) so cold storage lookups, trie updates, and history prunes never thrash each other's caches:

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
| `meta` | ASCII keys | Schema version, persisted marker, head/safe/finalized, snap cursor |

### Why Hashed Flat Keys

1. **Direct flat reads:** EVM `SLOAD` and account lookups go straight to `accounts`/`storage` without walking the Merkle Patricia Trie.
2. **Zero-preimage-gap `snap/1` adoption:** `snap/1` delivers hashed account and storage ranges. `FlatSnapSink` (`src/snapsync/`) streams verified ranges directly into `accounts`, `storage`, and `code`, builds `PathTrie` nodes, verifies the pivot root, and atomically advances `meta.persisted` without needing raw address preimages.
3. **In-place trie updates:** `PathTrie` (`src/pathtrie/`) addresses every node by its nibble path (`packed_nibbles || len`), overwriting nodes in place on disk so there is no orphan trie garbage and no pruning pass.

## Layered Snapshots, Prewarming & Pure-Zig LSM

- **LayerTree (`src/flat/layer_tree.zig`):** Unfinalized blocks sit in a parent-linked in-memory tree of per-block diffs (`BlockLayer`) above `meta.persisted`. Side branches and unfinalized reorgs cost `O(diff)` with zero disk rewrites, `engine_newPayloadV*` builds the `BlockLayer` once during state-root verification and hands it straight to `commitPreparedLayer` without double merkleization, and `flushTo()` merges canonical ancestors into one atomic cross-column batch.
- **Parallel Merkleization & Prewarming (`src/pathtrie/parallel.zig`, `src/prewarm/`):** Dirty contract storage tries hash concurrently through `platform.Executor.runBatch`, while `Prewarmer` prefetches transaction accounts and slots into the thread-safe sharded block cache via `platform.Executor.spawnAdvisory` (a deterministic no-op on `InlineExecutor` / WASM).
- **Pure-Zig Multi-Column LSM (`src/lsm/`):** Native file-backed `NativeFlatKv` implements `platform.KvBackend` with 10-bit/key Bloom filters (`< 1%` false-positive rate), restart-point binary-search SSTable v2 blocks (eliminating linear index scans), a 16-shard thread-safe LRU block cache, lock-free `pin()` reader snapshots, chunked `deleteRange`, a shared atomic cross-column WAL, and leveled compaction.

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

On the 20,000-account / 20,000-holder cross-client cold-restart benchmark (`bench/cross-client/results/2026-12-06-fullnode/report.md`), `--storage-engine flat_lsm` stops gracefully in **57.8 ms**, reopens to RPC readiness in **163 ms** with **0 blocks lost** (67× faster than Nethermind's 10.97 s), and executes `cold_accounts_1000tx` at **215 MGas/s** (2.19× Nethermind) and `cold_erc20_500tx` at **164 MGas/s** (1.34× Nethermind, 2.39× Reth).

## Light-Mode Isolation Guarantee

Every full-node subsystem is comptime-excluded when `light_only_wasm` is set, and `tools/wasm_light_guard.mjs` enforces exact byte/SHA-256 identity of `zevm-light.wasm`.

## Related Pages

- [Run A Full Node](../quickstart/run-full-node)
- [P2P Sync](./p2p-sync)
- [Database Library Reference](../reference/library/database)
- [Trusted-Mode Configuration](../reference/configuration/trusted-mode)
