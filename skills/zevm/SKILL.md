---
name: zevm
description: Operate, query, trace, debug, benchmark, and verify ZEVM Ethereum execution nodes across CLI, HTTP/WS server mode, Engine API, full-node flat_lsm storage, trustless light client, live Geth fail-fast shadow-diff mode, Prometheus/OTel observability, and the native `zevm mcp` MCP server. Use whenever running, inspecting, profiling, debugging, or integrating with ZEVM.
---

# ZEVM Agent Skill

ZEVM is a high-performance Ethereum execution client written in Zig (Guillotine EVM + Nethermind-inspired `flat_lsm` FlatDB/PathTrie/NativeFlatKv LSM storage + trustless Helios-style light client).

## 1. Native MCP Server (`zevm mcp`)

ZEVM ships a built-in zero-dependency Model Context Protocol (MCP) JSON-RPC 2.0 server over stdio:

```bash
zevm mcp \
  --rpc-url http://127.0.0.1:8545 \
  --engine-url http://127.0.0.1:8551 \
  --metrics-url http://127.0.0.1:6060 \
  --jwt-secret /path/to/jwt.hex
```

Environment variable defaults: `ZEVM_RPC_URL`, `ZEVM_ENGINE_URL`, `ZEVM_METRICS_URL`, `ZEVM_JWT_SECRET`.

### MCP Tools
| Tool | Purpose |
|---|---|
| `zevm_rpc` | Invoke any JSON-RPC method (`eth_*`, `debug_*`, `txpool_*`, `net_*`, `web3_*`, `zevm_*`, `anvil_*`) |
| `zevm_engine_rpc` | Invoke JWT-authenticated Engine API methods (`engine_*`) with auto-signed HS256 Bearer auth |
| `zevm_node_health` | Composite health check (`/healthz` with `zevm_syncStatus` fallback) |
| `zevm_storage_stats` | Inspect `flat_lsm` FlatDB layers, account/storage/code LRU hit rates, LSM block cache bytes/evictions, RSS |
| `zevm_telemetry` | Per-stage block timings (`mgas/s`, `sigRecovery`, `evmExec`, `storageRoots`, `stateRoot`, `persist`) + RPC p50/p95/p99 |
| `zevm_trace` | Export trace spans in `chrome` (Perfetto / `chrome://tracing`) or `otel` (OpenTelemetry OTLP/JSON) |
| `zevm_shadow_diff` | Inspect live side-by-side Geth shadow-diff counters (`comparedTotal`, `matchedTotal`, `divergedTotal`, `lastDiff`) |
| `zevm_metrics` | Fetch raw Prometheus 0.0.4 `/metrics` exposition |
| `zevm_cli_reference` | Return CLI usage and flags for `all`, `fullnode`, `light`, `dev`, `shadow`, or `observability` |

### MCP Resources
- `zevm://node/health`, `zevm://node/storage`, `zevm://node/telemetry`, `zevm://node/shadow-diff`, `zevm://node/metrics`, `zevm://docs/cli-reference`

## 2. Operating Modes (CLI & Server Mode)

### Full Node (`flat_lsm` — Mainnet / Sepolia / Hoodi + Engine API + P2P)
```bash
zevm --network mainnet \
  --datadir /data/zevm \
  --storage-engine flat_lsm \
  --cache-mb 4096 \
  --history-retention 10064 \
  --p2p-port 30303 --snap \
  --engine-host 127.0.0.1 --engine-port 8551 --authrpc.jwtsecret /data/jwt.hex \
  --host 127.0.0.1 --port 8545 \
  --metrics-host 127.0.0.1 --metrics-port 6060
```
- Optional pre-merge archive import: add `--era1-dir /data/era1`.
- Optional archive retention: `--history-retention 0` disables reverse-diff history; omitting or setting a large window retains historical state via O(log N) reverse pre-image lookup.
- Cold restarts reopen in O(1) without hydrating world state into RAM.

### Dev / Fork Server (Anvil/Hardhat/Tevm Compatible)
```bash
zevm --host 127.0.0.1 --port 8545 --fork-url https://eth.llamarpc.com
```
Loopback dev servers automatically expose `anvil_*`, `hardhat_*`, `evm_*`, `tevm_*`, `zevm_*` (impersonation, snapshots, balance/storage overrides, time travel, `eth_simulateV1`).

### Trustless Light Client (Helios-style Beacon Sync + MPT Proofs)
```bash
zevm --mode light --network mainnet \
  --consensus-rpc-url https://lodestar-mainnet.chainsafe.io \
  --execution-rpc-url https://eth.llamarpc.com \
  --port 8545 --metrics-port 6060
```

## 3. Side-by-Side Live Geth Fail-Fast Shadow Mode

