# ZEVM Cross-Client Benchmark & Telemetry Suite

Reproducible, consensus-verified cross-client execution benchmark suite comparing **ZEVM** directly against **Reth**, **Nethermind**, and **Geth** over the canonical Ethereum **Engine API** (`engine_newPayloadV3` + `engine_forkchoiceUpdatedV3`) and **JSON-RPC** (`flood`-style concurrent keep-alive load).

Modeled directly on the Ethereum ecosystem's canonical client benchmarking standards:
- [`ethpandaops/benchmarkoor`](https://github.com/ethpandaops/benchmarkoor) & [`NethermindEth/gas-benchmarks`](https://github.com/NethermindEth/gas-benchmarks) (deterministic Engine API payload replay, MGas/s throughput)
- `reth bench new-payload` (isolated `newPayload` vs end-to-end `newPayload + forkchoiceUpdated` timing)
- Paradigm `flood` (concurrent JSON-RPC throughput & p50/p95 latency)
- `revme bench` / `evmone-bench` (pure EVM interpreter benchmarks: `snailtracer`, `transfer`, `analysis`)

## Methodology & Fairness Guarantees

1. **100% Consensus-Verified Payload Replay**:
   - Deterministic Cancun genesis (`chainId=31337`, `gasLimit=60M`, 64 funded EOAs + 4 benchmark contracts + optional `--accounts=N` state bloat).
   - Canonical `ExecutionPayloadV3` blocks are sealed once by **Geth** (reference EL) and cached in `.cache/sealed_payloads*.json`.
   - Every client imports the **exact same sealed payloads** via JWT-authenticated `engine_newPayloadV3` + `engine_forkchoiceUpdatedV3`.
   - The harness asserts **100% agreement** on `genesisHash`, `VALID` payload status, `blockHash`, and post-block `stateRoot`.
2. **Zero Precompile Cache Cheating**:
   - Every precompile stress block (`ecrecover`, `modexp256`, `bn254mul`) mutates a 32-byte input word (`+1`) on **every iteration** and starts from a distinct per-tx seed, defeating input-memoization caches (such as Reth's `PrecompileCache`).
3. **Same-Kernel Linux Docker Comparison**:
   - `zevm-docker` runs a `ReleaseFast` Linux container (`Dockerfile.zevm`) on the exact same Linux kernel and Docker network stack as `reth`, `nethermind`, and `geth`.
4. **Honest Persistence Accounting**:
   - ZEVM currently runs an in-memory state database (no persistent disk MDBX/Pebble/MonadDb yet). Storage-heavy workloads (`storage_cold_1200slots`) and `--accounts=N` prestate scaling runs explicitly annotate this distinction.

## Quick Start

### 1. Build Linux ReleaseFast ZEVM Container
```bash
docker build -f bench/cross-client/Dockerfile.zevm \
  --build-context voltaire=.deps/voltaire \
  --build-context guillotine_mini=.deps/guillotine-mini \
  -t zevm-bench:local .
```

### 2. Run Full Cross-Client Suite (Engine API + Telemetry + RPC Flood)
```bash
node bench/cross-client/engine_gas_bench.mjs \
  --reseal \
  --clients=reth,nethermind,geth,zevm-docker,zevm,zevm-profile \
  --rpc-secs=2
```

### 3. Run Large-Prestate Scaling Test (10,000 Genesis Accounts)
```bash
node bench/cross-client/engine_gas_bench.mjs \
  --accounts=10000 \
  --clients=reth,nethermind,geth,zevm-docker,zevm-profile \
  --rpc-secs=0
```

### 4. Run Pure EVM Interpreter Benchmark (`revme` vs `guillotine`)
```bash
node bench/cross-client/evm_engine_bench.mjs
```

### 5. Run Artifact Size, Cold-Start & RSS Measurement
```bash
node tools/measure_artifacts.mjs
```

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
