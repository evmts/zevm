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
const node = new NativeNode({ chain_id: 31337 })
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

The browser runtime supports local trusted execution, manual mining, and automining, and `createWasmLightClient` runs the consensus light client over `fetch`. Only the native package provides network forks, the Engine API, and background interval mining.

`createWasmLightClient` fetches `zevm-light.wasm`, a light-client-only reactor about 463 KB gzip, instead of `zevm.wasm` (about 750 KB gzip). It verifies sync committees, execution proofs, and `eth_call`/`eth_estimateGas`/`eth_createAccessList` like `zevm.wasm` in light mode, but has no trusted dev node, Engine API, mining, txpool, debug tracers, `eth_simulateV1`, forking, or blob KZG verification. Pass `{ wasm }` to load `zevm.wasm` instead.

Build locally with Zig 0.15.2 and the Rust `wasm32-unknown-unknown` target. `zig build wasm` writes `zig-out/npm/browser/zevm.wasm` and `zig build wasm-light` writes `zig-out/npm/browser/zevm-light.wasm`. Both run Binaryen `wasm-opt -Oz` (without single-caller inlining or `remove-unused-brs`, which slow the EVM interpreter in V8) when a `wasm-opt` that accepts `--skip-pass` is on `PATH`; `-Dwasm-opt=true` requires it and `-Dwasm-opt=false` skips it. `zig build wasm-opt` also writes `zig-out/npm/browser/zevm.opt.wasm`.
