# Check local zEVM blocks on an Apple GPU

Use this experimental option to compare Guillotine Metal with the CPU as a
trusted, in-memory zEVM development node mines transactions. Both the build
option and the runtime setting default to off. Only the CPU validates and
commits blocks. Running both engines and copying state adds overhead.

## Build

Use an Apple silicon Mac with macOS 15 or later, Metal 3, tier 2 argument
buffers, and Xcode with the Metal compiler. Follow the [normal installation
instructions](../../docs/quickstart/installation.mdx) for zEVM, including Zig
0.15.2, Rust, Bun, and jj. Install Zig 0.17.1 separately for Metal. Keep
0.15.2 on PATH for zEVM. Run these commands at the zEVM repository root.

```sh
bash tools/checkout-native.sh
jj git clone https://github.com/evmts/guillotine.git .deps/guillotine-metal
jj --repository .deps/guillotine-metal new e32abe18b8d9fbe3da5b7385c9731701a6371d1a
export GPU_ZIG="$HOME/.local/zig-0.17.1/zig"
bash tools/metal/build.sh .deps/guillotine-metal
zig build test-lib -Dgpu-metal=true -Dtest-filter='GPU shadow'
zig build -Dgpu-metal=true
```

Adjust GPU_ZIG to your 0.17.1 binary. The script compiles the Metal kernels,
Objective-C bridge and GPU engine into `.deps/metal/libzevm_metal.a`. It leaves
the pinned CPU dependencies alone. Rebuild the archive and zEVM together after
changing either bridge, the ABI, or the GPU sources. The first Metal run may
take a minute to compile pipelines.

To check the ABI alone, run these randomized transfer and refusal cases
(seed 901) across Cancun, Prague and Osaka with zEVM's Zig.

```sh
zig test -lc -lobjc -framework Metal -framework Foundation .deps/metal/libzevm_metal.a \
  --dep abi -Mroot=tools/metal/abi_test.zig -Mabi=src/gpu_abi.zig
```

## Turn on comparisons

Save this configuration as `gpu.json`.

```json
{
  "mode": {
    "trusted": {
      "inMemory": true,
      "gpuShadow": true
    }
  }
}
```

Run `./zig-out/bin/zevm --config gpu.json` and send a local development
transaction. With info logging, a matching block prints
`GPU shadow matched 1 transactions (status, gas, log count)`. The test above
also mines test batches through the block builder, including a reverting
contract, with no RPC requests or real funds. Zig callers can set
`NodeConfig.gpu_shadow = true` and inspect `runtime.gpu_shadow.?` for
`checked` (transactions), `skipped` and `mismatches` (batches).

An ordinary build returns `GpuMetalNotBuilt` on explicit opt-in. Use the
build command above or remove the setting. A fork, persistent datadir, light
node, external EVM, or custom post-quantum precompiles cannot supply the
supported execution environment. Use a plain in-memory dev chain. To turn
off the checks, remove `gpuShadow` or set it to false and restart. To remove
the Metal dependency entirely, rebuild with `zig build`. No storage
migration is required.

## What is checked

- The local mining path submits the block after pre-transaction system calls.
  It uses the selected Cancun, Prague or Osaka fork, parent-first hashes,
  complete cached accounts, bytecode, nonzero storage and ordered transactions.
  Legacy, access-list and dynamic-fee transactions are supported.
- Metal runs alongside CPU execution. Each batch reloads state and encodes
  fresh transactions. The engine persists across compatible blocks. Blocking
  waits limit CPU polling. The host releases per-batch buffers after use.
- Empty batches do no GPU work. Unsupported input, device errors and batches
  with CPU-filtered candidates are skipped with a warning. A receipt mismatch
  logs the first differing index. If the CPU rejects the block, it rolls back
  normally and the pending GPU session is discarded.
- The comparison checks success, gas and log count in order. It does not
  certify log contents, post-state, receipts roots or consensus. Imported
  blocks, light clients, individual RPC calls and the Engine API do not
  use this mining hook. See [known GPU limitations](https://github.com/evmts/guillotine/blob/e32abe18b8d9fbe3da5b7385c9731701a6371d1a/tools/gpu-evm/STATUS.md).

For repeated fixed-input simulations use the separate
[synthetic MEV benchmark](https://github.com/evmts/guillotine/blob/e32abe18b8d9fbe3da5b7385c9731701a6371d1a/tools/gpu-evm/MEV.md).
Its candidates per second measure a different workload from node throughput.
