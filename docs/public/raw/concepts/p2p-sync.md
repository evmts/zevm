ZEVM speaks `eth/69` (EIP-7642 `Status69`, `BlockRangeUpdate`, bloom-less receipts) with automatic `eth/68` fallback over RLPx. Devp2p starts when you pass `--p2p-port`, `--bootnodes`, `--max-peers`, `--snap`, or `--fork-policy`. `snap/1` is advertised and served with `--snap` (and enabled automatically by `--network` snap sync).

```bash
zevm --p2p-port 30303 --bootnodes enode://<node-id>@127.0.0.1:30304
```

| Flag | Config key | Default | Effect |
| --- | --- | --- | --- |
| `--snap` | `mode.trusted.p2p.snap` (boolean) | `false` | Advertise `snap/1` and serve state ranges. |
| `--fork-policy <extend-only\|longest-chain>` | `mode.trusted.p2p.forkPolicy` (string) | `extend-only` | Whether peers may reorg the local tip. |

Both are trusted-mode flags; light mode rejects them. A CLI flag overrides the config file.

```json
{ "mode": { "trusted": { "p2pPort": 30303, "p2p": { "snap": true, "forkPolicy": "extend-only" } } } }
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

### Who Chooses The Head

The local canonical tip is the authority. Peers extend it; they do not replace it.

| Situation | What ZEVM does |
| --- | --- |
| A peer's chain contains the local head and is longer | Downloads and imports the missing blocks. |
| A peer is on another branch, even a longer one | Keeps its head. The peer stays connected and is not penalized. |
| The Engine API has issued a forkchoice | Stops following peers. The consensus client owns the head; peers serve data and ancestor backfill. |

`--fork-policy longest-chain` lets a network without a consensus client adopt a longer fork. It never reorgs below the finalized block.

### How A Session Ends

| Outcome | Meaning |
| --- | --- |
| `completed` | Every block up to the target was imported. |
| `unavailable` | Data was still needed and no connected peer could serve it. |
| `diverged` | The target is on another branch. |
| `invalid_chain` | A block of the advertised chain failed validation. |
| `local_failure` | The node itself failed to import (memory, storage). |

The download loop runs until shutdown. After any outcome it waits for the next usable peer head.

### How Peers Are Treated

| Peer behavior | Result |
| --- | --- |
| Sends data that fails verification | Loses score; banned for 60 seconds at the threshold. |
| Does not answer three requests in a row | Disconnected, not banned. It can reconnect at once. |
| Lacks the requested blocks or answers from another branch | Left out of the current session only. |

A local import failure is never charged to a peer.

## Snap Serving

ZEVM answers `GetAccountRange`, `GetStorageRanges`, `GetByteCodes`, and `GetTrieNodes` from a hashed snapshot of its head state. Replies carry boundary Merkle proofs and stay under 512 KiB.

ZEVM serves the head state root and the last few head roots it was asked for. A request for any other root gets the empty reply that `snap/1` defines for unavailable state, and the client picks a newer pivot.

## Snap State Sync

The snap client downloads the state of a pivot block and proves every reply:

- account ranges against the pivot state root
- storage ranges against each account's storage root
- bytecode against its code hash

When the serving peer moves to a new head, the client re-pivots and keeps what it has. `GetTrieNodes` healing then walks the new trie, skips every subtree whose hash already matches, and repairs the rest. Progress is saved to disk, so a restarted sync resumes.

The result is hashed flat state whose root equals the pivot header state root. On `--storage-engine flat_lsm`, `FlatSnapSink` (`src/snapsync/`, `src/p2p/snap_flat_sync.zig`) streams verified hashed account, storage, and bytecode ranges straight into `FlatDB` and `PathTrie` and atomically adopts the pivot (`adoptSnapPivot`) with **zero preimage gap**, allowing immediate EVM execution of `pivot + 1` via `--sync-mode snap`.

## Engine Ancestor Backfill

When `engine_newPayload` or `engine_forkchoiceUpdated` references a block whose ancestors ZEVM lacks, ZEVM fetches them from connected peers, verifies hash linkage and body roots, imports them, and then validates the payload. Without a peer that has the blocks, the payload status stays `SYNCING`.

## What Is Validated

These flows are tested between ZEVM nodes over loopback TCP. Interoperability with other execution clients over devp2p has not been validated.
