# ZEVM

ZEVM is a high-performance, embeddable Ethereum execution full client and proof-backed light client written in Zig (`0.15.2`), part of the **Tevm** Ethereum stack. One native Zig core runs as an **Ethereum Full Node** (`flat_lsm` + Engine API v1–v5 + devp2p `eth/69`/`eth/68`/`snap/1`), a **Trustless Light Client** (`zevm-light.wasm`), a **Local Dev / Fork Node**, an 11-platform Node.js addon (`@evmts/zevm`), a browser WebAssembly reactor, a C library (`libzevm`), and a Zig library.

![ZEVM Architecture: Full Node, Trustless Light Client, and Local Dev / Fork / Embedded](./docs/public/diagrams/architecture-3-modes.svg)

ZEVM serves **three operating profiles** (selected via CLI `--mode trusted | light` plus full-node network, storage, Engine API, and P2P flags):

| Profile | CLI `--mode` | What it is | Chain data comes from |
| --- | --- | --- | --- |
| **Ethereum Full Node** | `trusted` (default) + `--network` / `--storage-engine flat_lsm` / `--engine-port` / `--p2p-port` | Disk-backed execution client with full **Guillotine** EVM, Nethermind-inspired `FlatDB`+`PathTrie`+12-col `NativeFlatKv` LSM, lock-free background compaction, 16-way L4 `BulkShardWriter`, 32-worker bottom-up `DiskHealer`, Engine API v1–v5 (Lighthouse / Prysm / Lodestar), Prometheus/OTel, live Geth shadow-diff, and `zevm mcp` | Its own execution of every block (`snap/1` streaming state sync or genesis + `.era1` full sync) |
| **Trustless Light Client** | `light` | Helios-class consensus-anchored client verifying BLS sync committees and EIP-1186 MPT proofs, with **0 bytes** of full-node code compiled into `zevm-light.wasm` (`441 KiB` gzip) | A Beacon API and execution RPC that it does not trust |
| **Local Dev / Fork / Embedded** | `trusted` (default) | Writable Anvil/Hardhat/Tevm-compatible local devnet (`2.45 ms` start), upstream `--fork-url` / `--fork-follow` overlay, or embedded `@evmts/zevm` / `libzevm` / `ape-zevm` / Zig `ExEx` | Local execution + optional forked upstream RPC |

## Status

ZEVM is package version `0.3.0` (`build.zig.zon`, `@evmts/zevm`, C ABI) and under active development. Read this table before you depend on it.

