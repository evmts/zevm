//! Static MCP tool schemas, annotations, resource catalog, and CLI reference for `zevm mcp`.
const std = @import("std");
const cli = @import("cli.zig");

pub const MCP_USAGE =
    \\Usage: zevm mcp [options]
    \\
    \\Runs the built-in ZEVM Model Context Protocol (MCP) JSON-RPC 2.0 server over stdio.
    \\
    \\Options:
    \\  --rpc-url <url>                    Default JSON-RPC URL (env: ZEVM_RPC_URL, default: http://127.0.0.1:8545)
    \\  --engine-url <url>                 Operator-bound Engine API URL (env: ZEVM_ENGINE_URL, default: http://127.0.0.1:8551)
    \\  --metrics-url <url>                Default observability HTTP URL (env: ZEVM_METRICS_URL, default: http://127.0.0.1:6060)
    \\  --jwt-secret <path>                Hex-encoded 32-byte Engine JWT secret (env: ZEVM_JWT_SECRET)
    \\  --authrpc.jwtsecret <path>         Alias for --jwt-secret
    \\  --read-only                        Disable mutating tools (`zevm_rpc`, `zevm_engine_rpc`) for production safety
    \\  --allow-arbitrary-urls             Allow per-call rpcUrl/metricsUrl overrides outside configured origins (never applies to Engine JWT)
    \\  -h, --help                         Print this help and exit
    \\
;

pub const TOOLS_LIST_JSON =
    "{\"tools\":[" ++
    "{\"name\":\"zevm_rpc\",\"description\":\"Invoke any JSON-RPC method " ++
    "(eth_*, debug_*, txpool_*, net_*, web3_*, zevm_*, anvil_*) on a running ZEVM node.\"," ++
    "\"annotations\":{\"readOnlyHint\":false,\"destructiveHint\":true,\"idempotentHint\":false,\"openWorldHint\":false}," ++
    "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++
    "\"method\":{\"type\":\"string\",\"description\":\"JSON-RPC method name\"}," ++
    "\"params\":{\"type\":\"array\",\"description\":\"Positional JSON-RPC params array\"}," ++
    "\"rpcUrl\":{\"type\":\"string\",\"description\":\"Optional configured-origin RPC URL override\"}}," ++
    "\"required\":[\"method\"]}}," ++
    "{\"name\":\"zevm_engine_rpc\",\"description\":\"Invoke a JWT-authenticated Engine API " ++
    "method (engine_*) on the operator-configured --engine-url using automatic HS256 Bearer auth. " ++
    "Per-call URL overrides are forbidden to prevent JWT credential exfiltration.\"," ++
    "\"annotations\":{\"readOnlyHint\":false,\"destructiveHint\":true,\"idempotentHint\":false,\"openWorldHint\":false}," ++
    "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++
    "\"method\":{\"type\":\"string\",\"description\":\"Engine API method\"}," ++
    "\"params\":{\"type\":\"array\",\"description\":\"Positional Engine API params\"}}," ++
    "\"required\":[\"method\"]}}," ++
    "{\"name\":\"zevm_node_health\",\"description\":\"Fetch node health, readiness, chain head, sync/snap state, " ++
    "peer count, storage engine, uptime, RSS, and txpool counts.\"," ++
    "\"annotations\":{\"readOnlyHint\":true,\"destructiveHint\":false,\"idempotentHint\":true,\"openWorldHint\":false}," ++
    "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++
    "\"rpcUrl\":{\"type\":\"string\"},\"metricsUrl\":{\"type\":\"string\"}}}}," ++
    "{\"name\":\"zevm_light_sync_status\",\"description\":\"Fetch trustless Helios-style light client sync status " ++
    "(zevm_lightSyncStatus) including checkpoint, verified beacon slot, and finality.\"," ++
    "\"annotations\":{\"readOnlyHint\":true,\"destructiveHint\":false,\"idempotentHint\":true,\"openWorldHint\":false}," ++
    "\"inputSchema\":{\"type\":\"object\",\"properties\":{\"rpcUrl\":{\"type\":\"string\"}}}}," ++
    "{\"name\":\"zevm_storage_stats\",\"description\":\"Inspect ZEVM flat_lsm storage engine: " ++
    "FlatDB hot layers, account/storage LRU hit/miss counts, code cache entries/bytes, LSM block cache, and RSS.\"," ++
    "\"annotations\":{\"readOnlyHint\":true,\"destructiveHint\":false,\"idempotentHint\":true,\"openWorldHint\":false}," ++
    "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++
    "\"rpcUrl\":{\"type\":\"string\"},\"metricsUrl\":{\"type\":\"string\"}}}}," ++
    "{\"name\":\"zevm_telemetry\",\"description\":\"Fetch per-stage block execution timings " ++
    "(Mgas/s, sig recovery, EVM exec, PathTrie storage/state roots, persist) and RPC p50/p95/p99 histograms.\"," ++
    "\"annotations\":{\"readOnlyHint\":true,\"destructiveHint\":false,\"idempotentHint\":true,\"openWorldHint\":false}," ++
    "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++
    "\"rpcUrl\":{\"type\":\"string\"},\"metricsUrl\":{\"type\":\"string\"}}}}," ++
    "{\"name\":\"zevm_trace\",\"description\":\"Export parent/child block-stage and RPC trace spans in Chrome " ++
    "Trace / Perfetto JSON or OpenTelemetry OTLP/JSON format.\"," ++
    "\"annotations\":{\"readOnlyHint\":true,\"destructiveHint\":false,\"idempotentHint\":true,\"openWorldHint\":false}," ++
    "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++
    "\"format\":{\"type\":\"string\",\"enum\":[\"chrome\",\"otel\"]," ++
    "\"description\":\"Trace format: chrome (Perfetto) or otel (OTLP/JSON)\"}," ++
    "\"rpcUrl\":{\"type\":\"string\"},\"metricsUrl\":{\"type\":\"string\"}}}}," ++
    "{\"name\":\"zevm_shadow_diff\",\"description\":\"Inspect live side-by-side Geth shadow-diff " ++
    "counters (comparedTotal, matchedTotal, divergedTotal, transportErrors, lastMethod, lastDiff).\"," ++
    "\"annotations\":{\"readOnlyHint\":true,\"destructiveHint\":false,\"idempotentHint\":true,\"openWorldHint\":false}," ++
    "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++
    "\"rpcUrl\":{\"type\":\"string\"},\"metricsUrl\":{\"type\":\"string\"}}}}," ++
    "{\"name\":\"zevm_metrics\",\"description\":\"Fetch raw Prometheus 0.0.4 metrics exposition " ++
    "from the ZEVM observability server (/metrics).\"," ++
    "\"annotations\":{\"readOnlyHint\":true,\"destructiveHint\":false,\"idempotentHint\":true,\"openWorldHint\":false}," ++
    "\"inputSchema\":{\"type\":\"object\",\"properties\":{\"metricsUrl\":{\"type\":\"string\"}}}}," ++
    "{\"name\":\"zevm_cli_reference\",\"description\":\"Return ZEVM CLI usage, flags, and " ++
    "operational recipes for full-node flat_lsm, light client, dev/fork, Engine API, shadow-diff, " ++
    "and observability.\",\"annotations\":{\"readOnlyHint\":true,\"destructiveHint\":false,\"idempotentHint\":true,\"openWorldHint\":false}," ++
    "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++
    "\"topic\":{\"type\":\"string\",\"enum\":" ++
    "[\"all\",\"fullnode\",\"light\",\"dev\",\"shadow\",\"observability\"]}}}}" ++
    "]}";

pub const READ_ONLY_TOOLS_LIST_JSON =
    "{\"tools\":[" ++
    "{\"name\":\"zevm_node_health\",\"description\":\"Fetch node health, readiness, chain head, sync/snap state, " ++
    "peer count, storage engine, uptime, RSS, and txpool counts.\"," ++
    "\"annotations\":{\"readOnlyHint\":true,\"destructiveHint\":false,\"idempotentHint\":true,\"openWorldHint\":false}," ++
    "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++
    "\"rpcUrl\":{\"type\":\"string\"},\"metricsUrl\":{\"type\":\"string\"}}}}," ++
    "{\"name\":\"zevm_light_sync_status\",\"description\":\"Fetch trustless Helios-style light client sync status " ++
    "(zevm_lightSyncStatus) including checkpoint, verified beacon slot, and finality.\"," ++
    "\"annotations\":{\"readOnlyHint\":true,\"destructiveHint\":false,\"idempotentHint\":true,\"openWorldHint\":false}," ++
    "\"inputSchema\":{\"type\":\"object\",\"properties\":{\"rpcUrl\":{\"type\":\"string\"}}}}," ++
    "{\"name\":\"zevm_storage_stats\",\"description\":\"Inspect ZEVM flat_lsm storage engine: " ++
    "FlatDB hot layers, account/storage LRU hit/miss counts, code cache entries/bytes, LSM block cache, and RSS.\"," ++
    "\"annotations\":{\"readOnlyHint\":true,\"destructiveHint\":false,\"idempotentHint\":true,\"openWorldHint\":false}," ++
    "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++
    "\"rpcUrl\":{\"type\":\"string\"},\"metricsUrl\":{\"type\":\"string\"}}}}," ++
    "{\"name\":\"zevm_telemetry\",\"description\":\"Fetch per-stage block execution timings " ++
    "(Mgas/s, sig recovery, EVM exec, PathTrie storage/state roots, persist) and RPC p50/p95/p99 histograms.\"," ++
    "\"annotations\":{\"readOnlyHint\":true,\"destructiveHint\":false,\"idempotentHint\":true,\"openWorldHint\":false}," ++
    "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++
    "\"rpcUrl\":{\"type\":\"string\"},\"metricsUrl\":{\"type\":\"string\"}}}}," ++
    "{\"name\":\"zevm_trace\",\"description\":\"Export parent/child block-stage and RPC trace spans in Chrome " ++
    "Trace / Perfetto JSON or OpenTelemetry OTLP/JSON format.\"," ++
    "\"annotations\":{\"readOnlyHint\":true,\"destructiveHint\":false,\"idempotentHint\":true,\"openWorldHint\":false}," ++
    "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++
    "\"format\":{\"type\":\"string\",\"enum\":[\"chrome\",\"otel\"]," ++
    "\"description\":\"Trace format: chrome (Perfetto) or otel (OTLP/JSON)\"}," ++
    "\"rpcUrl\":{\"type\":\"string\"},\"metricsUrl\":{\"type\":\"string\"}}}}," ++
    "{\"name\":\"zevm_shadow_diff\",\"description\":\"Inspect live side-by-side Geth shadow-diff " ++
    "counters (comparedTotal, matchedTotal, divergedTotal, transportErrors, lastMethod, lastDiff).\"," ++
    "\"annotations\":{\"readOnlyHint\":true,\"destructiveHint\":false,\"idempotentHint\":true,\"openWorldHint\":false}," ++
    "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++
    "\"rpcUrl\":{\"type\":\"string\"},\"metricsUrl\":{\"type\":\"string\"}}}}," ++
    "{\"name\":\"zevm_metrics\",\"description\":\"Fetch raw Prometheus 0.0.4 metrics exposition " ++
    "from the ZEVM observability server (/metrics).\"," ++
    "\"annotations\":{\"readOnlyHint\":true,\"destructiveHint\":false,\"idempotentHint\":true,\"openWorldHint\":false}," ++
    "\"inputSchema\":{\"type\":\"object\",\"properties\":{\"metricsUrl\":{\"type\":\"string\"}}}}," ++
    "{\"name\":\"zevm_cli_reference\",\"description\":\"Return ZEVM CLI usage, flags, and " ++
    "operational recipes for full-node flat_lsm, light client, dev/fork, Engine API, shadow-diff, " ++
    "and observability.\",\"annotations\":{\"readOnlyHint\":true,\"destructiveHint\":false,\"idempotentHint\":true,\"openWorldHint\":false}," ++
    "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++
    "\"topic\":{\"type\":\"string\",\"enum\":" ++
    "[\"all\",\"fullnode\",\"light\",\"dev\",\"shadow\",\"observability\"]}}}}" ++
    "]}";

pub const RESOURCES_LIST_JSON =
    "{\"resources\":[" ++
    "{\"uri\":\"zevm://node/health\",\"name\":\"ZEVM Node Health\"," ++
    "\"description\":\"Live node health, readiness, chain head, sync/snap status, peers, and txpool\"," ++
    "\"mimeType\":\"application/json\"}," ++
    "{\"uri\":\"zevm://node/storage\",\"name\":\"ZEVM Storage Stats\"," ++
    "\"description\":\"FlatDB layers, read caches, LSM block cache, and RSS\"," ++
    "\"mimeType\":\"application/json\"}," ++
    "{\"uri\":\"zevm://node/telemetry\",\"name\":\"ZEVM Telemetry\"," ++
    "\"description\":\"Per-stage block execution timings and RPC latency histograms\"," ++
    "\"mimeType\":\"application/json\"}," ++
    "{\"uri\":\"zevm://node/shadow-diff\",\"name\":\"ZEVM Geth Shadow-Diff Status\"," ++
    "\"description\":\"Side-by-side Geth differential verification counters\"," ++
    "\"mimeType\":\"application/json\"}," ++
    "{\"uri\":\"zevm://node/metrics\",\"name\":\"ZEVM Prometheus Metrics\"," ++
    "\"description\":\"Prometheus 0.0.4 metrics exposition\"," ++
    "\"mimeType\":\"text/plain\"}," ++
    "{\"uri\":\"zevm://docs/cli-reference\",\"name\":\"ZEVM CLI Reference\"," ++
    "\"description\":\"Complete ZEVM CLI flags and mode recipes\"," ++
    "\"mimeType\":\"text/plain\"}" ++
    "]}";

pub fn cliReferenceForTopic(topic: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, topic, "all")) return cli.usage;
    if (std.mem.eql(u8, topic, "fullnode")) {
        return "ZEVM Full Node (Nethermind-inspired flat_lsm):\n" ++
            "  zevm --network mainnet --datadir /data/zevm --storage-engine flat_lsm \\\n" ++
            "    --sync-mode snap --cache-mb 4096 --history-retention 10064 \\\n" ++
            "    --p2p-port 30303 --max-peers 50 --snap \\\n" ++
            "    --engine-host 127.0.0.1 --engine-port 8551 --authrpc.jwtsecret /data/jwt.hex \\\n" ++
            "    --metrics-host 127.0.0.1 --metrics-port 6060 --host 127.0.0.1 --port 8545\n";
    }
    if (std.mem.eql(u8, topic, "shadow")) {
        return "ZEVM Live Side-by-Side Geth Fail-Fast Shadow Mode:\n" ++
            "  zevm --datadir /tmp/zevm --storage-engine flat_lsm --genesis /tmp/genesis.json \\\n" ++
            "    --engine-host 127.0.0.1 --engine-port 8551 --authrpc.jwtsecret /tmp/jwt.hex \\\n" ++
            "    --debug-shadow-rpc http://127.0.0.1:18545 \\\n" ++
            "    --debug-shadow-engine http://127.0.0.1:18551 \\\n" ++
            "    --debug-shadow-dump /tmp/zevm-divergence.json\n" ++
            "  Exits immediately with code 134 on semantic divergence (135 on transport error).\n" ++
            "  Pass --debug-shadow-no-abort to log and count divergences without aborting.\n";
    }
    if (std.mem.eql(u8, topic, "observability")) {
        return "ZEVM Observability & Tracing:\n" ++
            "  Flags: --metrics-host 127.0.0.1 --metrics-port 6060\n" ++
            "  Env:   ZEVM_PROFILE=1 ZEVM_TRACE_FILE=/tmp/zevm-trace.json OTEL_EXPORTER_OTLP_ENDPOINT=...\n" ++
            "  HTTP:  /metrics (Prometheus 0.0.4), /healthz, /readyz, /debug/telemetry,\n" ++
            "         /debug/trace (Chrome/Perfetto), /debug/otel (OTLP/JSON),\n" ++
            "         /debug/storage, /debug/shadow\n" ++
            "  RPC:   zevm_telemetry, zevm_chromeTrace, zevm_otelTrace,\n" ++
            "         zevm_storageStats, zevm_syncStatus, zevm_shadowDiffStatus, zevm_lightSyncStatus\n";
    }
    if (std.mem.eql(u8, topic, "light")) {
        return "ZEVM Trustless Helios-style Light Client:\n" ++
            "  zevm --mode light --network mainnet --consensus-rpc-url <beacon-url> \\\n" ++
            "    --execution-rpc-url <el-url> --port 8545 --metrics-port 6060\n";
    }
    if (std.mem.eql(u8, topic, "dev")) {
        return "ZEVM Dev / Fork Server:\n" ++
            "  zevm --port 8545 --fork-url <rpc-url> --fork-block-number <num>\n";
    }
    return null;
}

test "mcp_catalog embeds valid JSON tool and resource schemas with annotations" {
    const allocator = std.testing.allocator;
    var tools = try std.json.parseFromSlice(std.json.Value, allocator, TOOLS_LIST_JSON, .{});
    defer tools.deinit();
    const list = tools.value.object.get("tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 10), list.len);
    for (list) |tool| {
        try std.testing.expect(tool.object.get("annotations") != null);
        if (std.mem.eql(u8, tool.object.get("name").?.string, "zevm_engine_rpc")) {
            const props = tool.object.get("inputSchema").?.object.get("properties").?.object;
            try std.testing.expect(props.get("engineUrl") == null);
        }
    }

    var ro_tools = try std.json.parseFromSlice(std.json.Value, allocator, READ_ONLY_TOOLS_LIST_JSON, .{});
    defer ro_tools.deinit();
    const ro_list = ro_tools.value.object.get("tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 8), ro_list.len);
    for (ro_list) |tool| {
        const name = tool.object.get("name").?.string;
        try std.testing.expect(!std.mem.eql(u8, name, "zevm_rpc"));
        try std.testing.expect(!std.mem.eql(u8, name, "zevm_engine_rpc"));
    }

    var resources = try std.json.parseFromSlice(std.json.Value, allocator, RESOURCES_LIST_JSON, .{});
    defer resources.deinit();
    try std.testing.expectEqual(@as(usize, 6), resources.value.object.get("resources").?.array.items.len);
}
