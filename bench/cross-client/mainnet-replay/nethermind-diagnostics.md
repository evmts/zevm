# Nethermind replay diagnostics

Use the same payloads, parent database, warmup, processor affinity and memory limit as the timed reference. Run diagnostics on a separate clone. Record the clean and instrumented throughput for the same binary so readers can see the cost of detailed metrics, logging and profiling.

## CPU on 112 Ethereum mainnet blocks

Across the two instrumented runs, six RocksDB low-priority threads consumed 56–58 CPU-seconds and the dedicated CLR tiered-JIT thread used 4.86–5.07 CPU-seconds. The entire process used 109–112 CPU-seconds during 18.74 seconds of measured work per run. These bounds use thread counters bracketing the 112 measured blocks after the 16-block warmup.

![Whole-process CPU and sampled user-mode CPU during two verified Nethermind mainnet replays](../../../docs/public/diagrams/replay/nethermind-mainnet-cpu.png)

RocksDB accounted for 53.00% and 53.24% of sampled user-mode CPU, including 86.60% and 86.54% of its own samples on those six low-priority workers. Stacks on other threads identified reads and writes. The shipped native library strips private symbols, so the operation underlying many background samples is unknown. Stateless instruction dispatch, host state reads, state hashing and background work can overlap. The 13.5 s execution residual reported by the block processor measures elapsed time across that stage. Linux attributed 5.34–5.61% of sampled user-mode CPU directly to managed methods from the Nethermind.Evm assembly.

On stock Nethermind, a completed file-sync call overlapped 4.803 s of payload processing on some thread across these blocks. RocksDB low-priority workers accounted for 4.621 s of that overlap. In the source-instrumented run the corresponding totals were 4.709 s and 4.452 s. An overlap with another thread does not establish a stall on the request thread. [Measured stage, CPU and storage results](results/nethermind-26032571/nethermind-mainnet-attribution.json)

To reproduce the CPU figure, from the saved results directory run `python3 nethermind_cpu_figure.py --evidence . --input /tmp/nethermind-cpu.json --output /tmp/nethermind-cpu` with Matplotlib installed. The script checks the recording summaries and sample windows, writes the compact inputs, and emits PNG and PDF figures. [Figure source and audited inputs](results/nethermind-26032571/)

## Block stages

