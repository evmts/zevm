# Execute local zEVM blocks on an Apple GPU

A trusted, in-memory development node can use Guillotine Metal for mining,
`testing_buildBlockV1` and local `engine_getPayload` previews. Choose execution
or shadow comparisons. Both default to off. Block import, light clients and
individual `eth_call` requests stay on their existing paths.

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
zig build test-lib -Dgpu-metal=true -Dtest-filter='GPU '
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
Metal memory during comparison. Execution mode copies logs into a batch
arena before the callback returns. No borrowed pointers escape. The original scalar-only `zevm_metal_finish_v1` still works.

To check the ABI alone, run the randomized transfer and refusal cases
(seed 901) across Cancun, Prague and Osaka with zEVM's Zig. The same test
also covers LOG1, return, revert, halt, repeated submissions and a mismatched
receipt count. It checks a persistent session with identical account addresses
but changing nonces, code and storage, then changes the address order. Each
case checks gas, status and log count. LOG1 also checks the emitter, topic
and payload. A reverted log must never reach the callback. The suite also
crosses the 256- and 512-transaction boundaries, forces a fee overflow,
then checks a memory-expanding contract on the recovered session.

```sh
zig test -lc -lobjc -framework Metal -framework Foundation .deps/metal/libzevm_metal.a \
  --dep abi -Mroot=tools/metal/abi_test.zig -Mabi=src/gpu_abi.zig
```

Use the GPU toolchain to check session capacities, dispatch widths and
scratch allocation on the device after building the archive.

```sh
gpu=.deps/guillotine-metal/tools/gpu-evm
"$GPU_ZIG" test -lc -lobjc -framework Metal -framework Foundation .deps/metal/metal.o \
  --dep gpu --dep abi -Mroot=tools/metal/bridge.zig --dep metallib \
  "-Mgpu=$gpu/gpu.zig" -Mmetallib=.deps/metal/engine.metallib -Mabi=src/gpu_abi.zig
```

## Execute contract calls

Save this configuration as `gpu.json` and run `./zig-out/bin/zevm --config gpu.json`.

```json
{"mode":{"trusted":{"inMemory":true,"gpuExecute":true}}}
```

The node keeps batches below 256 contract calls on the CPU. Plain transfers
do not count toward the threshold. Set `gpuMinCalls` in `mode.trusted` to a
value from 1 through 65,536 to tune it. Use 1 to exercise a single call.
For example, a one-transaction automined block otherwise stays on CPU.

This experimental mode trusts the device for EVM execution on a local chain.
Do not use it for consensus validation or untrusted workloads. Choose only
one GPU mode. The node rejects conflicting settings, missing Metal support,
disk or fork state, external EVMs and custom post-quantum precompiles.

* For Cancun, Prague and Osaka the builder snapshots the complete local state
  after system calls. It sends legacy, access-list and dynamic-fee transactions
  in order. A batch must contain a contract call. Plain transfers in that
  batch retain the CPU transfer shortcut.
* Each contract can use calldata, arithmetic, memory, hashing, jumps, its own
  storage, logs, returns and reverts. The admission scan checks the entire
  bytecode, skipping PUSH data. A creation, nested call, delegation, external
  account inspection, precompile, SELFDESTRUCT, unknown instruction or
  unsupported transaction sends the entire block to CPU. Even unreachable
  instructions or compiler metadata can cause this conservative fallback.
  Tracing also uses CPU.
* Straight-line batches use the prebuilt Metal interpreter. If a program
  contains a jump, the engine may compile hot contracts. First compilation
  can take seconds. Warm runs of a repeated contract can be much faster.
* The normal processor checks each transaction, charges fees, increments
  nonces and builds receipts. A Metal message supplies status, final gas and
  logs without rerunning contract code. The host transfers value on success.
  The builder imports only changed slots for writable targets, including
  clears, before withdrawals and post-block system calls. It computes all
  roots on CPU. Previews and rejected blocks use normal checkpoint rollback.
* A refusal, missing result, invalid gas range or failed readback before
  settlement uses CPU. If candidate filtering changes the batch or receipt
  accounting disagrees, zEVM rolls the attempt back and retries the original
  candidates on CPU. A device bug that produces plausible but incorrect
  results can escape these checks. Use shadow mode for comparisons.
