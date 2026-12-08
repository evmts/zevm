This reference lists every verified startup flag, JSON config key, and environment variable for operating ZEVM as a disk-backed Ethereum execution full node.

Full nodes run under `--mode trusted` (the default) when configured with `--network mainnet|sepolia|hoodi` (or a custom `--genesis` + `--chain-id`), `--storage-engine flat_lsm`, the Engine API listener, and devp2p.

## Recommended Mainnet Full-Node Command

```bash
ZEVM_PROFILE=1 ./zig-out/bin/zevm \
  --network mainnet \
  --datadir /data/zevm-mainnet \
  --storage-engine flat_lsm \
  --cache-mb 8192 \
  --sync-mode snap \
  --history-retention 10064 \
  --p2p-port 30303 \
  --max-peers 80 \
  --snap \
  --engine-host 127.0.0.1 \
  --engine-port 8551 \
  --authrpc.jwtsecret /data/jwt.hex \
  --host 127.0.0.1 \
  --port 8545 \
  --metrics-host 127.0.0.1 \
  --metrics-port 6060
```

## Storage & Network Flags

| CLI Flag | JSON Config Key | Type | Default | Purpose |
| --- | --- | --- | --- | --- |
| `--network <mainnet\|sepolia\|hoodi>` | `mode.trusted.network` | string | none | Selects embedded hash-verified genesis, chain ID, hardfork & EIP-7892 BPO blob schedule, default bootnodes, `manual` mining, `flat_lsm` engine, `snap` sync, and default file datadir |
| `--datadir <path>` | `mode.trusted.datadir` | path | `$XDG_DATA_HOME/zevm/<network>` or `~/.zevm/<network>` (with `--network`) | On-disk database directory (`<datadir>/kv/`, `nodekey`, `genesis-<network>.json`) |
| `--storage-engine <flat_lsm\|legacy_disk>` | `mode.trusted.storageEngine` | string | `flat_lsm` on `--network` or `--era1-dir`; `legacy_disk` otherwise | Selects Nethermind-inspired zero-RAM `FlatDB`+`PathTrie`+`NativeFlatKv` LSM (`flat-lsm` alias accepted) or legacy hydrated disk store |
| `--in-memory` | `mode.trusted.inMemory` | presence flag / bool | `false` | Opts out of the default file-based `--datadir` on `--network` (cannot combine with `--datadir`) |
| `--sync-mode <snap\|full>` | `mode.trusted.syncMode` | string | `snap` with `--network`, else `full` | `snap` streams hashed flat state + parallel `StackTrie` + 32-worker `DiskHealer` from pivot; `full` executes from genesis |
| `--cache-mb <MiB>` | `mode.trusted.cacheMb` | `u32` (min `16`) | `2048` | Total bounded RAM budget for FlatDB read caches, trie cache, and 16-shard LSM block cache |
| `--storage-lookahead` | `mode.trusted.storageLookahead` | presence flag / `bool` | off | Prefetch storage slots that bytecode analysis predicts for upcoming transactions during `flat_lsm` block import. See [Storage Lookahead](/reference/storage-lookahead) |
| `--era1-dir <path>` | `mode.trusted.era1Dir` | path | none | Directory of pre-Merge `.era1` archives (blocks `0..15,537,393`) for `--sync-mode full` |
| `--history-retention <blocks\|all>` | *(CLI only)* | `u64` or `all` | `10064` | Reverse-diff historical pre-images retained on disk (~33 h default; `0` disables; `all` keeps full archive history) |
| `--persistence <sync\|fixed\|adaptive>` | `mode.trusted.persistence` | string | `sync` | When finalized `flat_lsm` state reaches disk: inside `engine_forkchoiceUpdated` (`sync`), or on one background writer in fixed 32-block batches (`fixed`) or stall-bounded batches (`adaptive`). See [Finalized-layer persistence](../../concepts/storage-and-sync#finalized-layer-persistence) |
| `--genesis <path>` | `mode.trusted.genesis` | path | none | Custom network genesis JSON (cannot combine with `--network`) |
| `--chain-id <u64>` | `mode.trusted.chainId` | `u64` (non-zero) | preset or `31337` | Custom network chain ID (must match preset if `--network` is set) |

## Engine API Flags (Consensus Layer Pairing)

| CLI Flag | JSON Config Key | Type | Default | Purpose |
| --- | --- | --- | --- | --- |
| `--engine-host <ip\|localhost>` | `engineRpc.host` | string | main RPC host when enabled | Engine API listener bind host (keep `127.0.0.1` in production) |
| `--engine-port <u16>` | `engineRpc.port` | `u16` | off (`8551` when enabled) | Authenticated Engine API HTTP port (`engine_newPayloadV1`–`V5`, `engine_forkchoiceUpdatedV1`–`V4`, `engine_getPayloadV1`–`V6`, payload bodies V1–V2, blobs V1–V3) |
| `--authrpc.jwtsecret <path>` | `engineRpc.jwtSecretFile` | path | `.zevm/jwtsecret` (auto-created `0600`) | Hex-encoded 32-byte HS256 JWT secret shared with Lighthouse / Prysm / Lodestar / Nimbus / Teku (`±60 s` `iat` window) |
| *(config only)* | `mode.trusted.engineSyncFallbackRpc` | URL | none | Optional fallback execution RPC URL for Engine sync |

Enabling the Engine API listener automatically turns off dev-only JSON-RPC mutators (`anvil_*`, `hardhat_*`, `evm_*`, `tevm_*`, `testing_*`, and mutating `zevm_*`).

## P2P & `snap/1` Flags

P2P networking is disabled unless at least one of these flags/keys is configured. TCP and UDP share `--p2p-port`.

| CLI Flag | JSON Config Key | Type | Default | Purpose |
| --- | --- | --- | --- | --- |
| `--p2p-port <u16>` | `mode.trusted.p2pPort` | `u16` | off (`30303` when P2P enabled) | devp2p RLPx (`eth/69`, `eth/68`, `snap/1`) TCP port + `discv4` UDP port |
| `--bootnodes <enode,...>` | `mode.trusted.bootnodes` | string | preset bootnodes (with `--network`) | Comma-separated `enode://` URLs; overrides `--network` default bootnodes |
| `--max-peers <u32>` | `mode.trusted.maxPeers` | `u32` (non-zero) | `25` | Maximum concurrent devp2p peers (`80` recommended for Mainnet snap sync) |
| `--snap` | `mode.trusted.p2p.snap` | presence flag / bool | `false` | Advertise `snap/1` capability and serve state ranges to peers (snap sync also enables `snap/1` automatically when `--sync-mode snap`) |
| `--fork-policy <extend-only\|longest-chain>` | `mode.trusted.p2p.forkPolicy` | string | `extend-only` | Controls whether peers may reorg local tip when no Consensus Layer is attached (never reorgs below finalized) |

## Observability & Live Geth Shadow-Diff Flags (CLI Only)

Top-level JSON config keys are strictly `rpc`, `engineRpc`, and `mode`. Observability and shadow-diff flags are supplied via CLI flags and environment variables:

| CLI Flag | Environment Variable | Default | Purpose |
| --- | --- | --- | --- |
| `--metrics-host <ip\|localhost>` | — | `127.0.0.1` | Observability bind host (loopback enforces RFC 9110 `Host` header check; requires `--metrics-port`) |
| `--metrics-port <u16>` | — | off | Serves `/metrics`, `/healthz`, `/readyz`, `/debug/telemetry`, `/debug/trace`, `/debug/otel`, `/debug/storage`, `/debug/shadow` |
| `--debug-shadow-rpc <url>` | — | off | Mirror deterministic HTTP/WS JSON-RPC requests to reference Geth and deep-compare |
| `--debug-shadow-engine <url>` | — | off | Mirror Engine API requests to reference Geth (with `payloadId` translation) and deep-compare |
| `--debug-shadow-dump <path>` | `ZEVM_SHADOW_DUMP_PATH` | off | Atomically write `0600` redacted JSON divergence dump on mismatch |
| `--debug-shadow-raw-dump` | `ZEVM_SHADOW_RAW_DUMP=1` | `false` | Opt in to unredacted request/response bodies in shadow divergence dumps |
| `--debug-shadow-no-abort` | — | `false` | Log and count divergences without fail-fast `exit(134)` / `exit(135)` |
| — | `ZEVM_LOG_LEVEL` | `info` | Structured stderr log level (`err`, `warn`, `info`, `debug`) |
| — | `ZEVM_PROFILE` | off | `1` enables 16-stage block timings + trace ring; `log` also prints per-block breakdown to `stderr` |
| — | `ZEVM_TRACE_FILE` | off | Atomically flushes Chrome Trace / Perfetto JSON on exit and before shadow-diff abort |
| — | `OTEL_EXPORTER_OTLP_ENDPOINT` | off | Enables 15 s periodic + shutdown/abort OTLP/HTTP JSON span export |
| — | `OTEL_EXPORTER_OTLP_HEADERS` | off | Comma-separated percent-decoded headers for OTLP pushes |

## Full-Node JSON Config Example

```json
{
  "rpc": { "host": "127.0.0.1", "port": 8545 },
  "engineRpc": {
    "host": "127.0.0.1",
    "port": 8551,
    "jwtSecretFile": "/data/jwt.hex"
  },
  "mode": {
    "trusted": {
      "network": "mainnet",
      "datadir": "/data/zevm-mainnet",
      "storageEngine": "flat_lsm",
      "syncMode": "snap",
      "cacheMb": 8192,
      "p2pPort": 30303,
      "maxPeers": 80,
      "p2p": {
        "snap": true,
        "forkPolicy": "extend-only"
      }
    }
  }
}
```

Launch with CLI observability flags layered on top:

```bash
ZEVM_PROFILE=1 ./zig-out/bin/zevm \
  --config /etc/zevm/mainnet.json \
  --history-retention 10064 \
  --metrics-host 127.0.0.1 \
  --metrics-port 6060
```

## OS Tuning & Automatic Limits

- **File descriptors (`RLIMIT_NOFILE`):** On POSIX hosts (Linux and macOS), ZEVM automatically raises its soft `NOFILE` limit to `min(hard_limit, 262144)` on startup (falling back to `10240` if the OS caps soft raises). Under `systemd`, set `LimitNOFILE=262144` so the hard limit gives Mainnet SSTables and P2P sockets full headroom.
- **Disk layout (`flat_lsm`):** `<datadir>/kv/wal.log` (shared atomic cross-column WAL), `<datadir>/kv/MANIFEST` (live SSTable version table), `<datadir>/kv/<column>/NNNNNNNNNNNN.sst` (12 isolated column directories), `<datadir>/nodekey` (persistent P2P identity), and `<datadir>/genesis-<network>.json`.
- **Clean shutdown:** Send `SIGINT` or `SIGTERM`. ZEVM cancels background LSM compaction cleanly, flushes traces/OTLP, syncs canonical state, and exits with zero block loss.

## Related Pages

- [Run A Full Node](../../quickstart/run-full-node)
- [Full Node Architecture](../../concepts/full-node)
- [Storage And Sync Architecture](../../concepts/storage-and-sync)
- [Observability, Tracing & Shadow Diff](../../quickstart/observability-and-shadow-diff)
- [Native MCP Server & Agent Skill](../../quickstart/mcp-and-agent-skill)
- [Configuration Overview](./overview)
- [Trusted-Mode Configuration](./trusted-mode)
