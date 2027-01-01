Trusted mode (`--mode trusted`, the default) powers both **Ethereum Full Nodes** (`--network`, `--storage-engine flat_lsm`, Engine API, devp2p `snap/1`) and **Local Dev / Fork Nodes**. For a focused full-node production flag guide, see [Full-Node Configuration](./full-node).

> Normative sources: [`docs/specs/prd.md`](https://github.com/evmts/zevm/blob/main/docs/specs/prd.md) and [`docs/specs/json-rpc-contract.md`](https://github.com/evmts/zevm/blob/main/docs/specs/json-rpc-contract.md).
>
> This page covers `mode.trusted` fields across both local dev/fork and full-node setups, except `hardfork`, `gpuShadow`, `gpuExecute`, and `gpuMinCalls`.

## Runtime Defaults

| Field | Default |
| --- | --- |
| `chainId` | `31337` (`0x7a69`) |
| managed accounts | 10 deterministic dev accounts |
| `coinbaseIndex` | `0` |
| `initialBalance` | `10000000000000000000000` wei |
| `gasPrice` | `2000000000` |
| `baseFee` | `1000000000` |
| `blobBaseFee` | `1` |
| `maxPriorityFeePerGas` | `1000000000` |
| `blockGasLimit` | `30000000` |
| mining mode | `auto` |

## CLI And Config Field Map

| CLI flag | Config field | Type | Default |
| --- | --- | --- | --- |
| `--chain-id` | `mode.trusted.chainId` | `u64` | `31337` |
| `--coinbase-index` | `mode.trusted.coinbaseIndex` | integer `0..9` | `0` |
| `--initial-balance` | `mode.trusted.initialBalance` | decimal wei string | `10000000000000000000000` |
| `--gas-price` | `mode.trusted.gasPrice` | decimal wei string | `2000000000` |
| `--base-fee` | `mode.trusted.baseFee` | decimal wei string | `1000000000` |
| `--blob-base-fee` | `mode.trusted.blobBaseFee` | decimal wei string | `1` |
| `--max-priority-fee-per-gas` | `mode.trusted.maxPriorityFeePerGas` | decimal wei string | `1000000000` |
| `--block-gas-limit` | `mode.trusted.blockGasLimit` | `u64` | `30000000` |
| `--mining` | `mode.trusted.mining.type` | `auto`, `manual`, `interval` | `auto` |
| `--block-time` | `mode.trusted.mining.blockTime` | seconds (`u64`) | none |
| `--fork-url` | `mode.trusted.fork.url` | execution RPC URL | none |
| `--fork-block-number` | `mode.trusted.fork.blockNumber` | `u64` | none (when omitted with `--fork-url`, read upstream state at the `latest` tag) |
| `--fork-follow` | `mode.trusted.fork.follow` | presence flag / boolean | `false` |
| `--genesis` | `mode.trusted.genesis` | genesis JSON path | none |
| `--chain-rlp` | `mode.trusted.chainRlp` | concatenated RLP block stream path | none |
| `--network` | `mode.trusted.network` | `mainnet`, `sepolia`, `hoodi` | none (dev chain) |
| `--datadir` | `mode.trusted.datadir` | directory path | `~/.zevm/<network>` with `--network`, else none (in-memory dev chain) |
| `--storage-engine` | `mode.trusted.storageEngine` | `flat_lsm`, `legacy_disk` | `flat_lsm` with `--network`, `legacy_disk` for local `--datadir` |
| `--in-memory` | `mode.trusted.inMemory` | presence flag / boolean | `false` (opts out of default file datadir on `--network`) |
| `--sync-mode` | `mode.trusted.syncMode` | `snap`, `full` | `snap` with `--network`, else `full` |
| `--cache-mb` | `mode.trusted.cacheMb` | `u32` (MiB, min `16`) | `2048` |
| `--era1-dir` | `mode.trusted.era1Dir` | directory path | none (pre-Merge `era1` archives for genesis full sync) |
| `--history-retention` | none (CLI only) | `u64` or `all` | `10064` |
| `--p2p-port` | `mode.trusted.p2pPort` | `u16`, TCP and UDP | `30303` when P2P is enabled |
| `--bootnodes` | `mode.trusted.bootnodes` | comma-separated `enode://` URLs | none |
| `--max-peers` | `mode.trusted.maxPeers` | `u32`, non-zero | `25` when P2P is enabled |
| `--snap` | `mode.trusted.p2p.snap` | presence flag / boolean | `false` (advertise and serve `snap/1` state ranges) |
| `--fork-policy` | `mode.trusted.p2p.forkPolicy` | `extend-only`, `longest-chain` | `extend-only` |
| `--execution-apis` | none (CLI only) | presence flag; needs a loopback `--host` | off |
| `--execution-fixture-rpc-dir` | `mode.trusted.executionFixtureRpcDir` | directory of recorded `.io` fixtures | none |
| none | `mode.trusted.engineSyncFallbackRpc` | execution RPC URL | none |

Fork block-number representation bridge: startup CLI/config values are decimal `u64`, while JSON-RPC `zevm_reset` uses `QuantityHex` for `forkConfig.blockNumber` (example: `22000000` -> `"0x14fb180"`).

## Mining Shapes

`mode.trusted.mining` accepts:

```json
{ "type": "auto" }
```

```json
{ "type": "manual" }
```

```json
{ "type": "interval", "blockTime": 12 }
```

## Fork Shapes

`mode.trusted.fork` accepts:

```json
null
```

```json
{ "url": "https://rpc.example" }
```

```json
{ "url": "https://rpc.example", "blockNumber": 22000000 }
```

```json
{ "url": "https://rpc.example", "follow": true }
```

When `fork.url` is set and `fork.blockNumber` is omitted, ZEVM reads upstream state at the `latest` tag. `follow` (CLI `--fork-follow`) starts a poller that moves the fork base to each new upstream head and replays local transactions on top; replayed results are reused when their access sets do not overlap the upstream changes.

## Genesis Allocation

`mode.trusted.genesis` accepts a path to a genesis JSON file:

```json
{ "genesis": "/path/to/genesis.json" }
```

ZEVM reads the file at startup and imports the top-level `alloc` object. Account entries support `balance` or legacy `wei`, and optional `nonce`, `code`, and `storage` fields. Supplying a genesis file replaces default dev-account pre-funding; the deterministic managed accounts still exist for signing and `eth_accounts`.

## Network Presets

`--network mainnet|sepolia|hoodi` (`mode.trusted.network`) configures trusted mode for a public network. The constants are transcribed from go-ethereum v1.17.10.

| Preset sets | `mainnet` | `sepolia` | `hoodi` |
| --- | --- | --- | --- |
| Chain id | `1` | `11155111` | `560048` |
| Genesis hash | `0xd4e56740…b1cb8fa3` | `0x25a5cc10…993e6dd9` | `0xbbe31286…557c971b` |
| Embedded genesis accounts | 8,893 | 15 | 335 |
| Hardfork and BPO blob schedule, deposit contract, fork ID inputs | yes | yes | yes |
| Default bootnodes | 4 | 5 | 3 |

| Behavior | Detail |
| --- | --- |
| Genesis | Startup writes the embedded genesis to `<datadir>/genesis-<network>.json`, or to `$TMPDIR/zevm-<uid>/` without `--datadir`, rewrites it on every start, and fails with `GenesisHashMismatch` before the listener opens unless the built genesis block hashes to the well-known value |
| Mining | Defaults to `manual`, so the node does not produce its own blocks; an explicit `--mining` wins |
| P2P | Stays off. When P2P is enabled and `--bootnodes` is not set, the preset bootnodes are used |
| Invalid with a preset | a different `--chain-id`, `--genesis`, any fork flag or `mode.trusted.fork`, and `mode.trusted.hardfork` |
| Allowed with a preset | `--chain-rlp`, `--datadir`, Engine API and P2P flags |
| `holesky` | Light mode only; invalid in trusted mode |

A restart with the same `--datadir` and another network fails before the listener opens. See Restart checks under [Persistence](#persistence).

Tests assert each genesis hash, every go-ethereum fork ID vector the schedule can express, the EIP-7892 BPO blob schedules, and bootnode parsing. See [Run A Full Node](../../quickstart/run-full-node) and [Full-Node Configuration](./full-node) for full-node sync, Consensus Layer pairing, and observability.

## Persistence

`--datadir <path>` (`mode.trusted.datadir`) persists the chain and state in a pure-Zig crash-safe ordered LSM key-value store and reloads them on restart.

| Item | Behavior |
| --- | --- |
| Files (`flat_lsm`) | `<datadir>/kv/wal.log` (shared atomic cross-column WAL), `<datadir>/kv/MANIFEST`, `<datadir>/kv/<column>/NNNNNNNNNNNN.sst` (12 isolated columns), plus `nodekey` when P2P is enabled and `genesis-<network>.json` with `--network` |
| Files (`legacy_disk`) | `<datadir>/kv/` (`kv.wal`, `MANIFEST`, `NNNNNNNNNNNN.sst`), `meta.json` (version 2 marker), plus `nodekey` when P2P is enabled |
| Persisted | accounts, storage, contract code, HalfPath `PathTrie` nodes (`flat_lsm`), canonical blocks with receipts and logs, per-block reverse changesets + history index, snap/heal checkpoints, and head metadata |
| Not persisted | the transaction pool, snapshots (`evm_snapshot`), filters, and impersonation |
| Commit & compaction | after each canonical-state-changing RPC, interval-mined block, Engine forkchoice advance, and P2P import: stage diffs (`O(diff)` on the Engine FCU fast path), append one atomic batch to the WAL, `fsync` (`F_FULLFSYNC` on macOS), and flush/compact SSTables via lock-free background compaction (`flat_lsm`). Read-only RPCs, `engine_newPayload*`, and `engine_getPayload*` never scan or write disk |
| History & past-block reads | `--history-retention <blocks\|all>` (default `10064`; `0` disables; `all` archives) retains reverse changesets so historical state reads, `eth_call`, `eth_estimateGas`, and `eth_createAccessList` at past blocks reconstruct pre-images directly from disk in `O(log N)` without replaying from genesis |
| Recovery & migration | a torn WAL tail is truncated cleanly; a damaged batch before a later commit is refused (`CorruptKvWal`); version-1 datadirs (`state.wal`, `chain.wal`, `snapshot.bin`) are automatically imported, verified, and archived to `<datadir>/legacy-v1/` without deleting user data |
| Restart checks | startup fails when the directory holds another chain id (`DataDirChainIdMismatch`) or genesis (`DataDirGenesisMismatch`), or is corrupt. A refused start adds no block or state to the directory; use a separate `--datadir` for each chain |
| Restart checks (`flat_lsm`) | the genesis check compares stored block 0. The chain id is stored when the datadir is created; a datadir from an earlier build has none, so only its genesis is checked and nothing is added to it. Older dev directories need the original genesis settings. A directory created with a dev marker still opens after `--initial-balance`, `--coinbase-index`, `--block-gas-limit`, or the hardfork changes: ZEVM logs `fullnode_dev_genesis_changed` and keeps the stored head and state |
| Exclusive use | one node per datadir: startup locks `<datadir>/zevm.lock` before it opens the store, and a second node fails with `error=DataDirLocked` (exit code 1) whichever `--storage-engine` it uses. The lock ends with its process, including after `SIGKILL`; a leftover `zevm.lock` is harmless. A supervisor must let the old process exit before it starts the new one. Storage without file locks fails with `FileLocksNotSupported` |
| Memory & OS limits | `flat_lsm` reads flat accounts/storage and HalfPath `PathTrie` nodes directly from disk with **zero startup RAM world-state hydration**, bounding memory to `--cache-mb` plus unfinalized `LayerTree` diffs, and auto-raises POSIX soft `RLIMIT_NOFILE` up to `262,144`; `legacy_disk` hydrates live world state into Voltaire's in-memory `StateManager` |

`--datadir` cannot be combined with forking or `--in-memory`, and light mode rejects it. On the 20,000-account / 20,000-ERC-20-holder cross-client Warm-OS Restart suite (`bench/cross-client/results/2026-12-07-v0.2.0/report.md`, `pageCacheDropped: false`), `--storage-engine flat_lsm` stops gracefully in **103.9 ms**, reopens to RPC readiness in **212.2 ms** with **0 blocks lost**, and occupies **14.1 MiB** on disk (while `legacy_disk` stops in 30.8 ms, reopens in 233.9 ms, and occupies 8.4 MiB).

## P2P Networking

P2P is off by default. Setting any of `--p2p-port`, `--bootnodes`, `--max-peers`, `--snap`, or `--fork-policy` (or the config keys) turns it on; TCP and UDP share the port.

| Layer | Implemented |
| --- | --- |
| Discovery | `discv4` over UDP |
| Transport | RLPx v4 with EIP-8, Snappy |
| Capabilities | `eth/69` (EIP-7642 `Status69`, `BlockRangeUpdate`, bloom-less receipts) with `eth/68` fallback, and `snap/1` (account/storage range serving, 16-shard disk-streaming sync, 16-way L4 `BulkShardWriter` `StackTrie`, barrier-free 32-worker strict bottom-up `DiskHealer`, 16-way parallel missing-bytecode healing, and zero-preimage-gap `adoptSnapPivot`) |
| Sync & backfill | multi-peer coordinated header/body/receipt downloader, Engine API ancestor backfill on unknown parents, `--snap`, `--sync-mode`, `--era1-dir`, and `--fork-policy` |
| Not implemented | `discv5` |

The node key is stored at `<datadir>/nodekey` when `--datadir` is set. `net_peerCount`, `eth_syncing`, `admin_nodeInfo`, `/healthz`, `/readyz`, and `/metrics` report live P2P and snap-sync state. See [P2P Sync](../../concepts/p2p-sync) for the full sync phase lifecycle.

## Chain RLP Import

`mode.trusted.chainRlp` accepts a path to a concatenated RLP block stream:

```json
{ "chainRlp": "/path/to/chain.rlp" }
```

ZEVM imports the stream after genesis initialization as query-only block history and advances the canonical head to the last imported block. Imported block bodies retain raw transaction envelopes for block transaction arrays and transaction-by-block/index lookups.

`chainRlp` does not execute imported transactions, validate post-state roots, materialize account/storage state, or populate receipt/log indexes in phase 1. State-backed reads, simulation/testing methods, receipts, and logs continue to use the local runtime state created from genesis plus subsequent local transactions. The startup log emits `chain_rlp_query_only_imported` with `state_materialized=false`, `receipts_indexed=false`, and `logs_indexed=false` whenever this path is used.

## Engine API Listener

Trusted mode can expose a second HTTP Engine API listener with top-level `engineRpc` or CLI `--engine-host` / `--engine-port` / `--authrpc.jwtsecret`:

```json
{ "engineRpc": { "host": "127.0.0.1", "port": 8551, "jwtSecretFile": "./jwt.hex" } }
```

On that listener, every request needs an `Authorization: Bearer` HS256 JWT whose `iat` is within 60 seconds of the node clock, signed with the listener's 32-byte secret; other requests get HTTP `401`. The secret is read from the file named by `--authrpc.jwtsecret` or `engineRpc.jwtSecretFile` (64 hex characters, optional `0x` prefix). Without one, ZEVM loads `.zevm/jwtsecret` from the working directory, or creates it with a random secret and mode `0600` on first start.

Enabling the Engine listener turns off the `anvil_*`, `hardhat_*`, `evm_*`, `zevm_*`, `testing_*`, and `tevm_*` dev methods on the public JSON-RPC listener.

The implemented Engine surface covers capability exchange, transition configuration exchange, forkchoice updates that validate referenced hashes against ZEVM's local block history, payload attribute build jobs, strict local payload import for known canonical parents, P2P ancestor backfill on unknown parents when P2P is enabled, getPayload lookup for known payload ids, payload body lookup against local blocks, and blob lookup nulls for unavailable sidecars. Public-network sync soak validation, Hive `engine`/`consensus` CI gating, and blob sidecar retention remain out of scope.

Implemented Engine listener methods:

| Method | Params | Result |
| --- | --- | --- |
| `engine_exchangeCapabilities` | `[capabilities]` where `capabilities` is an array of strings | array of implemented Engine method names |
| `engine_exchangeTransitionConfigurationV1` | `[config]` where `config` is an object | echo of the supplied transition config |
| `engine_getClientVersionV1` | `[clientVersion]` | single-element ZEVM client version array |
| `engine_forkchoiceUpdatedV1` / `engine_forkchoiceUpdatedV2` / `engine_forkchoiceUpdatedV3` / `engine_forkchoiceUpdatedV4` | `[forkchoiceState]`, `[forkchoiceState, null]`, or `[forkchoiceState, payloadAttributes]` | `{ payloadStatus, payloadId }`; `payloadId` is non-null when payload attributes are accepted |
| `engine_newPayloadV1` / `engine_newPayloadV2` / `engine_newPayloadV3` / `engine_newPayloadV4` / `engine_newPayloadV5` | version-specific payload validation params | `PayloadStatusV1`; locally valid payloads with known canonical parents import as `VALID`, unknown parents return `SYNCING`, invalid payloads return `INVALID` or `INVALID_BLOCK_HASH` |
| `engine_getPayloadV1` / `engine_getPayloadV2` / `engine_getPayloadV3` / `engine_getPayloadV4` / `engine_getPayloadV5` / `engine_getPayloadV6` | `[payloadId]` | payload envelope when known; `-38001` for unknown payload id |
| `engine_getPayloadBodiesByHashV1` / `engine_getPayloadBodiesByHashV2` / `engine_getPayloadBodiesByRangeV1` / `engine_getPayloadBodiesByRangeV2` | hash/range body lookup params | payload body array with `null` for unknown local blocks; V2 includes `blockAccessList: null` |
| `engine_getBlobsV1` / `engine_getBlobsV2` / `engine_getBlobsV3` | `[versionedHashes]` | blob array with `null` for unknown hashes |

`forkchoiceState` must include `headBlockHash`, `safeBlockHash`, and `finalizedBlockHash` as `Hash32` strings. `safeBlockHash` and `finalizedBlockHash` may be zero hashes.

## Validation Rules

- `--block-time` is required when `--mining interval`
- `--block-time` is invalid for `auto` and `manual`
- any CLI fork flag replaces `mode.trusted.fork` entirely, so `--fork-block-number` or `--fork-follow` without `--fork-url` fails startup
- `--fork-url` without `--fork-block-number` is valid and reads upstream state at the `latest` tag
- `--datadir` is invalid with a fork
- `--network` accepts `mainnet`, `sepolia`, and `hoodi` in trusted mode and is invalid with `--genesis`, a fork, `mode.trusted.hardfork`, or a different `--chain-id`
- `--max-peers 0` is invalid
- `--execution-apis` requires a loopback `--host`
- `--genesis` is trusted-mode only and must point to a readable genesis file
- `--chain-rlp` is trusted-mode only, query-only in phase 1, and the stream must link to the configured genesis/imported parent chain
- `--engine-host`, `--engine-port`, `--authrpc.jwtsecret`, and top-level `engineRpc` are trusted-mode only
- trusted-only flags are invalid in light mode
- `coinbaseIndex` must be within `0..9`

## Example: Trusted Mode With Interval Mining And Fork

```json
{
  "rpc": { "host": "127.0.0.1", "port": 8545 },
  "mode": {
    "trusted": {
      "chainId": 31337,
      "coinbaseIndex": 0,
      "initialBalance": "10000000000000000000000",
      "gasPrice": "2000000000",
      "baseFee": "1000000000",
      "blobBaseFee": "1",
      "maxPriorityFeePerGas": "1000000000",
      "blockGasLimit": 30000000,
      "mining": { "type": "interval", "blockTime": 12 },
      "fork": { "url": "https://rpc.example", "blockNumber": 22000000 },
      "genesis": "./genesis.json",
      "chainRlp": "./chain.rlp"
    }
  }
}
```

## Example: CLI Startup

```bash
zevm \
  --mode trusted \
  --chain-id 31337 \
  --mining interval \
  --block-time 12 \
  --fork-url https://rpc.example \
  --fork-block-number 22000000 \
  --genesis ./genesis.json \
  --chain-rlp ./chain.rlp
```

## Related Pages

- [Full-Node Configuration](./full-node)
- [Configuration Overview](./overview)
- [Light-Mode Configuration](./light-mode)
- [Run A Full Node](../../quickstart/run-full-node)
- [Observability, Tracing & Shadow Diff](../../quickstart/observability-and-shadow-diff)
