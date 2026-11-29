# ZEVM

ZEVM is an Ethereum execution client written in Zig. One native core runs as a CLI node, a Node.js addon, a browser WebAssembly module, a C library, and a Zig library.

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

ZEVM is version `0.1.0` and under active development. Read this table before you depend on it.

| Area | What is validated today | What is not |
| --- | --- | --- |
| EVM and state transition | Ethereum `GeneralStateTests` for Cancun and Prague with per-category pass floors in [`tools/latest_fork_state_baseline.json`](./tools/latest_fork_state_baseline.json); see [Latest Fork State Tests](./docs/reference/latest-fork-state-tests.md). Blockchain, transaction, difficulty, EOF, trie, RLP, and ABI fixture suites run under `zig build verify` | Osaka state fixtures are not in the gate yet |
| Dev node and JSON-RPC | Unit, integration, and fuzz suites; Hive `ethereum/rpc-compat` smoke | |
| Engine API | Unit and fuzz tests | The Hive `engine` and `consensus` simulators are not wired into CI |
| devp2p (discv4, RLPx, eth/68) | Protocol test vectors and a two-node loopback sync and transaction-gossip test | **Not validated against public-network peers** |
| `--network mainnet\|sepolia\|hoodi` presets | Genesis hashes, fork IDs, and blob schedules are checked against the well-known values in tests | **Syncing a public network end to end is not validated** |
| `--datadir` persistence | Crash-recovery and restart tests on local chains | The full state is also held in memory; there is no on-disk trie database |
| Light mode | Proof and consensus verification unit and fuzz tests | |

<!-- COORDINATOR: single-source status lines for sync, storage, and light-subscription results go here. -->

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

<!-- COORDINATOR: wasm artifact size goes here (single source: tools/measure_artifacts.mjs). -->

### CLI: build from source

