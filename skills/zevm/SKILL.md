---
name: zevm
description: Operate, query, trace, debug, benchmark, and verify ZEVM Ethereum execution nodes across CLI, HTTP/WS server mode, Engine API, full-node flat_lsm storage, trustless light client, live Geth fail-fast shadow-diff mode, Prometheus/OTel observability, and the native `zevm mcp` MCP server. Use whenever running, inspecting, profiling, debugging, or integrating with ZEVM.
---

# ZEVM Agent Skill

ZEVM is a high-performance Ethereum execution client written in Zig (Guillotine EVM + Nethermind-inspired `flat_lsm` FlatDB/PathTrie/NativeFlatKv LSM storage + trustless Helios-style light client).

## 1. Native MCP Server (`zevm mcp`)

ZEVM ships a built-in zero-dependency Model Context Protocol (MCP) JSON-RPC 2.0 server over stdio (stream-bounded 8 MiB lines, strict JSON-RPC 2.0 validation, bounded HTTP timeouts):

```bash
zevm mcp \
  --rpc-url http://127.0.0.1:8545 \
  --engine-url http://127.0.0.1:8551 \
  --metrics-url http://127.0.0.1:6060 \
  --jwt-secret /path/to/jwt.hex
```

- Run `zevm mcp --help` for all options.
- Environment variable defaults: `ZEVM_RPC_URL`, `ZEVM_ENGINE_URL`, `ZEVM_METRICS_URL`, `ZEVM_JWT_SECRET` (unreadable/invalid secret files fail startup rather than silently falling back).
- **Security boundary**: `zevm_engine_rpc` is strictly bound to the operator-configured `--engine-url` (per-call `engineUrl` overrides are rejected with `-32602` and redirects are disallowed so JWT credentials can never leak). Per-call `rpcUrl`/`metricsUrl` overrides are restricted to loopback or configured origins unless the operator explicitly passes `--allow-arbitrary-urls`.
- **Node-selection precedence**: passing `rpcUrl` alone queries that node's JSON-RPC directly and unwraps `.result`; passing `metricsUrl` alone queries that observability HTTP server directly; omitting both queries `--metrics-url` first with bare-JSON fallback to `--rpc-url`.

### MCP Client Registration (`.mcp.json` / Claude / Antigravity)
```json
{
  "mcpServers": {
    "zevm": {
      "command": "zevm",
      "args": [
        "mcp",
        "--rpc-url", "http://127.0.0.1:8545",
        "--engine-url", "http://127.0.0.1:8551",
        "--metrics-url", "http://127.0.0.1:6060",
        "--jwt-secret", "/data/jwt.hex"
      ]
    }
  }
}
```

### MCP Tools (10, with `readOnlyHint`/`destructiveHint` annotations)
| Tool | Read-Only | Purpose |
|---|---|---|
| `zevm_rpc` | No | Invoke any JSON-RPC method (`eth_*`, `debug_*`, `txpool_*`, `net_*`, `web3_*`, `zevm_*`, `anvil_*`) |
| `zevm_engine_rpc` | No | Invoke JWT-authenticated Engine API methods (`engine_*`) on operator-bound `--engine-url` |
| `zevm_node_health` | Yes | Node health, readiness (`ready`, `notReadyReason`), chain head, snap-sync phase, peers, uptime, RSS |
| `zevm_light_sync_status` | Yes | Trustless light client sync status (`zevm_lightSyncStatus`: checkpoint, beacon slot, finality) |
| `zevm_storage_stats` | Yes | Inspect `flat_lsm` FlatDB layers, account/storage LRU hits & misses, code cache entries/bytes, LSM block cache, RSS |
| `zevm_telemetry` | Yes | Per-stage block timings (`mgas/s`, `sigRecovery`, `evmExec`, `hostState`, `storageRoots`, `stateRoot`, `persist`), lifetime totals, and RPC p50/p95/p99 |
| `zevm_trace` | Yes | Export parent/child block-stage & RPC spans in `chrome` (Perfetto) or `otel` (OTLP/JSON) |
| `zevm_shadow_diff` | Yes | Inspect live Geth shadow-diff counters (`comparedTotal`, `matchedTotal`, `divergedTotal`, `transportErrors`, `lastMethod`, `lastDiff`) |
| `zevm_metrics` | Yes | Fetch raw Prometheus 0.0.4 `/metrics` exposition |
| `zevm_cli_reference` | Yes | Return CLI usage and flags for `all`, `fullnode`, `light`, `dev`, `shadow`, or `observability` |