* Zig callers can enable `NodeConfig.gpu_execute`. The shared session at
  `runtime.gpu_shadow.?` records `executed` (contract messages consumed by
  successful builds, including previews) and `fallbacks` (batches).
  The `checked` and `mismatches` counters belong to comparison mode.
  Set `NodeConfig.gpu_min_calls` to change the threshold. Low-level
  `block_builder.MetalSession` callers can set `min_calls` directly, with
  a default of 1. Rebuild the archive for `zevm_metal_submit_v2` and
  `zevm_metal_storage_v1`.

## Benchmark CPU and GPU block building

Run these commands after building the archive.

```sh
zig build bench-block-builder -Dgpu-metal=true -Doptimize=ReleaseFast -- --metal 2>block.log
sed -n '/^backend,/,$p' block.log > block.csv
python3 tools/metal/block_stats.py < block.csv
```

The same ReleaseFast executable calls `buildBlockWithOptions` with Metal
disabled for CPU-only runs and an execution session for GPU runs.
Both use the same Cancun context, 60 million gas limit, bytecode and
calldata. Independent funded senders call one contract. The fixture starts
with a fresh identical state per block. Setup, network I/O, signing, sender
recovery and result destruction are outside the timer. The timer includes
state snapshot, upload, dispatch, compilation, readback, gas accounting,
receipts, bloom and root computation. A session persists across blocks.
This low-level benchmark lowers the minimum to one to expose crossover costs.

Each workload emits one 32-byte log per transaction. The log case only emits
the input. Storage also writes the input to a slot keyed by the caller.
Compute performs 1,024 multiply-add loop iterations. Hash chains 128
KECCAK256 calls over 1 KiB. The benchmark rejects failed transactions,
fallbacks, incomplete execution and discrepancies in gas, bloom, state
root, receipts root or transactions root. It alternates which path goes
first, records two warmup pairs and uses ten measured pairs per case.

### M4 Pro results

On a shared Apple M4 Pro Mac mini with 64 GiB, macOS 26.6.2, Zig 0.15.2
and GPU Zig 0.17.1, all 288 pairs across [run 1](block-m4pro.csv) and
[run 2](block-m4pro-repeat.csv) matched. Metal supplied 74,496 contract
results with zero fallbacks. These synthetic blocks measure parallel calls
to a single contract. They do not predict throughput for general blocks.

Times are warm median milliseconds for run 1. Each speedup is the median of
the paired CPU/Metal ratios, with the middle 50% in parentheses for run 1.
The script also prints nearest-rank p95, the maximum of ten measured samples.

| Workload | Calls | CPU ms | Metal ms | Run 1 speedup (Q1–Q3) | Run 2 speedup |
| --- | ---: | ---: | ---: | ---: | ---: |
| Log | 8 | 0.16 | 0.94 | 0.17× (0.13–0.18) | 0.11× |
| Log | 256 | 3.29 | 4.29 | 0.75× (0.73–0.84) | 0.68× |
| Log | 512 | 6.69 | 7.64 | 0.92× (0.84–0.94) | 0.99× |
| Storage | 8 | 0.11 | 1.29 | 0.08× (0.08–0.09) | 0.08× |
| Storage | 256 | 4.11 | 5.02 | 0.83× (0.78–0.87) | 0.79× |
| Storage | 512 | 8.62 | 8.97 | 0.98× (0.94–1.04) | 0.90× |
| Compute | 8 | 0.22 | 7.04 | 0.03× (0.03–0.03) | 0.04× |
| Compute | 256 | 6.57 | 4.61 | 1.53× (1.25–1.64) | 1.60× |
| Compute | 512 | 15.14 | 7.43 | 1.99× (1.86–2.29) | 2.42× |
| Hash | 8 | 4.47 | 12.99 | 0.35× (0.34–0.38) | 0.22× |
| Hash | 256 | 147.74 | 26.60 | 5.79× (4.36–6.97) | 6.18× |
| Hash | 512 | 301.18 | 30.08 | 9.98× (7.76–12.33) | 9.86× |

