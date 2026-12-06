# ZEVM

ZEVM is an embeddable Ethereum execution and proof-backed light client written in Zig (`0.15.2`), part of the **Tevm** Ethereum stack. One native core runs as a CLI node, a Node.js addon, a browser WebAssembly module, a C library, and a Zig library.

```text
                         zevm core (Zig)
   ┌─────────────┬──────────────┬──────────────┬─────────────┐
   │  zevm CLI   │ @evmts/zevm  │ @evmts/zevm  │ libzevm     │
   │  (binary)   │ Node addon   │ browser wasm │ C ABI / Zig │
   └─────────────┴──────────────┴──────────────┴─────────────┘
```

It has two runtime modes:

| Mode | What it is | Chain data comes from |
| --- | --- | --- |
| `trusted` (default) | A writable execution node: local dev chain, fork of an upstream RPC, or a full node driven by the Engine API and devp2p | Its own execution of every block |
| `light` | A consensus-anchored client that verifies execution reads with Merkle proofs | A beacon API and an execution RPC that it does not trust |

Forking is trusted-mode configuration, not a third mode.

## Status

ZEVM is package version `0.2.0` (`build.zig.zon`, `@evmts/zevm`, C ABI) and under active development. Read this table before you depend on it.

| Area | What is validated today | What is not |
| --- | --- | --- |
| EVM and state transition | Full **Guillotine** is the default 64-bit native EVM backend (`guillotine-mini` stays default for 32-bit/WASM and opcode-level inspector tracing). **37,724 / 37,724 (100.00%)** Ethereum `GeneralStateTests` pass across Cancun (19,732/19,732) and Prague (17,992/17,992), and **18,444 / 18,444 (100.00%)** `zig build verify` external fixtures pass (Frontier–Cancun legacy state, execution-spec-tests, RLP, and Hive `rpc-compat`); see [`tools/latest_fork_state_baseline.json`](./tools/latest_fork_state_baseline.json) and [Latest Fork State Tests](./docs/reference/latest-fork-state-tests.md). `BlockchainTests` (1,142/1,142), `DifficultyTests` (18,598/18,598), `TransactionTests` (2,966/2,966), `EOFTests` (343/343), `RLPTests` (55/55), `TrieTests` (25/25), and `ABITests` (2/2) all pass. Opt-in post-quantum precompiles (`0x0203` negacyclic NTT, `0x0204` LeanSphincs V2 128-bit) and `AMSTERDAM`/`BOGOTA` (`EIP-8141`) mapping are available; see [Post-Quantum & Hegotá Readiness](./docs/concepts/post-quantum.mdx) | Osaka state fixtures are not in the gate yet |
| Dev node and JSON-RPC | Unit, integration, and fuzz suites; Hive `ethereum/rpc-compat` smoke; WebSocket `eth_subscribe` in both trusted and light modes; past-block `eth_call`/`eth_estimateGas`/`eth_createAccessList` | |
| Engine API | Unit, fuzz, and cross-client sealed-payload consensus tests against Reth, Geth, and Nethermind; P2P ancestor backfill on unknown parents | The Hive `engine` and `consensus` simulators are not wired into CI |
| devp2p (`discv4`, RLPx, `eth/69`, `eth/68`, `snap/1`) | Protocol test vectors, `eth/69` (EIP-7642) `Status69` / `BlockRangeUpdate` / bloom-less receipts with `eth/68` fallback, multi-peer coordinated header/body/receipt downloader, zero-RAM `FlatDb` `snap/1` serving + client + trie healing + zero-preimage-gap pivot adoption (`FlatSnapSink`), `--snap`, `--sync-mode`, `--era1-dir`, `--fork-policy`, and multi-peer loopback sync + transaction-gossip tests | **Not validated against public-network peers** |
| `--network mainnet\|sepolia\|hoodi` presets | Embedded hash-verified genesis blocks, fork IDs, blob schedules, and bootnode lists checked against well-known values in tests; pre-Merge `era1` import (`--era1-dir`) with EIP-779 Mainnet DAO transition | **Syncing a public network end to end is not validated** |
| `--datadir` persistence | Full nodes (`--network`) default to file-backed `~/.zevm/<network>` using a 12-column pure-Zig LSM (`NativeFlatKv`), hashed `FlatDB` + `LayerTree` O(1) reorgs, HalfPath on-disk `PathTrie`, and zero startup RAM state hydration; dev-mode `--datadir` retains WAL+SSTable crash-safe LSM persistence, reverse changesets, history index (`--history-retention`, default 10,064 blocks), automatic v1→v2 migration, and O(diff) Engine FCU persistence (0 blocks lost across cold restart) | Multi-hundred-GB mainnet state stress benchmarks are not published yet |
| Light mode | Proof and consensus verification unit and fuzz tests, `eth_subscribe` (`newHeads`, `logs`), `eth_feeHistory`, multi-endpoint fallback (up to 8 URLs), exponential-backoff auto-recovery, checkpoint persistence, and Node + headless Chromium WASM smoke | |

