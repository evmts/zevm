# ZEVM Cross-Client Benchmark & Telemetry Suite

Reproducible, consensus-verified cross-client execution benchmark suite comparing **ZEVM** directly against **Reth**, **Nethermind**, and **Geth** over the canonical Ethereum **Engine API** (`engine_newPayloadV3` + `engine_forkchoiceUpdatedV3`) and **JSON-RPC** (`flood`-style concurrent keep-alive load).

Modeled directly on the Ethereum ecosystem's canonical client benchmarking standards:
- [`ethpandaops/benchmarkoor`](https://github.com/ethpandaops/benchmarkoor) & [`NethermindEth/gas-benchmarks`](https://github.com/NethermindEth/gas-benchmarks) (deterministic Engine API payload replay, MGas/s throughput)
- `reth bench new-payload` (isolated `newPayload` vs end-to-end `newPayload + forkchoiceUpdated` timing)
- Paradigm `flood` (concurrent JSON-RPC throughput & p50/p95 latency)
- `revme bench` / `evmone-bench` (pure EVM interpreter benchmarks: `snailtracer`, `transfer`, `analysis`)

## Status of the numbers

The latest numbers are the x86_64 Linux results in [`results/2026-12-07-77116d32/`](results/2026-12-07-77116d32/) (ZEVM binary `a95ed4f8…`, commit `77116d32`); see its `report.md`. [`results/2026-12-07-v0.2.0/`](results/2026-12-07-v0.2.0/) holds the earlier run on binary `7f8b4639…` (commit `2ecd0f53`). The Apple Silicon results below are the earlier `2026-12-03/04` baseline.

Published 3-round quiet-host cross-client results (Apple Silicon arm64, 16 CPUs, load average 7.0–11.5, full Guillotine default backend, Linux Docker vs Docker) live in [`results/2026-12-03-ship/`](results/2026-12-03-ship/):

- [`report.md`](results/2026-12-03-ship/report.md) — formatted tables for both `ram` and `disk` (20k accounts / 20k holders + cold restart) 3-round runs with min-max spreads, versions, and per-round load averages.
- [`ram-r3.json`](results/2026-12-03-ship/ram-r3.json) & [`disk-cold-r3.json`](results/2026-12-03-ship/disk-cold-r3.json) — raw consensus-verified Engine API + JSON-RPC samples across `reth`, `reth-durable`, `reth-serial`, `nethermind`, `geth`, `zevm-docker`, and native `zevm`.
- [`artifacts.json`](results/2026-12-03-ship/artifacts.json), [`wasm-full-bench.json`](results/2026-12-03-ship/wasm-full-bench.json), [`wasm-light-bench.json`](results/2026-12-03-ship/wasm-light-bench.json), [`guillotine-vs-mini.txt`](results/2026-12-03-ship/guillotine-vs-mini.txt), and [`zig-bench-all.txt`](results/2026-12-03-ship/zig-bench-all.txt) — binary/WASM artifact telemetry, browser WASM benchmarks, Guillotine vs `guillotine-mini`, and all 16 Zig microbenchmark suites.

Every client in both runs returned `VALID` for every sealed payload and ended on the identical canonical `blockHash` and `stateRoot`, with `0` blocks lost across cold restart. Key caveats:
- ZEVM's `--storage=disk` mode persists durably via its pure-Zig LSM KV store (`fsync` per commit) and recovers cold with 0 lost blocks, but hydrates live state into Voltaire's in-memory `StateManager` rather than paging an on-disk trie (larger-than-RAM prestates are not yet tested).
- `reth` runs multi-core transaction prewarming + precompile caching; `reth-serial` disables both to isolate single-threaded execution (where ZEVM matches `ecrecover_4k` at 141 vs 141 MGas/s and beats `reth-serial` 1.5× on `modexp256_5k` and `bn254mul_2k`).
- The older single-round smoke files in [`results/2026-11-29-smoke/`](results/2026-11-29-smoke/) are retained as historical reference only.

## Methodology & Fairness Guarantees

1. **Consensus-verified payload replay**:
   - Deterministic Cancun genesis (`chainId=31337`, `gasLimit=60M`, 64 funded EOAs + 4 benchmark contracts +
     optional `--accounts=N` prestate accounts and `--holders=N` ERC-20 holder slots).
   - Canonical `ExecutionPayloadV3` blocks are sealed once by **Geth** (reference EL) and cached in
     `.cache/sealed_payloads*.json`.
   - Every client imports the **exact same sealed payloads** via JWT-authenticated `engine_newPayloadV3` +
     `engine_forkchoiceUpdatedV3`.
   - The harness fails unless every client agrees on `genesisHash`, returns `VALID` for every payload and
     forkchoice update, and reports the last sealed block's `blockHash` and `stateRoot` as its canonical head.
     After a `--restart-after` restart it also checks that the head survived.
2. **Precompile inputs differ on every call, which does not defeat every cache**:
   - Every precompile stress block (`ecrecover`, `modexp256`, `bn254mul`) mutates a 32-byte input word (`+1`) on
     **every iteration** and starts from a distinct per-tx seed, so a cache keyed on input never hits within one
     execution of a block.
   - Reth also runs a block's transactions on prewarming threads before the canonical pass, and its precompile
     cache can serve the canonical pass from those results. The `reth-serial` client
     (`--engine.disable-prewarming --engine.disable-precompile-cache`) exists to measure that share. It has not
     been run yet, so the size of the effect is unmeasured.
3. **Same-kernel Linux Docker comparison**:
   - `zevm-docker` runs a `ReleaseFast` Linux container (`Dockerfile.zevm`) on the same Linux kernel and Docker
     network stack as `reth`, `nethermind`, and `geth`. The native `zevm` client runs on the host OS and skips
     the Docker port forward, so compare the Docker clients with `zevm-docker`.
4. **Storage is labeled on every row**:
   - `--storage=ram` (default, the original suite): ZEVM keeps all state in memory with no `--datadir`. Reth,
     Geth, and Nethermind use their normal on-disk databases in a bind-mounted host temp directory. ZEVM rows
     carry `"storage": "in-ram"` and the other clients `"storage": "on-disk"`.
   - `--storage=disk`: every client persists. ZEVM runs with `--datadir` (WAL + snapshot, fsync per commit) and
     the Docker clients keep their database on a Docker named volume, which lives on the VM's own file system.
     Every row carries `"storage": "on-disk"`.
   - ZEVM's `--datadir` store is durable but not disk-backed for reads: the whole state is loaded into memory on
     start. Reth (MDBX), Geth (Pebble), and Nethermind (RocksDB) read state from disk on demand.
5. **Spread and machine load are recorded**:
   - `--rounds=N` restarts each client on a fresh data location N times. Result rows hold the median plus
     `min`, `max`, and every sample (`newPayloadMsSpread`, `fcuMsSpread`, `totalMsSpread`, `rpsSpread`).
   - Each round records the host load average at start and end, the client's `web3_clientVersion`, and the
     Docker image id, because the Docker clients use `:latest` tags.

## Quick Start

### 1. Build Linux ReleaseFast ZEVM Container
```bash
docker build -f bench/cross-client/Dockerfile.zevm \
  --build-context voltaire=.deps/voltaire \
  --build-context guillotine_mini=.deps/guillotine-mini \
  --build-context guillotine=.deps/guillotine \
  -t zevm-bench:local .
```

### 2. Run Full Cross-Client Suite (Engine API + Telemetry + RPC Flood, in-RAM ZEVM)
```bash
node bench/cross-client/engine_gas_bench.mjs \
  --reseal \
  --clients=reth,nethermind,geth,zevm-docker,zevm,zevm-profile \
  --rounds=3 --max-load=12 --rpc-secs=2
```

### 3. Run the On-Disk, Large-Prestate, Cold-Restart Suite
```bash
node bench/cross-client/engine_gas_bench.mjs \
  --storage=disk \
  --accounts=200000 --holders=200000 --cold-workloads \
  --restart-after=prestate_erc20_500tx \
  --clients=reth,reth-durable,nethermind,geth,zevm-docker,zevm,zevm-profile \
  --rounds=3 --max-load=12 --rpc-secs=0
```

What this run does for each client:

```
start on an empty data location
  -> import 11 blocks (8 original workloads + prestate_accounts_1000tx + prestate_erc20_500tx)
  -> graceful stop (SIGTERM, up to 60 s)
  -> drop the Docker VM page cache (Docker clients only)
  -> restart on the same data location, time until JSON-RPC answers
  -> check the head is still block 11; re-import and count any block the client lost
  -> import cold_accounts_1000tx and cold_erc20_500tx (targets never read before the restart)
  -> check the final head hash and state root
```

- `prestate_*` and `cold_*` have the same shape and touch disjoint prestate accounts and holder slots spread
  across the whole prestate, so `cold_*` minus `prestate_*` is the cost of reading state the process has not
  cached.
- `reth-durable` adds `--engine.persistence-threshold 0 --engine.memory-block-buffer-target 0`, which makes Reth
  write each block to MDBX before answering. Default Reth persists in the background.
- The native `zevm` client keeps its datadir on the macOS host. macOS `fsync` does not flush the drive cache
  and the host page cache cannot be dropped without root, so use `zevm-docker` for the same-file-system row.
- This is a cold-cache test, not a larger-than-memory test. 200,000 accounts and 200,000 slots fit in memory on
  any modern machine. A prestate larger than RAM has not been built or run.

### 4. Render Result Tables
```bash
node tools/bench_cross_client_report.mjs bench/.results/cross-client-latest.json --out report.md
```

### 5. Run Pure EVM Interpreter Benchmark (`revme` vs `guillotine`)
```bash
node bench/cross-client/evm_engine_bench.mjs
```

### 6. Run Artifact Size, Cold-Start & RSS Measurement
```bash
node tools/measure_artifacts.mjs
```

### 7. Replay the 1,000-Block Chain at a Fixed Arrival Interval
```bash
node bench/cross-client/chain_1000_bench.mjs --clients=zevm-flat,reth --arrival-ms=20
```

By default `chain_1000_bench.mjs` sends a block only after the previous one finishes. A client that stalls for
70 ms then shows one slow block, because the blocks that would have been waiting were never sent (coordinated
omission). With `--arrival-ms=N`, block `i` is due `i * N` ms after the replay starts, on one monotonic clock.
Each block still waits for its parent's `newPayload` and `forkchoiceUpdated`, so no block is dropped, reordered or
sent concurrently. A late block starts as soon as it can, and later due times do not move.

`N` is a positive decimal number of milliseconds. The flag cannot be combined with `--crash-recovery` or
`--seal-only`. Results go to `bench/.results/chain-<blocks>-arrival-<N>ms-results.json` with
`"benchmark": "chain-1000-fixed-arrival"`, `config.arrivalMs`, and an `arrival` object per client. Without the flag,
the output has none of these.

| Field in `arrival` | Meaning |
|---|---|
| `arrivalToCompletionMs` | Due time to the `VALID` forkchoice response, so it includes queueing. p50, p95, p99, max |
| `startLagMs` | Due time to the `newPayload` send. `final` is the last block's lag |
| `missedDeadlines` | Blocks that finished after the next block was due, i.e. took longer than `N` ms from arrival |
| `offeredBlocksPerSec` | `1000 / N` |
| `deliveredBlocksPerSec`, `deliveredMgasPerSec` | Completed work over `rateWindowSec`, which includes idle time |
| `rateWindowSec` | Start of the replay to the last completion, or to the end of the last block's `N` ms slot if that is later |
| `serviceUtilization` | Total request time divided by `blocks * N`. Above 1, the client cannot keep up at this interval |
| `fcuMs` | `forkchoiceUpdated` round trip: p50, p95, p99, max |
| `harnessStartDelayMs` | The part of a block's start lag added after the previous block finished: checkpoints, memory sampling and timer overshoot |
| `harnessWorkMs` | Total time spent on checkpoints, memory sampling and bookkeeping |

How to read a run:

- A client that keeps up delivers the offered rate, whatever its speed. `deliveredMgasPerSec` is then set by `N` and
  is not a throughput result. Compare latency and missed deadlines instead.
- Fields outside `arrival`, such as `sustainedMgasPerSec`, `blocksPerSec` and `p99MsPerBlock`, keep their definitions.
  They cover request time only and are not the delivered rate. Do not compare them with unpaced runs either, because a
  paced client can flush and compact while it is idle.
- If `startLagMs.final` is large, the run ended with a backlog. Under sustained overload the lag grows with the chain
  length, so the percentiles describe the run length as much as the client.

Limitations:

- Client start and the genesis check finish before the first due time and are reported in `readyMs`. Checkpoints and
  memory sampling run between blocks and do not pause the schedule, so they can delay blocks. Check
  `harnessStartDelayMs` before blaming the client. Blocks queued behind such a delay show it as ordinary start lag.
- Node timers have about 1 ms resolution, so an idle client still shows a small start lag. Intervals of a few
  milliseconds or less mostly measure the timer and overload.
- Arrivals are evenly spaced, and there is one run per client. Mainnet slots are 12 s apart, so short intervals are a
  stress test and not a Mainnet simulation. At long intervals a client may close the idle connection; the harness does
  not retry a reset request, and the run fails.

The schedule, stall, recovery and flag tests use a fake clock and need no client or network:

```bash
node --test bench/cross-client/arrival_schedule.test.mjs
```

## Flags

| Flag | Default | Effect |
|---|---|---|
| `--clients=a,b` | all six original clients | `reth`, `reth-durable`, `reth-serial`, `nethermind`, `geth`, `zevm-docker`, `zevm`, `zevm-profile` |
| `--rounds=N` | 1 | Fresh client and data location per round; medians plus min, max, samples |
| `--storage=ram\|disk` | `ram` | See methodology item 4 |
| `--restart-after=<workload>` | off | Graceful stop, page-cache drop, restart, head check (needs `--storage=disk`) |
| `--accounts=N` | 0 | Extra funded prestate accounts |
| `--holders=N` | 0 | Give the first N extra accounts an ERC-20 balance (N storage slots) |
| `--cold-workloads` | off | Append `prestate_*` and `cold_*` blocks (needs `--accounts >= 4000`) |
| `--max-load=N`, `--load-wait-secs=S` | off, 600 | Wait for the 1-minute load average to drop below N before each round |
| `--rpc-secs=S` | 2 | Seconds per JSON-RPC flood workload; 0 skips the flood |
| `--reseal` | off | Reseal payloads with Geth instead of reading `.cache/` |
| `--zevm-bin=PATH`, `--zevm-image=TAG` | `zig-out/bin/zevm`, `zevm-bench:local` | ZEVM build under test |
| `--geth-image`, `--reth-image`, `--nethermind-image` | `:latest` tags | Pin a client image |
| `--out=PATH` | `bench/.results/cross-client<suffix>-latest.json` | Result file |

## What the 2026-11-29 single-round runs showed

These are observations from one round at load 37 to 50, kept because they point at defects that do not depend
on timing precision. Full tables: [`results/2026-11-29-smoke/tables.md`](results/2026-11-29-smoke/tables.md).

| Observation | Evidence (file in `results/2026-11-29-smoke/`) |
|---|---|
| All clients agree on consensus in both modes and across a restart | Every run completed; the harness throws on any `VALID`, head hash, or state root mismatch |
| No client lost a block across a graceful restart | `restart.blocksLost` is 0 for zevm, geth, reth, reth-durable, nethermind in `on-disk-restart-20k-1round.json` |
| ZEVM re-executed the whole chain on the first payload after a `--datadir` restart | `cold_accounts_1000tx`: 2,222 ms on ZEVM against 54 to 453 ms on the other clients; telemetry `stateReplay` 2,094 ms of a 2,249 ms block in `zevm-profile-on-disk-restart-20k-before-fix.json`. Fixed in `src/node/runtime.zig` (`copyCanonicalHeadState`); measured on 2026-12-03 below |
| ZEVM `--datadir` adds a state-sized cost to every mutating RPC | With 20,000 accounts and 20,000 slots, `engine_newPayloadV3` wall time exceeds the telemetry block total by 17 to 45 ms on every pre-restart block, and `engine_forkchoiceUpdatedV3` costs 22 to 177 ms against 0.6 to 10 ms in RAM mode |
| ZEVM restart is fast at this size | Ready 0.3 s after restart with a 9 MiB datadir; Reth 0.7 s, Reth durable 1.5 s, Nethermind 23.9 s, Geth 29.5 s (Docker start included for those four, under load) |

## 2026-12-03 ZEVM before/after runs (load 12 to 19)

ZEVM-only runs on the same 16-core arm64 Mac, `before` = commit `7f48c64e`, `after` = native ECRECOVER and warm
engine trie caches. Files: [`results/2026-12-03-perf-v2/`](results/2026-12-03-perf-v2/). The load is below the
core count, but other jobs shared the host; compare only the paired rows.

| Block (`engine_newPayloadV3`, ms) | before | after | Note |
|---|---:|---:|---|
| `precompile_ecrecover_4k`, in-RAM, median of 3, two pairs | 209, 202 | 130, 133 | ECRECOVER on libsecp256k1 in nested calls |
| `precompile_modexp256_5k`, same runs | 56, 57 | 53, 53 | Unchanged code; noise level |
| `precompile_bn254mul_2k`, same runs | 89, 91 | 85, 89 | Unchanged code; noise level |
| `cold_accounts_1000tx`, first block after a 20k restart | 109.5 | 153.1 | Both builds rebuild the tries once; one round, noise |
| `cold_erc20_500tx`, second block after the restart | 84.2 | 37.5 | Telemetry total 63.6 to 15.7 ms; account leaves hashed 20,069 to 66 |

The 888 ms `stateRoot` of the 2026-11-29 profile was nested inside the 2,094 ms `stateReplay`: it summed the
state roots of the replayed blocks. With the replay gone, a cold rebuild of the 20,000-account trie costs about
6 to 24 ms and the 20,000-slot storage trie about 20 to 50 ms, paid once on the first block after a restart.

## ZEVM Built-in Telemetry & Perfetto Tracing

ZEVM ships zero-overhead-when-disabled (`atomic.load(.monotonic)`) stage-level telemetry in `src/telemetry.zig`:

- **Enable via environment**:
  ```bash
  ZEVM_PROFILE=1 ZEVM_TRACE_FILE=bench/.results/zevm-engine-trace.json ./zig-out/bin/zevm ...
  ```
- **Inspect live via JSON-RPC**:
  - `zevm_telemetry` — 17 nanosecond block stages (`headerCheck`, `stateReplay`, `txDecode`, `sigRecovery`, `systemCallsPre`, `txValidate`, `evmExec`, `hostState`, `withdrawals`, `systemCallsPost`, `pruneEmpty`, `txsRoot`, `receiptsRoot`, `storageRoots`, `stateRoot`, `persist`, `total`), 11 operational counters (SLOAD/SSTORE/account/code reads, storage trie & code hash cache hits, EVM instance creation vs reuse), and per-RPC-method log2 latency histograms (`p50/p95/p99`, `parseNs/dispatchNs/serializeNs`).
  - `zevm_chromeTrace` — returns Chrome Trace Event JSON ready for [ui.perfetto.dev](https://ui.perfetto.dev).
  - `zevm_resetTelemetry` / `zevm_setTelemetry([bool])` — zero-restart runtime toggling.

## Plugging ZEVM into `ethpandaops/benchmarkoor`

ZEVM speaks standard Geth genesis (`--genesis`) and JWT-authenticated Engine API (`--authrpc.jwtsecret`), so it plugs directly into `ethpandaops/benchmarkoor`'s client matrix:

```yaml
# benchmarkoor clients.yaml entry for ZEVM
zevm:
  image: zevm-bench:local
  ports:
    rpc: 8545
    engine: 8551
  args:
    - --config=/configs/zevm.json
    - --authrpc.jwtsecret=/configs/jwt.hex
  env:
    ZEVM_LOG_LEVEL: err
    # Optional per-stage profiling & Perfetto export:
    # ZEVM_PROFILE: "1"
    # ZEVM_TRACE_FILE: /results/zevm-trace.json
```
