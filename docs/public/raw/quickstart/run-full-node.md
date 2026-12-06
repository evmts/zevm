ZEVM runs as an Ethereum execution client in `trusted` mode when configured with `--network mainnet|sepolia|hoodi`, the Engine API listener, and devp2p.

On 64-bit native targets, ZEVM defaults to the full **Guillotine** EVM backend and a **file-based on-disk datadir** (`$XDG_DATA_HOME/zevm/<network>` or `~/.zevm/<network>`).

> Normative sources: [`docs/specs/prd.md`](https://github.com/evmts/zevm/blob/main/docs/specs/prd.md) and [`docs/specs/json-rpc-contract.md`](https://github.com/evmts/zevm/blob/main/docs/specs/json-rpc-contract.md).

## 1. Build ReleaseFast With Guillotine

Complete [Installation](./installation), then build the native `ReleaseFast` binary (64-bit native builds enable full **Guillotine** by default):

```bash
bash tools/build.sh -Doptimize=ReleaseFast
```

## 2. Generate A Shared JWT Secret

Consensus clients authenticate Engine API requests with a shared 32-byte hex secret:

```bash
openssl rand -hex 32 > ./jwt.hex
chmod 600 ./jwt.hex
```

## 3. Start ZEVM (Snap Sync Or Genesis Full Sync)

### Snap sync (default with `--network`)

```bash
./zig-out/bin/zevm \
  --network mainnet \
  --sync-mode snap \
  --cache-mb 8192 \
  --max-peers 80 \
  --engine-host 127.0.0.1 \
  --engine-port 8551 \
  --authrpc.jwtsecret ./jwt.hex \
  --metrics-host 127.0.0.1 \
  --metrics-port 6060 \
  --p2p-port 30303 \
  --snap
```

By default `--network mainnet` stores its chain and state on disk at `~/.zevm/mainnet` (or `$XDG_DATA_HOME/zevm/mainnet`). On POSIX hosts ZEVM automatically raises its soft `RLIMIT_NOFILE` limit up to `262,144` (within the OS hard limit) and runs lock-free background LSM compaction. Pass `--datadir /path/to/data` to pick a custom location, or `--in-memory` for an ephemeral test run.

### Full sync from genesis (with `era1` pre-Merge history)

Because public P2P peers expire pre-Merge history (EIP-4444), genesis full sync reads pre-Merge blocks `0..15,537,393` from local `era1` archives via `--era1-dir` and executes every block from genesis to head:

```bash
./zig-out/bin/zevm \
  --network mainnet \
  --datadir /mnt/nvme/zevm-mainnet \
  --sync-mode full \
  --era1-dir /mnt/nvme/mainnet-era1 \
  --cache-mb 4096 \
  --engine-host 127.0.0.1 \
  --engine-port 8551 \
  --authrpc.jwtsecret ./jwt.hex \
  --p2p-port 30303
```

### Testnets (Hoodi & Sepolia)

Replace `--network mainnet` with `--network hoodi` or `--network sepolia`:

```bash
./zig-out/bin/zevm \
  --network hoodi \
  --engine-port 8551 \
  --authrpc.jwtsecret ./jwt.hex \
  --p2p-port 30303
```

## 4. Pair With A Consensus Client

Point any Ethereum consensus client (Lighthouse, Lodestar, Prysm, Nimbus, Teku) at ZEVM's Engine API endpoint and the same JWT secret. Example with Lighthouse:

```bash
lighthouse bn \
  --network mainnet \
  --execution-endpoint http://127.0.0.1:8551 \
  --execution-jwt ./jwt.hex \
  --checkpoint-sync-url https://mainnet.checkpoint.sigp.io
```

Enabling the Engine API listener automatically disables dev-only RPC methods (`anvil_*`, `hardhat_*`, `evm_*`, `zevm_*`, `tevm_*`, `testing_*`).

## Full-Node CLI Flags

| Flag | Config key | Default | Purpose |
| --- | --- | --- | --- |
| `--network <mainnet\|sepolia\|hoodi>` | `mode.trusted.network` | none (dev chain) | Embedded genesis, fork schedule, bootnodes, manual mining, default file datadir |
| `--datadir <path>` | `mode.trusted.datadir` | `~/.zevm/<network>` (with `--network`) | On-disk database directory |
| `--storage-engine <flat_lsm\|legacy_disk>` | `mode.trusted.storageEngine` | `flat_lsm` with `--network`, `legacy_disk` for local `--datadir` | Selects Nethermind-style zero-RAM `FlatDB+PathTrie+NativeFlatKv` or legacy hydrated disk store |
| `--in-memory` | `mode.trusted.inMemory` | `false` | Opt out of default file-based `--datadir` on `--network` |
| `--sync-mode <snap\|full>` | `mode.trusted.syncMode` | `snap` (with `--network`) | `snap` adopts hashed flat state from pivot; `full` executes from genesis |
| `--cache-mb <MiB>` | `mode.trusted.cacheMb` | `2048` (min `16`) | Total bounded RAM budget for flat read cache, trie cache, and LSM block caches |
| `--era1-dir <path>` | `mode.trusted.era1Dir` | none | Pre-Merge `era1` archive directory for genesis full sync |
| `--history-retention <blocks\|all>` | — | `10064` | Reverse state pre-images retained for past-block reads (`0` disables, `all` archives) |
| `--engine-port <u16>` | `engineRpc.port` | off (`8551`) | Authenticated Engine API listener |
| `--p2p-port <u16>` | `mode.trusted.p2pPort` | off (`30303`) | devp2p RLPx (`eth/68`, `eth/69`, `snap/1`) + `discv4` UDP port |
| `--max-peers <u32>` | `mode.trusted.maxPeers` | `25` | Maximum concurrent devp2p peers (`80` recommended for Mainnet snap sync) |
| `--metrics-host` / `--metrics-port` | `observability.metrics*` | loopback / off (`6060`) | Dedicated observability server (`/metrics`, `/healthz`, `/readyz`, `/debug/telemetry`, `/debug/storage`, `/debug/otlp`) |
| `--shadow-rpc-url <url>` | `observability.shadowRpcUrl` | off | Live side-by-side Geth shadow-diff mode; exits `134` on divergence (`135` on transport failure) with redacted crash artifact |

## 5. Observability, Live Geth Shadow Mode & Native MCP

- **Prometheus, Readiness & Stage Profiling:** Start with `ZEVM_PROFILE=1` and `--metrics-port 6060` to expose Prometheus `0.0.4` gauges/counters/histograms across all 16 block-execution and RPC stages (`/metrics`), Kubernetes liveness/readiness probes (`/healthz`, `/readyz`), per-block nanosecond stage profiles (`/debug/telemetry`), `FlatDb`/LSM cache stats (`/debug/storage`), and OTLP/HTTP trace export (`ZEVM_OTLP_ENDPOINT` / `/debug/otlp`).
- **Live Geth Fail-Fast Shadow Mode:** Pass `--shadow-rpc-url http://127.0.0.1:18545 --shadow-fail-fast --shadow-dump-dir ./shadow-diffs` (plus `--shadow-engine-url` and `--shadow-engine-jwtsecret` for Engine API mirroring) to compare every JSON-RPC and Engine API response against a live Geth instance and abort violently (`exit(134)` on canonical diff, `exit(135)` on upstream failure) after writing a redacted `0600` JSON diff artifact.
- **Native MCP Server & Agent Skill:** Run `zevm mcp --rpc-url http://127.0.0.1:8545 --metrics-url http://127.0.0.1:6060` (or `--read-only` to hide mutating tools) for JSON-RPC 2.0 stdio Model Context Protocol integration, paired with the agent skill at [`skills/zevm/SKILL.md`](https://github.com/evmts/zevm/blob/main/skills/zevm/SKILL.md).

## Hardware & Memory Expectations

| Workload | Recommended RAM (`--cache-mb`) | Disk |
| --- | --- | --- |
| Local devnet with `--datadir` | 512 MiB – 2 GiB | < 1 GiB |
| Hoodi / Sepolia full node | 8 – 16 GiB (`--cache-mb 2048`) | 200 – 400 GiB NVMe |
| Mainnet full node (snap / pruned) | 16 – 32 GiB (`--cache-mb 4096`) | 1.5 – 2 TB NVMe |

RAM usage stays bounded by `--cache-mb` plus the unfinalized block diff buffer (`LayerTree`), independent of total database size on disk.

## Related Pages

- [Storage And Sync Architecture](../concepts/storage-and-sync)
- [Trusted-Mode Configuration](../reference/configuration/trusted-mode)
- [P2P Sync](../concepts/p2p-sync)
- [Run Light Mode](./run-light-mode)
