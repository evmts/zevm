# Spending CPU on native compilation

ZEVM’s Ethereum mainnet baseline at `cde4f9e5` uses Guillotine’s cold execution tier and caches fused dispatch schedules. Its `EvmTypeFor` leaves `enable_jit` at the pinned Guillotine default of `false`. That makes native **compile CPU zero** for this configuration. Decoding and analyzing bytecode still consumes CPU. A node compiled with Zig `ReleaseFast` is a native executable regardless of whether it compiles contracts at runtime. [ZEVM mainnet EVM configuration](https://github.com/evmts/zevm/blob/cde4f9e5d80a789cf6a46a50cdf1bce39efef600/src/guillotine_backend.zig#L722) · [Pinned Guillotine configuration](https://github.com/evmts/guillotine/blob/840f87e62085cdc1489a619b142b399d15ebc988/src/evm_config.zig#L268)

## What real mainnet contracts cost

![Median elapsed time to execute 100 mainnet blocks with four JIT policies, starting cold and then repeating the blocks](../../../docs/public/diagrams/jit/mainnet-jit-replay.png)

Ethereum mainnet blocks **26,498,000–26,498,099** contain 29,560 transactions and 2,973,053,521 gas. We replayed their transaction workloads from captured prestate using the Guillotine revision pinned by ZEVM. The harness checks each transaction’s receipt status and gas, and each JIT configuration’s resulting account, storage and code state against the serial interpreter. This experiment times the EVM with in-memory state. Disk reads, block validation, durable persistence, and Engine API delivery belong to the separate full-client EXPB run. [Pinned fixture manifest](https://github.com/evmts/guillotine/blob/840f87e62085cdc1489a619b142b399d15ebc988/bench/blocks/manifest.json)

Each process had one EVM execution thread and affinity to one logical CPU on each of two different physical cores of a shared GCE Xeon Platinum 8481C. We rotated policy order across four rounds. Synchronous compilation and the background 3× setting admit a contract after its accumulated interpreted time reaches three times its estimated compile cost. The background 0.2× setting admits it sooner. Each repeat pass reuses the first pass’s code cache. Real traffic keeps moving through new blocks, so the cold pass and its second half answer a different question from replaying the same blocks twice. [Per-run timing records](../jit-study/two-core-timing.json)

![Measured JIT analysis and code-generation CPU compared with remaining process CPU on the first mainnet pass](../../../docs/public/diagrams/jit/mainnet-jit-cpu.png)

The conservative background policy spent **22 ms** on native analysis and code generation during the cold pass, or **1.7%** of process CPU. The aggressive background policy spent **532 ms**, or **27.6%**. It used about 24 times as much compiler CPU and its median first pass took 55 ms longer. On the repeat pass it saved 16 ms of elapsed time versus the conservative policy. For a node validating new blocks alongside receipt and state-root workers, the conservative setting is the candidate to test first.

The instrumented run used Linux per-thread CPU time around x86-64 code analysis and generation. The process clock covers all threads over the same replay interval, including a final wait for any admitted background jobs. CPU spent mapping and installing code, choosing admissions, and running native programs is included in the remainder. Elapsed times in the preceding figure come from a separate uninstrumented executable. [Per-pass CPU records](../jit-study/two-core-profile.json)

### What happens when there is only one core

With the execution thread and compiler pinned to the same logical CPU, the aggressive background policy took **1.511 s** on a cold replay and **1.402 s** on the repeat. JIT off took **1.403 s** and **1.346 s**. The conservative background setting took **1.359 s** and **1.226 s**. This is a contention experiment. One core emulates a shortage of spare CPU, while a live node also incurs database waits, competing runnable work and changing cache pressure. [One-core run records](../jit-study/one-core-timing.json)

## Runtime compilation in the full clients

On the 1,000-block synthetic replay, Nethermind’s dedicated .NET tiered JIT thread used **11.33 CPU-seconds out of 82.23 process CPU-seconds (13.8%)**. This measures the background thread that compiles the client’s managed code. Synchronous compilation on other threads can add to this cost. Across all threads the CLR reported 22,369 methods compiled and 11.81 aggregate seconds spent compiling. That counter measures elapsed compilation time. The client processed the workload in 20.58 seconds including warmup. Linux samples bracketed the 968 measured iterations tightly enough to place **11.283–11.298 CPU-seconds** of that JIT thread inside the measured interval. Most of the background compilation therefore continued after warmup. [Paired diagnostic measurements](../mainnet-replay/mixed-trace-results.json)

In a separate run ZEVM used **70.97 process CPU-seconds and completed zero native contract compilations** with conservative JIT admission enabled. The four contract runtimes in this fixture were 37–118 bytes long, all below Guillotine’s 256-byte admission floor. The real-contract experiment above exercised that compiler and provides the evidence for comparing admission policies. [Replay results and executable hashes](../mainnet-replay/mixed-trace-results.json)

## Do compiled contracts survive a new Engine API connection?

We replayed eight synthetic blocks with 16 calls per block to one hot contract on Google Cloud. Reusing one HTTP connection across blocks let the native backend compile once. Opening a fresh connection for each block made eager admission compile the same contract eight times. With ordinary synchronous admission, reconnecting discarded the accumulated interpreter work and the contract never qualified for compilation.

The reviewed cache change lets the execution context retain its native Guillotine instance across connections. With a fresh connection per block, eager admission then compiled once in block 1. Ordinary admission compiled once in block 5. Both policies finished the 128-transaction replay. The binary for this diagnostic explicitly enabled native compilation. Default ZEVM still has the JIT off. The build and block-level compile counts are recorded below.

| Cache owner | Admission | Connections | Compiles in blocks 1–8 |
| --- | --- | --- | --- |
| Connection thread | Eager | Fresh per block | 1, 1, 1, 1, 1, 1, 1, 1 |
| Connection thread | Ordinary | Fresh per block | 0, 0, 0, 0, 0, 0, 0, 0 |
| Execution context | Eager | Fresh per block | 1, 0, 0, 0, 0, 0, 0, 0 |
| Execution context | Ordinary | Fresh per block | 0, 0, 0, 0, 1, 0, 0, 0 |

The builder retained the per-block counts in `~/zevm-mainnet-review/smoke-{9b5fdvr2,7xsq67tc,tkfkn574,vg9etif3}/cpu-profile.json` in table order. The cache change is in ZEVM review revision `85121b6b`. [Fixture, executable hashes and per-block counts](../jit-study/cache-lifetime.json)

## What competes for a core

![Illustrative timeline of four cores running execution, receipt hashing, state roots, prefetch and JIT compilation](../../../docs/public/diagrams/jit/worker-schedule.png)

During a block, execution needs one or more cores to make progress. Sender recovery and hashing sometimes hold up the next transaction or the response. Lookahead and native compilation can use remaining capacity. Once admitted, a compilation occupies a core until it completes or reaches a supported cancellation point. Budget that core across the whole node, including speculative workers that own their own Guillotine instances.

![Animated, illustrative four-core worker timeline with a moving time cursor](../../../docs/public/diagrams/jit/worker-schedule.gif)

In the integrated ZEVM review build, streaming receipt hashes originally ran on a dedicated thread outside the payload budget. The full-node import path now submits bounded batches to the payload’s worker pool. At a budget of one the importing thread hashes inline. The caller can also finish a pending batch when it needs the result. Cancellation and canonical roots passed the focused tests at budgets one and four and matched Nethermind on the 768-transaction fixture. When speculation or lookahead needs the complete sender array, the importer joins signature recovery before publishing any sender to a planner. With neither planner active, the execution thread can consume one recovered chunk at a time. Adaptive persistence still has a separate flush worker. Native compilation remains disabled in the default binary.

The timeline illustrates a candidate policy. Durations and colors show scheduling decisions. Timing measurements belong to the specific revision, hardware and block range that produced them.

## When compilation pays

Suppose compiling a contract takes 2 milliseconds of CPU and each later call saves 50 microseconds of execution CPU. Forty later calls recover the compiler cost. Calling the same contract forty times across worker-local caches only recovers that cost if the resulting program is reused. Queue delay also matters. A compiler holding a core needed to finish the current block can increase time to VALID even if the code eventually saves CPU.

Guillotine already provides admission based on accumulated interpreted work and measured compile cost. Compare its existing admission policy before changing thresholds. A node scheduler must also decide when an eligible compilation may take a core. Enforce a shared cap on active compiler work across EVM instances. Let required work claim an available core first. Avoid counting a blocked storage read as busy CPU. [Guillotine tier policy](https://github.com/evmts/guillotine/blob/840f87e62085cdc1489a619b142b399d15ebc988/src/jit/tier_policy.zig)

## Measuring a policy

Run the same payloads with JIT off, then with a bounded compiler allocation. Report cold and warm cache runs separately at identical core and memory limits. Begin with one compiler slot. Test an additional slot only when actual compilation demand and headroom make it a meaningful comparison.

| Measure | Interpretation |
| --- | --- |
| Native compiler CPU / total process CPU | Sum on-CPU compiler time across threads. Count synchronous compilation on the execution thread too. |
| Bytecode analysis, interpreted execution and native execution CPU | Charge these separately so compilation and execution cannot both claim the same sample. |
| Hashing, prefetch, persistence and unattributed CPU | Include other node work so compiler share has a meaningful denominator. |
| Compiles, first native reuse, native hits, unused or duplicate compiles | Show where compilation paid back and where worker-local ownership duplicated it. |
| Runnable queue delay and time waiting for I/O | Explain stalls in wall time. CPU-share totals exclude sleeping threads. |
| p99 time to VALID and throughput through a common durable checkpoint | Measure the effect on the user-facing deadline and sustained replay. |

Use per-thread CPU clocks around compiler work or on-CPU sampling with compiler symbols and sample coverage recorded. Subtract nested compiler CPU from execution if using inclusive spans. Process CPU time can exceed elapsed wall time on multicore runs. Validate all payloads and preserve raw samples and build options before publishing a winning allocation. [Mainnet replay fixture and verification](../mainnet-replay/README.md)
