ZEVM speaks `eth/68` and `snap/1` over RLPx. Devp2p starts when you pass `--p2p-port`, `--bootnodes`, or `--max-peers`.

```bash
zevm --p2p-port 30303 --bootnodes enode://<node-id>@127.0.0.1:30304
```

## Block Download

One downloader coordinates every connected peer.

| Step | What happens |
| --- | --- |
| Target | The downloader follows the peer with the highest head. |
| Common ancestor | It bisects that peer for the highest block both chains share. |
| Headers | Disjoint header ranges go to idle peers. Ranges arrive in any order and are verified top-down against the target hash. |
| Bodies | Disjoint body batches go to idle peers. A body must match its header's transactions root, ommers hash, and withdrawals root. |
| Import | Blocks are executed and imported in ascending order. |

When the peer chain forks below the local head, ZEVM imports the fork as a side chain and switches to it once it is longer than the local chain. ZEVM does not adopt a fork of equal height.

A peer that times out or sends data that does not verify loses score. At the ban threshold ZEVM disconnects it, refuses its node key for 60 seconds, and reassigns its work. A peer whose advertised chain fails execution is banned at once.

## Snap Serving

ZEVM answers `GetAccountRange`, `GetStorageRanges`, `GetByteCodes`, and `GetTrieNodes` from a hashed snapshot of its head state. Replies carry boundary Merkle proofs and stay under 512 KiB.

ZEVM serves the head state root and the last few head roots it was asked for. A request for any other root gets the empty reply that `snap/1` defines for unavailable state, and the client picks a newer pivot.

## Snap State Sync

The snap client downloads the state of a pivot block and proves every reply:

- account ranges against the pivot state root
- storage ranges against each account's storage root
- bytecode against its code hash

When the serving peer moves to a new head, the client re-pivots and keeps what it has. `GetTrieNodes` healing then walks the new trie, skips every subtree whose hash already matches, and repairs the rest. Progress is saved to disk, so a restarted sync resumes.

The result is hashed flat state whose root equals the pivot header state root. ZEVM's executing state is keyed by address, and `snap/1` carries only hashed keys, so ZEVM does not yet run on a snap-synced state. The client is a library surface; there is no CLI snap sync mode.

## Engine Ancestor Backfill

When `engine_newPayload` or `engine_forkchoiceUpdated` references a block whose ancestors ZEVM lacks, ZEVM fetches them from connected peers, verifies hash linkage and body roots, imports them, and then validates the payload. Without a peer that has the blocks, the payload status stays `SYNCING`.

## What Is Validated

These flows are tested between ZEVM nodes over loopback TCP. Interoperability with other execution clients over devp2p has not been validated.
