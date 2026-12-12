# @evmts/zevm

ZEVM runs Ethereum bytecode using the same Zig runtime in Node.js and browsers. Node.js loads the platform-specific Node-API addon. Browsers load a WebAssembly reactor.

```sh
npm install @evmts/zevm
```

To use a locally built addon instead of the platform package, run this from the repository root:

```sh
zig build npm-smoke -Doptimize=ReleaseSafe
cp zig-out/npm/native/zevm.node npm/zevm/native/zevm.node
```

```js
import { NativeNode } from '@evmts/zevm'
const node = new NativeNode({ chainId: 31337 })
try {
  console.log(node.rpc('{"jsonrpc":"2.0","id":1,"method":"eth_chainId"}'))
} finally {
  node.close()
}
```

`rpc` accepts raw JSON and returns response JSON, or `null` for a notification. Calls are synchronous. Serialize access to each node. `close` is idempotent and subsequent RPC calls fail; garbage collection is a final fallback for releasing handles. Use TEVM's event-emitting wrapper for asynchronous serialized requests and lifecycle events.

The loader prefers an explicitly configured `ZEVM_NATIVE_PATH`, then a matching platform package, then the locally built addon. It rejects addons without execution bindings. The existing `LightClient` wrapper remains available independently.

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
| `fork: { url, blockNumber }` | Forks upstream state lazily. `blockNumber` defaults to `latest`. |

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

`createWasmLightClient` fetches `zevm-light.wasm`, a light-client-only reactor about 452 KB gzip, instead of `zevm.wasm` (about 750 KB gzip). It verifies sync committees, execution proofs, and `eth_call`/`eth_estimateGas`/`eth_createAccessList` like `zevm.wasm` in light mode, but has no trusted dev node, Engine API, mining, txpool, debug tracers, `eth_simulateV1`, forking, or blob KZG verification. Pass `{ wasm }` to load `zevm.wasm` instead.

Build locally with Zig 0.17.1 and the Rust `wasm32-unknown-unknown` target. `zig build wasm` writes `zig-out/npm/browser/zevm.wasm` and `zig build wasm-light` writes `zig-out/npm/browser/zevm-light.wasm`. Both run Binaryen `wasm-opt -Oz` (without single-caller inlining or `remove-unused-brs`, which slow the EVM interpreter in V8) when a `wasm-opt` that accepts `--skip-pass` is on `PATH`; `-Dwasm-opt=true` requires it and `-Dwasm-opt=false` skips it. `zig build wasm-opt` also writes `zig-out/npm/browser/zevm.opt.wasm`.