| Area | What is validated today | What is not |
| --- | --- | --- |
| EVM and state transition | Full **Guillotine** is the default 64-bit native EVM backend (`guillotine-mini` stays default for 32-bit/WASM and opcode-level inspector tracing). **37,724 / 37,724 (100.00%)** Ethereum `GeneralStateTests` pass across Cancun (19,732/19,732) and Prague (17,992/17,992), and **18,444 / 18,444 (100.00%)** `zig build verify` external fixtures pass (Frontier–Cancun legacy state, execution-spec-tests, RLP, and Hive `rpc-compat`); see [`tools/latest_fork_state_baseline.json`](./tools/latest_fork_state_baseline.json) and [Latest Fork State Tests](./docs/reference/latest-fork-state-tests.md). `BlockchainTests` (1,142/1,142), `DifficultyTests` (18,598/18,598), `TransactionTests` (2,966/2,966), `EOFTests` (343/343), `RLPTests` (55/55), `TrieTests` (25/25), and `ABITests` (2/2) all pass. Opt-in post-quantum precompiles (`0x0203` negacyclic NTT, `0x0204` LeanSphincs V2 128-bit) are available, and `AMSTERDAM`/`BOGOTA` execute partial Amsterdam rules on `guillotine-mini`; see [Post-Quantum & Hegotá Readiness](./docs/concepts/post-quantum.mdx) | Osaka state fixtures are not in the CI gate yet |
| Full-node `flat_lsm` storage | Nethermind-inspired 12-column pure-Zig LSM (`NativeFlatKv`), hashed `FlatDB` + `LayerTree` `O(diff)` reorgs (64-block unfinalized RAM tail + cryptographically verified persisted rewind), HalfPath on-disk `PathTrie`, lock-free background compaction, 16-way zero-compaction L4 `BulkShardWriter`, reverse-diff history (`--history-retention`, default `10064`), automatic POSIX `RLIMIT_NOFILE` raise (to `262,144`), zero startup RAM hydration (**212.2 ms** Warm-OS restart, **0 blocks lost**), **566.6 MGas/s** 12-workload Engine API geomean (**1.27×** Nethermind, **1.10×** Geth on `--network host`), and **29.25 s** 1,000-block mixed-workload execution (`509.2 MGas/s`, `810.1 MiB` kernel `VmHWM`, `447.6 MiB` disk, `5/5` 0-diff) | |
| devp2p & `snap/1` streaming sync | **Verified end-to-end on Ethereum Mainnet (Chain ID 1):** full `snap/1` sync (`436.5M` accounts, `~1.55B` slots, `~2.7M` bytecodes, `501 GiB` disk) + **5,632 consecutive canonical Mainnet blocks** (`#26575620..#26581251`) stored with 0 parent-chain breaks and **12/12** header checkpoints matching public Mainnet RPC (`138–466 ms` warm tip blocks, up to `177.4 MGas/s`), recorded on binary `22c2c6e2…` built from commit `77f3998c`. Memory: `7.18 GiB` RSS sampled 174 s after a restart, not a steady-state figure; an earlier long-running build peaked at `20.34 GiB` `VmHWM`. The `#26577241 → #26577240` persisted-state rewind in the log is recovery of an 11-hour-old block by an earlier build, not a Mainnet reorg. Paired with `Lighthouse/v8.3.3` (`is_syncing: false`, `is_optimistic: false`, `el_offline: false`, `sync_distance: 0`); verify with `node bench/cross-client/verify_mainnet_proof.mjs --online` | Public-network end-to-end sync soak tests are not wired into CI yet |
| Multi-chain execution profiles (20 chains / 35 networks) | Zero-cost comptime EVM execution profiles via Guillotine's `ChainSpec` registry (`src/chains.zig`): CLI `--chain <name>` / `--list-chains` (8 deduplicated `ExecutionClass` instantiations, `14.8 MB` total binary) + Zig `ChainNode(comptime chain)` / `ChainReusableEvm(comptime chain)` across Ethereum, Base, OP Stack, Arbitrum, Polygon, Monad, BSC, HyperEVM, Avalanche, Flare, Gnosis, Mantle, Cronos, Plasma, Arc, Tempo, Ink, World Chain, and X Layer (**0 bytes** added to `zevm-light.wasm`); see [Multi-Chain Execution Profiles](./docs/concepts/multi-chain.mdx) | Chain-specific L2 rollup derivation pipelines, deposit tx types (`0x7E`), and non-Ethereum opcode inspector tracing (`error.UnsupportedChainInspector`) are out of scope for v0.3.0 |
| Engine API | `engine_newPayloadV1`–`V5`, `engine_forkchoiceUpdatedV1`–`V4`, `engine_getPayloadV1`–`V6`, payload bodies V1–V2, blobs V1–V3 (PeerDAS 128-cell proofs), HS256 JWT auth, and 0-diff cross-client sealed-payload consensus tests against Reth, Geth, and Nethermind | Hive `engine`/`consensus` simulators are not wired into CI yet |
| Observability, Shadow-Diff & MCP | Dedicated loopback `--metrics-port` (`/metrics` Prometheus 0.0.4, `/healthz`, `/readyz`, `/debug/telemetry`, `/debug/trace`, `/debug/otel`, `/debug/storage`, `/debug/shadow`), 15 s background OTLP push, live Geth fail-fast shadow-diff mode (`--debug-shadow-rpc` / `--debug-shadow-engine`, `exit(134)`/`135`), and built-in `zevm mcp` stdio server (10 tools / 6 resources) + `skills/zevm/SKILL.md` | |
| Dev node & JSON-RPC | Unit, integration, and fuzz suites; Hive `ethereum/rpc-compat` smoke; WebSocket `eth_subscribe` in both trusted and light modes; past-block `eth_call`/`eth_estimateGas`/`eth_createAccessList` | |
| Light client | Proof and consensus verification unit and fuzz tests, `eth_subscribe` (`newHeads`, `logs`), `eth_feeHistory`, multi-endpoint fallback (up to 8 URLs), exponential-backoff auto-recovery, atomic checkpoint persistence, and Node + headless Chromium WASM smoke | |

## How ZEVM Works Under The Hood

### Nethermind-Inspired `flat_lsm` Storage Engine

![ZEVM Nethermind-Inspired flat_lsm Storage Engine](./docs/public/diagrams/flat-lsm-storage.svg)

### `snap/1` Streaming Sync & 32-Worker Bottom-Up `DiskHealer`

![ZEVM snap/1 Streaming Sync and 32-Worker DiskHealer Pipeline](./docs/public/diagrams/snap-sync-pipeline.gif)

### Block Execution, Telemetry & Live Geth Shadow-Diff

![ZEVM Block Execution, Telemetry, and Live Geth Shadow-Diff Pipeline](./docs/public/diagrams/block-execution-observability.gif)

## Install

### CLI: build from source