### MCP Resources (6)
- `zevm://node/health`, `zevm://node/storage`, `zevm://node/telemetry`, `zevm://node/shadow-diff`, `zevm://node/metrics`, `zevm://docs/cli-reference`

## 2. Operating Modes (CLI & Server Mode)

### Full Node (`flat_lsm` — Mainnet / Sepolia / Hoodi + Engine API + P2P)
```bash
ZEVM_PROFILE=1 zevm --network mainnet \
  --datadir /data/zevm \
  --storage-engine flat_lsm \
  --sync-mode snap \
  --cache-mb 4096 \
  --history-retention 10064 \
  --p2p-port 30303 --max-peers 50 --snap \
  --engine-host 127.0.0.1 --engine-port 8551 --authrpc.jwtsecret /data/jwt.hex \
  --host 127.0.0.1 --port 8545 \
  --metrics-host 127.0.0.1 --metrics-port 6060
```
- `--sync-mode <snap|full>`: selects initial sync strategy (default `snap` with `--network`). `--snap` advertises and serves `snap/1` ranges to peers.
- `--history-retention <blocks|all>`: defaults to `10064` blocks (~33 hours of reverse-diff history); pass `--history-retention all` for archive retention or `0` to disable historical reverse-diffs.
- Optional flags: `--in-memory`, `--era1-dir /data/era1`, `--bootnodes <enode,...>`, `--fork-policy <extend-only|longest-chain>`, `--config <path>`.
- `--metrics-host` defaults strictly to `127.0.0.1` even if `--host 0.0.0.0` is set, preventing accidental public exposure of unauthenticated `/debug/*` endpoints.
- **Post-launch verification**: check `curl -s http://127.0.0.1:6060/healthz` (`chainId`, `storageEngine: "flat_lsm"`, `snapPhase`, `clTargetActive`, `peers`) and `curl -i http://127.0.0.1:6060/readyz` (`503` while syncing/snap-syncing, `200` when caught up).

### Dev / Fork Server (Anvil/Hardhat/Tevm Compatible)
```bash
zevm --host 127.0.0.1 --port 8545 \
  --fork-url https://eth.llamarpc.com \
  --fork-block-number 21000000 \
  --mining auto \
  --metrics-port 6060
```
- Supports `--chain-id`, `--genesis <path>`, `--chain-rlp <path>`, `--mining <auto|manual|interval>`, `--block-time <sec>`, `--fork-follow`, and `--execution-apis` (loopback only).
- Loopback dev servers **without** `--engine-port` expose `anvil_*`, `hardhat_*`, `evm_*`, `tevm_*`, and mutating `zevm_*` (`zevm_setTelemetry`, `zevm_resetTelemetry`). When `--engine-port` is enabled or `--host` is non-loopback, dev mutators are disabled; pass `ZEVM_PROFILE=1` at launch or scrape `--metrics-port`.
- **Post-launch verification**: `eth_chainId` + `web3_clientVersion` (`zevm/0.2.0`).

