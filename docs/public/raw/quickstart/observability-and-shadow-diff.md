ZEVM ships first-class operational telemetry and differential verification directly inside the binary — zero external sidecars required.

![ZEVM Block Execution, Telemetry, and Live Geth Shadow-Diff Pipeline](/docs/diagrams/block-execution-observability.gif)

## 1. Dedicated Observability HTTP Server (`--metrics-port`)

Enable the observability listener alongside any full node, dev/fork node, or light client:

```bash
ZEVM_PROFILE=1 ./zig-out/bin/zevm \
  --network mainnet \
  --datadir /data/zevm \
  --storage-engine flat_lsm \
  --metrics-host 127.0.0.1 \
  --metrics-port 6060 \
  --engine-host 127.0.0.1 --engine-port 8551 --authrpc.jwtsecret /data/jwt.hex \
  --p2p-port 30303 --max-peers 80 --snap
```

### Security Defaults

- `--metrics-host` defaults strictly to `127.0.0.1` even when `--host 0.0.0.0` is configured, and accepts IPv4, bracketed IPv6 (e.g. `[::1]`), or `localhost`.
- On loopback binds, ZEVM enforces RFC 9110 single-header loopback `Host` validation (`127.0.0.0/8`, `::1`, `localhost`) to prevent DNS rebinding attacks.
- Binding `--metrics-host` to a non-loopback address logs an explicit startup warning because `/debug/*` endpoints are unauthenticated.
- Passing `--metrics-host` without `--metrics-port` is rejected at startup.

### HTTP Endpoints

All endpoints support `GET` (and `/metrics`, `/healthz`, `/readyz` support `HEAD`):

| Endpoint | Format | Contents |
| --- | --- | --- |
| `/metrics` | Prometheus `0.0.4` | Full `# HELP`/`# TYPE` exposition: `zevm_info`, `zevm_ready`, `zevm_chain_head_block`, P2P & snap peers, `zevm_snap_phase` state-set & counters, FlatDB layers & account/storage/code caches, LSM block cache, all 16 monotonic `zevm_telemetry_stage_seconds_total` stages, always-on `zevm_rpc_requests_total`, `zevm_rpc_errors_total`, `zevm_rpc_latency_seconds` histogram, shadow-diff counters, RSS, uptime |
| `/healthz` | JSON (`200 OK`) | Process liveness plus chain ID, head block, `mode`, `storageEngine`, `peers`, `snapPeers`, `syncing`, `highestBlock`, `clTargetActive`, `snapPhase`, snap counters, txpool counts, `uptimeSeconds`, `residentMemoryBytes` |
| `/readyz` | JSON (`200` / `503`) | Mode-aware Kubernetes readiness probe. Returns HTTP `503` with `"status":"not_ready","ready":false` and `notReadyReason` whenever syncing (`node_syncing`), mid-snap-sync (`waiting_peers`, `accounts`, `storage_and_code`, `trie_build`, `healing`, `adopting`, `error`), CL-pending at head 0 (`cl_sync_pending`), or light client unready (`light_client_not_synced`) |
| `/debug/telemetry` | JSON | Recent 256-block & monotonic lifetime stage breakdowns across all 16 stages (`header_check`, `state_replay`, `tx_decode`, `sig_recovery`, `system_calls_pre`, `tx_validate`, `evm_exec`, nested `host_state`, `withdrawals`, `system_calls_post`, `prune_empty`, `txs_root`, `receipts_root`, `storage_roots`, `state_root`, `persist`) + per-method RPC counts & `p50Ns`/`p95Ns`/`p99Ns`, `parseNs`, `dispatchNs`, `serializeNs` |
| `/debug/trace` | Chrome Trace JSON | Lock-free Perfetto / `chrome://tracing` timeline with parent block spans, sequential child stage spans, and RPC spans |
| `/debug/otel` | OTLP/JSON (`resourceSpans` v1) | Up to the newest 2,048 spans with process-unique random trace namespace, scrape-stable `traceId`/`spanId`/`parentSpanId`, `eth.chain_id`, `zevm.storage_engine`, and OTLP status (`0=UNSET`, `2=ERROR`) |
| `/debug/storage` | JSON | `flat_lsm` FlatDB `layers`, `persistedBlock`, `historyFloor`, `accountCache` & `storageCache` hits/misses/entries, `codeCache` entries/usedBytes, `lsmBlockCache` hits/misses/evictions/usedBytes/budgetBytes/entries, and `residentMemoryBytes` (`null` for `flatDb`/`lsmBlockCache` when not `flat_lsm`) |
| `/debug/shadow` | JSON | Live Geth shadow-diff counters (`active`, `failFast`, `comparedTotal`, `matchedTotal`, `divergedTotal`, `transportErrors`, `lastMethod`, `lastDiff`) |