There are no prebuilt CLI binaries, Docker images, or installers yet. Building takes one command and needs Zig `0.15.2`, Rust/Cargo, and [jj](https://jj-vcs.dev) (Jujutsu):

```bash
jj git clone https://github.com/evmts/zevm.git
cd zevm
bash tools/build.sh
./zig-out/bin/zevm --version
```

`tools/build.sh` clones the two native dependencies (Voltaire and Guillotine Mini) with `jj` into the untracked `.deps/` directory at the commits pinned in `native-dependencies.json`, then runs `zig build`. No sibling checkout is needed, and none is read or modified. Arguments go to `zig build`:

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

Missing state is read from the upstream RPC; writes and mining stay local. Add `--fork-follow` to move the fork base to each new upstream head and replay local transactions on top. `--datadir` cannot be combined with forking.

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
| `--p2p-port`, `--bootnodes`, `--max-peers` | Turns on devp2p: discv4 discovery, RLPx, and eth/68 header, body, receipt, and transaction exchange. P2P is off unless one of these is set |
| `--datadir` | Persists state and the canonical chain in a write-ahead log and reloads them on restart |

Public-network sync is not validated yet; see [Status](#status). Custom networks use `--chain-id` with `--genesis` and explicit `--bootnodes`.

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
| WebSocket | Same port as HTTP. `eth_subscribe` supports `newHeads`, `logs`, and `newPendingTransactions` in trusted mode |
| `eth_*` | Reads, filters, `eth_getProof`, `eth_feeHistory`, `eth_simulateV1`, `eth_createAccessList`, raw and managed-wallet transaction submission |
| Tracing | `debug_traceTransaction`, `debug_traceBlockByNumber`, and `debug_traceBlockByHash` with the struct logger or `callTracer`; `debug_traceCall` with the struct logger; `debug_getRaw*`. No `prestateTracer`, JavaScript tracers, or `trace_*` |
| Dev controls | `anvil_*`, `hardhat_*`, `evm_*`, and `zevm_*`: impersonation, snapshots, state overrides, time travel, mining control, runtime fork reset |
| `txpool_*`, `net_*`, `web3_*`, `admin_nodeInfo` | Pool inspection, peer count, client version, node identity |
| Engine API | `engine_newPayloadV1`-`V5`, `engine_forkchoiceUpdatedV1`-`V4`, `engine_getPayloadV1`-`V6`, payload bodies, blobs, and capability exchange, on a separate JWT-authenticated port |
| Hardforks | Frontier through Osaka, including the EIP-7892 blob-parameter schedule |

The exact method list, parameters, and error codes are in [docs/specs/json-rpc-contract.md](./docs/specs/json-rpc-contract.md). [Method Support By Mode](./docs/concepts/method-support-by-mode.mdx) shows which mode serves what. There is no IPC transport.

<!-- COORDINATOR: benchmark summary and link go here; performance tables are owned by the bench lane. -->

## Embed It

| Target | Entry point |
| --- | --- |
| Node.js | `NativeNode` and `LightClient` from `@evmts/zevm` |
| Browser | `createWasmBackend` and `createWasmLightClient` from `@evmts/zevm/browser` |
| C | [`include/zevm.h`](./include/zevm.h); `zig build c-ffi` writes `libzevm.a`, a shared library, and the header under `zig-out/` |
| Zig | `src/root.zig`: `Node`, `DefaultNode`, and in-process execution extensions (`src/exex.zig`) |

## Documentation

The docs are authored under [docs/](./docs/) and published at <https://zevm.sh/docs>. Start with:

- [Installation](./docs/quickstart/installation.mdx), [Run Trusted Mode](./docs/quickstart/run-trusted-mode.mdx), [Forked Dev Node](./docs/quickstart/forked-dev-node.mdx), [Run Light Mode](./docs/quickstart/run-light-mode.mdx)
- [Trusted-Mode Configuration](./docs/reference/configuration/trusted-mode.mdx) and [Light-Mode Configuration](./docs/reference/configuration/light-mode.mdx): every flag and config-file key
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

ZEVM has 50 native `std.testing.fuzz` targets across consensus, EVM execution, state and MPT proofs, KZG blobs, JSON-RPC, the Engine API, the light client, and config, CLI, and genesis parsing, plus C ABI fuzz targets under `zig build fuzz-c-abi`:

```bash
zig build fuzz -Dfuzz-filter="rpc"
./tools/fuzz_ubuntu.sh --list
./tools/fuzz_ubuntu.sh --optimize ReleaseSafe --seconds 30 --jobs 8
```

Coverage-guided `--fuzz` runs on Linux; `tools/fuzz_ubuntu.sh` syncs the checkout to a Linux host from macOS.

Behavior changes are docs-first: update `docs/specs/prd.md` and `docs/specs/json-rpc-contract.md` before landing code that changes startup, runtime modes, JSON-RPC behavior, release metadata, the C ABI, or npm distribution. The process is in [docs/specs/docs-first-process.md](./docs/specs/docs-first-process.md).

See [CONTRIBUTING.md](./CONTRIBUTING.md) for the local workflow, native dependency handling, release gates, C ABI, and npm package notes, and the [submodule update policy](./docs/reference/submodule-update-policy.md) for the fixture inputs `zig build verify` needs.

## npm release

Run `gh workflow run release.yml --ref main` to build all 11 platform addons and the browser WASM, validate their tarballs, and test installation. The workflow retains the 12 tarballs as the `npm-tarballs` artifact. To publish, dispatch with `-f publish=true` or push the matching version tag (for this release, `v0.1.0`) at the tip of main. Publication requires successful CI on that commit and uploads the platform packages first.

Configure the npm trusted publisher on each package for `evmts/zevm`, workflow `release.yml`, environment `npm`. For bootstrap, the environment can supply an npm granular publish token as `NPM_TOKEN`. The publisher checks registry integrity before resuming a partial publication.

## License

[MIT](./LICENSE)
