ZEVM is a complete, embeddable Ethereum execution client written in Zig (`0.15.2`). Alongside its **Trustless Light Client** (`--mode light`) and **Local Dev / Fork / Embedded** profiles, ZEVM runs as a full disk-backed Ethereum execution node for **Mainnet**, **Sepolia**, **Hoodi**, and custom genesis networks.

![ZEVM Architecture: Full Node, Trustless Light Client, and Local Dev / Fork / Embedded](/docs/diagrams/architecture-3-modes.svg)

Under the hood, CLI `--mode` selects between `trusted` (Full Node and Local Dev/Fork execution) and `light` (read-only consensus-anchored proof verification). Passing `--network mainnet|sepolia|hoodi`, `--storage-engine flat_lsm`, `--engine-port`, and `--p2p-port` activates the full-node stack and automatically disables dev-only RPC mutators.

## Core Subsystems

| Subsystem | Source | Role in Full Node |
| --- | --- | --- |
| **Execution Engine** | `src/evm_backend.zig` + `.deps/guillotine` | Default 64-bit native **Guillotine** EVM backend (100% Cancun + Prague `GeneralStateTests`); `guillotine-mini` handles opcode-level tracing (`debug_trace*`) and 32-bit/WASM targets |
| **Flat State & Reorg Tree** | `src/flat/` | Nethermind-inspired `FlatDB` with hashed `keccak256` keys, in-memory `LayerTree` (`O(diff)` unfinalized reorgs), bounded `ReadCache` (33 ns hits), and reverse-diff history (`--history-retention`) |
| **On-Disk State Trie** | `src/pathtrie/` | HalfPath `PathTrie` addressing nodes in place (`packed_nibbles \|\| len`) with zero orphan trie garbage and parallel per-contract storage merkleization |
| **Pure-Zig 12-Column LSM** | `src/lsm/` | `NativeFlatKv` with shared atomic cross-column `wal.log`, 10-bit/key Bloom filters, restart-point SSTable v2 blocks, 16-shard LRU block cache, lock-free `pin()` readers, lock-free background compaction, and 16-way zero-compaction L4 `BulkShardWriter` |
| **Snap & P2P Sync** | `src/p2p/`, `src/snapsync/`, `src/era/` | `discv4` + RLPx v4 (Snappy) speaking `eth/69` (EIP-7642) with `eth/68` fallback and `snap/1`: 16-shard streaming state download, single-pass merge-join `StackTrie`, barrier-free 32-worker bottom-up `DiskHealer`, Engine ancestor backfill, and pre-Merge `.era1` import |
| **Engine API & CL Pairing** | `src/rpc/` | HS256 JWT-authenticated Engine API (`engine_newPayloadV1`–`V5`, `engine_forkchoiceUpdatedV1`–`V4`, `engine_getPayloadV1`–`V6`, payload bodies V1–V2, blobs V1–V3) compatible with Lighthouse, Prysm, Lodestar, Nimbus, and Teku |
| **Observability & Shadow QA** | `src/metrics.zig`, `src/otel.zig`, `src/rpc/shadow_diff.zig`, `src/mcp.zig` | Dedicated loopback observability server (`/metrics`, `/healthz`, `/readyz`, `/debug/telemetry`, `/debug/trace`, `/debug/otel`, `/debug/storage`, `/debug/shadow`), periodic OTLP/HTTP push, live Geth fail-fast shadow-diff mode, and built-in `zevm mcp` stdio server |

## Storage Engine (`flat_lsm`)

When `--network` or `--era1-dir` is set (or `--storage-engine flat_lsm` is passed explicitly), ZEVM uses `flat_lsm` instead of hydrating world state into RAM:

![ZEVM Nethermind-Inspired flat_lsm Storage Engine](/docs/diagrams/flat-lsm-storage.svg)

Key full-node guarantees:

- **Zero startup RAM world-state hydration:** Warm-OS restarts reopen in `O(1)` (`212.2 ms` ready on the 20,000-account / 20,000-ERC-20-holder benchmark — **29.6× faster than Nethermind v2.3.0** with **0 blocks lost**, `pageCacheDropped: false`). Total memory stays bounded by `--cache-mb` plus unfinalized `LayerTree` diffs (keeping a 64-block unfinalized RAM tail plus cryptographically-verified persisted rewind) regardless of total on-disk database size.
- **Lock-free background compaction:** `NativeFlatKv` runs leveled `L0 → L4` compaction on a dedicated background thread off the write path, swaps versions atomically via `MANIFEST`, and cancels cleanly on `SIGTERM`.
- **16-way zero-compaction L4 `BulkShardWriter`:** During `snap/1` `trie_build`, 16 nibble shards (`0x0..0xf`) stream sorted 64 MiB SSTables straight into level 4 (`L4`), bypassing the WAL and `L0`–`L3` write amplification entirely.
- **Automatic `RLIMIT_NOFILE` headroom:** On POSIX hosts, ZEVM raises its soft file-descriptor limit up to `262,144` (clamped to the OS hard limit, with a `10,240` fallback) on startup so Mainnet LSM SSTables and P2P sockets do not hit `EMFILE`.
- **Reverse-diff historical reads:** `--history-retention <blocks|all>` (default `10064`, ~33 hours; `all` for archive; `0` to disable) stores compact pre-images in the `history` column for `O(log N)` past-block `eth_call`, `eth_getBalance`, `eth_getStorageAt`, and `debug_trace*`.

## Sync Lifecycle & Live Block Execution

A full node syncs to the chain tip via `--sync-mode snap` (default with `--network`) or `--sync-mode full` (executing from genesis with `--era1-dir` for pre-Merge blocks `0..15,537,393`):

![ZEVM snap/1 Streaming Sync and 32-Worker DiskHealer Pipeline](/docs/diagrams/snap-sync-pipeline.gif)

Once synced (`snapPhase = "synced"` and `/readyz` flips from `503` to `200 OK`), the Consensus Layer client drives canonical head progression over the JWT-authenticated Engine API (`:8551`):

![ZEVM Block Execution, Telemetry, and Live Geth Shadow-Diff Pipeline](/docs/diagrams/block-execution-observability.gif)

## Zero-Byte Light-Client Isolation

Every full-node subsystem (`src/flat/`, `src/pathtrie/`, `src/lsm/`, `src/chainstore/`, `src/snapsync/`, `src/era/`, `src/prewarm/`, `src/p2p/`, `src/metrics.zig`, `src/rpc/shadow_diff.zig`, `src/mcp.zig`) is strictly gated at compile time out of `zevm-light.wasm` (`-Dlight-only-wasm`), enforced by `tools/wasm_light_guard.mjs` and `zig build arch-purity-check`.

## Where To Go Next

- Quickstart: [Run A Full Node](../quickstart/run-full-node)
- Quickstart: [Observability, Tracing & Shadow Diff](../quickstart/observability-and-shadow-diff)
- Quickstart: [Native MCP Server & Agent Skill](../quickstart/mcp-and-agent-skill)
- Deep Dive: [Storage And Sync Architecture](./storage-and-sync)
- Deep Dive: [P2P Sync](./p2p-sync)
- Reference: [Full-Node Configuration](../reference/configuration/full-node)
- Benchmarks: [Cross-Client Benchmarks vs Nethermind, Reth & Geth](../reference/benchmarks)
