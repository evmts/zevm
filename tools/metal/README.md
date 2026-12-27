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
jj --repository .deps/guillotine-metal new 0495080a35e55fae33801c65f434ca6b575a2f0f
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

Rebuild older archives. This version requires
[`View.logIterator`](https://github.com/evmts/guillotine/blob/0495080a35e55fae33801c65f434ca6b575a2f0f/tools/gpu-evm/README.md#reading-receipts-without-allocating)
and exports `zevm_metal_finish_logs_v1`. The bridge validates receipt bounds,
log framing and applicable chunk totals before visiting logs. It converts
up to four topics per event to wire order on the stack. Payloads stay in
Metal memory and the CPU compares them during the callback. No borrowed
pointers escape. The original scalar-only `zevm_metal_finish_v1` still works.

To check the ABI alone, run the randomized transfer and refusal cases
(seed 901) across Cancun, Prague and Osaka with zEVM's Zig. The same test
also covers LOG1, return, revert, halt, repeated submissions and a mismatched
receipt count. It checks a persistent session with identical account addresses
but changing nonces, code and storage, then changes the address order. Each
case checks gas, status and log count. LOG1 also checks the emitter, topic
and payload. A reverted log must never reach the callback.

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
`GPU shadow matched 1 transactions (status, gas, logs)`. The test above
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
- The pinned [snapshot loader](https://github.com/evmts/guillotine/blob/0495080a35e55fae33801c65f434ca6b575a2f0f/tools/gpu-evm/MEV.md#snapshot-loading-and-the-compact-profile)
  can keep the address index on a healthy engine if the account count and
  every address in order still match. You still supply a complete snapshot.
  Balances, nonces, storage and code come from that snapshot. A reordered
  address list or recovery from an error requires a fresh index. This
  optimization needs no additional configuration.
- Empty batches do no GPU work. Unsupported input, device errors and batches
  with CPU-filtered candidates are skipped with a warning. A receipt mismatch
  logs the first differing index. If the CPU rejects the block, it rolls back
  normally and the pending GPU session is discarded.
- Each receipt must match success, gas and the complete ordered logs
  (emitter, topic order and data bytes). Return bytes, created addresses,
  post-state and receipt roots are outside this check. Imported
  blocks, light clients, individual RPC calls and the Engine API do not
  use this mining hook. See [known GPU limitations](https://github.com/evmts/guillotine/blob/0495080a35e55fae33801c65f434ca6b575a2f0f/tools/gpu-evm/STATUS.md).

For repeated fixed-input simulations use the separate
[synthetic MEV benchmark](https://github.com/evmts/guillotine/blob/0495080a35e55fae33801c65f434ca6b575a2f0f/tools/gpu-evm/MEV.md).
Its candidates per second measure a different workload from node throughput.

## Measure log comparison

After building the archive, use Zig 0.15.2 to time submission through
completion, including the callback. Each transaction emits a LOG4 with
31 bytes of data and an empty LOG0. Each pair uses identical inputs and
alternates which path runs first. The benchmark drops two warmup pairs
and checks gas, status, log counts and the streamed contents.

```sh
zig run -O ReleaseFast -lc -lobjc -framework Metal -framework Foundation \
  .deps/metal/libzevm_metal.a --dep abi -Mroot=tools/metal/log_bench.zig \
  -Mabi=src/gpu_abi.zig > log-pairs.csv
```

In [one M4 Pro run](log-m4pro.csv), the median ratio of full log time to
scalar time was 1.055, 0.984 and 0.980 for 1, 64 and 512 transactions
respectively (12 pairs each). The machine was under load. These small
differences do not establish a speedup or measure node throughput.

## Measure CPU state preparation

Before each local block, the shadow copies all addresses in the account, code
and storage caches. If both side caches are empty, one loop copies account
addresses, balances and nonces without looking up code or storage. It emits account entries first, then code entries missing
from accounts, then storage entries missing from both. Empty storage maps still
contribute an address. Zero-valued slots are omitted. Each nonempty slot list
is allocated at its exact live length. The bridge consumes borrowed code before
returning from submit. No cache pointers survive submission.

Run these checks from the repository root with Zig 0.15.2, Bitwuzla and Z3.
They work without Metal. The first test uses the previous temporary address map as a
differential oracle and exercises allocation failures. The SMT suite checks the
per-address partition, slot filter and index bounds under immutable map
iteration. It also checks the log cursor bounds and rejection of missing,
extra or out-of-order events for each step, assuming valid borrowed memory.
The Zig tests cover field comparisons, serialization and Voltaire caches.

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

[Earlier pairs](snapshot-m4pro.csv) from a 14-core M4 Pro Mac mini, Zig 0.15.2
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

### Accounts-only comparison

[Linux x86-64 timings](snapshot-linux.csv) isolate the empty-cache change.
The reference was [the previous collector](https://github.com/evmts/zevm/blob/87c711c139fccb1763c8add19e58655eb8d3aead/src/gpu_snapshot.zig)
in place of `Fixture.reference`, with 38 pairs per size and shape. Both
collectors ran in the same Zig 0.15.2 ReleaseFast binary in Cloudflare.
After two warmups, seeds 903–938 gave median speedups of **3.34×, 2.90×
and 2.00×** for 64, 1,024 and 16,384 accounts. Other shapes ranged from
0.99× to 1.06×. Arena capacity was unchanged. A separate ReleaseSafe run
matched the original address-union oracle on seeds 321000000–321999999.
These host timings exclude Metal and block execution.
