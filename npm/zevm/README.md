# @evmts/zevm

ZEVM runs Ethereum bytecode using the same Zig runtime in Node.js and browsers. Node.js loads the platform-specific Node-API addon. Browsers load a WebAssembly reactor.

```sh
npm install @evmts/zevm
```

For the source checkout, use Node.js 22.12+, Zig 0.15.2, Rust/Cargo and [jj](https://jj-vcs.dev). From the repository root, build the native addon and select it for this shell. The build script checks out the pinned native dependencies.

```sh
bash tools/build.sh npm-native -Doptimize=ReleaseSafe
export ZEVM_NATIVE_PATH="$PWD/zig-out/npm/native/zevm.node"
```

If you already have a matching addon, set `ZEVM_NATIVE_PATH` to its absolute path. In PowerShell, use `$env:ZEVM_NATIVE_PATH = (Resolve-Path ./zig-out/npm/native/zevm.node).Path` for the build above.

```js
import { NativeNode } from '@evmts/zevm'
const node = new NativeNode({ chainId: 31337 })
try {
  console.log(node.rpc('{"jsonrpc":"2.0","id":1,"method":"eth_chainId"}'))
  console.log(await node.rpcAsync('{"jsonrpc":"2.0","id":2,"method":"eth_blockNumber"}'))
} finally {
  node.close()
}
```

`rpc` accepts raw JSON and returns response JSON or `null` for a notification. It blocks the event loop until the request finishes. Use `rpcAsync` for fork requests that may wait on an upstream server. It runs on the libuv thread pool and returns a promise for the same result.

Await each request before starting the next on the same node. During a pending request, `rpc` throws and `rpcAsync` rejects with code `ZEVM_BUSY`. TEVM's wrapper adds request queueing and lifecycle events.

Calling `close()` more than once is safe. It blocks new requests immediately. An in-flight request still settles before the addon releases the node.

For a persistent node, use `createFullClient({ datadir })`. It defaults to `storageEngine: "flat_lsm"` and `allowEngineMethods: true`. Both options also accept snake_case names. For example, `createFullClient({ datadir, allow_engine_methods: false })` disables Engine methods. If you provide both spellings of either setting, the defined camelCase value wins.

Use non-negative safe integers for `fork.blockNumber` and `historyRetention`, or equivalent `bigint` values. Use an integer from 16 through 4,294,967,295 for `cacheMb` in MiB. The same bounds apply to `fork_block_number`, `history_retention` and `cache_mb`. Omit the fork height to follow the upstream default of `latest`.

The [option tests](https://github.com/evmts/zevm/blob/main/tools/node_config.test.mjs) check these bounds and which spelling wins. The [package test](https://github.com/evmts/zevm/blob/main/npm/zevm/scripts/full-client-consumer.mjs) packs the SDK and checks the `createFullClient` defaults and overrides.

The loader prefers an explicitly configured `ZEVM_NATIVE_PATH`, then a matching platform package, then the locally built addon. It rejects addons without execution bindings. The existing `LightClient` wrapper remains available independently.

## Inspect one simulation

A trusted node accepts `zevmTrace: true` on the options object passed to `eth_simulateV1`. Use a single block with a single call. The opt-in field `zevmEvaluator` identifies the actual execution path, including transfer shortcuts, even when the path has no inspector. When the selected evaluator supports inline inspection, the call result contains `zevmInspection.callTrace` and `zevmInspection.stateDiff`. The prestate includes request overrides. The poststate is captured before end-of-block operations. The simulation still rolls back.

This optional field is absent for bundles, unsupported evaluators, shortcuts and exhausted trace budgets. Enabling inspection preserves evaluator selection. A separate `debug_traceCall` can observe a different block, even when both calls return empty bytes.

`gasUsed` is the charged gas included in the receipt. `maxUsedGas` records consumption before refunds. Neither field guarantees every internal call will succeed if that value becomes the gas limit.

From a checkout with a matching built addon and reactor, check activation boundaries, transfer logs and gas accounting on both runtimes.

```sh
ZEVM_NATIVE_PATH=/path/to/zevm.node ZEVM_WASM=/path/to/zevm.wasm node npm/zevm/scripts/simulation-activation.mjs
```

The command exits nonzero on a discrepancy. Use `--control /path/to/node_modules/@evmts/zevm 0.2.0` to record a published baseline separately. A null evaluator is permitted only on the historical control. Each candidate row compares the normal result with an observed call and records the reported evaluator.

## Save a test setup and branch it in Node.js

Use this when several tests need the same initial accounts. The example saves a balance of 42 wei, changes it to 1 wei on an independent branch and reopens the original setup from disk.

**Availability.** This example uses the Node.js SDK in this checkout. Older npm releases can lack these methods. For the source build above, save the example as `npm/zevm/setup.mjs` and run `node npm/zevm/setup.mjs` from the repository root. This lets Node resolve the checkout's own `@evmts/zevm`. In a project with a release that includes the methods, save it as `setup.mjs` and run `node setup.mjs` there. Choose a working directory without an existing `setup.json`. The example refuses to overwrite it.

```js
import { NativeNode } from '@evmts/zevm'
import { readFileSync, writeFileSync } from 'node:fs'
import assert from 'node:assert/strict'

function rpc(node, method, params) {
  const reply = JSON.parse(node.rpc(JSON.stringify({ jsonrpc: '2.0', id: 1, method, params })))
  if (reply.error) throw new Error(reply.error.message)
  return reply.result
}

const address = '0x0000000000000000000000000000000000001234'
const setup = new NativeNode({ chainId: 31337, hardfork: 'cancun' })
let branch, reopened
try {
  rpc(setup, 'anvil_setBalance', [address, '0x2a'])
  writeFileSync('setup.json', setup.exportDevState(), { flag: 'wx', mode: 0o600 })

  branch = setup.branch()
  rpc(branch, 'anvil_setBalance', [address, '0x1'])
  reopened = NativeNode.fromDevState(readFileSync('setup.json', 'utf8'))

  const balance = node => rpc(node, 'eth_getBalance', [address, 'latest'])
  assert.equal(balance(branch), '0x1')
  assert.equal(balance(setup), '0x2a')
  assert.equal(balance(reopened), '0x2a')
  console.log('Saved setup.json. Original and reopened balances are 42 wei. Branch balance is 1 wei.')
} finally {
  branch?.close()
  reopened?.close()
  setup.close()
}
```

Both `branch()` and `NativeNode.fromDevState(text)` start at **block zero**. They restore the accounts returned by `zevm_dumpState` (balances, nonces, code and storage), chain ID, active hardfork and post-quantum flags. Blocks, receipts, logs, time overrides, mining settings, impersonation and snapshot IDs are omitted. Use `evm_snapshot` and `evm_revert` for rollback on the original node.

Use an in-memory `NativeNode` with automatic mining and an empty transaction pool. The supported options are `chainId`, `hardfork` and `postQuantum`. Forked nodes and disk-backed clients cannot export fixtures. Keep the SDK and native addon on the same version that wrote the file. The 8 MiB limit applies to the exact UTF-8 string, so save it without reformatting. New exports sort storage slots so that insertion order does not change the checksum. You can still open older v1 files with unsorted slots. The checksum detects accidental changes. Only load trusted fixtures and treat the account data and contract storage as private.

### Check the same sample on another machine

This repository-only test generates its own synthetic accounts and checks their exact values. **For your own files**, including `setup.json` above, use `NativeNode.fromDevState(readFileSync('setup.json', 'utf8'))` and assert the balances or code you expect. The smoke test will reject a valid setup that differs from its sample.

Use the same ZEVM revision on both machines with each machine's own native addon. From the repository root, run the following on the first machine. Help works before you build the addon.

```sh
node npm/zevm/scripts/dev-state-smoke.mjs --help
node npm/zevm/scripts/dev-state-smoke.mjs write interchange.json
```

Copy only `interchange.json` byte for byte to the second machine. Run this command there, also from the repository root.

```sh
node npm/zevm/scripts/dev-state-smoke.mjs verify interchange.json
```

Compare the two JSON reports. Their `sha256`, `version` and `abi` must match. The verifier checks this specific fixture's chain ID, hardfork, post-quantum flags, balance, nonce, code, storage and contract output, then changes a branch and checks that the reopened node stays unchanged. Running the script without arguments exercises both commands locally in separate processes.

## Browser execution

```js
import { createWasmBackend } from '@evmts/zevm/browser'

const backend = await createWasmBackend()
try {
  const response = backend.rpc(JSON.stringify({
    jsonrpc: '2.0', id: 1, method: 'eth_call',
    params: [{ data: '0x602a60005260206000f3' }, 'latest']
  }))
  console.log(JSON.parse(response).result) // 32-byte encoding of 42
} finally {
  backend.close()
}
```

The loader fetches `zevm.wasm` next to its JavaScript module. Bundlers can resolve the asset through `new URL(..., import.meta.url)`. Hosts can also pass a compiled `WebAssembly.Module` or bytes as `{ wasm }`. Pass `{ chainId }` to override 31337. Each instance owns its local chain and implements TEVM's `ZevmBackend` interface.

`NativeNode` and `createWasmBackend` take the same node options:

| Option | Effect |
| --- | --- |
| `chainId` | Chain ID. Defaults to 31337. |
| `hardfork` | Activates every fork through this one at genesis: any fork name through `amsterdam`, or `bogota` / `hegota` (Amsterdam with the EIP-8141 flag on). Unknown names fail creation. Defaults to Cancun. |
| `postQuantum.enableEip8141` | Overrides the hardfork's EIP-8141 capability flag, which `zevm_nodeInfo` reports as `postQuantum.enableEip8141`. The flag does not enable frame transactions yet: ZEVM rejects frame transactions with every setting. |
| `postQuantum.enablePqPrecompiles` | Exposes the opt-in post-quantum precompiles `0x0203` (NTT) and `0x0204` (LeanSphincs). Defaults to off. |
| `fork: { url, blockNumber, blockHash }` | Forks upstream state lazily. Omit both block fields for `latest`. Supply a hash for strict historical replay. |

### Replay one upstream block

Pass the same `fork` object to `new NativeNode({ fork })` or `await createWasmBackend({ fork })`.

```js
import { NativeNode } from '@evmts/zevm'

export async function replayBalance(url, savedHeader, address) {
  const fork = { url, blockHash: savedHeader.hash, blockNumber: BigInt(savedHeader.number) }
  const node = new NativeNode({ fork: { ...fork, cacheDir: './fork-cache' } })
  try {
    const raw = await node.rpcAsync(JSON.stringify({
      jsonrpc: '2.0', id: 1, method: 'eth_getBalance', params: [address, 'latest'],
    }))
    return JSON.parse(raw)
  } finally {
    node.close()
  }
}
```

`blockHash` is a 32-byte hex string prefixed with `0x`. ZEVM loads the header with `eth_getBlockByHash` and checks the returned hash. If supplied, `blockNumber` must match the returned height. Use a safe integer or bigint for the height. For an existing node, call `anvil_reset` with `[{ forking: { jsonRpcUrl: url, blockHash, blockNumber } }]`. Hash pinning and `follow: true` are incompatible.

The upstream must support [EIP-1898](https://eips.ethereum.org/EIPS/eip-1898) selectors. Proof, balance, nonce, code and storage reads all use `{ blockHash, requireCanonical: false }`, so a retained block can still be replayed after a reorg. This trusts the provider to honor the selector. A missing or mismatched header or an unavailable hash-scoped read returns JSON-RPC error `-32016 ForkBlockUnavailable`. ZEVM never retries by height. Reset the fork to retry a failed header lookup. Number-only forks retain their previous behavior and can mix data across a reorg.

`cacheDir` persists pinned reads on native nodes. The cache key includes the request's hash selector. Reopening the same directory at a different hash cannot reuse those responses. Wasm caches reads in memory for the node's lifetime. The embedded configuration fields are `fork_url`, `fork_block_hash`, `fork_block_number` and, on native nodes, `fork_cache_dir`.

### Browser forking

```js
const backend = await createWasmBackend({
  fork: { url: 'https://ethereum-rpc.publicnode.com', blockNumber: 21_000_000 },
})
const balance = await backend.rpc(JSON.stringify({
  jsonrpc: '2.0', id: 1, method: 'eth_getBalance',
  params: ['0xd8dA6BF26964aF9D7eEd9e03E53415D37aA96045', 'latest']
}))
```

The reactor fetches each missing account, code, and storage slot through `fetch` (or the `fetch` option) and caches it, so a repeated read returns without a request. `rpc` returns a string when it needs no upstream data and a promise when it does; requests run in call order. `anvil_reset` with `forking` also enables forking on a local backend. The upstream must allow cross-origin requests from the page.

The browser runtime supports local trusted execution, forking over `fetch`, manual mining, and automining, and `createWasmLightClient` runs the consensus light client over `fetch`. Only the native package provides the Engine API, follow-mode rebasing, and background interval mining.

`createWasmLightClient` fetches `zevm-light.wasm`, a light-client-only reactor about 452 KB gzip, instead of `zevm.wasm` (about 750 KB gzip). It leaves out the KZG setup, so calls to the point evaluation precompile (`0x0A`) fail. It verifies sync committees, execution proofs, and `eth_call`/`eth_estimateGas`/`eth_createAccessList` like `zevm.wasm` in light mode, but has no trusted dev node, Engine API, mining, txpool, debug tracers, `eth_simulateV1`, forking, or blob KZG verification. Pass `{ wasm }` to load `zevm.wasm` instead.

Build locally with Zig 0.15.2 and the Rust `wasm32-unknown-unknown` target. `zig build wasm` writes `zig-out/npm/browser/zevm.wasm` and `zig build wasm-light` writes `zig-out/npm/browser/zevm-light.wasm`. Both run Binaryen `wasm-opt -Oz` (without single-caller inlining or `remove-unused-brs`, which slow the EVM interpreter in V8) when a `wasm-opt` that accepts `--skip-pass` is on `PATH`; `-Dwasm-opt=true` requires it and `-Dwasm-opt=false` skips it. `zig build wasm-opt` also writes `zig-out/npm/browser/zevm.opt.wasm`.
