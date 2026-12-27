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
jj --repository .deps/guillotine-metal new bfe668ebeeb4bc0dc72b85f62654df5928434d59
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

This revision includes the [Metal precompile output fix](https://github.com/evmts/guillotine/commit/bfe668ebeeb4bc0dc72b85f62654df5928434d59).
If you built an earlier archive, update the GPU checkout and rebuild both
the archive and zEVM. The shadow checks status, gas and log count, so it
can miss incorrect return bytes when those three values agree.

The bridge requires Guillotine's `Engine.checkedView`. It checks receipt bounds,
log framing and applicable chunk totals while the Metal buffers are live.
Only the success flag, gas used and log count cross the ABI. No pointers to
borrowed data escape the call. This avoids allocating full receipts and
copying log payloads and return data. The CPU remains authoritative.
See the [host projection benchmark](https://github.com/evmts/guillotine/blob/bfe668ebeeb4bc0dc72b85f62654df5928434d59/tools/gpu-evm/BENCHMARK.md#receipt-projection).

To check the ABI alone, run the randomized transfer and refusal cases
(seed 901) across Cancun, Prague and Osaka with zEVM's Zig. The same test
also covers LOG1, return, revert, halt, repeated submissions and a mismatched
receipt count. It checks a persistent session with identical account addresses
but changing nonces, code and storage, then changes the address order. Each
case checks the exact gas, status and log count.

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
- The pinned [snapshot loader](https://github.com/evmts/guillotine/blob/bfe668ebeeb4bc0dc72b85f62654df5928434d59/tools/gpu-evm/MEV.md#snapshot-loading-and-the-compact-profile)
  can keep the address index on a healthy engine if the account count and
  every address in order still match. You still supply a complete snapshot.
  Balances, nonces, storage and code come from that snapshot. A reordered
  address list or recovery from an error requires a fresh index. This
  optimization needs no additional configuration.
- Empty batches do no GPU work. Unsupported input, device errors and batches
  with CPU-filtered candidates are skipped with a warning. A receipt mismatch
  logs the first differing index. If the CPU rejects the block, it rolls back
  normally and the pending GPU session is discarded.
- The comparison checks success, gas and log count in order. It does not
  certify log contents, post-state, receipts roots or consensus. Imported
  blocks, light clients, individual RPC calls and the Engine API do not
  use this mining hook. See [known GPU limitations](https://github.com/evmts/guillotine/blob/bfe668ebeeb4bc0dc72b85f62654df5928434d59/tools/gpu-evm/STATUS.md).

For repeated fixed-input simulations use the separate
[synthetic MEV benchmark](https://github.com/evmts/guillotine/blob/bfe668ebeeb4bc0dc72b85f62654df5928434d59/tools/gpu-evm/MEV.md).
Its candidates per second measure a different workload from node throughput.

## Measure CPU state preparation

Before each local block, the shadow copies all addresses in the account, code
and storage caches. It emits account entries first, then code entries missing
from accounts, then storage entries missing from both. Empty storage maps still
contribute an address. Zero-valued slots are omitted. Each nonempty slot list
is allocated at its exact live length. The bridge consumes borrowed code before
returning from submit. No cache pointers survive submission.

Run these checks from the repository root with Zig 0.15.2, Bitwuzla and Z3.
They work without Metal. The first test uses the previous temporary address map as a
differential oracle and exercises allocation failures. The SMT suite checks the
per-address partition, slot filter and index bounds under immutable map
iteration. The Zig tests also cover serialization and actual Voltaire caches.

```sh
zig test --dep snapshot -Mroot=tools/metal/snapshot_bench.zig -Msnapshot=src/gpu_snapshot.zig
zig build test-lib -Dtest-filter='GPU shadow snapshot'
python3 verify/smt/run_smt_suite.py --check --solver auto
mkdir -p zig-out
zig build-exe -O ReleaseSafe -lc -femit-bin=zig-out/snapshot-check \
  --dep snapshot -Mroot=tools/metal/snapshot_bench.zig -Msnapshot=src/gpu_snapshot.zig
zig-out/snapshot-check --verify 27100000 1000000
```

To time only the snapshot operation, run the paired benchmark. Every fixture
is compared before timing. It alternates the order of old and new code, drops
two warmup pairs and emits 12 matched pairs per size and shape. Both timings
include arena creation and teardown. Arena capacity is reserved bytes, not
process RSS. The address column counts generated addresses, including those
with no cache membership in the mixed case.

```sh
mkdir -p zig-out
zig build-exe -O ReleaseFast -lc -femit-bin=zig-out/snapshot-bench \
  --dep snapshot -Mroot=tools/metal/snapshot_bench.zig -Msnapshot=src/gpu_snapshot.zig
zig-out/snapshot-bench > zig-out/snapshot.csv
```

For each shape and size, take the median of the paired ratios
`reference_ns / candidate_ns`. The reference reproduces the address union
from [99977208](https://github.com/evmts/zevm/commit/999772089166ad53aa1094702b28e38f9dad5a46).
This benchmark excludes transaction encoding, GPU dispatch, device execution
and CPU mining. Its speedups apply only to snapshot preparation.

### M4 Pro diagnostic run

[Raw pairs](snapshot-m4pro.csv) from a 14-core M4 Pro Mac mini, Zig 0.15.2
ReleaseFast, seeds 903–914. Concurrent builds made this a busy-host run.
Each cell is the median of 12 paired wall-time ratios. The memory column
shows median arena KiB at 16,384 generated addresses.

| Cache membership | 64 | 1,024 | 16,384 | Arena KiB before → after |
| --- | ---: | ---: | ---: | ---: |
| Accounts only | 6.03× | 7.19× | 11.30× | 5,841 → 2,304 |
| Random subset of each cache | 1.84× | 1.84× | 1.69× | 5,552 → 3,412 |
| Every address in all three | 1.37× | 1.36× | 1.59× | 11,949 → 5,088 |
| Exactly one cache per address | 2.41× | 2.64× | 3.73× | 5,841 → 3,232 |

The separate ReleaseSafe run matched the reference on 1,000,000 generated
snapshots, seeds 27,100,000 through 28,099,999. These cases use up to 96
generated addresses and compare account fields, code and every live slot,
independent of account order.
