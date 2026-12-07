ZEVM speaks **`eth/69`** (EIP-7642 `Status69`, `BlockRangeUpdate`, bloom-less receipts) with automatic **`eth/68`** fallback and **`snap/1`** over RLPx v4 (EIP-8, Snappy) and `discv4` UDP discovery. Devp2p starts whenever you pass `--p2p-port`, `--bootnodes`, `--max-peers`, `--snap`, or `--fork-policy`.

![ZEVM snap/1 Streaming Sync and 32-Worker DiskHealer Pipeline](/docs/diagrams/snap-sync-pipeline.gif)

```bash
./zig-out/bin/zevm \
  --network mainnet \
  --datadir /data/zevm/mainnet \
  --storage-engine flat_lsm \
  --sync-mode snap \
  --p2p-port 30303 \
  --max-peers 80 \
  --snap \
  --engine-host 127.0.0.1 --engine-port 8551 --authrpc.jwtsecret /data/zevm/jwt.hex \
  --metrics-host 127.0.0.1 --metrics-port 6060
```

| Flag | Config key | Default | Effect |
| --- | --- | --- | --- |
| `--p2p-port <u16>` | `mode.trusted.p2pPort` | off (`30303` when P2P active) | TCP RLPx + UDP `discv4` listening port |
| `--max-peers <u32>` | `mode.trusted.maxPeers` | `25` | Maximum concurrent devp2p peers (`80` recommended for Mainnet snap sync) |
| `--sync-mode <snap\|full>` | `mode.trusted.syncMode` | `snap` with `--network`, else `full` | Selects `snap/1` flat state sync or genesis-to-head full execution (`--era1-dir`) |
| `--snap` | `mode.trusted.p2p.snap` | `false` | Advertise `snap/1` and serve state ranges to peers (auto-active during `--sync-mode snap`) |
| `--bootnodes <enode,...>` | `mode.trusted.bootnodes` | preset bootnodes | Comma-separated `enode://` URLs; replaces `--network` defaults |
| `--fork-policy <extend-only\|longest-chain>` | `mode.trusted.p2p.forkPolicy` | `extend-only` | Whether peers may reorg the local tip when no Consensus Client is attached |

All P2P flags are trusted-mode only; light mode rejects them at startup.

## `snap/1` Streaming Sync Lifecycle & Phases

When `--sync-mode snap` is active on `--storage-engine flat_lsm`, ZEVM's disk-streaming syncer (`src/p2p/snap_stream_sync.zig`) progresses through explicit observable phases exposed on `/healthz`, `/readyz`, and Prometheus (`zevm_snap_phase`):

| Phase (`snapPhase`) | `/readyz` | What Happens |
| --- | --- | --- |
| `idle` | `200` (if not syncing) | Initial state before snap sync starts (or when `--sync-mode full` is used) |
| `waiting_peers` | `503` | Connects over `discv4`/RLPx until `snap/1`-capable peers provide a verifiable pivot header |
| `accounts` | `503` | 16 parallel nibble shards (`0x0..0xf`) stream `GetAccountRange` replies, verify boundary Merkle proofs against the pivot state root, persist slim RLP accounts directly into `.accounts`, and checkpoint shard cursors |
| `storage_and_code` | `503` | Streams contract storage slots (`GetStorageRanges`, repivot-tolerant) into `.storage` and missing contract bytecodes (`GetByteCodes`) into `.code` with bounded RAM |
| `trie_build` | `503` | Single-pass merge-join over `.accounts` and `.storage` (16 cursors instead of 30M+ per-contract iterators) runs 16-way parallel `StackTrie` (`src/p2p/snap_parallel_trie.zig`) and streams sorted 64 MiB SSTables straight into `L4` via `BulkShardWriter` — zero WAL writes, zero `L0`–`L3` compaction amplification, plus `snap:trie_built` resume marker |
| `healing` | `503` | Runs the barrier-free **32-worker streaming `DiskHealer`** (`src/p2p/snap_disk_heal.zig`) + 16-way parallel missing-bytecode healing until local `PathTrie` root matches the active pivot state root |
| `adopting` | `503` | Atomically adopts the verified pivot header + ancestor headers via `adoptSnapPivot`, advancing `meta.persisted` with zero preimage gap |
| `synced` | `200 OK` | State is complete and verifiable at the pivot; Consensus Layer Engine API or `eth/69` block downloader executes forward from `pivot + 1` |
| `error` | `503` | Unrecoverable sync failure surfaced in stderr logs and `/readyz` |

