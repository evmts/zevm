ZEVM operates as a complete disk-backed Ethereum execution client for **Mainnet**, **Sepolia**, **Hoodi**, and custom genesis networks. On 64-bit native hosts, ZEVM defaults to the full **Guillotine** EVM backend and the Nethermind-inspired **`flat_lsm`** storage engine (`FlatDB` + `LayerTree` + HalfPath `PathTrie` + 12-column pure-Zig `NativeFlatKv` LSM) with **zero startup RAM world-state hydration**.

![Full-Node Operator Topology: Consensus Client paired with ZEVM Execution Layer](/docs/diagrams/cl-el-topology.svg)

> Normative sources: [`docs/specs/prd.md`](https://github.com/evmts/zevm/blob/main/docs/specs/prd.md) and [`docs/specs/json-rpc-contract.md`](https://github.com/evmts/zevm/blob/main/docs/specs/json-rpc-contract.md). See [Full-Node Configuration](../reference/configuration/full-node) for the complete flag reference.

## 1. Build `ReleaseFast` With Full Guillotine

Complete [Installation](./installation), then build the native `ReleaseFast` binary (64-bit native builds enable full **Guillotine** by default):

```bash
bash tools/build.sh -Doptimize=ReleaseFast
./zig-out/bin/zevm --version
```

## 2. Generate A Shared JWT Secret

Consensus clients authenticate Engine API (`:8551`) requests with a shared 32-byte hex secret (`HS256`, `±60 s` clock-drift tolerance):

```bash
mkdir -p /data/zevm
openssl rand -hex 32 > /data/zevm/jwt.hex
chmod 600 /data/zevm/jwt.hex
```

If `--authrpc.jwtsecret` is omitted, ZEVM creates or loads `.zevm/jwtsecret` (mode `0600`) in the working directory.

## 3. Start ZEVM (Snap Sync Or Genesis Full Sync)

### Ethereum Mainnet — Snap Sync (Recommended)

```bash
ZEVM_PROFILE=1 ./zig-out/bin/zevm \
  --network mainnet \
  --datadir /data/zevm/mainnet \
  --storage-engine flat_lsm \
  --cache-mb 8192 \
  --sync-mode snap \
  --history-retention 10064 \
  --p2p-port 30303 \
  --max-peers 80 \
  --snap \
  --engine-host 127.0.0.1 \
  --engine-port 8551 \
  --authrpc.jwtsecret /data/zevm/jwt.hex \
  --host 127.0.0.1 \
  --port 8545 \
  --metrics-host 127.0.0.1 \
  --metrics-port 6060
```

What happens automatically on startup:

- **Datadir & Storage:** If `--datadir` is omitted with `--network`, ZEVM defaults to `$XDG_DATA_HOME/zevm/<network>` or `~/.zevm/<network>` using `--storage-engine flat_lsm`. Pass `--in-memory` only for ephemeral test runs.
- **OS File Descriptor Headroom:** On POSIX hosts, ZEVM automatically raises its soft `RLIMIT_NOFILE` limit up to `262,144` (within the OS hard limit) so Mainnet LSM SSTables and P2P sockets do not exhaust descriptors. Under `systemd`, set `LimitNOFILE=262144`.
- **Lock-Free Compaction & Streaming Snap Sync:** `NativeFlatKv` runs background leveled compaction off the write path, `trie_build` writes sorted 64 MiB SSTables straight to `L4` via the 16-way `BulkShardWriter`, and a barrier-free 32-worker strict bottom-up `DiskHealer` converges the state trie to exact pivot parity.
- **RPC Safety:** Enabling the Engine API listener automatically disables dev-only RPC mutators (`anvil_*`, `hardhat_*`, `evm_*`, `tevm_*`, `testing_*`, and mutating `zevm_*`). Loopback listeners keep the 6 read-only `zevm_*` observability RPCs; `--metrics-port` exposes full Prometheus/health/trace endpoints on loopback (`127.0.0.1`).

### Full Sync From Genesis (With `era1` Pre-Merge History)

Because public P2P peers expire pre-Merge history (EIP-4444), genesis full sync reads pre-Merge blocks `0..15,537,393` from local `.era1` archives via `--era1-dir` and executes every block from genesis to head:

```bash
./zig-out/bin/zevm \
  --network mainnet \
  --datadir /mnt/nvme/zevm-mainnet \
  --storage-engine flat_lsm \
  --sync-mode full \
  --era1-dir /mnt/nvme/mainnet-era1 \
  --cache-mb 4096 \
  --engine-host 127.0.0.1 \
  --engine-port 8551 \
  --authrpc.jwtsecret /data/zevm/jwt.hex \
  --p2p-port 30303 \
  --max-peers 80 \
  --metrics-host 127.0.0.1 \
  --metrics-port 6060
```

### Public Testnets (Hoodi & Sepolia)

Replace `--network mainnet` with `--network hoodi` or `--network sepolia`:

```bash
./zig-out/bin/zevm \
  --network hoodi \
  --datadir /data/zevm/hoodi \
  --storage-engine flat_lsm \
  --cache-mb 2048 \
  --sync-mode snap \
  --p2p-port 30303 \
  --max-peers 50 \
  --snap \
  --engine-host 127.0.0.1 \
  --engine-port 8551 \
  --authrpc.jwtsecret /data/zevm/jwt.hex \
  --metrics-host 127.0.0.1 \
  --metrics-port 6060
```

## 4. Pair With A Consensus Layer Client (Engine API v4)

Point any Ethereum Consensus Layer client (**Lighthouse v8.3.3+**, **Prysm**, **Lodestar**, **Nimbus**, or **Teku**) at ZEVM's Engine API endpoint (`http://127.0.0.1:8551`) using the exact same `jwt.hex`:

### Lighthouse (v8.3.3+)

```bash
lighthouse bn \
  --network mainnet \
  --execution-endpoint http://127.0.0.1:8551 \
  --execution-jwt /data/zevm/jwt.hex \
  --checkpoint-sync-url https://mainnet.checkpoint.sigp.io
```

### Prysm

```bash
prysm.sh beacon-chain \
  --mainnet \
  --execution-endpoint=http://127.0.0.1:8551 \
  --jwt-secret=/data/zevm/jwt.hex \
  --checkpoint-sync-url=https://mainnet.checkpoint.sigp.io \
  --genesis-beacon-api-url=https://mainnet.checkpoint.sigp.io
```

### Lodestar

```bash
lodestar beacon \
  --network mainnet \
  --execution.urls http://127.0.0.1:8551 \
  --jwtSecret /data/zevm/jwt.hex \
  --checkpointSyncUrl https://mainnet.checkpoint.sigp.io
```

ZEVM serves `engine_exchangeCapabilities`, `engine_exchangeTransitionConfigurationV1`, `engine_getClientVersionV1`, `engine_forkchoiceUpdatedV1`–`V4`, `engine_newPayloadV1`–`V5`, `engine_getPayloadV1`–`V6`, `engine_getPayloadBodiesByHashV1`–`V2`, `engine_getPayloadBodiesByRangeV1`–`V2`, and `engine_getBlobsV1`–`V3` (including PeerDAS 128-cell proofs).

## 5. Monitor Sync Phases & Verify Readiness

During initial `--sync-mode snap`, ZEVM progresses through explicit phases visible in `/healthz`, `/readyz`, and Prometheus (`zevm_snap_phase`):

`waiting_peers` → `accounts` → `storage_and_code` → `trie_build` → `healing` → `adopting` → `synced`

![ZEVM snap/1 Streaming Sync and 32-Worker DiskHealer Pipeline](/docs/diagrams/snap-sync-pipeline.gif)

Check live sync health, readiness, and storage cache stats:

```bash
# Live snap phase, peer counts, head block, and RSS
curl -s http://127.0.0.1:6060/healthz | jq '{
  ready, notReadyReason, chainId, storageEngine, headBlock,
  peers, snapPeers, clTargetActive, snapPhase, snapPivotBlock,
  snapAccountsSynced, snapStorageSlotsSynced, snapHealNodes
}'

# Readiness gate: returns HTTP 503 while syncing/healing, HTTP 200 when synced
curl -i http://127.0.0.1:6060/readyz

# FlatDB LayerTree, ReadCache hits/misses, and LSM BlockCache utilization
curl -s http://127.0.0.1:6060/debug/storage | jq .

# Standard Ethereum JSON-RPC sync check
curl -s -X POST http://127.0.0.1:8545 \
  -H 'content-type: application/json' \
  --data '{"jsonrpc":"2.0","id":1,"method":"eth_syncing","params":[]}'
```

## 6. Observability, Live Geth Shadow Mode & Native MCP

- **Prometheus, Readiness & Distributed Tracing:** Start with `ZEVM_PROFILE=1` and `--metrics-port 6060` to expose Prometheus `0.0.4` metrics (`/metrics`), liveness & readiness probes (`/healthz`, `/readyz`), 16-stage per-block nanosecond profiles & RPC latency percentiles (`/debug/telemetry`), Chrome Trace / Perfetto timelines (`/debug/trace` or `ZEVM_TRACE_FILE`), OpenTelemetry OTLP/JSON export (`/debug/otel` + periodic 15 s background push via `OTEL_EXPORTER_OTLP_ENDPOINT`), `FlatDB`/LSM stats (`/debug/storage`), and shadow-diff status (`/debug/shadow`). See [Observability, Tracing & Shadow Diff](./observability-and-shadow-diff).
- **Live Geth Fail-Fast Shadow Mode:** Pass `--debug-shadow-rpc http://127.0.0.1:18545 --debug-shadow-engine http://127.0.0.1:18551 --debug-shadow-dump ./zevm-divergence.json` (do **not** pass `--execution-apis`) to mirror every deterministic RPC and Engine API call against a reference Geth node and terminate immediately (`exit(134)` on semantic diff, `exit(135)` on transport failure) after atomically writing a redacted `0600` JSON divergence artifact. Add `--debug-shadow-no-abort` to count without aborting or `--debug-shadow-raw-dump` for unredacted payloads.
- **Native MCP Server & Agent Skill:** Run `zevm mcp --rpc-url http://127.0.0.1:8545 --engine-url http://127.0.0.1:8551 --metrics-url http://127.0.0.1:6060 --jwt-secret /data/zevm/jwt.hex --read-only` to give AI agents 10 structured tools and 6 live resources over stdio. See [Native MCP Server & Agent Skill](./mcp-and-agent-skill).

## Key Full-Node CLI Flags

| Flag | Config key | Default | Purpose |
| --- | --- | --- | --- |
| `--network <mainnet\|sepolia\|hoodi>` | `mode.trusted.network` | none (dev chain) | Embedded genesis, fork & BPO blob schedule, bootnodes, `manual` mining, default `flat_lsm` & `snap` |
| `--datadir <path>` | `mode.trusted.datadir` | `~/.zevm/<network>` (with `--network`) | On-disk database directory (`<datadir>/kv/`, `nodekey`) |
| `--storage-engine <flat_lsm\|legacy_disk>` | `mode.trusted.storageEngine` | `flat_lsm` on `--network`/`--era1-dir`, else `legacy_disk` | Nethermind-inspired zero-RAM `FlatDB`+`PathTrie`+`NativeFlatKv` LSM or legacy hydrated disk store |
| `--in-memory` | `mode.trusted.inMemory` | `false` | Opt out of default file-based `--datadir` on `--network` |
| `--sync-mode <snap\|full>` | `mode.trusted.syncMode` | `snap` (with `--network`), else `full` | `snap` streams hashed state from pivot; `full` executes from genesis |
| `--cache-mb <MiB>` | `mode.trusted.cacheMb` | `2048` (min `16`) | Bounded RAM budget for FlatDB read caches, trie cache, and LSM block cache |
| `--era1-dir <path>` | `mode.trusted.era1Dir` | none | Pre-Merge `.era1` archive directory for `--sync-mode full` |
| `--history-retention <blocks\|all>` | *(CLI only)* | `10064` | Reverse state pre-images retained for past-block reads (`0` disables, `all` archives) |
| `--engine-host` / `--engine-port` / `--authrpc.jwtsecret` | `engineRpc.*` | off (`8551`, `.zevm/jwtsecret`) | HS256 JWT-authenticated Engine API listener for Consensus Layer clients |
| `--p2p-port <u16>` | `mode.trusted.p2pPort` | off (`30303`) | devp2p RLPx (`eth/69`, `eth/68`, `snap/1`) TCP + `discv4` UDP port |
| `--max-peers <u32>` | `mode.trusted.maxPeers` | `25` | Maximum concurrent devp2p peers (`80` recommended for Mainnet snap sync) |
| `--snap` | `mode.trusted.p2p.snap` | `false` | Advertise and serve `snap/1` state ranges (auto-active during `--sync-mode snap`) |
| `--metrics-host` / `--metrics-port` | *(CLI only)* | `127.0.0.1` / off | Observability server (`/metrics`, `/healthz`, `/readyz`, `/debug/telemetry`, `/debug/trace`, `/debug/otel`, `/debug/storage`, `/debug/shadow`) |
| `--debug-shadow-rpc` / `--debug-shadow-engine` | *(CLI only)* | off | Live side-by-side Geth shadow-diff mode (`exit(134)` on semantic diff, `exit(135)` on transport failure; `--debug-shadow-dump`, `--debug-shadow-raw-dump`, `--debug-shadow-no-abort`) |

See [Full-Node Configuration](../reference/configuration/full-node) for every flag, JSON config example, and OS tuning guide.

## Hardware & Memory Expectations

| Workload | Recommended RAM (`--cache-mb`) | Disk (NVMe SSD) | Open Ports |
| --- | --- | --- | --- |
| Local devnet with `--datadir` | 512 MiB – 2 GiB | < 1 GiB | Loopback only |
| Hoodi / Sepolia full node | 8 – 16 GiB (`--cache-mb 2048`) | 200 – 400 GiB NVMe | `30303` TCP+UDP |
| Ethereum Mainnet full node (`snap` / pruned) | 16 – 32 GiB (`--cache-mb 8192`) | 1.5 – 2 TB NVMe | `30303` TCP+UDP |

RAM usage stays strictly bounded by `--cache-mb` plus the unfinalized block diff buffer (`LayerTree`), independent of total database size on disk.

## Related Pages

- [Full Node Architecture](../concepts/full-node)
- [Storage And Sync Architecture](../concepts/storage-and-sync)
- [P2P Sync](../concepts/p2p-sync)
- [Observability, Tracing & Shadow Diff](./observability-and-shadow-diff)
- [Native MCP Server & Agent Skill](./mcp-and-agent-skill)
- [Full-Node Configuration](../reference/configuration/full-node)
- [Troubleshooting](./troubleshooting)