### Trustless Light Client (Helios-style Beacon Sync + MPT Proofs)
```bash
zevm --mode light --network mainnet \
  --consensus-rpc-url https://lodestar-mainnet.chainsafe.io \
  --execution-rpc-url https://eth.llamarpc.com \
  --checkpoint 0x<weak-subjectivity-root> \
  --checkpoint-dir ~/.zevm/checkpoints \
  --max-checkpoint-age-seconds 1209600 \
  --host 127.0.0.1 --port 8545 \
  --metrics-port 6060
```
- Optional `--strict-checkpoint-age` rejects stale checkpoints. `--debug-shadow-engine` is rejected in `--mode light`.
- **Post-launch verification**: query `zevm_lightSyncStatus` (or `curl -i http://127.0.0.1:6060/readyz`, which returns `503` with `notReadyReason: "light_client_not_synced"` until beacon sync verifies a head, then `200`), then verify an MPT-proven read such as `eth_getBalance` / `eth_getProof`.

## 3. Side-by-Side Live Geth Fail-Fast Shadow Mode

Run ZEVM alongside a reference Geth node on identical genesis/head to mirror deterministic HTTP & WebSocket JSON-RPC and Engine API requests (including notifications, filtered batches, and automatic `engine_forkchoiceUpdated*` -> `engine_getPayload*` `payloadId` translation), deep-compare responses (envelope `jsonrpc`/`id`, `result` vs missing, `error.code` + `error.data` revert payload), and terminate violently on mismatch:

1. **Preflight (required before enabling fail-fast)**: verify identical genesis hash (`eth_getBlockByNumber("0x0", false)`) and identical head block on both ZEVM and Geth, and **do NOT pass `--execution-apis`** (it adds non-standard `blockTimestamp` fields to tx/receipt/log responses that diverge from Geth).
2. **Launch**:
```bash
zevm --datadir /tmp/zevm --storage-engine flat_lsm \
  --genesis /tmp/genesis.json \
  --engine-host 127.0.0.1 --engine-port 8551 --authrpc.jwtsecret /tmp/jwt.hex \
  --host 127.0.0.1 --port 8545 \
  --debug-shadow-rpc http://127.0.0.1:18545 \
  --debug-shadow-engine http://127.0.0.1:18551 \
  --debug-shadow-dump /tmp/zevm-divergence.json \
  --metrics-port 6060
```
- **Exit codes in fail-fast mode (default)**: `134` on semantic divergence, `135` on reference Geth transport error/timeout (15s idle / 30s total). Flushes `ZEVM_TRACE_FILE` if set, and writes the divergence dump once with `0600` permissions (redacted by default; set `ZEVM_SHADOW_RAW_DUMP=1` for unredacted replay capture). Pass `--debug-shadow-no-abort` to log and count without exiting.
- **Skipped client-local/nondeterministic methods**: `zevm_*`, `anvil_*`, `hardhat_*`, `evm_*`, `tevm_*`, `admin_*`, `txpool_*`, `miner_*`, `web3_clientVersion`, `engine_getClientVersionV1`, `engine_exchangeCapabilities`, `eth_syncing`, `net_peerCount`, `eth_gasPrice`, `eth_maxPriorityFeePerGas`, `eth_accounts`, `eth_estimateGas`, `eth_subscribe`/`eth_unsubscribe`, and filter RPCs.
- **Live verification suites**:
  - `node tools/test_shadow_and_observability.mjs --zevm-bin ./zig-out/bin/zevm`
  - `node tools/geth_diff_rpc.mjs --zevm-bin ./zig-out/bin/zevm --geth-image docker.io/ethereum/client-go:v1.17.12`

## 4. Observability, Profiling & Distributed Tracing

Enable profiling at startup via `ZEVM_PROFILE=1` (or `ZEVM_PROFILE=log` for stderr per-block lines), `ZEVM_TRACE_FILE=/tmp/trace.json` (flushed on clean exit and before shadow-diff abort), `OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:4318` (optional OTLP/HTTP push on shutdown), or dynamically on loopback dev nodes via `zevm_setTelemetry([true])`.