There are no prebuilt CLI binaries, Docker images, or installers yet. Building takes one command and needs Zig `0.15.2`, Rust/Cargo, and [jj](https://jj-vcs.dev) (Jujutsu):

```bash
jj git clone https://github.com/evmts/zevm.git
cd zevm
bash tools/build.sh -Doptimize=ReleaseFast
./zig-out/bin/zevm --version
```

On Apple silicon, [execute eligible contract batches with Guillotine Metal](./tools/metal/README.md) during local mining and payload previews. Build with `-Dgpu-metal=true` after preparing the GPU archive. Set `mode.trusted.gpuExecute` to `true` for experimental execution or choose `gpuShadow` for CPU comparisons. Both default to off.

`tools/build.sh` clones the three pinned native dependencies (`voltaire`, `guillotine`, and `guillotine-mini`) with `jj` into the untracked `.deps/` directory at the commits pinned in `native-dependencies.json`, then runs `zig build` (64-bit native builds default to full Guillotine; pass `-Devm-backend=guillotine-mini` to select the mini interpreter). See [Installation](./docs/quickstart/installation.mdx) and [CONTRIBUTING.md](./CONTRIBUTING.md).

With Zig `0.15.2`, the native Guillotine backend uses both interpreter tiers, the dispatch cache and thread-local Keccak caching. The pinned JIT needs newer Zig mutex and reflection APIs, so this build leaves native code generation off.

### Node.js and browsers: npm

```bash
npm install @evmts/zevm
```

```js
import { NativeNode } from '@evmts/zevm'

const node = new NativeNode({ chain_id: 31337 })
try {
  console.log(node.rpc('{"jsonrpc":"2.0","id":1,"method":"eth_chainId"}'))
} finally {
  node.close()
}
```

The package loads a prebuilt Node-API addon for 11 platforms (macOS, Linux glibc and musl, FreeBSD, Windows) and needs Node `22.12.0` or newer. It does not install the `zevm` CLI. In a browser, the same runtime loads as WebAssembly:

```js
import { createWasmBackend } from '@evmts/zevm/browser'

const backend = await createWasmBackend()
const response = backend.rpc(JSON.stringify({
  jsonrpc: '2.0', id: 1, method: 'eth_call',
  params: [{ data: '0x602a60005260206000f3' }, 'latest'],
}))
backend.close()
```

`createWasmLightClient` runs the light client in the browser. The API is in [npm/zevm/README.md](./npm/zevm/README.md).

| Browser WASM artifact | Raw | Gzip `-9` | Brotli `-11` | `WebAssembly.compile` |
| --- | ---: | ---: | ---: | ---: |
| `zevm-light.wasm` (light-only reactor, Binaryen `wasm-opt -Oz`) | 1,085,203 B (1.03 MiB) | **451,905 B (441.3 KiB)** | 361,646 B (353.2 KiB) | 1.35 ms |
| `zevm-light.wasm` (Zig `ReleaseSmall`, `-Dwasm-opt=false`) | 1,728,391 B (1.65 MiB) | **461,718 B (450.9 KiB)** | — | — |
| `zevm.wasm` (trusted + light reactor) | 1,874,353 B (1.79 MiB) | **762,872 B (745.0 KiB)** | 596,047 B (582.1 KiB) | 2.08 ms |

Measured with `tools/measure_artifacts.mjs` and `npm/zevm/scripts/browser-bench.mjs` (Binaryen v123 `-Oz`, verify-only KZG setup, 32 KiB secp256k1 table).

## Run

**Before upgrading a flat_lsm store**, stop the node and back up its data directory.
ZEVM reads V2 manifests and publishes V3 on the next manifest write or before
rotating the write-ahead log. V2 clients cannot read V3 stores because they
do not understand the new Bloom filters and rotated logs. To downgrade, restore
the pre-upgrade backup or sync into a fresh directory.

### 1. Ethereum Full Node (Mainnet / Sepolia / Hoodi + Engine API + `snap/1`)

```bash
# Generate shared 32-byte Engine API JWT secret
openssl rand -hex 32 > /data/zevm/jwt.hex && chmod 600 /data/zevm/jwt.hex

# Start ZEVM full node with flat_lsm storage, snap/1 sync, Engine API, and Prometheus/OTel observability
ZEVM_PROFILE=1 ./zig-out/bin/zevm \
  --network mainnet \
  --datadir /data/zevm/mainnet \
  --storage-engine flat_lsm \
  --cache-mb 8192 \
  --sync-mode snap \
  --history-retention 10064 \
  --p2p-port 30303 --max-peers 80 --snap \
  --engine-host 127.0.0.1 --engine-port 8551 --authrpc.jwtsecret /data/zevm/jwt.hex \
  --host 127.0.0.1 --port 8545 \
  --metrics-host 127.0.0.1 --metrics-port 6060
```

Pair with any Consensus Layer client (e.g. Lighthouse v8.3.3+, Prysm, Lodestar):

```bash
lighthouse bn --network mainnet \
  --execution-endpoint http://127.0.0.1:8551 \
  --execution-jwt /data/zevm/jwt.hex \
  --checkpoint-sync-url https://mainnet.checkpoint.sigp.io
```

Check live readiness, snap phase (`waiting_peers → accounts → storage_and_code → trie_build → healing → adopting → synced`), and storage stats:

```bash
curl -s http://127.0.0.1:6060/healthz | jq '{ready, snapPhase, headBlock, peers, snapPeers, snapAccountsSynced, snapHealNodes}'
curl -i http://127.0.0.1:6060/readyz
curl -s http://127.0.0.1:6060/debug/storage | jq .
```

See [Run A Full Node](./docs/quickstart/run-full-node.mdx), [Full Node Architecture](./docs/concepts/full-node.mdx), [Storage & Sync Architecture](./docs/concepts/storage-and-sync.mdx), and [Full-Node Configuration](./docs/reference/configuration/full-node.mdx). For genesis full sync with pre-Merge history, pass `--sync-mode full --era1-dir /path/to/era1`. Custom networks use `--chain-id` with `--genesis` and explicit `--bootnodes`.

### 2. Trustless Light Client (Helios-Class Beacon Sync + MPT Proofs)

```bash
./zig-out/bin/zevm --mode light --network mainnet \
  --consensus-rpc-url "$BEACON_API_URL" \
  --execution-rpc-url "$EXECUTION_RPC_URL" \
  --metrics-port 6060
```

Light mode follows the beacon chain's sync committee from a checkpoint, then answers `eth_getBalance`, `eth_getCode`, `eth_getStorageAt`, `eth_call`, `eth_getLogs`, and the other supported reads only after verifying proofs against a consensus-verified state root. It relays `eth_sendRawTransaction` and serves no dev methods. Networks: `mainnet`, `sepolia`, `holesky`, `hoodi`. See [Run Light Mode](./docs/quickstart/run-light-mode.mdx).

### 3. Local Dev Node & Upstream Fork

```bash
# Local dev node (127.0.0.1:8545, chainId 31337, 10 funded accounts, automine)
./zig-out/bin/zevm

# Fork an upstream chain (with optional live head rebase via --fork-follow)
./zig-out/bin/zevm --fork-url "$RPC_URL" --fork-block-number 21000000
```

| Goal | Flags |
| --- | --- |
| Mine on a timer / manually | `--mining interval --block-time 12` / `--mining manual` |
| Keep local chain across restarts | `--datadir ./data` (optional `--storage-engine flat_lsm`) |
| Start from a Geth-style genesis file | `--genesis genesis.json` |
| Live upstream fork + rebase replay | `--fork-url "$RPC_URL" --fork-follow` |
| Read every verified CLI flag | `--help` |

`anvil_*`, `hardhat_*`, `evm_*`, `tevm_*`, and mutating `zevm_*` dev methods are served only while `--host` is loopback and `--engine-port` is off.

### 4. Observability, Live Geth Shadow-Diff & Native MCP Server

- **Prometheus, Readiness & Tracing:** Pass `--metrics-host 127.0.0.1 --metrics-port 6060` with `ZEVM_PROFILE=1` (or `ZEVM_TRACE_FILE=/tmp/trace.json` / `OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:4318`) for `/metrics`, `/healthz`, `/readyz`, `/debug/telemetry`, `/debug/trace` (Perfetto), `/debug/otel`, `/debug/storage`, and `/debug/shadow`. See [Observability, Tracing & Shadow Diff](./docs/quickstart/observability-and-shadow-diff.mdx).
- **Live Geth Fail-Fast Shadow Mode:** Pass `--debug-shadow-rpc http://127.0.0.1:18545 --debug-shadow-engine http://127.0.0.1:18551 --debug-shadow-dump ./divergence.json` (without `--execution-apis`) to mirror deterministic RPC and Engine API traffic to a reference Geth node and fail fast (`exit(134)` on semantic divergence, `exit(135)` on transport failure) with a redacted `0600` JSON diff artifact.
- **Native MCP Server (`zevm mcp`) & Agent Skill:** Connect AI coding agents over stdio with 10 annotated tools and 6 live resources (`zevm://node/*`, `zevm://docs/cli-reference`):
  ```bash
  ./zig-out/bin/zevm mcp --rpc-url http://127.0.0.1:8545 --engine-url http://127.0.0.1:8551 \
    --metrics-url http://127.0.0.1:6060 --jwt-secret /data/zevm/jwt.hex --read-only
  ```
  See [Native MCP Server & Agent Skill](./docs/quickstart/mcp-and-agent-skill.mdx) and [`skills/zevm/SKILL.md`](./skills/zevm/SKILL.md).

## What It Serves

| Surface | Details |
| --- | --- |
| HTTP JSON-RPC | `POST /`, batches up to 256 requests. No TLS and no authentication on this port: keep `--host` on loopback or put a reverse proxy in front |
| WebSocket | Same port as HTTP. `eth_subscribe` supports `newHeads`, `logs`, and `newPendingTransactions` in trusted mode, and `newHeads` + `logs` in light mode |
| `eth_*` | Reads, filters, `eth_getProof`, `eth_feeHistory`, `eth_simulateV1`, `eth_createAccessList`, raw and managed-wallet transaction submission |
| Tracing | `debug_traceTransaction`, `debug_traceBlockByNumber`, and `debug_traceBlockByHash` with struct logger or `callTracer`; `debug_traceCall` with struct logger, `callTracer`, or `prestateTracer`; `debug_getRaw*`. No JavaScript tracers or `trace_*` |
| Observability & MCP | `--metrics-port` (`/metrics`, `/healthz`, `/readyz`, `/debug/telemetry`, `/debug/trace`, `/debug/otel`, `/debug/storage`, `/debug/shadow`), `ZEVM_PROFILE=1\|log`, `ZEVM_TRACE_FILE`, `OTEL_EXPORTER_OTLP_ENDPOINT`, loopback `zevm_telemetry` / `zevm_storageStats` / `zevm_syncStatus` / `zevm_chromeTrace` / `zevm_otelTrace` / `zevm_shadowDiffStatus`, and `zevm mcp` |
| Dev controls | `anvil_*`, `hardhat_*`, `evm_*`, `tevm_*`, and `zevm_*`: impersonation, snapshots, state overrides, time travel, mining control, runtime fork reset (disabled on full nodes / non-loopback) |
| `txpool_*`, `net_*`, `web3_*`, `admin_nodeInfo` | Pool inspection, peer count, client version, node identity |
| Engine API | `engine_newPayloadV1`–`V5`, `engine_forkchoiceUpdatedV1`–`V4`, `engine_getPayloadV1`–`V6`, payload bodies V1–V2, blobs V1–V3 (PeerDAS), and capability exchange on a separate HS256 JWT-authenticated port |
| Hardforks | Frontier through Osaka (including EIP-7892 BPO blob schedules), plus partial [Amsterdam](./docs/concepts/post-quantum.mdx#amsterdam-execution) execution for embedded nodes and opt-in PQ precompiles (`0x0203`–`0x0204`); see [Post-Quantum & Hegotá Readiness](./docs/concepts/post-quantum.mdx) |

The exact method list, parameters, and error codes are in [docs/specs/json-rpc-contract.md](./docs/specs/json-rpc-contract.md). [Method Support By Mode](./docs/concepts/method-support-by-mode.mdx) shows which profile serves what. There is no IPC transport.

## Performance

### Full-Node `flat_lsm` vs Nethermind, Reth, and Geth (`2026-12-07`, x86_64 Linux, 48 CPUs, `--network host`, Kernel `VmHWM`)

> **Latest run (commit `77116d32`, binary `a95ed4f8…`, [`report.md`](./bench/cross-client/results/2026-12-07-77116d32/report.md)):** on 1,000 consecutive mixed blocks ZEVM is the slowest of four clients (`25.13 s`; Reth `11.48 s`, Nethermind `13.34 s`, Geth `19.96 s`) with the lowest peak memory (`666 MiB`). On 12 single-block workloads its `newPayloadV3` geomean is `634.2 MGas/s` (`1.18×` Nethermind, `1.12×` Geth, `0.56×` Reth); it beats both Nethermind and Geth on 8/12 and Reth on 0/12. It restarts fastest (`187.5 ms`).
>
> **Binary provenance of the tables below:** they were measured earlier on ZEVM binary `7f8b4639…` (commit `2ecd0f53`) on a busier host, so every client is slower there than in the latest run. Do not mix the two. The raw `disk-r3.json` and `disk-cold-r3.json` of that run predate the `networkMode` and `zevmBinarySha256` fields.

Consensus-verified on-disk Engine API, 1,000-block sustained mixed-workload, 20k-prestate Warm-OS Restart (`pageCacheDropped: false`), and concurrent JSON-RPC benchmarks comparing **ZEVM `flat_lsm` v0.2.0** against **Nethermind v2.3.0** (HalfPath RocksDB), **Reth v2.11.0** (MDBX), **Geth v1.17.12** (PathDB), and ZEVM `legacy_disk` are published in [Benchmarks](./docs/reference/benchmarks.mdx) and [`bench/cross-client/results/2026-12-07-v0.2.0/report.md`](./bench/cross-client/results/2026-12-07-v0.2.0/report.md). All containerized clients run under `--network host` (`host-loopback`) for fair transport latency parity with native ZEVM.

- **1,000-Block Consecutive Mixed-Workload Execution (`14.89 GGas`, `384,400 txs`, 10k-acct prestate, on-disk, 0-diff `5/5` checkpoints — [`chain-1000-results.json`](./bench/cross-client/results/chain-1000-results.json)):**

| Client | Engine API Wall (Continuous) | Avg ms/blk | p50 / p99 ms | Engine API MGas/s | Peak `VmHWM` | Final Disk | Ready | 0-Diff |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :---: |
| **Reth v2.11.0** | **13.84 s** (14.39 s) | 13.84 ms | 12.04 / 41.18 ms | **1,076.0 MGas/s** | 1,275.7 MiB | **134.9 MiB** | 362 ms | 5/5 |
| **Nethermind v2.3.0 (HalfPath)** | **14.27 s** (14.85 s) | 14.27 ms | 12.54 / **38.53 ms** | 1,043.3 MGas/s | 2,949.0 MiB | 261.8 MiB | 6,152 ms | 5/5 |
| **Geth v1.17.12** | **21.53 s** (22.07 s) | 21.53 ms | 19.93 / 70.14 ms | 691.6 MGas/s | **755.7 MiB** | 899.9 MiB | 649 ms | 5/5 |
| **ZEVM `flat_lsm` v0.2.0** | **29.25 s** (29.26 s) | 29.25 ms | 23.50 / 59.72 ms | 509.2 MGas/s | 810.1 MiB | 447.6 MiB | **181 ms** | 5/5 |

*(Engine API MGas/s divides total gas `14.891 GGas` by accumulated Engine API wall time; over continuous wall-clock time the corresponding rates are Reth `1,035`, Nethermind `1,003`, Geth `675`, ZEVM `509 MGas/s`.)*

- **12-Workload 20k-Prestate + Warm-OS Restart (`2026-12-07-v0.2.0/disk-cold-r3.json`, 3-round medians, 0-diff `headStateRoot`):** ZEVM `flat_lsm` achieves **566.6 MGas/s** geometric mean on `engine_newPayloadV3` (`456.8` on `NP+FCU`, **1.27×** Nethermind's `446.4`/`431.5`, **1.10×** Geth's `513.8`/`450.3`; Reth leads at `903.7`/`847.0` with parallel prewarming + precompile cache), outperforming both Nethermind and Geth on **8 of 12** Engine API `newPayloadV3` workloads (**6 of 12** `NP+FCU`; Geth leads `eth_transfers_1000tx` at `1,143.8` vs `1,010.1`) and **4 of 5** JSON-RPC methods (`72,995 RPS` `eth_chainId` #1, `70,840 RPS` `eth_getBalance` #1; Nethermind leads `eth_getLogs_erc20` at `181` vs `176`), and winning **#1 fastest Warm-OS restart (`212.2 ms`, 29.6× faster than Nethermind)** and **#1 fastest graceful shutdown (`103.9 ms`)**.

- **Live Ethereum Mainnet Verification (`436.5M` accounts, `501 GiB` disk — [`mainnet-live-proof.json`](./bench/cross-client/results/mainnet-live-proof.json) + `mainnet-live-blocks.jsonl.gz`):** Paired live with `Lighthouse/v8.3.3` (`is_syncing: false`, `is_optimistic: false`, `el_offline: false`, `sync_distance: 0`), the `flat_lsm` datadir holds **5,632 consecutive canonical Mainnet blocks** (`#26575620..#26581251`, **12/12** raw-RLP `keccak256` + external Mainnet RPC checkpoints, incl. preserved `#26577241` `flatdb_persisted_rewound` log evidence), with 18 tip heights (`#26581234..#26581251`) reached after binary `22c2c6e2…` (commit `77f3998c`, `srcTreeSha256: 7e3a41a2…`) started. The schema-v3 bundle has no per-block execution records, so the verifier reports that 18-block range as **not verified**; captures made with the current script (schema v4) carry one `engine_payload_executed` record per height. Warm tip latency was **`138–466 ms`** (up to **`177.4 MGas/s`** on `#26581249` `31.88M gas`), with two post-restart cold outliers (`2.10 s` on `#26581243`, `9.12 s` on `#26581244`). **`7.18 GiB` `VmRSS` / `VmHWM`** was sampled 174 s after process start, so it does not measure steady-state memory (`node bench/cross-client/verify_mainnet_proof.mjs --online`). Commits after `77f3998c` have not been re-measured on Mainnet.

| Workload / Metric (`disk-cold-r3.json`, 20k prestate + Warm-OS restart, 3-round medians) | ZEVM `flat_lsm` | Nethermind v2.3.0 | Reth v2.11.0 | Geth v1.17.12 | ZEVM `legacy_disk` |
| --- | ---: | ---: | ---: | ---: | ---: |
| `erc20_500tx` (`newPayload` / `NP+FCU`) | 1,028.4 / 835.9 MGas/s | 328.9 / 319.7 MGas/s | **1,457.0** / **1,375.1** MGas/s | 793.1 / 629.7 MGas/s | 1,225.2 / 831.8 MGas/s |
| `erc20_500tx_warm` (`newPayload` / `NP+FCU`) | 1,046.1 / 845.7 MGas/s | 431.4 / 422.8 MGas/s | **1,600.8** / **1,513.5** MGas/s | 1,019.5 / 787.4 MGas/s | 1,280.7 / 862.0 MGas/s |
| `eth_transfers_1000tx` (`newPayload`) | 1,010.1 MGas/s | 720.7 MGas/s | **1,559.5** MGas/s | 1,143.8 MGas/s | 1,326.5 MGas/s |
| `storage_cold_1200slots` (`newPayload`) | 3,504.8 MGas/s | 1,785.9 MGas/s | **3,513.5** MGas/s | 2,258.7 MGas/s | 4,192.1 MGas/s |
| `cold_accounts_1000tx` post-restart (`newPayload` / `NP+FCU`) | 639.1 / 458.7 MGas/s | 358.3 / 348.3 MGas/s | **685.3** / **651.4** MGas/s | 488.8 / 442.0 MGas/s | 203.4 / 176.9 MGas/s |
| `cold_erc20_500tx` post-restart (`newPayload` / `NP+FCU`) | 713.4 / 508.9 MGas/s | 378.4 / 369.4 MGas/s | **871.8** / **726.8** MGas/s | 677.2 / 570.8 MGas/s | 1,096.3 / 649.3 MGas/s |
| Warm-OS restart ready / graceful stop / blocks lost | **212.2 ms** / **103.9 ms** / 0 | 6,270.8 ms / 477.8 ms / 0 | 331.4 ms / 2,392.3 ms / 0 | 411.2 ms / 1,507.5 ms / 0 | 233.9 ms / 30.8 ms / 0 |
| On-disk data size at stop | 14.1 MiB | 11.5 MiB | **9.0 MiB** | 290.2 MiB | 8.4 MiB |
| Concurrent RPC: `eth_chainId` / `eth_getBalance` | **72,995** / **70,840 RPS** | 41,664 / 41,134 RPS | 55,023 / 50,862 RPS | 43,933 / 40,822 RPS | 78,524 / 74,235 RPS |
| Concurrent RPC: `eth_call_erc20_balanceOf` / `eth_getBlockByNumber` | 34,088 / 28,893 RPS | 23,370 / 18,045 RPS | **48,414** / **33,959 RPS** | 31,776 / 12,628 RPS | 33,857 / 29,994 RPS |

Subsystem microbenchmarks (`bench/{flat-db,pathtrie,lsm,fullnode}`, `ReleaseFast`, x86_64 Linux): `FlatDB` read-cache hit **33.3 ns**, 8-layer lookup **458.6 ns**, 64-block reverse history **884.6 ns**; `PathTrie` EIP-1186 prove+verify **5.50 µs**, 16 parallel storage tries **275 µs**; `NativeFlatKv` Bloom probe **22.8 ns**, SSTable hit **336.2 ns**, 64-op WAL batch **43.7 µs** (111.7 MiB/s); `FullNode` O(1) cold reopen **694.9 ns**, 64-dirty-account block commit **1.31 ms**.

## Embed It

| Target | Entry point |
| --- | --- |
| Node.js | `NativeNode` and `LightClient` from `@evmts/zevm` |
| Browser | `createWasmBackend` and `createWasmLightClient` from `@evmts/zevm/browser` |
| TypeScript | [Tevm](https://tevm.sh) (`evmts/tevm`) and [`evmts/tevm-effect`](https://github.com/evmts/tevm-effect) |
| Python (ApeWorX) | [`evmts/ape-zevm`](https://github.com/evmts/ape-zevm) (`pip install ape-zevm`) |
| C | [`include/zevm.h`](./include/zevm.h); `zig build c-ffi` writes `libzevm.a`, a shared library, and the header under `zig-out/` |
| Zig | `src/root.zig`: `Node`, `DefaultNode`, and in-process execution extensions (`src/exex.zig`) |

Zig consumers need a prepared local checkout. `zig fetch --save` on a ZEVM archive is not enough, because `build.zig.zon` resolves Voltaire from `.deps/voltaire`, which the fetched package does not contain. Clone this repository, run `bash tools/build.sh` once to fill `.deps/`, then add the checkout to the `.dependencies` in your own `build.zig.zon`, using a path relative to your project:

```zig
.zevm = .{ .path = "../zevm" },
```

## The Tevm Stack

ZEVM sits at the execution-node layer of the **Tevm (`evmts/*`)** Ethereum stack:

| Layer | Projects | Relationship to ZEVM |
| --- | --- | --- |
| **Primitives & Crypto** | [Voltaire](https://voltaire.tevm.sh) ([`evmts/voltaire`](https://github.com/evmts/voltaire)) | Pinned foundation providing Ethereum primitives, `StateBackend` / `JournaledState`, RLP/ABI, and native cryptography (`native-dependencies.json`) |
| **EVM Engines** | [Guillotine](https://guillotine.tevm.sh) ([`evmts/guillotine`](https://github.com/evmts/guillotine)) & [guillotine-mini](https://mini.tevm.sh) ([`evmts/guillotine-mini`](https://github.com/evmts/guillotine-mini)) | Both embedded behind `src/evm_backend.zig`: full Guillotine is the default 64-bit native EVM backend, while `guillotine-mini` serves 32-bit/WASM targets and opcode-level inspector tracing |
| **Execution Nodes & Plugins** | **ZEVM** ([`zevm.sh`](https://zevm.sh)), [`ape-zevm`](https://github.com/evmts/ape-zevm), [Tevm](https://tevm.sh) ([`evmts/tevm`](https://github.com/evmts/tevm)), [`tevm-effect`](https://github.com/evmts/tevm-effect) | ZEVM powers Python ApeWorX workflows via `ape-zevm`, serves as a native backend for Tevm across Browser/Bun/Deno/Node.js, and backs Effect-native `tevm-effect` with `flat_lsm` |
| **App Frameworks & Apps** | [Stax](https://stack.tevm.sh) ([`evmts/stax`](https://github.com/evmts/stax)) & [Tevm Games](https://games.tevm.sh) ([`evmts/tevm-games`](https://github.com/evmts/tevm-games)) | Local-first agentic full-stack Ethereum framework, Simulator Studio, trustless wallet browser, and verifiable state-channel arcade built on the Tevm stack |
| **Benchmarks** | [`evm-client-benchmarks`](https://github.com/evmts/evm-client-benchmarks) & [`benchmark-methodology`](https://github.com/evmts/benchmark-methodology) | Full-client Ethereum benchmarks comparing Geth, Reth, Nethermind, Besu, Erigon, Ethrex, and ZEVM |

See [The Tevm Stack](./docs/concepts/tevm-stack.mdx) for architectural boundaries and downstream integrations.

## Documentation

The docs are authored under [docs/](./docs/) and published at <https://zevm.sh/docs> (with `llms.txt` at <https://zevm.sh/docs/llms.txt>). Start with:

- **Full Node:** [Run A Full Node](./docs/quickstart/run-full-node.mdx), [Full Node Architecture](./docs/concepts/full-node.mdx), [Multi-Chain (20 Chains)](./docs/concepts/multi-chain.mdx), [Storage & Sync Architecture](./docs/concepts/storage-and-sync.mdx), [P2P Sync](./docs/concepts/p2p-sync.mdx), [Full-Node Configuration](./docs/reference/configuration/full-node.mdx)
- **Observability, Shadow Diff & MCP:** [Observability, Tracing & Shadow Diff](./docs/quickstart/observability-and-shadow-diff.mdx), [Native MCP Server & Agent Skill](./docs/quickstart/mcp-and-agent-skill.mdx), [Troubleshooting](./docs/quickstart/troubleshooting.mdx)
- **Light Client & Local Dev / Fork:** [Installation](./docs/quickstart/installation.mdx), [Run Light Mode](./docs/quickstart/run-light-mode.mdx), [Run Trusted Mode](./docs/quickstart/run-trusted-mode.mdx), [Forked Dev Node](./docs/quickstart/forked-dev-node.mdx)
- **Architecture & Verification:** [Runtime Modes](./docs/concepts/runtime-modes.mdx), [The Tevm Stack](./docs/concepts/tevm-stack.mdx), [Formal Verification & Fuzzing](./docs/concepts/formal-verification-and-fuzzing.mdx), [Benchmarks](./docs/reference/benchmarks.mdx), [Post-Quantum & Hegotá Readiness](./docs/concepts/post-quantum.mdx)
- **Changeset Review & Specs:** [Changeset Review Artifact](./docs/reference/changeset-review.mdx) (<https://zevm.sh/docs/review/>), [docs/specs/prd.md](./docs/specs/prd.md), [docs/specs/json-rpc-contract.md](./docs/specs/json-rpc-contract.md)

After editing `docs/`, run `node tools/docs_mirror.mjs --write` and `node tools/generate_llms_txt.mjs --write`. To build the site locally, run `npm --prefix docs run build`.

## Contributing

```bash
bash tools/build.sh test
npm --prefix npm/zevm install --ignore-scripts
zig build verify-fast
zig build fuzz -Doptimize=ReleaseSafe
zig build c-smoke
zig build npm-smoke
```

ZEVM has **117 native Zig fuzz targets** (`110` `std.testing.fuzz` + `7` `t.fuzz` call sites: `114` in `src/` + `3` in `tools/`, `118` entries in `tools/fuzz_ubuntu.sh --list`, plus the multi-threaded `zig build fuzz-campaign` havoc harness and C ABI fuzz targets under `zig build fuzz-c-abi`) across FlatDB, PathTrie, NativeFlatKv LSM, DiskChainStore, Era1, SnapSync, P2P `eth/69`, pre-Merge/DAO consensus, EVM execution, KZG blobs, JSON-RPC, Engine API, light client, and config/CLI/genesis parsing, paired with a **4-layer Guillotine-style formal verification stack** (`zig build verify-formal`, machine-verifiable report in [`verify/verification-report-77116d32.json`](./verify/verification-report-77116d32.json): **254** `ZevmSpec` + **29** Zean Zig-AIR Lean 4.35.0 theorems with 0 `sorry`, 110k Zig↔Lean differential vectors, **121** bit-precise SMT-LIB2 theorems / **201** Bitwuzla+Z3 queries / **90** SHA-256 source pins, **35/35** compiled `ReleaseFast` LLVM 20 IR kernel pairs proved equivalent + UB/poison-free on Bitwuzla, and **1,630** audited memory scopes / **43** FFI boundary symbols):

```bash
zig build verify-formal
zig build fuzz -Dfuzz-filter="flat"
zig build fuzz-campaign -Doptimize=ReleaseSafe -- --iters 5000 --threads 4
./tools/fuzz_ubuntu.sh --list
./tools/fuzz_ubuntu.sh --optimize ReleaseSafe --seconds 30 --jobs 8
```

Coverage-guided `--fuzz` runs on Linux; `tools/fuzz_ubuntu.sh` syncs the checkout to a Linux host from macOS.

Behavior changes are docs-first: update `docs/specs/prd.md` and `docs/specs/json-rpc-contract.md` before landing code that changes startup, runtime modes, JSON-RPC behavior, release metadata, the C ABI, or npm distribution. The process is in [docs/specs/docs-first-process.md](./docs/specs/docs-first-process.md).

See [CONTRIBUTING.md](./CONTRIBUTING.md) for the local workflow, native dependency handling, release gates, C ABI, and npm package notes, and the [submodule update policy](./docs/reference/submodule-update-policy.md) for the fixture inputs `zig build verify` needs. For contributor CI, cached builds, Lighthouse backpressure audits, and PR review workflows (tooling for maintaining `evmts/zevm`, not a runtime dependency of ZEVM nodes), see [Smithers Cloud Coding Factory](./docs/reference/smithers-factory.mdx).

## npm release

Run `gh workflow run release.yml --ref main` to build all 11 platform addons and the browser WASM, validate their tarballs, and test installation. The workflow retains the 12 tarballs as the `npm-tarballs` artifact. To publish, dispatch with `-f publish=true` or push the matching version tag (for this release, `v0.3.0`) on a main commit. A dispatch releases the newest main commit. A tag can release an earlier one whose CI already passed. Publication requires successful CI on that commit and a version higher than the one npm serves, and it uploads the platform packages first.

Configure the npm trusted publisher on each package for `evmts/zevm`, workflow `release.yml`, environment `npm`. Publishing requires GitHub Actions OIDC for all 12 packages. The publisher checks registry integrity before resuming a partial publication.

## License

[MIT](./LICENSE)