Run ZEVM alongside a reference Geth node to mirror every public JSON-RPC and Engine API request (with automatic JWT signing), deep-diff responses field-by-field, and abort violently (`exit(134)`) with a structured JSON divergence artifact the instant ANY discrepancy occurs:

```bash
zevm --datadir /tmp/zevm --storage-engine flat_lsm \
  --genesis /tmp/genesis.json --execution-apis \
  --engine-host 127.0.0.1 --engine-port 8551 --authrpc.jwtsecret /tmp/jwt.hex \
  --host 127.0.0.1 --port 8545 \
  --debug-shadow-rpc http://127.0.0.1:18545 \
  --debug-shadow-engine http://127.0.0.1:18551 \
  --debug-shadow-dump /tmp/zevm-divergence.json \
  --metrics-port 6060
```
- Pass `--debug-shadow-no-abort` to record/count divergences without exiting.
- Query live shadow-diff status via `zevm_shadowDiffStatus` RPC, `GET /debug/shadow`, or Prometheus `zevm_shadow_diff_*`.
- Standalone differential parity suite: `node tools/geth_diff_rpc.mjs --zevm-bin ./zig-out/bin/zevm --geth-image docker.io/ethereum/client-go:latest`.

## 4. Observability, Profiling & Distributed Tracing

Enable high-resolution profiling via environment (`ZEVM_PROFILE=1`, `ZEVM_TRACE_FILE=/tmp/trace.json`, `ZEVM_LOG_LEVEL=debug`) or dynamically at runtime (`zevm_setTelemetry` with `[true]`), and start the observability HTTP server with `--metrics-port 6060`:

| Endpoint / RPC | Format | Contents |
|---|---|---|
| `GET /metrics` | Prometheus 0.0.4 | Chain head, P2P peers/sync, txpool, FlatDB layers & cache hit/miss, LSM block cache hits/misses/evictions/bytes, block stage cumulative seconds & last Mgas/s, RPC latency p50/p95/p99, shadow-diff counters, RSS, uptime |
| `GET /healthz` / `/readyz` | JSON | Liveness & readiness probes (503 when syncing with head 0) |
| `GET /debug/telemetry` or `zevm_telemetry` | JSON | Per-block stage breakdowns (`txDecode`, `sigRecovery`, `evmExec`, `hostState`, `storageRoots`, `stateRoot`, `persist`) & RPC histograms |
| `GET /debug/trace` or `zevm_chromeTrace` | Chrome Trace JSON | Perfetto / `chrome://tracing` timeline spans |
| `GET /debug/otel` or `zevm_otelTrace` | OpenTelemetry OTLP/JSON | Standard `resourceSpans` v1 for Jaeger, Grafana Tempo, Datadog, Honeycomb |
| `GET /debug/storage` or `zevm_storageStats` | JSON | `flat_lsm` FlatDB + LSM cache metrics and RSS |
| `GET /debug/shadow` or `zevm_shadowDiffStatus` | JSON | Live Geth shadow-diff comparison counters & last diff |

### Diagnostic Playbook
1. **High block latency?** Enable `zevm_setTelemetry([true])`, inspect `zevm_telemetry` stage breakdown (`sigRecovery` vs `evmExec` vs `storageRoots` vs `stateRoot` vs `persist`), and export `/debug/trace` into Perfetto.
2. **High RSS or slow cold reads?** Check `/debug/storage` (`lsmBlockCache.usedBytes / budgetBytes`, `flatDb.layers`, `accountCache` & `storageCache` hit ratio). Tune `--cache-mb` and `--history-retention`.
3. **Consensus or RPC parity issue?** Re-run with `--debug-shadow-rpc` / `--debug-shadow-engine` and inspect `--debug-shadow-dump` JSON plus `debug_traceTransaction` / `eth_getProof`.
4. **Sync stuck?** Check `/readyz`, `eth_syncing`, `admin_nodeInfo`, `net_peerCount`, and `zevm_syncStatus`.

## 5. Verification, Fuzzing & Benchmarks

- Fast checks: `sh .smithers/checks/fast-check.sh`
- Full unit & integration tests: `zig build test -Doptimize=ReleaseSafe`
- Official Ethereum suites: `zig build external-verify`, `zig build verify-latest-state`, `zig build verify-mid-forks`, `zig build verify-early-state`, `zig build genesis-basic-tests`, `zig build blockchain-tests-archive`
- 4-layer formal verification (Lean 4 + Z3 SMT + LLVM IR + Zean): `zig build verify-formal`
- Native `std.testing.fuzz` targets (116+): `zig build fuzz`
- Subsystem & cross-client benchmarks: `zig build bench-all -Doptimize=ReleaseFast` and `node bench/cross-client/engine_gas_bench.mjs`
