# ZEVM contract compilation on Ethereum mainnet

**Reviewed production was fastest in all three clean trials.** Its median was **85.79 million gas/s**, compared with **83.18** for conservative JIT admission and **81.82** for aggressive admission. In separate diagnostic replays, aggressive admission used **3.97× as much CPU in completed x86-64 code-generation calls** as conservative admission. The added compilation did not pay back during these 112 measured blocks. [Figure](../../../../../docs/public/diagrams/replay/zevm-mainnet-jit-cpu.png) · [Data](zevm-mainnet-jit-attribution.json)

| Client and policy | Trial 1 | Trial 2 | Trial 3 | Median Mgas/s | Median `newPayload` total | Median forkchoice total |
|---|---:|---:|---:|---:|---:|---:|
| Reviewed production | 85.55 | 86.55 | 85.79 | 85.79 | 40.324 s | 0.517 s |
| Reviewed conservative JIT | 84.56 | 82.30 | 83.18 | 83.18 | 41.614 s | 0.522 s |
| Reviewed aggressive JIT | 79.43 | 81.82 | 82.47 | 81.82 | 42.323 s | 0.526 s |
| Original ZEVM | 57.51 | 57.37 | 56.39 | 57.37 | 53.534 s | 7.714 s |

The JIT comparisons use the reviewed runtime throughout. Conservative admission waits for estimated interpreter work to reach three times the estimated compile cost. Aggressive admission lowers that threshold to 0.2 times the estimate. The original client predates the reviewed changes and provides historical context. On these same blocks, reviewed production delivered 49.54% more throughput than the original. [Aggressive build attestation](aggressive-jit-build.json)

The median throughput changes from reviewed production were −3.04% for conservative and −4.62% for aggressive. The difference was predominantly in `newPayload`. Comparing the median of the three trials separately at each block height, conservative payload delivery was slower on 102 of 112 blocks, by a median 10.35 ms. Aggressive was slower on all 112, by a median 19.29 ms. The conservative and aggressive throughput ranges overlap. Three trials on this pinned sequence establish the observed ranking for this experiment and leave longer-lived contract caches and other block sequences open. [Per-policy and same-block statistics](zevm-mainnet-jit-attribution.json)

## Where the CPU went

| Within the 112 measured blocks | Conservative diagnostic | Aggressive diagnostic |
|---|---:|---:|
| Elapsed wall time | 42.834 s | 44.654 s |
| Whole-process user and kernel CPU | 115.07–115.54 s | 124.75–125.72 s |
| CPU inside completed `buildX86_64` calls | 1.737 s | 6.899 s |
| Share of whole-process CPU | 1.503–1.509% | 5.488–5.531% |
| Remaining process CPU | 113.33–113.80 s | 117.85–118.82 s |
| Completed calls | 1,726 | 8,428 |
| Input bytecode bytes summed across calls | 17,405,933 | 74,858,896 |
| Wall time with any observed compiler call active | 1.820 s | 6.366 s |
| Wall time with two or more calls active | 0.374 s | 1.752 s |
| Peak simultaneous calls | 4 | 4 |

Aggressive admission consumed **5.16 additional CPU-seconds inside the timed code-generation function** and **4.05–5.49 additional CPU-seconds in remaining process activity**. The reviewed production diagnostic used 110.91–111.69 process CPU-seconds. Each policy has one CPU diagnostic on six vCPUs. These diagnostic intervals are independent of the three scoring trials. The interval with an observed compiler call active fell wholly within `newPayload` in both profiles. Since other threads execute at the same time, those wall intervals cannot be subtracted from request latency to predict a speedup. [Machine-readable measured windows](zevm-mainnet-jit-attribution.json)

The compiler records thread CPU on exit from `buildX86_64`, including exits that return null or an error. Counts are completed calls, which may process the same bytecode repeatedly. They do not count unique contracts or installed programs. Remaining CPU includes admission, front-end analysis, installation, any unrecorded compiler activity and all other client work. The scheduler snapshots bracket the measured process CPU. Every recorded call intersecting the measured window was fully contained in it in these runs, so the lower and upper code-generation CPU estimates agree. [Measurement and build protocol](../../../jit-study/README.md#comparing-admission-policies-in-the-full-client)

Each scored client started from a fresh copy of the same sealed mainnet parent with a 48 GiB memory limit. A cold process start and 16 warmup blocks preceded mainnet blocks 26,032,587–26,032,698, carrying 3,532,682,422 gas. Every scored and diagnostic round produced two clean exits and verified the block hash, state root and receipts root for all 128 blocks after reopening. The compact input and portable renderer regenerate the chart. [Compact figure input](zevm-mainnet-jit-figure.json) · [Renderer](zevm_jit_figure.py) · [Evidence reducer](zevm_jit_policies.py)