| Endpoint / RPC | Format | Contents |
|---|---|---|
| `GET/HEAD /metrics` | Prometheus 0.0.4 | Full `# HELP`/`# TYPE` grouped exposition: `zevm_ready`, head, peers, snap state-set & counters, FlatDB layers & account/storage/code cache metrics, LSM block cache, monotonic lifetime `zevm_telemetry_stage_seconds_total`, RPC counters & summary (`0.5`/`0.95`/`0.99` + `_sum`/`_count`), shadow-diff counters, Linux/macOS RSS, uptime |
| `GET/HEAD /healthz` / `/readyz` | JSON | Liveness (`/healthz`) and mode-aware readiness (`/readyz`: `503` + `"status":"not_ready","ready":false` whenever syncing, mid-snap-sync, or light-client unready) |
| `GET /debug/telemetry` or `zevm_telemetry` | JSON | Recent 256-block & monotonic lifetime stage breakdowns (`headerCheck`, `stateReplay`, `txDecode`, `sigRecovery`, `evmExec`, nested `hostState`, `storageRoots`, `stateRoot`, `persist`) + 64-bucket RPC histograms |
| `GET /debug/trace` or `zevm_chromeTrace` | Chrome Trace JSON | Perfetto / `chrome://tracing` timeline with parent block spans, per-stage child spans, and RPC spans |
| `GET /debug/otel` or `zevm_otelTrace` | OpenTelemetry OTLP/JSON | Standard `resourceSpans` v1 with capture-time invariant `traceId`/`spanId`/`parentSpanId`, `eth.block.number`, and error status |
| `GET /debug/storage` or `zevm_storageStats` | JSON | `flat_lsm` FlatDB layers, account/storage cache hits/misses/entries, code cache entries/usedBytes, LSM block cache, RSS (`null` flatDb/lsmBlockCache when not `flat_lsm`) |
| `GET /debug/shadow` or `zevm_shadowDiffStatus` | JSON | Live Geth shadow-diff counters (`comparedTotal`, `matchedTotal`, `divergedTotal`, `transportErrors`, `lastMethod`, `lastDiff`) |

### Diagnostic Playbook
1. **High block latency?** Launch with `ZEVM_PROFILE=1 --metrics-port 6060` (or `zevm_setTelemetry([true])` on loopback dev servers), inspect `/debug/telemetry` stage breakdown (`sigRecovery` vs `evmExec` [includes nested `hostState`] vs `storageRoots` vs `stateRoot` vs `persist`), and load `/debug/trace` in Perfetto or scrape `/debug/otel`.
2. **High RSS or slow cold reads?** Check `/debug/storage` (`lsmBlockCache.usedBytes / budgetBytes`, `flatDb.layers`, `accountCache` & `storageCache` hits/misses, `codeCache.entries` & `usedBytes`, `residentMemoryBytes`). Tune `--cache-mb` and `--history-retention`.
3. **Consensus or RPC parity issue?** Run shadow mode (`--debug-shadow-rpc` + `--debug-shadow-engine`, without `--execution-apis`) and inspect `--debug-shadow-dump` plus `debug_traceTransaction` / `eth_getProof`.
4. **Sync stuck?** Check `/readyz` (`notReadyReason`, `snapPhase`, `snapPivotBlock`, `snapAccountsSynced`, `clTargetActive`), `eth_syncing`, `net_peerCount`, and (for light mode) `zevm_lightSyncStatus`.

## 5. Verification, Fuzzing & Benchmarks

- Fast checks: `sh .smithers/checks/fast-check.sh`
- Full unit & integration tests: `zig build test -Doptimize=ReleaseSafe`
- Official Ethereum suites: `zig build verify`, `zig build verify-latest-state`, `zig build verify-mid-forks`, `zig build verify-early-state`, `zig build genesis-basic-tests`, `zig build blockchain-tests-archive`
- 4-layer formal verification (Lean 4 + Z3 SMT + LLVM IR + Zean): `zig build verify-formal`
- Native `std.testing.fuzz` targets: `zig build fuzz`
- Subsystem & cross-client benchmarks: `zig build bench -Doptimize=ReleaseFast`, `zig build bench-microarch -Doptimize=ReleaseFast`, and `node bench/cross-client/engine_gas_bench.mjs`