### When the runtime is busy

If the listener cannot acquire the runtime lock within 20 ms, it skips the snapshot for that request.
`/healthz` still returns HTTP `200` with `"status":"ok"`. The process is alive.
`/readyz` returns HTTP `503` with `"status":"not_ready"` because readiness is unknown.
Both responses include `"ready":false`, `"notReadyReason":"runtime_busy"`, `"snapshotAvailable":false` and the version.
Treat missing fields such as `headBlock` and `peers` as unavailable.

`/metrics`, `/debug/storage` and `/debug/otel` return HTTP `503` for a missed snapshot.
Retry the request once the runtime is free. While waiting, use `/debug/telemetry`, `/debug/trace` or `/debug/shadow` to investigate.

### Quick Probe Commands

```bash
# Liveness & snap-sync progress
curl -s http://127.0.0.1:6060/healthz | jq .

# Readiness gate (HTTP 200 when caught up, 503 while syncing)
curl -i http://127.0.0.1:6060/readyz

# FlatDB & LSM BlockCache efficiency + RSS
curl -s http://127.0.0.1:6060/debug/storage | jq .

# Per-stage block execution timings & RPC latency percentiles
curl -s http://127.0.0.1:6060/debug/telemetry | jq .

# Save Chrome Trace for https://ui.perfetto.dev
curl -s http://127.0.0.1:6060/debug/trace -o /tmp/zevm-trace.json
```

### Loopback Observability JSON-RPC Methods

Even without `--metrics-port`, loopback JSON-RPC listeners (`--host 127.0.0.1`) always expose 6 read-only observability RPCs:

- `zevm_telemetry`
- `zevm_chromeTrace`
- `zevm_otelTrace`
- `zevm_storageStats`
- `zevm_syncStatus`
- `zevm_shadowDiffStatus`

Loopback dev nodes **without** `--engine-port` additionally expose `zevm_setTelemetry([bool])` and `zevm_resetTelemetry()`. Non-loopback RPC listeners (`--host 0.0.0.0`) disable all `zevm_*` observability and dev RPCs; use `--metrics-port` on loopback instead.

## 2. Stage Profiling, Chrome Traces & OpenTelemetry Push

RPC request counters and `zevm_rpc_latency_seconds` histograms are always recorded on native builds (collapsing unknown methods to `_unknown`, malformed JSON to `_parse_error`, and invalid envelopes to `_invalid`).

Enable detailed 16-stage block profiling and distributed span recording with environment variables:

| Environment Variable | Effect |
| --- | --- |
| `ZEVM_LOG_LEVEL=err\|warn\|info\|debug` | Sets structured stderr JSON log verbosity (default `info`) |
| `ZEVM_PROFILE=1` | Enables nanosecond 16-stage block profiling and ring-buffered span capture (8,192-span ring; zero overhead when off) |
| `ZEVM_PROFILE=log` | Same as `ZEVM_PROFILE=1`, plus emits per-block stage summary lines to `stderr` |
| `ZEVM_HEAP_ACCOUNTING=1` | Counts live bytes of the root allocator and exports `zevm_heap_live_bytes`, `zevm_heap_small_live_bytes`, `zevm_heap_small_class_live_bytes`, and allocation totals on `/metrics`. Compare with `zevm_process_rss_anon_bytes` to tell data the node holds from memory the allocator retains (off by default) |
| `ZEVM_ALLOCATOR=c\|smp` | Selects the process allocator: libc `malloc` (`c`, the default on glibc Linux) or Zig's SMP allocator (`smp`, the default elsewhere) |
| `ZEVM_TRACE_FILE=<path>` | Enables span capture and atomically flushes Chrome Trace / Perfetto JSON to `<path>` on graceful exit and before shadow-diff abort |
| `OTEL_EXPORTER_OTLP_ENDPOINT=<url>` | Automatically enables span capture and starts a 15-second background OTLP/HTTP JSON pusher with oldest-first paginated `span_id` cursor draining (max 2,048 spans/page), graceful shutdown flush, and 1 s / 1-page wall-clock-bounded abort flush |
| `OTEL_EXPORTER_OTLP_HEADERS=<k=v,...>` | Optional comma-separated, percent-decoded auth/tenant headers for OTLP pushes (e.g. `Authorization=Bearer%20token,X-Tenant=prod`) |