Cold costs matter. The first eight-call log block took 152 ms on Metal in
run 1. The first 256-call compute block took 4.22 seconds with compilation
and 8.47 ms on the repeat run. The straight-line hash case took 33.90 ms
and 40.07 ms on its first 256-call blocks. Keep CPU execution for small
batches, cheap calls and one-off workloads where compilation dominates.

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
`GPU shadow matched 1 transactions (status, gas, logs)`. Zig callers can set
`NodeConfig.gpu_shadow = true` and inspect `runtime.gpu_shadow.?` for
`checked` (transactions), `skipped` and `mismatches` (batches). These counters
include every preview, even if the same transactions are later mined.

An ordinary build returns `GpuMetalNotBuilt` on explicit opt-in. Use the
build command above or remove the setting. A fork, persistent datadir, light
node, external EVM, or custom post-quantum precompiles cannot supply the
supported execution environment. Use a plain in-memory dev chain. To turn
off the checks, remove `gpuShadow` or set it to false and restart. To remove
the Metal dependency entirely, rebuild with `zig build`. No storage
migration is required.

## What shadow mode checks

- Mining, `testing_buildBlockV1` and local `engine_getPayload` builds submit
  the batch after pre-transaction system calls on the selected parent state.
  Previewing a payload leaves the chain head, state and transaction pool intact.
  Each batch uses the selected Cancun, Prague or Osaka fork, parent-first hashes,
  complete cached accounts, bytecode, nonzero storage and ordered transactions.
  Legacy, access-list and dynamic-fee transactions are supported.
- Metal runs alongside CPU execution, withdrawals, system calls and root
  computation. The builder waits for Metal only after CPU validation and
  result allocation succeed. Each batch reloads state and encodes fresh
  transactions. An explicit engine rollback leaves the session usable.
  Device failures and invalid receipts discard the session.
- The engine rounds batch capacity up to a power of two between 256 and
  65,536 transactions. A larger batch within that capacity reuses
  the engine. A fork change or a batch beyond capacity opens a new session.
  Each lane class allocates scratch for at most that many lanes. A dispatch
  has at most one group per transaction, and rounding up to 32 threads
  still fits. Stack, memory, step and retry limits per lane stay unchanged.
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
  post-state and receipt roots are outside this check. Imported blocks
  (including `engine_newPayload`), light clients and individual `eth_call`
  requests stay outside the hook. See [known GPU limitations](https://github.com/evmts/guillotine/blob/0495080a35e55fae33801c65f434ca6b575a2f0f/tools/gpu-evm/STATUS.md).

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

## Measure session growth

After building the archive, run the same log workload with a fixed 270-account
snapshot. Both submissions at each size check gas, status and all log contents.
The first includes any engine rebuild. The second repeats the exact batch.
The benchmark warms up at 256 and 257 transactions, then measures each size
from 258 through 269. This isolates repeated growth inside one capacity range.

```sh
zig run -O ReleaseFast -lc -lobjc -framework Metal -framework Foundation \
  .deps/metal/libzevm_metal.a --dep abi -Mroot=tools/metal/log_bench.zig \
  -Mabi=src/gpu_abi.zig -- --growth > growth.csv
```

On a busy M4 Pro Mac mini, the [48 pairs](growth-m4pro.csv) compare this
benchmark linked with the [previous bridge](https://github.com/evmts/zevm/blob/99a84ad2c51019fe08bca0e5d8c28c208e4f9305/tools/metal/bridge.zig)
and the new one. Both used the same pinned Guillotine kernels and ReleaseSafe
archives. Four runs alternated which build went first. Times below are
medians in milliseconds with the middle 50% in parentheses.

| Submission through log checks | Previous | New |
| --- | ---: | ---: |
| First at each larger size | 564.2 (511.2–655.9) | 22.6 (13.8–33.7) |
| Repeat at the same size | 27.3 (13.5–39.5) | 24.8 (16.0–31.4) |

The previous bridge recreated the engine at each new size. The new one
reused a 512-transaction session after the second warmup. For a session
with capacity 256, the device reserved 8.16 MiB of class-0 scratch for
256 lanes, down from 260.25 MiB for 8,192 lanes. This measures one scratch
class, excluding state and other buffers. Fixed-size results were noisy.
These measurements do not establish a change in node throughput.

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
