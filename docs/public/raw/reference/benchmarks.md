ZEVM benchmarks both **end-to-end consensus-verified Engine API + JSON-RPC workloads** against **Nethermind** (primary architectural reference), **Reth**, and **Geth**, and **steady-state native Zig microbenchmarks** for every full-node storage subsystem.

Full raw JSON samples, per-round host loads, min–max spreads, and `zevm_telemetry` stage breakdowns are committed under [`bench/cross-client/results/2026-12-07-v0.2.0/report.md`](https://github.com/evmts/zevm/blob/main/bench/cross-client/results/2026-12-07-v0.2.0/report.md) (`disk-cold-r3.json`, `disk-r3.json`, and `chain-1000-results.json`).

## Ethereum mainnet block replay

On **112 measured Ethereum mainnet blocks**, Nethermind 2.3.0 sustained **185.44 Mgas/s** and the reviewed production ZEVM build sustained **85.79 Mgas/s**. The ratio of the three-run medians is **2.162×**. Both clients received six physical cores and 48 GiB, used fresh writable clones of their own parent databases, started with the OS page cache cleared, and processed 16 warmup blocks. After each cold restart the harness verified all 128 canonical headers and their state and receipts roots. The measured blocks, 26,032,587–26,032,698, contained 31,812 transactions and consumed 3,532,682,422 gas.

![Elapsed time by block and Engine method in three verified paired mainnet replays.](/docs/diagrams/replay/paired-mainnet-stock.png)

ZEVM took a median **21.70 s longer accepting payloads** and **0.13 s longer applying forkchoice** in the paired trials. Its mean occupied CPU cores over the driver interval including warmup ranged from 2.35 to 2.36, while Nethermind used 5.91 to 5.92. [Verification and per-block measurements](https://github.com/evmts/zevm/tree/codex/zevm-mainnet-replay-review/bench/cross-client/mainnet-replay#verified-head-to-head-on-ethereum-mainnet)

Three blocks repeatedly stalled on ZEVM. At heights **26,032,612, 26,032,643 and 26,032,675**, the thread returning the Engine response spent **1.00 s per block** waiting for the number of level-0 storage tables to fall, plus **0.42–0.44 s** flushing columns. Together these maintenance intervals account for **4.43 s** in the diagnostic replay. Over all 112 blocks, the two longest ZEVM stages were ordered transaction processing (**19.68 s** elapsed) and computing the state root (**14.91 s** elapsed).

![ZEVM time in each Engine stage and the breakdown of three mainnet storage stalls.](/docs/diagrams/replay/paired-mainnet-stages.png)

The diagnostic measured **110.91–111.69 CPU-seconds** for ZEVM in **41.91 s**. Nethermind used **110.52–112.46 CPU-seconds** in **18.74 s**. Both did a similar amount of CPU work on this range, but Nethermind kept almost all six cores occupied while returning payload verdicts sooner. Native timers locate ZEVM’s three stalls. The rest of the gap has multiple contributors. [Per-stage timing evidence](https://github.com/evmts/zevm/blob/codex/zevm-mainnet-replay-review/bench/cross-client/mainnet-replay/results/mainnet-26032571/paired-mainnet-stages.md)

Across the full 128-block diagnostic, ZEVM reused **14,484 of 22,179** speculative transaction results (65.3%). Earlier transactions changed an account read by 3,732 candidates and a storage slot read by another 2,725. Storage lookahead finished before **14,524 of 161,228** distinct per-block slot reads (9.0%). In 2,681 cases it had already loaded an uncached table block. This gives separate measurements of how often ZEVM can reuse a transaction and how often it can fetch a needed slot early. [Speculation and storage-lookahead counters](https://github.com/evmts/zevm/blob/codex/zevm-mainnet-replay-review/bench/cross-client/mainnet-replay/results/mainnet-26032571/zevm-optimization-counters.json)

A preliminary three-run Nethermind reference, before ZEVM’s state sync, measured 167.63 Mgas/s at the median. The table and figure for that series remain available separately. [Earlier reference measurements](https://github.com/evmts/zevm/tree/codex/zevm-mainnet-replay-review/bench/cross-client/mainnet-replay#verified-ethereum-mainnet-reference)

### Which ZEVM configuration was fastest?

| Configuration | Median throughput | Median time over 112 blocks |
| --- | ---: | ---: |
| Original ZEVM | 57.37 Mgas/s | 61.58 s |
| Reviewed, contract JIT off | **85.79 Mgas/s** | **41.18 s** |
| Reviewed, conservative JIT | 83.18 Mgas/s | 42.47 s |
| Reviewed, aggressive JIT | 81.82 Mgas/s | 43.18 s |

The six changes together raised throughput **49.5%**. Most of the elapsed time saved came from two places. Median payload acceptance fell from 53.53 to 40.32 seconds, and forkchoice fell from 7.71 to 0.52 seconds. The three source-matched JIT configurations were each scored in three uninstrumented runs. [Per-run scores, CPU, startup and I/O measurements](https://github.com/evmts/zevm/blob/codex/zevm-mainnet-replay-review/bench/cross-client/mainnet-replay/results/mainnet-26032571/zevm-policy-scores.json)

![Throughput of four ZEVM configurations and the share of process CPU measured inside native code generation.](/docs/diagrams/replay/zevm-mainnet-jit-cpu.png)

Across the 112 measured blocks, conservative admission completed **1,726 x86-64 code-generator calls** and spent **1.74 CPU-seconds** in them, **1.50–1.51%** of process CPU. Aggressive admission completed **8,428 calls** and spent **6.90 CPU-seconds**, **5.49–5.53%**. The remaining process CPU includes execution, storage, and compiler work outside that routine. The scored builds with native contract JIT enabled both took longer than the reviewed JIT-off build on this workload.

![Cumulative whole-client and x86-64 code-generation CPU through the same 112 measured Ethereum mainnet blocks.](/docs/diagrams/replay/jit-progress.gif)

Each checkpoint advances eight blocks. CPU is summed across threads, and each policy ran from a separate fresh clone. [Static end-of-run chart](/docs/diagrams/replay/jit-progress.png) · [Compiler calls and measurement boundaries](https://github.com/evmts/zevm/tree/codex/zevm-mainnet-replay-review/bench/cross-client/jit-study#comparing-admission-policies-in-the-full-client)

### CPU spent during the mainnet replay

On ZEVM, **41.4%** of measured user-mode CPU sample periods were in LSM compaction, **36.1%** in storage reads and **8.4%** in EVM/host execution after accounting for storage and precompiles separately. Workers kept running while the Engine thread was waiting. Of 375 on-CPU samples from that thread during its three long maintenance pauses, 258 landed in CRC32C. Time asleep under storage backpressure is visible in the wall-clock trace above. [Per-block data and classifier](https://github.com/evmts/zevm/tree/codex/zevm-mainnet-replay-review/bench/cross-client/mainnet-replay/results/mainnet-26032571)

![ZEVM user-mode CPU sampled in storage, EVM and other work, with time spent on the Engine thread.](/docs/diagrams/replay/zevm-mainnet-native.png)

Six RocksDB background threads used **56–58 CPU-seconds** and the dedicated .NET tiered-JIT thread used **4.9–5.1 CPU-seconds** during the 112 measured blocks in each of two instrumented runs. The whole process used **109–112 CPU-seconds** in roughly **18.74 seconds**. This JIT compiles the managed node software. Contract bytecode compilation in ZEVM is measured separately below.

![CPU on six RocksDB workers and the CLR tiered compiler, plus user-mode code samples for two Nethermind mainnet replays.](/docs/diagrams/replay/nethermind-mainnet-cpu.png)

RocksDB accounted for about 53% of the sampled user-mode CPU, with 87% of those samples on its low-priority worker pool. Its stripped private symbols leave the exact mix of background operations unresolved. The three uninstrumented runs above supply the throughput scores. [CPU attribution and recording checksums](https://github.com/evmts/zevm/blob/codex/zevm-mainnet-replay-review/bench/cross-client/mainnet-replay/results/nethermind-26032571/nethermind-mainnet-attribution.json)

## Where the two clients spend block time

Nethermind took **19.07 seconds** and ZEVM took **34.63 seconds** to replay 968 measured synthetic Cancun blocks, the medians of three trials. Both used the same six physical cores and a 48 GiB memory limit. Each replay started from a fresh database clone, ran 32 warmup blocks and verified all 1,000 canonical headers after restarting. The OS page cache stayed populated and a mainnet snapshot downloaded in the background.

![Engine API time by client and a scatter plot showing ZEVM's five periodic pauses](/docs/diagrams/replay/mixed-client-times.png)

The figure shows the third trial. Nethermind saved **11.27 seconds** in `engine_newPayload` and **4.22 seconds** in `engine_forkchoiceUpdated`. Three independent replays each showed five ZEVM pauses above half a second, near heights 191, 381, 568, 751 and 933. Their position shifted by a few blocks and sometimes crossed from payload import to forkchoice. Together those five blocks explain **2.75–2.88 seconds** of the gap per trial. Most of the difference accumulated on ordinary blocks.

With both clients limited to one physical core, the ranking reversed. ZEVM took **51.66–52.14 seconds** and Nethermind took **72.27–75.47 seconds** across two runs each. Going from one to six cores improved Nethermind’s median by **3.9×** and ZEVM’s by **1.5×**. Both configurations reproduced the same headers and roots after restart.

In the native ZEVM trace, all five long requests crossed the **128 MiB** threshold for the database’s in-memory write table. Each time the thread serving the Engine request flushed the table’s columns. On that thread maintenance took **529–546 ms** including **488–503 ms** flushing columns, and ran zero foreground compactions. Across all 968 measured blocks, the importer also spent **4.49 seconds** waiting at the point that collects recovered transaction senders (**0.72 seconds** of caller CPU) and **15.23 seconds** in the ordered transaction loop (**12.90 seconds** of caller CPU). Other threads can use CPU during either interval.

A repeat captured the CPU profiler and ZEVM timing events on the same monotonic clock. During the five flushes, **556 of 728 user-mode CPU samples (76.4%)** on the request thread landed in the CRC32C routine that checksums sorted-table blocks. This percentage describes on-CPU work inside those five maintenance intervals.

In a separate diagnostic replay, Linux recorded **1,328** ZEVM file-sync calls and **427** Nethermind file-sync calls across all 1,000 blocks. At least one client thread was inside a file-sync syscall for **2.90 seconds** on ZEVM and **1.02 seconds** on Nethermind. These intervals can overlap useful work on another thread. The measured diagnostic replay took 35.71 seconds on ZEVM and 19.04 seconds on Nethermind. The 128-block mainnet replay uses a different parent database and workload.

Disabling Nethermind’s prewarmer increased median replay time from **19.07 s** to **21.98 s** across three runs per configuration. On ZEVM, the experimental native-code compiler completed **zero** compilations on this fixture. Its four seeded contracts contained 37, 58, 70 and 118 bytes of bytecode, all below the policy’s 256-byte admission floor. The real-block JIT study below exercises larger contracts.

The instrumented Nethermind build also shows where it overlaps work. Sender recovery ran for **6.27 s** in total, including **1.38 s** alongside block and transaction-root preparation. Its forkchoice handler spent **11.8 ms** waiting for head commit across all 968 measured blocks. Adding worker times to request latency would double-count overlapping work. The tracing runbook explains the clocks and how to follow one block through both clients.

![Nethermind sender recovery overlaps block submission, while ZEVM joins sender recovery before ordered execution in synthetic block 473.](/docs/diagrams/replay/block-473-timing.png)

Block 473 was the closest to both clients’ median payload times among 387 synthetic DeFi/ERC-20 blocks. Nethermind returned in 10.40 ms and ZEVM in 22.10 ms. The bars are measured wall-clock intervals on the same block hash, with time zero set independently for each client. Across the full 968-block measured interval, Linux CPU samples place 11.283–11.298 CPU-seconds on Nethermind’s dedicated .NET JIT thread. That thread compiles managed client code. The four small synthetic contracts all fell below Guillotine’s native JIT admission threshold.

## CPU spent compiling contracts

ZEVM’s native Ethereum configuration at `cde4f9e5` leaves the contract JIT disabled. To test what enabling it could buy, we ran the Guillotine revision pinned by ZEVM on Ethereum mainnet blocks **26,498,000–26,498,099**. Each policy executed the same 29,560 transactions from captured prestate and matched their receipt status and gas. One execution thread and up to one compiler worker shared an affinity mask covering two physical cores on Google Cloud.

![CPU spent in JIT code generation and the rest of replay, across four policies](/docs/diagrams/jit/mainnet-jit-cpu.png)

On the first pass, waiting until a contract had spent three times its estimated compile cost in the interpreter used **22 ms of compiler CPU**. Lowering that threshold to 0.2 times the estimate used **532 ms**, about **28% of total process CPU**. The more aggressive setting took **55 ms longer** on the first pass and saved **16 ms** on a repeat pass with the code cache retained. These are medians of four rounds. The timing includes in-memory EVM replay. A full-client result also needs block validation and disk-backed state on a matched database.

Cache lifetime also changes whether compilation pays off. In an eight-block Engine API test, a fresh HTTP connection per block made eager admission compile one hot contract eight times. Giving the execution context ownership of the native cache reduced that to one compilation for all 128 calls. Under ordinary admission the same change let the contract accumulate enough interpreted work to compile in block five.

![Elapsed time for cold and repeated mainnet replay under the four JIT policies](/docs/diagrams/jit/mainnet-jit-replay.png)

A node also needs cores for receipt hashing, state roots and fetching state. The animation shows a proposed schedule in which a compiler borrows spare capacity and releases it when its job finishes. Its durations are illustrative.

![Four-core animation of compilation running alongside execution, prefetch and hashing](/docs/diagrams/jit/worker-schedule.gif)

[Static schedule diagram](/docs/diagrams/jit/worker-schedule.png) · [Methodology and raw run records](https://github.com/evmts/zevm/blob/main/bench/cross-client/docs/CPU-SCHEDULING.md)

## Full-Node `flat_lsm` vs Nethermind, Reth & Geth

Recorded `2026-12-07` on bare-metal `x86_64` Linux (`nyc-01`, 48 threads, AMD EPYC 7443P) using sealed Geth `v1.17.12` `ExecutionPayloadV3` blocks against **ZEVM `v0.2.0`**, **Reth `v2.11.0`**, **Nethermind `v2.3.0`**, and **Geth `v1.17.12`**. Every client validates every block's state root, receipts root, and block hash on disk with **0-diff canonical consensus**.

> **Latest run (commit `77116d32`, binary `a95ed4f8…`, [`report.md`](https://github.com/evmts/zevm/blob/main/bench/cross-client/results/2026-12-07-77116d32/report.md)):** on 1,000 consecutive mixed blocks ZEVM is the slowest of four clients (`25.13 s`; Reth `11.48 s`, Nethermind `13.34 s`, Geth `19.96 s`) with the lowest peak memory (`666 MiB`). On 12 single-block workloads its `newPayloadV3` geomean is `634.2 MGas/s` (`1.18×` Nethermind, `1.12×` Geth, `0.56×` Reth); it beats both Nethermind and Geth on 8/12 and Reth on 0/12. It restarts fastest (`187.5 ms`).
>
> **Binary provenance of the tables below:** they were measured earlier on ZEVM binary `7f8b4639…` (commit `2ecd0f53`) on a busier host, so every client is slower there than in the latest run. Do not mix the two. The raw `disk-r3.json` and `disk-cold-r3.json` of that run predate the `networkMode` and `zevmBinarySha256` fields.

> **Fairness & transport disclosures:** All containerized clients (Nethermind, Reth, Geth) run with Linux `--network host` (`host-loopback`) alongside native ZEVM to eliminate rootless published-port proxy latency skew. Peak memory uses Linux kernel `VmHWM` (`/proc/<pid>/status`) alongside periodic `VmRSS` samples. Restart tests run with `pageCacheDropped: false` (rootless containers cannot drop kernel page cache) and are labeled **Warm-OS Restart (Page Cache Retained)**. Per-client defaults: ZEVM `flat_lsm` (`--cache-mb 2048` 1k-block / `1024` Wave-2b, synchronous finalized `fdatasync`), Nethermind (HalfPath RocksDB + .NET GC + parallel prewarming), Reth (MDBX + in-memory engine buffer + parallel prewarming + precompile cache), Geth (`--state.scheme=path --cache 4096`).

An interactive dark-editorial benchmark dashboard comparing all workloads, 1,000-block sustained execution curves, per-stage nanosecond flame bars, JSON-RPC throughput, and 0-diff `stateRoot` parity witnesses lives in [`evmts/evm-client-benchmarks`](https://github.com/evmts/evm-client-benchmarks) (`site/public/index.html`).

### 1,000-Block Consecutive Mixed-Workload Execution (`chain-1000-results.json`, On-Disk, `--network host`, 0-Diff `5/5` Checkpoints)

Replaying **1,000 consecutive Geth-sealed mixed blocks** (`14.89 GGas`, `384,400` EIP-1559 transactions across 40% DeFi ERC-20, 25% ETH transfers, 15% mixed Mainnet, 10% state-trie expansion, 5% EVM compute, and 5% uncached precompiles on a 10,000-account / 2,000-holder prestate) with full on-disk persistence and mandatory canonical `stateRoot` verification at blocks 100, 250, 500, 750, and 1,000 (`bench/cross-client/chain_1000_bench.mjs`):

| Client | Engine API Wall (Continuous) | Avg ms/blk | p50 / p99 ms | Engine API MGas/s | Peak `VmHWM` (Sampled RSS) | Final Disk | Ready | 0-Diff |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :---: |
| **Reth v2.11.0** | **13.84 s** (14.39 s) | 13.84 ms | 12.04 / 41.18 ms | **1,076.0 MGas/s** | 1,275.7 MiB (1,244.9) | **134.9 MiB** | 362 ms | 5/5 |
| **Nethermind v2.3.0 (HalfPath)** | **14.27 s** (14.85 s) | 14.27 ms | 12.54 / **38.53 ms** | 1,043.3 MGas/s | 2,949.0 MiB (2,949.0) | 261.8 MiB | 6,152 ms | 5/5 |
| **Geth v1.17.12** | **21.53 s** (22.07 s) | 21.53 ms | 19.93 / 70.14 ms | 691.6 MGas/s | **755.7 MiB** (753.7) | 899.9 MiB | 649 ms | 5/5 |
| **ZEVM `flat_lsm` v0.2.0** | **29.25 s** (29.26 s) | 29.25 ms | 23.50 / 59.72 ms | 509.2 MGas/s | 810.1 MiB (701.2) | 447.6 MiB | **181 ms** | 5/5 |

*(Engine API MGas/s divides total gas `14.891 GGas` by accumulated Engine API wall time; over continuous wall-clock time the rates are Reth `1,035`, Nethermind `1,003`, Geth `675`, ZEVM `509 MGas/s`.)*

Key sustained-chain takeaways:
- **Fastest startup, tighter tail latency than Geth, compact RAM & disk:** ZEVM `flat_lsm` starts in **181 ms** (34× faster than Nethermind, 3.6× faster than Geth), achieves **1.17× lower `p99` tail latency** than Geth (`59.72 ms` vs `70.14 ms`) and **2.0× smaller on-disk size** (`447.6 MiB` vs `899.9 MiB`), while keeping kernel peak `VmHWM` at **`810.1 MiB`** (**3.64× less RAM** than Nethermind's `2,949.0 MiB` and **1.57× less** than Reth's `1,275.7 MiB`).
- **Honest architectural gap on long warm chains:** Reth (`13.84 s`, async background MDBX persistence + parallel tx prewarming + precompile cache), Nethermind (`14.27 s`, accelerating from `24.2 ms/blk` to `7.5 ms/blk` after RyuJIT warmup at block 400+ using `2.95 GiB` RAM + parallel prewarming), and Geth (`21.53 s`, `--cache 4096`) finish 1,000 consecutive blocks faster than ZEVM (`29.25 s`), which executes transactions serially with synchronous durable `fdatasync` persistence.

### Live Ethereum Mainnet Execution Telemetry (`436.5M` Accounts, `501 GiB` Disk, `Lighthouse/v8.3.3`)

Recorded live on bare-metal `nyc-02` ([`bench/cross-client/results/mainnet-live-proof.json`](https://github.com/evmts/zevm/blob/main/bench/cross-client/results/mainnet-live-proof.json) + `mainnet-live-blocks.jsonl.gz`) on the exact final `v0.2.0` `ReleaseFast` binary (`/proc/<pid>/exe` `sha256: 22c2c6e2d78f…`, `srcTreeSha256: 7e3a41a24776…`) after full `snap/1` sync of Ethereum Mainnet (`436,510,449` accounts, `~1.55B` storage slots, `~2.7M` bytecodes) paired with `Lighthouse/v8.3.3` reporting `is_syncing: false`, `is_optimistic: false`, `el_offline: false`, `sync_distance: "0"` (`head_slot: 15821457`):

- **5,632 consecutive canonical Mainnet blocks stored** (`#26575620..#26581251`, including verbatim `#26577241 -> #26577240` `flatdb_persisted_rewound` log evidence) with **0 parent-chain breaks**, **12/12** raw-RLP `keccak256` + RLP-field + public Mainnet RPC checkpoints verified, and 18 tip heights (`#26581234..#26581251`) reached after the `22c2c6e2…` process started. The schema-v3 bundle carries no per-block execution records, so `verify_mainnet_proof.mjs` reports this 18-block range as not verified.
- **Independently checkable:** `node bench/cross-client/verify_mainnet_proof.mjs --online` checks the bundle's SHA-256 digests, the contiguous parent-hash chain, `keccak256(rawHeaderRlp)` plus RLP fields for the 12 checkpoint headers, the raw Lighthouse response, and the provenance fields, then re-checks the checkpoints against a public Mainnet RPC. It prints one status per claim. For this bundle: `canonicalChain` is `partial` (12 of 5,632 headers are hash-checked; the other rows are chained by the hashes the bundle declares), `finalBinaryExecution` and `memoryBound` are `not_verified`, and the last line reads `PASS-WITH-GAPS`. `--release-gate --expect-current-tree` exits 1 for it: the bundle describes source tree `7e3a41a2…` (commit `77f3998c`), not the current tree.
- **`7.18 GiB` `VmRSS` / `7.18 GiB` kernel `VmHWM`** on `501 GiB` on-disk `flat_lsm` state (`--cache-mb 8192`), sampled 174 s after process start. This is not a steady-state figure: an earlier long-running build peaked at `20.34 GiB` `VmHWM`.
- Live sample tip blocks from final `v0.2.0` (`22c2c6e2…`) `/debug/telemetry` (`ZEVM_PROFILE=1`):

| Mainnet Block | Txs | Gas Used | Total Time | EVM Exec | PathTrie Root | Persist | Effective Rate |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `#26581245` | 186 | 14.39 M | **137.8 ms** | 56.5 ms | 62.4 ms | 2.3 ms | 104.4 MGas/s |
| `#26581246` | 210 | 24.73 M | 162.9 ms | 79.3 ms | 53.4 ms | 5.2 ms | **151.8 MGas/s** |
| `#26581247` | 223 | 33.26 M | 243.2 ms | 164.6 ms | 56.3 ms | 3.4 ms | **136.8 MGas/s** |
| `#26581249` | 216 | 31.88 M | 179.7 ms | 108.0 ms | 48.5 ms | 2.7 ms | **177.4 MGas/s** |
| `#26581250` | 292 | 40.70 M | 394.2 ms | 308.6 ms | 61.1 ms | 3.5 ms | 103.2 MGas/s |
| `#26581251` | 230 | 29.17 M | 246.1 ms | 129.5 ms | 80.4 ms | 9.5 ms | 118.5 MGas/s |

*(In the full 10-block post-restart sample window, `#26581243` took `2.10 s` and `#26581244` took `9.12 s` on cold disk reads immediately after hot-swap, before settling into `138–466 ms` warm tip latency.)*

### 12-Workload 20k-Prestate + Warm-OS Restart Suite (`2026-12-07-v0.2.0/disk-cold-r3.json`, 3-Round Medians, `--network host`, 0-Diff)

All clients verified **13/13 `VALID` payloads** to identical canonical `headHash` and `headStateRoot` (`20,000` prestate accounts, `20,000` ERC-20 holders, graceful stop + Warm-OS Restart after `prestate_erc20_500tx`, host loadavg `13.96–23.47` on 48 threads):

| Workload (`newPayload` / `NP+FCU` MGas/s) | ZEVM `flat_lsm` | Nethermind v2.3.0 | Reth v2.11.0 | Geth v1.17.12 | ZEVM `legacy_disk` |
| --- | ---: | ---: | ---: | ---: | ---: |
| `compute_keccak_alu` | 391.3 / 385.7 | 274.1 / 271.2 | **493.9** / **487.5** | 252.4 / 249.6 | 396.8 / 391.6 |
| `erc20_500tx` | 1,028.4 / 835.9 | 328.9 / 319.7 | **1,457.0** / **1,375.1** | 793.1 / 629.7 | 1,225.2 / 831.8 |
| `storage_cold_1200slots` | 3,504.8 / 2,069.9 | 1,785.9 / 1,693.4 | **3,513.5** / **3,210.4** | 2,258.7 / 2,152.6 | 4,192.1 / 1,998.6 |
| `eth_transfers_1000tx` | 1,010.1 / 876.1 | 720.7 / 660.0 | **1,559.5** / **1,389.4** | 1,143.8 / 832.9 | 1,326.5 / 888.0 |
| `precompile_ecrecover_4k` | 84.4 / 83.9 | 296.7 / 289.7 | **402.9** / **396.5** | 132.9 / 132.0 | 83.4 / 83.0 |
| `precompile_modexp256_5k` | 177.5 / 173.8 | 315.1 / 302.0 | **321.6** / **314.9** | 58.5 / 58.2 | 168.2 / 165.2 |
| `precompile_bn254mul_2k` | 163.1 / 161.1 | 482.0 / 468.1 | 478.4 / 470.3 | **618.1** / **599.1** | 158.2 / 156.5 |
| `erc20_500tx_warm` | 1,046.1 / 845.7 | 431.4 / 422.8 | **1,600.8** / **1,513.5** | 1,019.5 / 787.4 | 1,280.7 / 862.0 |
| `prestate_accounts_1000tx` | 788.8 / 541.1 | 521.2 / 506.0 | **968.8** / **904.2** | 546.3 / 470.2 | 1,130.6 / 638.2 |
| `prestate_erc20_500tx` | 835.8 / 563.2 | 393.2 / 381.3 | **1,310.1** / **1,198.5** | 738.4 / 573.9 | 1,120.0 / 652.9 |
| `cold_accounts_1000tx` (post-restart) | 639.1 / 458.7 | 358.3 / 348.3 | **685.3** / **651.4** | 488.8 / 442.0 | 203.4 / 176.9 |
| `cold_erc20_500tx` (post-restart) | 713.4 / 508.9 | 378.4 / 369.4 | **871.8** / **726.8** | 677.2 / 570.8 | 1,096.3 / 649.3 |
| **12-Workload Geomean** | **566.6** / **456.8** | 446.4 / 431.5 | **903.7** / **847.0** | 513.8 / 450.3 | 599.8 / 439.0 |

### Warm-OS Restart (Page Cache Retained, `pageCacheDropped: false`) & Graceful Shutdown

| Metric (`disk-cold-r3.json`, 3-round medians) | ZEVM `flat_lsm` | Nethermind v2.3.0 | Reth v2.11.0 | Geth v1.17.12 | ZEVM `legacy_disk` |
| --- | ---: | ---: | ---: | ---: | ---: |
| Graceful stop | **103.9 ms** | 477.8 ms | 2,392.3 ms | 1,507.5 ms | 30.8 ms |
| Warm-OS restart ready (`pageCacheDropped: false`) | **212.2 ms** | 6,270.8 ms | 331.4 ms | 411.2 ms | 233.9 ms |
| Blocks lost on graceful stop | **0** | 0 | 0 | 0 | 0 |
| On-disk data size at stop | 14.1 MiB | 11.5 MiB | **9.0 MiB** | 290.2 MiB | 8.4 MiB |

Key takeaways vs **Nethermind v2.3.0** (reference architecture), **Geth v1.17.12**, and **Reth v2.11.0**:

- **Beats both Nethermind and Geth on 12-workload geometric mean** (`566.6` vs `446.4` Nethermind **1.27×**, vs `513.8` Geth **1.10×** on `engine_newPayloadV3`; `456.8` vs `431.5` / `450.3` on `NP+FCU`), outperforming both on **8 of 12** `engine_newPayloadV3` workloads (**6 of 12** on `NP+FCU`; `erc20_500tx` `3.13×` Nethermind / `1.30×` Geth; `storage_cold_1200slots` `1.96×` Nethermind / `1.55×` Geth; `cold_accounts_1000tx` `1.78×` Nethermind / `1.31×` Geth; Geth leads `eth_transfers_1000tx` at `1,143.8` vs `1,010.1`) and **4 of 5** concurrent JSON-RPC methods (Nethermind leads `eth_getLogs_erc20` at `181` vs `176`).
- **#1 fastest Warm-OS restart (`212.2 ms`)** across all 4 clients (**29.5× faster** than Nethermind `6,270.8 ms`, **1.94× faster** than Geth `411.2 ms`, **1.56× faster** than Reth `331.4 ms`) and **#1 fastest graceful shutdown (`103.9 ms`)** with **0 blocks lost**.
- **Where competitors lead:** Reth v2.11.0 leads 12-workload single-block throughput (`903.7 MGas/s` geomean) via parallel multi-core tx prewarming + precompile result caching + async MDBX writes; Geth leads `precompile_bn254mul_2k` (`618.1 MGas/s`) and Nethermind/Reth lead `precompile_ecrecover_4k` (`296.7`/`402.9 MGas/s`) over ZEVM's serial uncached precompile execution (`84.4`/`163.1 MGas/s`).

### Concurrent JSON-RPC Load (8 Keep-Alive Workers, 2s Each, `--network host`)

| Method (`disk-cold-r3.json` / `disk-r3.json`, 3-round medians) | ZEVM `flat_lsm` | Nethermind v2.3.0 | Reth v2.11.0 | Geth v1.17.12 | ZEVM `legacy_disk` |
| --- | ---: | ---: | ---: | ---: | ---: |
| `eth_chainId` | **72,995** / **66,546 RPS** (`96 µs` p50) | 41,664 / 41,991 RPS | 55,023 / 49,595 RPS | 43,933 / 40,922 RPS | 78,524 / 64,881 RPS |
| `eth_getBalance` | **70,840** / **67,872 RPS** (`96 µs` p50) | 41,134 / 42,514 RPS | 50,862 / 52,381 RPS | 40,822 / 29,283 RPS | 74,235 / 67,269 RPS |
| `eth_call_erc20_balanceOf` | 34,088 / 31,316 RPS (`234 µs` p50) | 23,370 / 27,708 RPS | **48,414** / **48,201 RPS** | 31,776 / 23,797 RPS | 33,857 / 32,792 RPS |
| `eth_getBlockByNumber` | 28,893 / **23,394 RPS** (`269 µs` p50) | 18,045 / 19,503 RPS | **33,959** / 22,122 RPS | 12,628 / 8,508 RPS | 29,994 / 22,370 RPS |
| `eth_getLogs_erc20` | 176 / 692 RPS | **181** / **783 RPS** | 170 / 688 RPS | 140 / 347 RPS | 179 / 750 RPS |

On the 8-workload `disk-r3.json` suite (0 extra prestate, 3 rounds, `--network host`), ZEVM `flat_lsm` posts `498.6 MGas/s` 8-workload `newPayloadV3` geomean (`1.07×` Nethermind `466.8`, `1.22×` Geth `408.1`; Reth `770.6`), leading all 4 clients on `storage_cold_1200slots` (`3,664.1` vs Reth `3,578.7`, Geth `1,791.4`, Nethermind `1,681.9`), `eth_chainId` (`66,546 RPS`), `eth_getBalance` (`67,872 RPS`), and `eth_getBlockByNumber` (`23,394 RPS`), and edging Reth by `0.9%` within sample spread on `erc20_500tx` `newPayloadV3` (`1,074.9` vs Reth `1,065.1`, while Reth leads `NP+FCU` `980.5` vs `908.0`).

## Native Zig `ReleaseFast` Subsystem Microbenchmarks

Measured with `bench/harness.zig` (`x86_64/linux`, `-Doptimize=ReleaseFast`, 25 samples per benchmark):

| Suite | Benchmark | p50 | Mean | Throughput |
| --- | --- | ---: | ---: | ---: |
| `bench/flat-db` | `read_cache_account_hit` | **33.3 ns** | 33.5 ns | 30.0M ops/s |
| `bench/flat-db` | `codec_account_roundtrip` | **37.7 ns** | 37.8 ns | 26.6M ops/s |
| `bench/flat-db` | `layer_read_depth_8` | **458.6 ns** | 459.2 ns | 2.18M ops/s |
| `bench/flat-db` | `layer_read_depth_32` | **1.81 µs** | 1.81 µs | 554k ops/s |
| `bench/flat-db` | `history_account_at_64blk` | **884.6 ns** | 886.0 ns | 1.13M ops/s |
| `bench/flat-db` | `flush_16_layers_atomic` | **5.42 ms** | 5.71 ms | 184.6 flushes/s |
| `bench/pathtrie` | `path_key_hp_roundtrip` | **285.8 ns** | 286.2 ns | 3.50M ops/s |
| `bench/pathtrie` | `eip1186_prove_and_verify_1k` | **5.50 µs** | 5.49 µs | 181.9k proofs/s |
| `bench/pathtrie` | `apply_10_mutations_over_1k` | **69.64 µs** | 72.66 µs | 14.4k blocks/s |
| `bench/pathtrie` | `apply_100_mutations_over_1k` | **671.75 µs** | 680.24 µs | 1.49k blocks/s |
| `bench/pathtrie` | `apply_500_mutations_over_1k` | **3.36 ms** | 3.36 ms | 298.0 blocks/s |
| `bench/pathtrie` | `parallel_16_storage_tries_x16` | **275.12 µs** | 276.90 µs | 3.63k batches/s |
| `bench/lsm` | `bloom_probe_hit_and_miss` | **22.8 ns** | 22.8 ns | 43.9M probes/s |
| `bench/lsm` | `bloom_build_1024_keys` | **7.90 µs** | 8.12 µs | 126.7k filters/s |
| `bench/lsm` | `kv_get_sstable_hit` | **336.2 ns** | 344.6 ns | 2.97M gets/s |
| `bench/lsm` | `kv_get_sstable_bloom_miss` | **450.0 ns** | 450.0 ns | 2.22M gets/s |
| `bench/lsm` | `kv_write_batch_64_ops` | **43.70 µs** | 45.01 µs | 22.9k batches/s (111.7 MiB/s) |
| `bench/lsm` | `kv_delete_range_128_slots` | **249.03 µs** | 244.73 µs | 4.02k wipes/s |
| `bench/fullnode` | `cold_reopen_o1` | **694.9 ns** | 702.4 ns | 1.44M opens/s |
| `bench/fullnode` | `snap_sink_write_256_accounts` | **33.61 µs** | 38.40 µs | 29.8k chunks/s |
| `bench/fullnode` | `prewarmer_64_accts_64_slots` | **251.20 µs** | 256.34 µs | 3.98k jobs/s |
| `bench/fullnode` | `commit_block_64_dirty_accts` | **1.31 ms** | 1.60 ms | 763.0 blocks/s |

## Differential Parity Gate (`bench/parity`)

`zig build bench-parity` compares every pair of independent ZEVM implementations on identical seeded inputs before it reports any timing. Tolerance is zero: every compared field must be byte-identical.

| Pair | Compared on every run |
| --- | --- |
| Guillotine vs Guillotine Mini (production `Backend` selectors and explicit reusable instances) | Per receipt: status, gas used, cumulative gas, effective gas price, type, blob gas, contract address, every log (address, topics, data), logs bloom. Per block: receipts, transactions, withdrawals and state roots, logs bloom, requests hash, gas totals. |
| `block_builder` full rebuild vs `AccountTrieCache` + `StorageTrieCache`, `IncrementalSecureTrie`, `PathTrie` over `MemPathStore`, `FullNode` over `MemKv`, `FullNode` over the native LSM | State root after every round, and per-account storage roots where the engine exposes them. Rounds include balance, nonce and code updates, slot writes and clears, account deletion, and resurrection with empty storage. |
| `MemKv` vs `NativeFlatKv` | Every key of the key space, every column's full ordered scan, and seeded seek scans after each phase and after each LSM close and reopen. Phases mix batched puts, deletes, same-batch overwrites, empty values, and range deletes; a small memtable forces flushes and compactions. |

The EVM workload is a seeded Prague chain followed by an Osaka chain. Its first block per chain holds one transaction of every kind: transfers (including zero-value to a new account), storage writes and clears, logs, reverts, out-of-gas, an invalid opcode, all precompiles, environment opcodes (`TSTORE`, `BLOBHASH`, `MCOPY`, `BLOBBASEFEE`), `CREATE`, `CREATE2` collisions, same-transaction `SELFDESTRUCT`, nested value calls, and calls into EIP-7702 delegated accounts. Envelopes cover legacy, EIP-2930, EIP-1559, EIP-4844, and EIP-7702 with applied and skipped authorizations.

Run order:

1. **Fail-closed self-check.** Every pair runs again with one side perturbed (one extra wei of genesis balance, one extra wei on an account, or one extra LSM key). Each pair must report at least one mismatch; otherwise the run is void and exits `1`.
2. **Parity gate.** Any mismatch prints the pair, workload, index, field, first differing byte, and both values in hex, writes them to the reports, withholds all timing, and exits `1`. `bench/parity/gate.zig` holds an explicit known-divergence list, empty by default; a listed divergence still prints as `KNOWN DIVERGENCE` and still suppresses timing.
3. **Interleaved timing.** Each round takes one sample of every implementation and rotates which implementation goes first. Cold samples build fresh state and fresh EVM instances in untimed setup; warm samples reuse one state and instance. All implementations use `std.heap.smp_allocator` and the same optimize mode. Reports give samples, min, median, p95, p99, IQR, mean, stddev, CV%, ops/s, and the ratio of medians against the first implementation of each group.
4. **Post-timing re-verification.** The warm (reused) EVM state must reproduce the fresh-run results, and every warm state-root engine must end on the reference root.

```bash
zig build bench-parity -Doptimize=ReleaseFast -- --json-out parity.json --md-out parity.md
zig build bench-parity -Doptimize=ReleaseFast -- --quick              # 2 blocks per chain, 5 samples
zig build bench-parity -Doptimize=ReleaseFast -- --seed 7             # another deterministic workload
zig build bench-parity -Doptimize=ReleaseFast -- --inject-mismatch    # perturbed run; must exit 1
```

The JSON report keeps the `zevm-bench.v1` `benchmarks` array (each entry adds `p25_ns`, `p75_ns`, and `iqr_ns`) and adds `environment`, `parity`, and `timing` members. Apart from timing values, both reports are deterministic for a given seed, build, and machine.

## Reproducing Locally

```bash
# Differential parity gate, then interleaved timing
zig build bench-parity -Doptimize=ReleaseFast

# Subsystem microbenchmarks
zig build bench-flat-db -Doptimize=ReleaseFast
zig build bench-pathtrie -Doptimize=ReleaseFast
zig build bench-lsm -Doptimize=ReleaseFast
zig build bench-fullnode -Doptimize=ReleaseFast

# Cross-client Engine API + 20k cold-restart benchmark (requires Docker or rootless Podman)
node bench/cross-client/engine_gas_bench.mjs \
  --storage=disk --rounds=2 --rpc-secs=2 \
  --accounts=20000 --holders=20000 --cold-workloads=true \
  --restart-after=prestate_erc20_500tx \
  --clients=nethermind,reth,geth,zevm,zevm-flat
```

## Related Pages

- [Storage And Sync Architecture](../concepts/storage-and-sync)
- [Formal Verification And Fuzzing](../concepts/formal-verification-and-fuzzing)
- [Run A Full Node](../quickstart/run-full-node)
