# Reproducing the JIT CPU study

Use Linux x86-64 on Google Cloud with Python 3.11+, a release build of Guillotine pinned at `840f87e62085cdc1489a619b142b399d15ebc988`, its Zig 0.17.1 and Rust prerequisites, and the pinned 100-block mainnet prestate bundle. On the benchmark builder the bundle is `~/zevm-mainnet-review/26498000-26498099.json`. Its SHA-256 is `0d5f37acd48cef2568ffa25cfcfeeb16d0c842ecd02c1531fe32e6c6876ef184`. The Guillotine fixture fetcher can regenerate the bundle using an archive execution RPC that supports the prestate tracer. [Pinned fixture instructions](https://github.com/evmts/guillotine/blob/840f87e62085cdc1489a619b142b399d15ebc988/bench/blocks/README.md)

In a clean Guillotine checkout at the pin, run `zig build bench-blocks-build -Doptimize=ReleaseFast`. Set `study` to the absolute path of this directory and `bundle` to the fixture. Each output directory below must be new.

```sh
python3 "$study/replay.py" zig-out/bin/guillotine-bench-blocks "$bundle" timing-two --cores 2
python3 "$study/replay.py" zig-out/bin/guillotine-bench-blocks "$bundle" timing-one --cores 1
```

In a separate disposable Guillotine checkout at the identical pin, apply the benchmark instrumentation and run the same four policies. This step edits the checkout’s x86-64 compiler and benchmark. Keep its executable separate from the timing build.

```sh
python3 "$study/instrument.py"
zig build bench-blocks-build -Doptimize=ReleaseFast
python3 "$study/replay.py" zig-out/bin/guillotine-bench-blocks "$bundle" profile-two --instrumented
```

Each run performs four rotated rounds of all policies. A fresh process runs a cold pass and a repeated pass. Each process verifies transaction gas and status and all JIT runs also check the final state against a serial interpreter run. The instrumented pass waits for outstanding compiler jobs at the boundary. It reports per-pass elapsed and process CPU nanoseconds, x86-64 analysis/code-generation CPU nanoseconds and invocation count. The reference replay is excluded from those samples. [Charts and interpretation](../docs/CPU-SCHEDULING.md)

## Measuring the whole ZEVM process

On Linux x86-64, build the integrated client twice from the same ZEVM and Guillotine revisions. Keep the default executable for the JIT-off run. In a disposable second checkout apply `zevm-linux-x86_64.patch` with `patch -p1` and run `zig build -Doptimize=ReleaseFast -Dcpu=znver3`. The patch enables one compiler worker per EVM, sets the admission threshold to three times the estimated compile cost, and adapts the pinned Guillotine JIT to ZEVM’s Zig 0.15.2 build. Use the verified output for the JIT-on timing run.

For compiler attribution, apply the same patch in a third checkout, run `python3 "$study/profile-zevm.py"`, and repeat the build. This executable retains symbols and frame pointers. Its x86-64 compiler records per-thread CPU nanoseconds, the thread ID, and monotonic start and finish times on completion. The report counts compiler threads and overlapping calls. Overlap includes time a compiler thread was descheduled. Pass its launcher and `--jit-profile` to the GCE round driver. The driver records the exact running executable’s SHA-256, completed compilation count and CPU time, total client CPU, and the ratio for the k6 interval including warmup. Startup and restart are outside that interval. Asynchronous calls that straddle the sample boundary are charged when their completion is logged. The process CPU denominator has kernel clock-tick resolution. The residual includes interpretation, native execution, hashing, state I/O handling, compiler work outside the measured routine and all other threads. Use the uninstrumented builds for latency and throughput comparisons. [Full-client replay procedure](../mainnet-replay/README.md)


## Comparing admission policies in the full client

The December full-node replay used the reviewed Guillotine pin `fd952c42`. For the aggressive policy, apply the same compatibility patch in a separate disposable checkout and change the single `.async_ski_mult_x10 = 30` in `src/guillotine_backend.zig` to `.async_ski_mult_x10 = 2`. This lowers the admission threshold from 3.0 to 0.2 times the estimated compilation cost. Both configurations request one background compiler per EVM instance. Compile each plain build for scores. Apply `profile-zevm.py` separately to each policy for CPU attribution, with the same target and release flags. The aggressive profile’s runtime source hash matched its scored counterpart. [Build attestation](../mainnet-replay/results/mainnet-26032571/aggressive-jit-build.json)

The harness measures thread CPU between entry and exit of `buildX86_64`. A completed call can return without installing native code. Admission, work outside this routine, installation and all other client work remain in the process CPU denominator. `measured_cpu.py` uses the monotonic timestamps and kernel process counters to bound CPU strictly within the same 112 measured blocks. Its full-window figures exclude the 16 warmup blocks. [Conservative CPU bounds](../mainnet-replay/results/mainnet-26032571/zevm-jit-profile-cpu.json) · [Aggressive CPU bounds](../mainnet-replay/results/mainnet-26032571/zevm-jit-aggressive-profile-cpu.json)

## Which compiler workers are active across blocks?

The 112 measured mainnet blocks contain one compiler TID that generated native code in 71 blocks with conservative admission and one in 110 blocks with aggressive admission. Every other TID was active in exactly one measured block. Those single-block threads accounted for 1,507 of 1,726 conservative calls (1.575 of 1.737 code-generation CPU-seconds) and 7,041 of 8,428 aggressive calls (5.666 of 6.899 CPU-seconds). All measured calls fell fully within one payload at the observed clock uncertainty.

ZEVM allocates a reusable EVM for each speculative worker in a block and destroys it when the speculative session closes. Guillotine attaches a background compiler to each cache in these JIT builds. The recorded TIDs establish when the compiler threads were active. Their identities alone cannot report which program was installed, whether two calls targeted the same hash, or whether native code ran afterward. [Thread distribution and source fingerprints](mainnet-compiler-threads.json)

Recompute the histogram using the canonical index and both recorded diagnostic directories with `python3 compiler_threads.py mainnet-block-index.json rounds/zevm-jit-profile rounds/zevm-jit-aggressive-profile`.

## Can the canonical EVM keep its JIT while workers interpret?

A 32-block synthetic Cancun chain isolates JIT ownership. Its 48 independent senders call the deployed Ethereum mainnet WETH9 runtime (3,124 bytes) in every block. The workload alternates two deposit blocks with two balance-read blocks. All 1,536 transactions execute through the Engine API. Nethermind independently imported the generated payloads and checked every canonical hash, state root and receipts root after reopening its database. Each ZEVM trial repeated those checks against a fresh store. The EXPB driver excludes four warmup blocks. The timing column includes the measured newPayload and forkchoice delivery cycles.

| ZEVM policy | Repetitions | Median Mgas/s | Median sum of newPayload over 28 blocks |
| --- | ---: | ---: | ---: |
| JIT off | 4 | 213.26 | 77.68 ms |
| Conservative JIT, ordered EVM and ephemeral workers | 4 | 181.51 | 103.79 ms |
| Aggressive JIT, ordered EVM and ephemeral workers | 3 | 183.05 | 101.87 ms |
| Conservative JIT, ordered EVM only | 3 | 211.44 | 77.81 ms |

![WETH replay medians across repeated fresh processes. Canonical-only compilation and JIT off each took about 78 ms in newPayload and 200 ms of process CPU. Enabling conservative JIT on ephemeral workers raised those medians to 104 ms and 300 ms.](../../../docs/public/diagrams/replay/jit-weth-worker-policy.png)

The worker ownership change recovered 16.5% throughput relative to conservative JIT on this contract. JIT off was 0.85% ahead of ordered-only. A single trial measured only about 0.16–0.20 seconds and shared the GCE host with other workloads. Page caches stayed warm. These numbers qualify the policy for a full mainnet replay. [Per-run values, CPU scope and executable fingerprints](weth-qualification.json)

To reproduce the ordered-only executable, start with ZEVM review commit `99299d85` and its Guillotine pin `fd952c42`. Apply `zevm-linux-x86_64.patch` and then `ordered-only.patch` in a disposable Linux checkout. Build with `zig build -Doptimize=ReleaseFast -Dcpu=znver3` using Zig 0.15.2. The ordered-only patch disables native dispatch and admission accounting only for the EVMs that a speculative session creates and destroys within one block. All controls use identical transactions, runtime code, speculation, import verification and resource limits. [Experimental owner policy](ordered-only.patch)

The qualification archive (SHA-256 `015e0aed61a026a89a231c6a0005831cddec733b67971db425ffc214e1664941`) contains the public synthetic genesis, signed payloads, forkchoice updates, input manifest and independent post-reopen commitments. Extract it to a new directory. Start each client with that genesis on chain ID 31337, Cancun from genesis, a fresh database, RPC and authenticated Engine endpoints. ZEVM used flat LSM, 256 MiB cache, adaptive persistence, storage lookahead, speculative execution and worker budget 6. Pin the client to six logical CPUs and k6 to two separate CPUs. Use the standard `mainnet-replay/run.py` with the extracted `inputs` directory, `--warmup 4`, and the client PID. Check every canonical block again after graceful stop and restart. The archived `checked-nethermind.json` contains the independent verifier’s commitment. [Public qualification inputs](weth-qualification-inputs.tar.gz) · [Engine replay driver](../mainnet-replay/run.py)