## 3. Live Side-by-Side Geth Fail-Fast Shadow-Diff Mode

Run ZEVM alongside a reference go-ethereum (Geth) node on identical genesis/head to mirror every deterministic HTTP and WebSocket JSON-RPC and Engine API request under a shared cross-listener serialization lock, deep-compare responses field-by-field, and terminate immediately on the very first semantic divergence.

### Preflight Checklist

1. Confirm identical genesis block hash (`eth_getBlockByNumber("0x0", false)`) and identical head block on both ZEVM and Geth.
2. Share the same `--authrpc.jwtsecret` file between ZEVM and Geth when mirroring Engine API traffic (`--debug-shadow-engine`).
3. **Do NOT pass `--execution-apis`** — that compatibility flag adds non-standard `blockTimestamp` fields to transaction/receipt/log payloads that will intentionally diverge from Geth.
4. `--debug-shadow-engine` is trusted-mode only and rejected in `--mode light`.

### Launch Example

```bash
./zig-out/bin/zevm \
  --datadir /tmp/zevm-shadow \
  --storage-engine flat_lsm \
  --genesis /tmp/genesis.json \
  --engine-host 127.0.0.1 --engine-port 8551 --authrpc.jwtsecret /tmp/jwt.hex \
  --host 127.0.0.1 --port 8545 \
  --metrics-host 127.0.0.1 --metrics-port 6060 \
  --debug-shadow-rpc http://127.0.0.1:18545 \
  --debug-shadow-engine http://127.0.0.1:18551 \
  --debug-shadow-dump /tmp/zevm-divergence.json
```

### Verified Shadow-Diff Flags & Environment Variables

| Flag / Env | Purpose |
| --- | --- |
| `--debug-shadow-rpc <url>` | Mirror deterministic HTTP & WebSocket JSON-RPC requests (including notifications and filtered batches) to reference Geth |
| `--debug-shadow-engine <url>` | Mirror Engine API requests (with single and batched `engine_forkchoiceUpdated*` → `engine_getPayload*` `payloadId` translation) using ZEVM's Engine JWT secret |
| `--debug-shadow-dump <path>` / `ZEVM_SHADOW_DUMP_PATH=<path>` | Atomically write a mode `0600` JSON divergence artifact on mismatch |
| `--debug-shadow-raw-dump` / `ZEVM_SHADOW_RAW_DUMP=1` | Opt in to unredacted request/response bodies and diff values in divergence dumps (default: structurally redacted — paths, hashed non-identifier keys, types, lengths, and short SHA-256 digests only) |
| `--debug-shadow-no-abort` | Log divergences and increment `/debug/shadow` & Prometheus counters without exiting |

### Fail-Fast Exit Codes & Shutdown Guarantees

- **Exit code `134`:** Semantic divergence detected (envelope `jsonrpc`/`id`, `result` mismatch, or `error.code` / `error.data` mismatch).
- **Exit code `135`:** Reference Geth transport error or timeout (15 s idle / 30 s total).
- Before exiting, ZEVM flushes `ZEVM_TRACE_FILE`, performs a best-effort 1 s / 1-page OTLP flush, and atomically replaces the `--debug-shadow-dump` file via a `0600` temp sibling + rename.
- Client-local and nondeterministic methods (`zevm_*`, `anvil_*`, `hardhat_*`, `evm_*`, `tevm_*`, `admin_*`, `txpool_*`, `miner_*`, `web3_clientVersion`, `engine_getClientVersionV1`, `engine_exchangeCapabilities`, `eth_syncing`, `net_peerCount`, `eth_gasPrice`, `eth_maxPriorityFeePerGas`, `eth_accounts`, `eth_estimateGas`, `eth_subscribe`/`eth_unsubscribe`, and filter RPCs) are automatically skipped.

### Live Verification Suites

```bash
# Built-in shadow-diff + observability integration suite
node tools/test_shadow_and_observability.mjs --zevm-bin ./zig-out/bin/zevm

# Live Docker Geth differential RPC suite
node tools/geth_diff_rpc.mjs --zevm-bin ./zig-out/bin/zevm --geth-image docker.io/ethereum/client-go:latest
```

## Related Pages

- [Run A Full Node](./run-full-node)
- [Native MCP Server & Agent Skill](./mcp-and-agent-skill)
- [Full-Node Configuration](../reference/configuration/full-node)
- [Troubleshooting](./troubleshooting)
