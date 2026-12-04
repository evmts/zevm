---
title: P2P Sync (eth/68, snap/1, Engine Backfill)
tags: [p2p, devp2p, sync, snap, engine-api]
---

# P2P Sync (eth/68, snap/1, Engine Backfill)

See [[Overview]], [[Architecture]] and [[JSON-RPC-and-Engine-API]].

ZEVM speaks `eth/68` and `snap/1` over RLPx. Peers keep no sync state; one downloader coordinates all of them. `snap/1` is off unless `--snap` (`mode.trusted.p2p.snap`) is set; `src/main.zig` forwards both flags to `Service.start`.

## Block Download

1. **Scheduler (`src/p2p/sync_scheduler.zig`, `src/p2p/sync_responses.zig`, `src/p2p/sync_session.zig`, `src/p2p/sync_types.zig`):** a pure state machine. It follows a peer whose chain contains the local head, assigns disjoint header chunks and body batches to idle peers, verifies headers top-down against the anchor hash, and hands blocks out for import in ascending order. Every session ends with an outcome; one that no connected peer can serve ends as `unavailable`.
2. **Fork choice (`src/p2p/sync_ancestor.zig`):** the local canonical tip is the authority. A peer on another branch is left alone, and once the Engine API issues a forkchoice the downloader stops moving the head. `--fork-policy longest-chain` (`mode.trusted.p2p.forkPolicy`, parsed in `src/cli.zig` and `src/config.zig`) is an opt-in for networks without a consensus client.
3. **Peer handling (`src/p2p/sync_peers.zig`):** unverifiable data lowers a score and bans at the threshold; unanswered requests end in a disconnect without a ban; a peer on another branch is only left out of the current session.
4. **Coordinator (`src/p2p/downloader.zig`, `src/p2p/chain.zig`):** one thread drains peer replies, sends scheduled requests, and imports through the Engine import path.

## snap/1

1. **Codecs (`src/p2p/snap_messages.zig`, `src/p2p/snap_account.zig`):** the eight messages and slim account encoding.
2. **Trie (`src/p2p/snap_trie.zig`, `src/p2p/snap_trie_verify.zig`):** a sorted-leaf Merkle Patricia Trie with proof generation and range-proof verification.
3. **Serving (`src/p2p/snap_serve.zig`, `src/p2p/snap_reply.zig`, `src/p2p/snap_state.zig`):** replies come from a hashed snapshot of the head state and are refused when the snapshot root differs from the head header state root.
4. **Client (`src/p2p/snap_sync.zig`, `src/p2p/snap_heal.zig`, `src/p2p/snap_progress.zig`):** pivot selection, proven range download, `GetTrieNodes` healing after a pivot move, and resumable progress.

The client produces hashed flat state. The executing state manager is keyed by address and slot preimages, so a snap-synced state is not yet adopted as the node head.

## Engine Ancestor Backfill

`src/p2p/backfill.zig` installs `EngineAncestorSource` on the runtime (`src/node/runtime.zig`). When the Engine API references unknown ancestors, the import path fetches them from peers in reverse batches, verifies linkage and body roots, and imports them before the payload.

## Validation Boundary

Loopback tests (`src/p2p/sync_loopback_test.zig`, `src/p2p/snap_loopback_test.zig`) run two or three in-process ZEVM nodes over real TCP. Interoperability with other clients over devp2p is not validated.
