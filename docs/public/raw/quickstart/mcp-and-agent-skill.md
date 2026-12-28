ZEVM ships a built-in, zero-dependency **Model Context Protocol (`2024-11-05`)** JSON-RPC 2.0 server over `stdio` (`zevm mcp`), paired with an agent skill at [`skills/zevm/SKILL.md`](https://github.com/evmts/zevm/blob/main/skills/zevm/SKILL.md).

AI agents can inspect live full-node health, `snap/1` sync progress, `flat_lsm` cache efficiency, 16-stage block timings, Perfetto/OTLP traces, Prometheus metrics, and Geth shadow-diff counters — or issue bounded JSON-RPC and JWT-authenticated Engine API calls — without shell glue.

## 1. Start `zevm mcp`

```bash
./zig-out/bin/zevm mcp \
  --rpc-url http://127.0.0.1:8545 \
  --engine-url http://127.0.0.1:8551 \
  --metrics-url http://127.0.0.1:6060 \
  --jwt-secret /data/jwt.hex \
  --read-only
```

### CLI Flags & Environment Defaults

| CLI Flag | Environment Variable | Default | Purpose |
| --- | --- | --- | --- |
| `--rpc-url <url>` | `ZEVM_RPC_URL` | `http://127.0.0.1:8545` | Default JSON-RPC endpoint |
| `--engine-url <url>` | `ZEVM_ENGINE_URL` | `http://127.0.0.1:8551` | Operator-bound Engine API endpoint |
| `--metrics-url <url>` | `ZEVM_METRICS_URL` | `http://127.0.0.1:6060` | Default observability HTTP endpoint |
| `--jwt-secret <path>` / `--authrpc.jwtsecret <path>` | `ZEVM_JWT_SECRET` | none | Hex-encoded 32-byte Engine API JWT secret file (exits with code `2` if missing/invalid) |
| `--read-only` | — | `false` | Omits `zevm_rpc` and `zevm_engine_rpc` from `tools/list` and rejects calls to them with `-32602` |
| `--allow-arbitrary-urls` | — | `false` | Allows per-call `rpcUrl`/`metricsUrl` overrides outside operator-configured origins (never applies to Engine JWT) |
| `-h`, `--help` | — | — | Prints `zevm mcp` usage and exits |

### Client Registration (`.mcp.json` / Claude / Antigravity / Cursor)

```json
{
  "mcpServers": {
    "zevm": {
      "command": "/path/to/zevm",
      "args": [
        "mcp",
        "--rpc-url", "http://127.0.0.1:8545",
        "--engine-url", "http://127.0.0.1:8551",
        "--metrics-url", "http://127.0.0.1:6060",
        "--jwt-secret", "/data/jwt.hex",
        "--read-only"
      ]
    }
  }
}
```

Remove `"--read-only"` when you explicitly want the agent to invoke `zevm_rpc` or `zevm_engine_rpc`.

## 2. Security & Transport Boundaries

- **JWT non-exfiltration:** `zevm_engine_rpc` is strictly bound to the operator-configured `--engine-url`. Per-call `engineUrl` overrides are rejected with `-32602` and HTTP redirects are disallowed so JWT bearer tokens can never leak to another host.
- **Origin-locked overrides:** Per-call `rpcUrl` and `metricsUrl` overrides are restricted strictly to the exact operator-configured origins (no path, query, fragment, or userinfo — unrelated loopback ports such as Docker or admin daemons are rejected with `-32602`) unless `--allow-arbitrary-urls` is explicitly passed.
- **Production `--read-only` mode:** Hides mutating tools (`zevm_rpc` and `zevm_engine_rpc`) while keeping all 8 inspection tools and 6 resources available.
- **Bounded framing & timeouts:** Chunk-buffered 8 MiB request line cap, 1 MiB bounded tool responses, strict `initialize` envelope validation, and 10 s idle / 20 s total HTTP timeouts.
- **Node-selection precedence:** Passing `rpcUrl` alone queries JSON-RPC directly and unwraps `.result`; passing `metricsUrl` alone queries the observability HTTP server directly; omitting both queries `--metrics-url` first with automatic fallback to `--rpc-url`.

## 3. MCP Tools (10)

Every tool carries explicit MCP `readOnlyHint` / `destructiveHint` annotations:

| Tool | Read-Only | Purpose |
| --- | --- | --- |
| `zevm_rpc` | No | Invoke any JSON-RPC method (`eth_*`, `debug_*`, `txpool_*`, `net_*`, `web3_*`, `zevm_*`, `anvil_*`) |
| `zevm_engine_rpc` | No | Invoke JWT-authenticated Engine API methods (`engine_*`) on operator-bound `--engine-url` |
| `zevm_node_health` | Yes | Node health, readiness (`ready`, `notReadyReason`), chain head, `snapPhase`, peers, uptime, RSS, txpool |
| `zevm_light_sync_status` | Yes | Trustless light client sync status (`zevm_lightSyncStatus`: checkpoint, verified beacon slot, finality) |
| `zevm_storage_stats` | Yes | Inspect `flat_lsm` FlatDB layers, account/storage LRU hits & misses, code cache entries/bytes, LSM block cache, RSS |
| `zevm_telemetry` | Yes | Per-stage 16-stage block timings (`mgas/s`, `sigRecovery`, `evmExec`, `hostState`, `storageRoots`, `stateRoot`, `persist`) and RPC `p50`/`p95`/`p99` histograms |
| `zevm_trace` | Yes | Export parent/child block-stage and RPC trace spans in `chrome` (Perfetto) or `otel` (OTLP/JSON) |
| `zevm_shadow_diff` | Yes | Inspect live Geth shadow-diff counters (`comparedTotal`, `matchedTotal`, `divergedTotal`, `transportErrors`, `lastMethod`, `lastDiff`) |
| `zevm_metrics` | Yes | Fetch raw Prometheus `0.0.4` `/metrics` exposition |
| `zevm_cli_reference` | Yes | Return verified CLI flags and operational recipes for `all`, `fullnode`, `light`, `dev`, `shadow`, or `observability` |

## 4. MCP Resources (6)

| Resource URI | MIME Type | Contents |
| --- | --- | --- |
| `zevm://node/health` | `application/json` | Live node health, readiness, chain head, sync/snap status, peers, txpool |
| `zevm://node/storage` | `application/json` | `flat_lsm` FlatDB layers, read caches, LSM block cache, RSS |
| `zevm://node/telemetry` | `application/json` | 16-stage block timings and RPC latency histograms |
| `zevm://node/shadow-diff` | `application/json` | Live Geth differential verification status |
| `zevm://node/metrics` | `text/plain` | Raw Prometheus `0.0.4` metrics exposition |
| `zevm://docs/cli-reference` | `text/plain` | Complete ZEVM CLI flags and mode recipes |

## 5. Agent Skill (`skills/zevm/SKILL.md`)

ZEVM includes a complete operational agent skill at [`skills/zevm/SKILL.md`](https://github.com/evmts/zevm/blob/main/skills/zevm/SKILL.md) (mirrored in `~/.agents/skills/zevm/SKILL.md`) covering:

- Full-node `flat_lsm` launch & post-launch verification (`/healthz`, `/readyz`)
- Dev/fork server and trustless light client workflows
- Live Geth fail-fast shadow-diff preflight and triage
- Diagnostic playbooks for high block latency, high RSS / cold reads, consensus parity diffs, and stalled syncs
- `zevm mcp` registration and tool usage

Read the [ZEVM agent skill](https://zevm.sh/docs/SKILL.md) online or install only the ZEVM skill with this command.

```bash
npx skills add evmts/zevm --skill zevm
```

For contributor CI and repository factory automation (separate from running ZEVM nodes), see [Smithers Cloud Factory](../reference/smithers-factory).

## Related Pages

- [Run A Full Node](./run-full-node)
- [Observability, Tracing & Shadow Diff](./observability-and-shadow-diff)
- [Full-Node Configuration](../reference/configuration/full-node)