### Barrier-Free 32-Worker Streaming `DiskHealer`

When the network advances faster than initial account/storage download, `StreamSyncer` proactively re-pivots to a newer block and `DiskHealer` reconciles only the changed subtrees:

- **32 concurrent `GetTrieNodes` workers (2.5 s trie timeout):** Mixes account trie and multi-contract storage trie pathsets in batches up to 256 nodes (512 KiB max response), skipping every unchanged subtree in `O(1)` by hash comparison.
- **Strict bottom-up `InflightParent` commits:** Parent trie nodes remain held in memory (`InflightParent`) until **every** non-matching child subtree has completely healed and committed to `.trie_accounts` / `.trie_storage`. A repivot or process crash can never persist a parent hash that falsely masks unhealed descendants on a later healing pass.
- **Hash-matched partial replies & orphan cleanup:** Replies are verified by `keccak256` so partial peer skips never discard valid nodes; deleted subtrees have orphan descendants purged cleanly.
- **Crash-safe resumable healing:** Pending storage tries (`snap:hst:`) and missing bytecodes (`snap:hcd:`) persist atomically in `.meta` alongside `snap:trie_built`, so restarts resume cleanly without redoing completed phases.
- **16-way parallel missing bytecode healing:** Contract code hashes discovered during `trie_build` or `healing` are fetched concurrently across 16 workers with live progress telemetry.

## Snap Serving (`--snap`)

ZEVM answers `GetAccountRange`, `GetStorageRanges`, `GetByteCodes`, and `GetTrieNodes` directly from `FlatDB` (`src/p2p/snap_flat_serve.zig`). Replies include canonical boundary Merkle proofs and stay bounded under `512 KiB`. Requests for unretained state roots receive the standard empty `snap/1` reply so requesting peers advance to a newer pivot.

## Multi-Peer Block Download (`eth/69` & `eth/68`)

One downloader coordinates every connected peer for full sync and catch-up:

| Step | What Happens |
| --- | --- |
| Target | Follows the peer with the highest head (or the Consensus Layer once Engine API forkchoice arrives) |
| Common ancestor | Bisects the peer for the highest block both chains share |
| Headers | Dispatches disjoint header ranges to idle peers and verifies top-down hash linkage |
| Bodies | Dispatches disjoint body batches and verifies transactions root, ommers hash, and withdrawals root |
| Import | Executes and commits blocks in ascending order via Guillotine + `FlatDB` |

### Who Chooses The Head

| Situation | What ZEVM Does |
| --- | --- |
| A peer extends the local head | Downloads, executes, and imports the missing blocks |
| A peer advertises a competing branch (`extend-only` default) | Keeps local canonical head; peer stays connected without penalty |
| Engine API has issued a `forkchoiceUpdated` | Stops following peer heads; the Consensus Layer owns the head while peers serve ancestor backfill and tx gossip |
| `--fork-policy longest-chain` (no CL attached) | Adopts a longer valid peer chain, never reorging below the finalized block |

### Peer Scoring

- Invalid/unverifiable data lowers peer score and bans for 60 s at threshold.
- Three consecutive timeouts disconnect the peer (no ban; immediate reconnect allowed).
- Local storage/memory failures are never charged against peers.

## Engine API Ancestor Backfill

When `engine_newPayloadV*` or `engine_forkchoiceUpdatedV*` references a block whose ancestors ZEVM does not yet hold, ZEVM backfills the missing ancestor chain from connected devp2p peers, verifies linkage and body roots, executes and commits them, and then validates the target payload. While backfill is in progress (or if no peer serves the ancestors), Engine API returns `SYNCING`.

## Related Pages

- [Full Node Architecture](./full-node)
- [Run A Full Node](../quickstart/run-full-node)
- [Storage And Sync Architecture](./storage-and-sync)
- [Full-Node Configuration](../reference/configuration/full-node)
- [Observability, Tracing & Shadow Diff](../quickstart/observability-and-shadow-diff)
