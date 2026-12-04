---
title: P2P Sync (eth/69, eth/68, snap/1, Engine Backfill)
tags: [p2p, devp2p, sync, snap, eth69, engine-api]
---

# P2P Sync (eth/69, eth/68, snap/1, Engine Backfill)

See [[Overview]], [[Architecture]] and [[JSON-RPC-and-Engine-API]].

ZEVM negotiates `eth/69` (EIP-7642, with fallback to `eth/68`) and `snap/1` over RLPx, tracking dynamic `snap_offset`, exchanging `Status69` / `BlockRangeUpdate` (`0x11`), and serving bloom-less `eth/69` receipts (`serveReceipts69`). Peers keep no sync state; one downloader coordinates all of them. `snap/1` is enabled with `--snap` (`mode.trusted.p2p.snap`) or `--sync-mode snap`.

## Block Download

1. **Scheduler (`src/p2p/sync_scheduler.zig`, `src/p2p/sync_responses.zig`, `src/p2p/sync_session.zig`, `src/p2p/sync_types.zig`):** a pure state machine. It follows a peer whose chain contains the local head, assigns disjoint header chunks and body batches to idle peers, verifies headers top-down against the anchor hash, and hands blocks out for import in ascending order. Every session ends with an outcome; one that no connected peer can serve ends as `unavailable`.
2. **Fork choice (`src/p2p/sync_ancestor.zig`):** the local canonical tip is the authority. A peer on another branch is left alone, and once the Engine API issues a forkchoice the downloader stops moving the head. `--fork-policy longest-chain` (`mode.trusted.p2p.forkPolicy`, parsed in `src/cli.zig` and `src/config.zig`) is an opt-in for networks without a consensus client.
3. **Peer handling (`src/p2p/sync_peers.zig`):** unverifiable data lowers a score and bans at the threshold; unanswered requests end in a disconnect without a ban; a peer on another branch is only left out of the current session.
4. **Coordinator (`src/p2p/downloader.zig`, `src/p2p/chain.zig`):** one thread drains peer replies, sends scheduled requests, and imports through the Engine import path.

## snap/1

1. **Codecs (`src/p2p/snap_messages.zig`, `src/p2p/snap_account.zig`):** the eight messages and slim account encoding.
2. **Trie (`src/p2p/snap_trie.zig`, `src/p2p/snap_trie_verify.zig`):** a sorted-leaf Merkle Patricia Trie with proof generation and range-proof verification.
3. **Serving (`src/p2p/snap_serve.zig`, `src/p2p/snap_flat_serve.zig`, `src/p2p/snap_reply.zig`, `src/p2p/snap_state.zig`):** on `.flat_lsm` full nodes (`rt.full != null`), `snap/1` replies stream directly from `FlatDb` and `PathTrie` without materializing an in-memory snapshot (`snapshots_built == 0`); legacy in-memory nodes fall back to hashed head snapshots.
4. **Client & Zero-Preimage-Gap Adoption (`src/p2p/snap_sync.zig`, `src/p2p/snap_heal.zig`, `src/p2p/snap_progress.zig`, `src/snapsync/flat_sink.zig`):** pivot selection, proven range download, `GetTrieNodes` healing after a pivot move, resumable cursor persistence, and direct adoption into `FlatDb` (`FlatSnapSink.verifyAndAdoptPivot` + `runtime_full.adoptSnapPivot`) so execution of block `pivot + 1` starts immediately with zero preimage gap.

## Pre-Merge Full Sync (`era1`)

Pre-Merge Ethereum history has expired on post-EIP-4444 peers. `--era1-dir <path>` streams Snappy-framed `.era1` archives through `src/era/` and `src/fullnode/era1_import.zig`, validating PoW difficulty, ommers, and EIP-779 Mainnet DAO transition before committing O(diff) to `FlatDb`.

## Engine Ancestor Backfill

`src/p2p/backfill.zig` installs `EngineAncestorSource` on the runtime (`src/node/runtime.zig`). When the Engine API references unknown ancestors, the import path fetches them from peers in reverse batches, verifies linkage and body roots, and imports them before the payload.

## Validation Boundary

Loopback tests (`src/p2p/sync_loopback_test.zig`, `src/p2p/snap_loopback_test.zig`, `src/p2p/peer_eth69_test.zig`, `src/p2p/snap_flat_serve_test.zig`) verify `eth/69`, `eth/68` fallback, `BlockRangeUpdate`, `serveReceipts69`, and zero-RAM `FlatDb` `snap/1` serving over real TCP and on-disk `NativeFlatKv`.
