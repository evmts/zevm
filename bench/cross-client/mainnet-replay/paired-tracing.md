# Compare the same block on both clients

The paired report identifies blocks that one client took longer to import and splits the elapsed time between accepting a payload and applying forkchoice. In three runs of the mixed Cancun fixture, ZEVM spent an extra 11.3–11.7 seconds accepting the 968 measured payloads and an extra 3.6–5.1 seconds applying forkchoice. Both clients ran on six physical cores with a 48 GiB memory ceiling. The operating system retained its page cache and the mainnet snapshot was downloading in the background.

![Three paired synthetic rounds show the newPayload and forkchoice time differences and five recurring ZEVM requests over 200 ms.](mixed-phase-timing.png)

Across those three pairs, the 242 plain ETH transfer blocks contributed 5.35–5.85 s of the total time gap. The 387 ERC-20 blocks contributed 3.76–5.11 s, and the 48 EVM-compute blocks contributed 0.12–0.16 s. These are end-to-end differences summed by workload, including any flush on the same block. [Per-workload results for all three pairs](mixed-trace-results.json)

ZEVM recorded five 0.53–0.61 second requests in every round. Their block heights recurred near 191, 381, 568, 750 and 933. At the first cluster, round one spent 543 ms applying forkchoice for block 191, while round two spent 558 ms accepting block 192. All 15 delays also appeared inside ZEVM's RPC handler. The five blocks accounted for 2.75–2.88 seconds of the difference per round. A separate profiled round observed 26–28 completed sync calls per slow request, occupying 89–106 ms of each 541–578 ms request window. The sync calls overlapped only part of each pause.

Two dedicated diagnostic replays identified five synchronous LSM maintenance calls on the Engine request thread in each run. A write crossing the 128 MiB memtable threshold triggered the call. In the repeat with explicit monotonic clocks, maintenance took 533–581 ms wall time, including 491–537 ms flushing the in-memory columns to sorted tables. The calling thread used 496–509 ms of CPU per call. All five reported zero foreground compactions.

![Five slow requests spent most of their wall time flushing sorted table columns. CRC32C accounted for most of the maintenance CPU samples in each.](mixed-maintenance.png)

In that repeat, 556 of the 728 user-mode CPU samples (76.4%) captured on the exact thread inside the measured maintenance intervals landed in CRC32C. The call stack ran through `TableWriter.emit` while writing a sorted table. The first diagnostic run independently observed 561 of 738 maintenance-stack samples (76.0%) in CRC32C. Its CPU profile used perf’s default clock, so those ranks used stacks explicitly containing the maintenance function. [Storage-block checksum implementation](../../../src/lsm/block.zig)

The final C6 symbolized build reproduced five synchronous flushes at blocks 188, 378, 563, 744 and 924. They took 536–547 ms each, with 568 of 748 same-thread CPU samples (75.9%) in CRC32C. Validation matched all 1,000 headers and the final state and receipts roots against the stripped C6 score build. The source comparison covered 447 ZEVM source files and the shared dependency targets. The sole source-file difference was inside a unit test. The diagnostic executable retained its symbol table and frame pointers. Its SHA-256 is `a9ac0b469cedc8601f997037a59973da3f48c1163ee933d3715408645edc77c3`.

### One matched payload on the reviewed build

![For block 473, Nethermind recovered senders while preparing and submitting the block. ZEVM joined sender recovery before its ordered transaction loop.](../../../docs/public/diagrams/replay/block-473-timing.png)

Synthetic block 473 contains 384 transactions and consumes 12,830,112 gas. Of the 387 DeFi/ERC-20 blocks, it was closest to both clients’ median payload timings using the sum of the relative deviations. In these separate instrumented runs, Nethermind returned in 10.40 ms and ZEVM in 22.10 ms. The axes start at each client’s own first traced stage. Nethermind spent 6.71 ms recovering senders while the request handler prepared and submitted the block. ZEVM spent 3.96 ms in its sender join before 9.93 ms in ordered execution. The waits include time during which other threads can run. Each row shows elapsed time. [Source intervals and build receipt](mixed-trace-results.json)