Pass `--nethermind-diagnostics` to the round driver. With the pinned Nethermind 2.3.0 release, it sets `Blocks.SlowBlockThresholdMs=0` and enables detailed Prometheus metrics on loopback port 16061. Before and after replay it verifies that the listener belongs to the measured PID. It captures the client's per-block log from the interval between those snapshots. Every output row must match the fixture's block number, full hash, transaction count and gas used. Warmup blocks are marked. The launch also asks the CLR to emit Linux perf symbol maps for managed methods. [Nethermind metrics](https://docs.nethermind.io/monitoring/metrics/) · [CLR perf maps](https://learn.microsoft.com/en-us/dotnet/core/runtime-config/debugging-profiling)

| Artifact | What it measures |
|---|---|
| `nethermind-blocks.jsonl` | Each block's state reads and writes, cache hits and misses, EVM counters and block-processor stage times in milliseconds. |
| `nethermind-{before,after}.prom` | Raw cumulative prewarm handoffs and rejections, database reads and writes, FlatDB metrics, GC collections, CPU and memory gauges. Database metrics follow a separate publication cadence. |
| `nethermind-{before,after}.json` | Process identity, log offsets and live Linux thread user/kernel CPU ticks, with thread start ticks to detect TID reuse. |
| `nethermind-stage-summary.json` | Stage sums over measured blocks, selected exporter counter changes including warmup, and CPU attributed to threads that existed at both boundaries. Short-lived threads are covered by the harness's process CPU total. |
| `nethermind-runtime.json` | Optional CLR counter changes across the k6 invocation, including warmup, with both raw snapshots and monotonic timestamps. |

`total_ms` covers the Nethermind block processor. `execution_ms` subtracts state hashing and commit from that interval. `evm_ms` subtracts blooms and receipt-root time as well, so it can include validation and other unmeasured work. Both residuals have fallback behavior when upstream counters would make them negative. Storage merkleization and state root overlap the reported state hashing. Several phase counters are maintained per processing thread. A worker can compute a receipt root while its main-thread time reads zero. Compare Engine call latency separately from these internal stages. The source flag `parallel_execution` reports a configured option, which only selects BAL-based execution for eligible blocks. [Pinned stage calculations](https://github.com/NethermindEth/nethermind/blob/8b187c8ce01590ea60cfae0aa6cc0665bb70c74e/src/Nethermind/Nethermind.Consensus/Processing/ProcessingStats.cs#L645) · [Pinned execution options](https://github.com/NethermindEth/nethermind/blob/8b187c8ce01590ea60cfae0aa6cc0665bb70c74e/src/Nethermind/Nethermind.Config/IBlocksConfig.cs)

## CLR compilation, allocation and pauses

Build the supplemental startup hook on the Google Cloud builder with the .NET 8 SDK. It has no NuGet package dependencies.

```sh
dotnet build bench/cross-client/mainnet-replay/nethermind-runtime/RuntimeSampler.csproj -c Release
```

Copy the resulting `bin/Release/net8.0/RuntimeSampler.dll` to the replay host. Pass its absolute path to `--nethermind-runtime-hook` along with `--nethermind-diagnostics`. The stock Nethermind executable loads the assembly using `DOTNET_STARTUP_HOOKS`. It exposes a user-only Unix socket for this process and takes no samples between requests. The driver verifies the kernel-reported peer PID and warms the serializer before measuring. It records process-wide JIT compilation duration, compiled methods and IL bytes, cumulative GC pauses, allocated bytes, generation collection counts and thread-pool completions. Heap size, thread count and pending work are snapshots. The JIT duration can exceed wall time when multiple threads compile. For compiler-thread CPU use the OS thread counters or a sampled CPU profile. [CLR JIT counters](https://learn.microsoft.com/en-us/dotnet/api/system.runtime.jitinfo) · [GC pause time](https://learn.microsoft.com/en-us/dotnet/api/system.gc.gettotalpauseduration) · [Thread-pool metrics](https://learn.microsoft.com/en-us/dotnet/api/system.threading.threadpool)

Nethermind requests a CLR no-GC region for eligible payloads. CLR 11 advances all three generation collection counts when entering these regions. On GCE, 100 successful entries raised each count by 100 while the last reported GC index and the cumulative pause duration stayed fixed. Ten forced full collections advanced both the index and the pause duration. Compare the counter changes with the last completed GC index and the pause timer. An unchanged pause timer measures the additional GC pause time that the CLR reported during replay. [CLR no-GC accounting](https://github.com/dotnet/runtime/blob/v11.0.0/src/coreclr/gc/no_gc.cpp#L12) · [Nethermind's Engine API no-GC region](https://github.com/NethermindEth/nethermind/blob/8b187c8ce01590ea60cfae0aa6cc0665bb70c74e/src/Nethermind/Nethermind.Merge.Plugin/EngineRpcModule.Paris.cs#L133)

## Payload and forkchoice spans

`nethermind-runtime/build-engine-stages.sh <new-build-directory>` applies `engine-stages.patch` to the exact upstream tarball and publishes with the upstream Linux x86-64 release settings and .NET SDK 11.0.100. Copy the whole `package` directory and `package-sha256.txt` to the benchmark host and verify every file. The diagnostic launcher sets `EXPB_NETHERMIND_BINARY` to the new executable. Pass `--nethermind-engine-stages --nethermind-diagnostics` for a trace. The executable defaults to leaving the new spans off. Its upstream version string stays the same, so record the executable digest in each result.

`nethermind-spans.jsonl` records the full block hash, monotonic start and wall duration in nanoseconds, Engine method, stage, and the managed thread IDs on entry and exit. All measured and warmup blocks must have one new-payload handler and one forkchoice handler. Conditional work can add sender recovery, validation wait, commit wait, canonical update and finalized/safe head notification spans. The two update spans cover the client method invocation and can enqueue deferred work. A sender job measures the wall time between worker entry and completion. Overlap with payload preparation or execution is expected. A zero or short wait for commit means the FCU had little remaining commit work to wait for. `nethermind-span-summary.json` reports counts and inclusive wall time by stage over measured blocks. Trace logging and the source-built binary can affect latency, so compare them with their own trace-disabled runs before estimating a speedup. [Pinned sender recovery](https://github.com/NethermindEth/nethermind/blob/8b187c8ce01590ea60cfae0aa6cc0665bb70c74e/src/Nethermind/Nethermind.Consensus/Processing/RecoverSignatures.cs) · [Pinned forkchoice processing](https://github.com/NethermindEth/nethermind/blob/8b187c8ce01590ea60cfae0aa6cc0665bb70c74e/src/Nethermind/Nethermind.Merge.Plugin/Handlers/ForkchoiceUpdatedHandler.cs)