## Install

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
| `zevm-light.wasm` (light-only reactor) | 1,085,203 B (1.03 MiB) | **451,905 B (441.3 KiB)** | 361,646 B (353.2 KiB) | 1.35 ms |
| `zevm.wasm` (trusted + light reactor) | 1,874,353 B (1.79 MiB) | **762,872 B (745.0 KiB)** | 596,047 B (582.1 KiB) | 2.08 ms |

Measured with `tools/measure_artifacts.mjs` and `npm/zevm/scripts/browser-bench.mjs` (Binaryen v123 `-Oz`, verify-only KZG setup, 32 KiB secp256k1 table).

### CLI: build from source

There are no prebuilt CLI binaries, Docker images, or installers yet. Building takes one command and needs Zig `0.15.2`, Rust/Cargo, and [jj](https://jj-vcs.dev) (Jujutsu):

```bash
jj git clone https://github.com/evmts/zevm.git
cd zevm
bash tools/build.sh
./zig-out/bin/zevm --version
```

`tools/build.sh` clones the three pinned native dependencies (`voltaire`, `guillotine`, and `guillotine-mini`) with `jj` into the untracked `.deps/` directory at the commits pinned in `native-dependencies.json`, then runs `zig build` (64-bit native builds default to full Guillotine; pass `-Devm-backend=guillotine-mini` to select the mini interpreter). No sibling checkout is needed, and none is read or modified. Arguments go to `zig build`:

```bash
bash tools/build.sh -Doptimize=ReleaseFast
```

The steps, the maintainer override for building against your own dependency checkout, and release artifacts are in [Installation](./docs/quickstart/installation.mdx) and [CONTRIBUTING.md](./CONTRIBUTING.md).

## Run

### Local dev node

```bash
./zig-out/bin/zevm
```

This serves JSON-RPC on `127.0.0.1:8545` with chain id `31337`, 10 funded dev accounts, and a block mined for each transaction.

```bash
curl -s -X POST -H 'content-type: application/json' \
  --data '{"jsonrpc":"2.0","id":1,"method":"eth_blockNumber","params":[]}' \
  http://127.0.0.1:8545
```

| Goal | Flags |
| --- | --- |
| Mine on a timer | `--mining interval --block-time 12` |
| Mine only on request | `--mining manual` |
| Keep the chain across restarts | `--datadir ./data` |
| Start from a Geth-style genesis file | `--genesis genesis.json` |
| Read every flag | `--help` |

`anvil_*`, `hardhat_*`, `evm_*`, and `zevm_*` dev methods are served only while the RPC host is loopback and the Engine API listener is off.

### Fork an upstream chain

```bash
./zig-out/bin/zevm --fork-url "$RPC_URL" --fork-block-number 21000000
```

Missing state is read from the upstream RPC; writes and mining stay local. The local chain starts at the fork block: `eth_blockNumber` returns `21000000`, `NUMBER` and `TIMESTAMP` match that upstream block, and the next mined block is `21000001`. Add `--fork-follow` to move the fork base to each new upstream head and replay local transactions on top. `--datadir` cannot be combined with forking.

At runtime, `anvil_reset` re-forks and can cache pinned upstream reads on disk, so test suites stop re-fetching the same accounts and storage:

```json
{"method":"anvil_reset","params":[{"forking":{"jsonRpcUrl":"https://...","blockNumber":21000000,"cacheDir":".zevm-fork-cache"}}]}
```

### Full node

```bash
./zig-out/bin/zevm --network sepolia --datadir ./sepolia \
  --engine-port 8551 --authrpc.jwtsecret ./jwt.hex \
  --p2p-port 30303
```

| Flag | Effect |
| --- | --- |
| `--network mainnet\|sepolia\|hoodi` | Sets the chain id, the hash-verified genesis block, the hardfork and blob schedule, the fork ID, and the default bootnodes |
| `--engine-port`, `--engine-host`, `--authrpc.jwtsecret` | Opens the Engine API listener for a consensus client. JWT (HS256) is required; without a secret file ZEVM creates one at `.zevm/jwtsecret` |
| `--p2p-port`, `--bootnodes`, `--max-peers`, `--snap`, `--sync-mode`, `--fork-policy` | Turns on devp2p: `discv4` discovery, RLPx, `eth/69` / `eth/68` multi-peer block sync + tx gossip, `snap/1` state sync/serving with zero-preimage-gap `FlatDB` adoption, and Engine ancestor backfill. P2P is off unless one of these is set |
| `--datadir`, `--storage-engine`, `--cache-mb`, `--era1-dir`, `--in-memory`, `--history-retention` | Selects `flat_lsm` (default with `--network`) or `legacy_disk` persistence: `flat_lsm` stores flat state, HalfPath on-disk `PathTrie`, canonical blocks, receipts, and reverse changesets in a 12-column pure-Zig LSM (`NativeFlatKv`) with zero RAM world-state hydration, optional pre-Merge `.era1` import, and `O(log N)` past-block reads |

Public-network sync is not validated yet; see [Status](#status), [Run Full Node](./docs/quickstart/run-full-node.mdx), and [Storage & Sync Architecture](./docs/concepts/storage-and-sync.mdx). Custom networks use `--chain-id` with `--genesis` and explicit `--bootnodes`.

### Light client

```bash
./zig-out/bin/zevm --mode light --network mainnet \
  --consensus-rpc-url "$BEACON_API_URL" \
  --execution-rpc-url "$EXECUTION_RPC_URL"
```

Light mode follows the beacon chain's sync committee from a checkpoint, then answers `eth_getBalance`, `eth_getCode`, `eth_getStorageAt`, `eth_call`, `eth_getLogs`, and the other supported reads only after verifying proofs against a consensus-verified state root. It relays `eth_sendRawTransaction` and serves no dev methods. Networks: `mainnet`, `sepolia`, `holesky`, `hoodi`. See [Run Light Mode](./docs/quickstart/run-light-mode.mdx).

## What It Serves

| Surface | Details |
| --- | --- |
| HTTP JSON-RPC | `POST /`, batches up to 256 requests. No TLS and no authentication on this port: keep `--host` on loopback or put a proxy in front |
| WebSocket | Same port as HTTP. `eth_subscribe` supports `newHeads`, `logs`, and `newPendingTransactions` in trusted mode, and `newHeads` + `logs` in light mode |
| `eth_*` | Reads, filters, `eth_getProof`, `eth_feeHistory`, `eth_simulateV1`, `eth_createAccessList`, raw and managed-wallet transaction submission |
| Tracing | `debug_traceTransaction`, `debug_traceBlockByNumber`, and `debug_traceBlockByHash` with the struct logger or `callTracer`; `debug_traceCall` with the struct logger or `callTracer`; `prestateTracer` for `debug_traceCall` and `debug_traceTransaction`; `debug_getRaw*`. No JavaScript tracers or `trace_*` |
| Telemetry & profiling | `ZEVM_PROFILE=1` / `ZEVM_PROFILE=log`, `ZEVM_TRACE_FILE=<path>`, `zevm_setTelemetry`, and `zevm_telemetry` for per-stage block timing, RPC latency histograms, and Chrome Trace / Perfetto span export (`src/telemetry.zig`; zero overhead when disabled) |
| Dev controls | `anvil_*`, `hardhat_*`, `evm_*`, and `zevm_*`: impersonation, snapshots, state overrides, time travel, mining control, runtime fork reset |
| `txpool_*`, `net_*`, `web3_*`, `admin_nodeInfo` | Pool inspection, peer count, client version, node identity |
| Engine API | `engine_newPayloadV1`-`V5`, `engine_forkchoiceUpdatedV1`-`V4`, `engine_getPayloadV1`-`V6`, payload bodies, blobs, and capability exchange, on a separate JWT-authenticated port |
| Hardforks | Frontier through Osaka (including EIP-7892 BPO blob schedules), plus Amsterdam/Bogotá (`EIP-8141`) fork mapping and opt-in PQ precompiles (`0x0203`–`0x0204`); see [Post-Quantum & Hegotá Readiness](./docs/concepts/post-quantum.mdx) |

The exact method list, parameters, and error codes are in [docs/specs/json-rpc-contract.md](./docs/specs/json-rpc-contract.md). [Method Support By Mode](./docs/concepts/method-support-by-mode.mdx) shows which mode serves what. There is no IPC transport.

## Performance

### Full-Node `flat_lsm` vs Nethermind, Reth, and Geth (2026-12-06, x86_64 Linux, 48 CPUs)

Consensus-verified on-disk Engine API, 20k-account / 20k-ERC-20-holder cold-restart, and concurrent JSON-RPC benchmarks comparing ZEVM's Nethermind-inspired `--storage-engine flat_lsm` against **Nethermind v2.3.0** (primary reference), **Reth v2.11.0**, **Geth v1.17.12**, and ZEVM `legacy_disk` are published in [`bench/cross-client/results/2026-12-06-fullnode/report.md`](./bench/cross-client/results/2026-12-06-fullnode/report.md) (with 4 native Zig `ReleaseFast` subsystem microbenchmark JSONs in `subsystems/`):

| Workload / Metric (20k prestate + cold restart, 2-round medians) | ZEVM `flat_lsm` | Nethermind v2.3.0 | Reth v2.11.0 | Geth v1.17.12 | ZEVM `legacy_disk` |
| --- | ---: | ---: | ---: | ---: | ---: |
| `erc20_500tx` (`newPayload` / `NP+FCU`) | **588** / **508** MGas/s | 227 / 198 MGas/s | 441 / 425 MGas/s | 185 / 138 MGas/s | 565 / 455 MGas/s |
| `erc20_500tx_warm` (`newPayload` / `NP+FCU`) | **522** / **470** MGas/s | 397 / 379 MGas/s | 491 / 462 MGas/s | 162 / 146 MGas/s | 396 / 340 MGas/s |
| `eth_transfers_1000tx` (`newPayload`) | **447** MGas/s | 369 MGas/s | 222 MGas/s | 106 MGas/s | 365 MGas/s |
| `storage_cold_1200slots` (`newPayload`) | **1,891** MGas/s | 547 MGas/s | **2,260** MGas/s | 625 MGas/s | 4,146 MGas/s |
| `cold_accounts_1000tx` post-restart (`newPayload` / `NP+FCU`) | **215** / **190** MGas/s | 98 / 97 MGas/s | 167 / 139 MGas/s | 94 / 87 MGas/s | 145 / 131 MGas/s |
| `cold_erc20_500tx` post-restart (`newPayload` / `NP+FCU`) | **164** / **147** MGas/s | 123 / 100 MGas/s | 69 / 67 MGas/s | 149 / 130 MGas/s | 586 / 427 MGas/s |
| Cold restart ready / graceful stop / blocks lost | **163 ms** / **57.8 ms** / 0 | 10,967 ms / 855 ms / 0 | 940 ms / 2,180 ms / 0 | 1,168 ms / 624 ms / 0 | 437 ms / 88.7 ms / 0 |
| On-disk data size at stop | **14.1 MiB** | 11.5 MiB | 9.0 MiB | 290.2 MiB | 8.4 MiB |
| Concurrent RPC: `eth_call_erc20_balanceOf` / `eth_getBlockByNumber` | **9,655** / **8,260** RPS | 2,822 / 3,408 RPS | 5,593 / 5,013 RPS | 4,251 / 2,353 RPS | 7,814 / 6,664 RPS |

Subsystem microbenchmarks (`bench/{flat-db,pathtrie,lsm,fullnode}`, `ReleaseFast`, x86_64 Linux): `FlatDB` read-cache hit **33.3 ns**, 8-layer lookup **458.6 ns**, 64-block reverse history **884.6 ns**; `PathTrie` EIP-1186 prove+verify **5.50 µs**, 16 parallel storage tries **275 µs**; `NativeFlatKv` Bloom probe **22.8 ns**, SSTable hit **336.2 ns**, 64-op WAL batch **43.7 µs** (111.7 MiB/s); `FullNode` O(1) cold reopen **694.9 ns**, 64-dirty-account block commit **1.31 ms**.

Earlier 3-round Apple Silicon arm64 Docker-to-Docker medians (`2026-12-03-ship`) are archived in [`bench/cross-client/results/2026-12-03-ship/report.md`](./bench/cross-client/results/2026-12-03-ship/report.md) and [`bench/cross-client/README.md`](./bench/cross-client/README.md).

**Caveats:** `--storage-engine flat_lsm` pages world state and HalfPath `PathTrie` nodes directly from disk with zero RAM world-state hydration (`163 ms` cold restart, **67× faster than Nethermind**'s 10.97 s, and **2.19× faster than Nethermind** on `cold_accounts_1000tx`), whereas dev-mode `--storage-engine legacy_disk` hydrates live state into Voltaire's in-memory `StateManager`. Multi-hundred-GB mainnet state stress benchmarks are not published yet. On pure EVM execution (`zig build bench-evm-guillotine-vs-mini -Doptimize=ReleaseFast`), default full Guillotine runs `snailtracer` in **22.83 ms (10.34 GGas/s)** vs `guillotine-mini`'s 31.40 ms, `sload_sstore_64` in **8.76 µs (6.29 GGas/s)** (6.1× faster than mini), and CLI cold start takes **2.45 ms** (1.87 MB RSS; 6.40 ms boot-to-RPC, 4.26 MB idle RSS).

## Embed It

| Target | Entry point |
| --- | --- |
| Node.js | `NativeNode` and `LightClient` from `@evmts/zevm` |
| Browser | `createWasmBackend` and `createWasmLightClient` from `@evmts/zevm/browser` |
| TypeScript | [Tevm](https://tevm.sh) (`evmts/tevm`) and [`evmts/tevm-effect`](https://github.com/evmts/tevm-effect) |
| Python (ApeWorX) | [`evmts/ape-zevm`](https://github.com/evmts/ape-zevm) (`pip install ape-zevm`) |
| C | [`include/zevm.h`](./include/zevm.h); `zig build c-ffi` writes `libzevm.a`, a shared library, and the header under `zig-out/` |
| Zig | `src/root.zig`: `Node`, `DefaultNode`, and in-process execution extensions (`src/exex.zig`) |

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

The docs are authored under [docs/](./docs/) and published at <https://zevm.sh/docs>. Start with:

- [Installation](./docs/quickstart/installation.mdx), [Run Trusted Mode](./docs/quickstart/run-trusted-mode.mdx), [Run Full Node](./docs/quickstart/run-full-node.mdx), [Forked Dev Node](./docs/quickstart/forked-dev-node.mdx), [Run Light Mode](./docs/quickstart/run-light-mode.mdx)
- [The Tevm Stack](./docs/concepts/tevm-stack.mdx), [Storage & Sync Architecture](./docs/concepts/storage-and-sync.mdx), and [Post-Quantum & Hegotá Readiness](./docs/concepts/post-quantum.mdx)
- [Trusted-Mode Configuration](./docs/reference/configuration/trusted-mode.mdx) and [Light-Mode Configuration](./docs/reference/configuration/light-mode.mdx): every flag and config-file key
- [Changeset Review Artifact](./docs/reference/changeset-review.mdx) (live showcase: <https://zevm.sh/docs/review/> and Guillotine preset: <https://zevm.sh/docs/review/guillotine.html>)
- [docs/specs/prd.md](./docs/specs/prd.md): product, startup, runtime, release, and qualification contract
- [docs/specs/json-rpc-contract.md](./docs/specs/json-rpc-contract.md): exact JSON-RPC methods, params, payloads, selectors, and errors

If implementation, tests, or public docs diverge from the two specs, treat the mismatch as release-blocking unless the behavior is explicitly moved to deferred or out-of-contract docs.

After editing `docs/`, run `node tools/docs_mirror.mjs --write` and `node tools/generate_llms_txt.mjs --write`. To build the site locally, use Node.js 22.23.4 or later and run `npm ci` followed by `npm run build` from `docs/`.

## Contributing

```bash
bash tools/build.sh test
npm --prefix npm/zevm install --ignore-scripts
zig build verify-fast
zig build fuzz -Doptimize=ReleaseSafe
zig build c-smoke
zig build npm-smoke
```

ZEVM has **116 native `std.testing.fuzz` targets** (plus the multi-threaded `zig build fuzz-campaign` havoc harness and C ABI fuzz targets under `zig build fuzz-c-abi`) across FlatDB, PathTrie, NativeFlatKv LSM, DiskChainStore, Era1, SnapSync, P2P `eth/69`, pre-Merge/DAO consensus, EVM execution, KZG blobs, JSON-RPC, Engine API, light client, and config/CLI/genesis parsing, paired with a **4-layer Guillotine-style formal verification stack** (`zig build verify-formal`: 185 `ZevmSpec` + 29 Zean Zig-AIR Lean 4 theorems with 0 `sorry`, 110k Zig↔Lean differential vectors, 77 bit-precise SMT-LIB2 theorems / 232 Bitwuzla+Z3 queries / 46 SHA-256 source pins, and 28 compiled `ReleaseFast` LLVM 20 IR kernels proved on both Bitwuzla and Z3):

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

Run `gh workflow run release.yml --ref main` to build all 11 platform addons and the browser WASM, validate their tarballs, and test installation. The workflow retains the 12 tarballs as the `npm-tarballs` artifact. To publish, dispatch with `-f publish=true` or push the matching version tag (for this release, `v0.2.0`) at the tip of main. Publication requires successful CI on that commit and uploads the platform packages first.

Configure the npm trusted publisher on each package for `evmts/zevm`, workflow `release.yml`, environment `npm`. For bootstrap, the environment can supply an npm granular publish token as `NPM_TOKEN`. The publisher checks registry integrity before resuming a partial publication.

## License

[MIT](./LICENSE)