A subsequent run with the inline worker-group fix reproduced all 1,000 headers and final roots. CRC32C appeared in 543 of 775 same-thread samples (70.1%) across five flushes lasting 574–635 ms. Archive extraction was active on the same machine during this qualification. The three uninstrumented timing pairs above used the earlier builds. [Build fingerprints](README.md#rebuild-the-reviewed-zevm-client)

### Where sender recovery overlaps other work

A second Nethermind binary timed sender recovery and both Engine handlers. We matched all 15 Nethermind stages and all 21 ZEVM stages to each of the same 968 measured mixed-fixture blocks. After calibrating the clocks separately for each run, every native request envelope fit inside its corresponding k6 HTTP interval. The largest observed clock residual was 14.51 µs for Nethermind and 1.04 µs for ZEVM.

| Measured across 968 blocks | Elapsed |
| --- | ---: |
| Nethermind parallel sender recovery, worker wall time | 6.269 s |
| Recovery overlapping block preparation and transaction-root calculation | 1.375 s |
| Recovery overlapping suggested-block validation | 0.557 s |
| Recovery overlapping the handler's wait for the block verdict | 3.853 s |
| ZEVM caller in `join_planner_senders` | 4.101 s wall, 0.834 s caller CPU |

When Nethermind began waiting for the verdict, the recovery worker had finished on 167 blocks, was active on 779 and had yet to enter its timed work on 22. The verdict depends on the whole block-processing pipeline. These timings establish concurrency but leave the share of verdict latency caused by waiting for individual recovered senders unresolved.

For forkchoice, Nethermind spent 11.76 ms in `wait_for_head_commit` across the entire run, with a median of 4.44 µs per block. Its full forkchoice handler took 294 ms in aggregate. ZEVM spent 2.745 s applying the head and 1.750 s writing durable pointers. Three of the five synchronous memtable flushes landed inside ZEVM's head-application stage. Both clients received the same generated finality updates. The spans measure the work each client puts on that request path.

To reproduce the sender intersections and the native-versus-HTTP clock checks, use a paired report generated with both source-level Engine diagnostics and scheduler clocks.

```sh
python3 paired_sender.py paired.blocks.jsonl paired.json > sender-and-forkchoice.json
```

## Generate a report

Run the indexer where the original payload and forkchoice files reside. It verifies their manifest checksums, contiguous parent and head hashes, JSON-RPC methods and IDs, and transaction and gas totals. The portable index contains block metadata only. Retain it with the round artifacts.

```sh
python3 paired_trace.py index /mnt/zevm-expb/tools/inputs > mainnet-index.json
python3 paired_trace.py compare mainnet-index.json \
  /mnt/zevm-expb/rounds/zevm-1 /mnt/zevm-expb/rounds/nethermind-1 \
  --blocks paired.blocks.jsonl > paired.json
```

A comparison checks both completion markers, the reopened canonical tip and roots, input digests, CPU sets, memory limits and page-cache policy. In every measured iteration, EXPB emits the payload's actual RPC ID, gas and complete request duration. The comparator matches these to the indexed height and the underlying HTTP timing. It validates the sequence of both RPCs and the iteration boundary before associating forkchoice with the same block. Warmup stays outside the per-block table. The full-client CPU and I/O counters cover the separate interval reported by the runner, including warmup.

The JSON summary ranks each client's slowest blocks and the largest gaps in either direction. Its category totals accept the mixed fixture's ordered `[height, category, transactionCount]` rows via `--categories`. The per-block JSONL includes client-side request duration, newPayload time to first byte and k6 UTC completion timestamps. Each client's timestamps belong to its own run.

## Attribute CPU after warmup

Run `python3 measured_cpu.py mainnet-index.json /mnt/zevm-expb/rounds/nethermind-trace` (or pass the ZEVM JIT profile round). It verifies the input and completed round, then reads CPU counters around the first and last measured k6 iterations. The results bound the counter delta using both fully interior sampling intervals and the two intervals crossing the boundaries. Process CPU has Linux clock-tick resolution. The .NET tiered compiler measurement covers a single persistent named thread. For ZEVM, the profiler records the thread, monotonic boundaries, CPU time and contract byte length of each completed native compilation. Compilations overlapping a measurement boundary contribute only to its upper bound. Compilations still running when logging ends have no completed record.

## Read the diagnostic fields

- **Native stages** use the block height and hash. The standard filenames are `zevm-stages.jsonl` and `nethermind-blocks.jsonl`. A separately built Nethermind binary can also emit `nethermind-spans.jsonl` with inclusive Engine and asynchronous sender-recovery spans. Those spans identify CLR-managed threads. Each stage includes its measured-block coverage. Within ZEVM, `np_materialize` and `fc_finalize` include inner stages. ZEVM's thread CPU counter covers the calling thread. Nethermind's `evm_ms` is a residual that includes block processing, and its receipt and bloom counters cover the main thread. Worker-side receipt work can coexist with a zero main-thread counter.
- **Storage events** from `zevm-storage-stages.jsonl` include maintenance and writer waits. Per-block entries give the overlap with each Engine call and whether both ran on the same OS thread. An event spanning several calls carries its full duration and its individual overlap on each attached row.
- **Observed sync time** comes from completed `fsync` and `fdatasync` intervals. The report computes the union across threads for each HTTP interval, reports unmatched trace events, and omits RPCs falling outside the scheduler's paired monotonic/UTC clock samples. It rejects clock offsets whose observed deviation exceeds 1 ms. An overlapping background sync can coexist with useful execution. Process-wide CPU and scheduler samples remain at their recorded granularity.
- **Plotting** uses `python3 render_paired_trace.py paired-1.blocks.jsonl paired-2.blocks.jsonl paired-3.blocks.jsonl --output mixed-phase-timing.png` with Matplotlib installed. The default 200 ms display threshold is adjustable through `--threshold-ms`.

## Qualify the real mainnet input before restoring state

The pinned range covers September 22, 2026, from 10:56:35 through 11:22:11 UTC. All 128 Osaka blocks use `engine_newPayloadV4` with four arguments and `engine_forkchoiceUpdatedV3` with one. The interval contains 36,287 transactions, 2,048 withdrawals, 597 blob versioned hashes and 32 blocks with execution requests. With the default 16-block warmup, the timed interval starts at height 26,032,587 and contains 112 blocks, 31,812 transactions and 3,532,682,422 gas.

The audit independently computed each canonical header hash from the supplied transactions, indexed transaction and withdrawal tries, beacon parent root, execution requests and other header fields. It also matched every versioned blob hash to the signed type-3 transaction that references it. The resulting tip hash, state root and receipts root matched the header served by dRPC and PublicNode. Run this check against the files generated by the pinned upstream tool.

```sh
uv run --no-project --with trie==3.1.0 --with 'eth-hash[pycryptodome]==0.7.1' \
  python audit_mainnet_payloads.py /mnt/zevm-expb/tools/inputs
```

EXPB generates forkchoice by setting both the safe and finalized hashes to the immediate parent of **every** payload. The 128 actual payloads span 129 beacon slots and four epoch boundaries. Replaying the generated forkchoice stream measures the cost of advancing finality on every imported block. An experiment using historical consensus checkpoints needs a separately verified forkchoice stream and its own digest. [Pinned upstream generator](https://github.com/NethermindEth/execution-payloads-benchmarks/blob/880f4dc7523224b011a8d5526b0cc77d259bde94/src/expb/payloads/generator.py#L207-L223) · [Pinned upstream mainnet clock and fork configuration](https://github.com/NethermindEth/execution-payloads-benchmarks/blob/880f4dc7523224b011a8d5526b0cc77d259bde94/src/expb/configs/networks.py#L83-L99)

A separate wire-format preflight sent all 256 original requests to each client's isolated Engine endpoint, with only the real mainnet genesis present. Both produced `SYNCING` for every request and retained height zero. Qualifying a timed block import requires both native parent databases, `VALID` with the expected hash, and verification after reopening. Use the immutable Btrfs parent and clone each round to reuse the restored state. ZEVM's snap client probes the peer at head minus 16 and can probe the exact peer head if the older root is unavailable. The sealed parent hash and root must match for either seeding path.


## Inspect a maintenance call stack

On the benchmark host, retain the exact symbolized executable until both perf commands finish. The first file captures the recording clock attributes, and the second captures thread IDs, nanosecond timestamps and symbolized stacks. On systems where perf data is root-owned, run the reads with the same privileges as the recorder.

```sh
perf evlist -v -i zevm-round/perf.data > cpu-attributes.txt
perf script -i zevm-round/perf.data --ns -F tid,time,event,ip,sym,dso | gzip > cpu-stacks.gz
python3 maintenance_profile.py paired.blocks.jsonl cpu-stacks.gz cpu-attributes.txt > maintenance.json
python3 render_paired_trace.py --maintenance maintenance.json --output mixed-maintenance.png
```

The report counts CPU samples containing the named maintenance function on the same thread as the storage interval. With the default perf clock, it also checks the number and ordering of stack clusters and bounds the admissible per-thread offset against every native event. With explicit `CLOCK_MONOTONIC` recording, that interval must contain zero. Edge samples with ambiguous membership stay out of the time-window rankings.

### Sampled scheduler states inside Engine stages

On Linux, a diagnostic round started with `--perf-profile` samples `/proc/PID/task/TID/stat` and `schedstat`. For a sleeping task (state `S` or `D`), the sampler also reads `wchan`, the name of its current kernel wait site when visible. A task can change state between those reads. The capture records unresolved, denied or unavailable sites explicitly. The ordinary scoring launch skips this collector.

Use `python3 stage_waits.py mainnet-block-index.json rounds/zevm-trace` or `rounds/nethermind-engine-stages` to count observations fully inside a measured, hash-verified native span. A ZEVM stage names its Linux caller TID. The Nethermind patch records CLR-managed IDs, so that report contains only process-wide thread states. A runnable observation can represent a task that is executing or waiting for a core. A blocked observation alone does not identify the operation causing the delay. Counts measure snapshots, which can miss short stages or fall in multiple overlapping spans. Reports expose the number of sampled heights and observations.

In the archived December trace, 76 observations fell inside ZEVM state-root stages on 69 of 112 measured heights. The caller was in uninterruptible sleep 32 times, interruptible sleep 26 times and runnable 18 times. Across 96 ordered transaction observations from 78 heights, the counts were 13, 33 and 50 respectively. These historical recordings predate the wait-site field.

The `withinSpan` counters cover adjacent procfs observations that both fall wholly inside one native interval. They report client CPU in kernel ticks, physical I/O bytes for the process, and pressure for its cgroup. Consult `observedNs` and `pairs` for coverage. Short stages can have zero covered pairs. Nested stages can include the same process activity.
