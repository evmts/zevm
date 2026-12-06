//! Static MCP tool schemas, resource catalog, and CLI reference for `zevm mcp`.
const std = @import("std");
const cli = @import("cli.zig");

pub const TOOLS_LIST_JSON =
    "{\"tools\":[" ++
    "{\"name\":\"zevm_rpc\",\"description\":\"Invoke any JSON-RPC method " ++
    "(eth_*, debug_*, txpool_*, net_*, web3_*, zevm_*, anvil_*) on a running ZEVM node.\"," ++
    "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++
    "\"method\":{\"type\":\"string\",\"description\":\"JSON-RPC method name\"}," ++
    "\"params\":{\"type\":\"array\",\"description\":\"Positional JSON-RPC params array\"}," ++
    "\"rpcUrl\":{\"type\":\"string\",\"description\":\"Optional RPC URL override\"}}," ++
    "\"required\":[\"method\"]}}," ++
    "{\"name\":\"zevm_engine_rpc\",\"description\":\"Invoke a JWT-authenticated Engine API " ++
    "method (engine_*) on a ZEVM node using automatic HS256 Bearer auth.\"," ++
    "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++
    "\"method\":{\"type\":\"string\",\"description\":\"Engine API method\"}," ++
    "\"params\":{\"type\":\"array\",\"description\":\"Positional Engine API params\"}," ++
    "\"engineUrl\":{\"type\":\"string\",\"description\":\"Optional Engine API URL override\"}}," ++
    "\"required\":[\"method\"]}}," ++
    "{\"name\":\"zevm_node_health\",\"description\":\"Fetch node health, chain head, sync state, " ++
    "peer count, storage engine, and txpool counts.\"," ++
    "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++
    "\"rpcUrl\":{\"type\":\"string\"},\"metricsUrl\":{\"type\":\"string\"}}}}," ++
    "{\"name\":\"zevm_storage_stats\",\"description\":\"Inspect ZEVM flat_lsm storage engine: " ++
    "FlatDB hot layers, read cache hit ratios, LSM block cache bytes/evictions, and RSS.\"," ++
    "\"inputSchema\":{\"type\":\"object\",\"properties\":{\"rpcUrl\":{\"type\":\"string\"}}}}," ++
    "{\"name\":\"zevm_telemetry\",\"description\":\"Fetch per-stage block execution timings " ++
    "(Mgas/s, sig recovery, EVM exec, PathTrie state root, persist) and RPC p50/p95/p99 histograms.\"," ++
    "\"inputSchema\":{\"type\":\"object\",\"properties\":{\"rpcUrl\":{\"type\":\"string\"}}}}," ++
    "{\"name\":\"zevm_trace\",\"description\":\"Export execution and RPC trace spans in Chrome " ++
    "Trace / Perfetto JSON or OpenTelemetry OTLP/JSON format.\"," ++
    "\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++
    "\"format\":{\"type\":\"string\",\"enum\":[\"chrome\",\"otel\"]," ++
    "\"description\":\"Trace format: chrome (Perfetto) or otel (OTLP/JSON)\"}," ++
    "\"rpcUrl\":{\"type\":\"string\"},\"metricsUrl\":{\"type\":\"string\"}}}}," ++
    "{\"name\":\"zevm_shadow_diff\",\"description\":\"Inspect live side-by-side Geth shadow-diff " ++
    "counters (comparedTotal, matchedTotal, divergedTotal, lastMethod, lastDiff).\"," ++
    "\"inputSchema\":{\"type\":\"object\",\"properties\":{\"rpcUrl\":{\"type\":\"string\"}}}}," ++
    "{\"name\":\"zevm_metrics\",\"description\":\"Fetch raw Prometheus 0.0.4 metrics exposition " ++
    "from the ZEVM observability server (/metrics).\"," ++
    "\"inputSchema\":{\"type\":\"object\",\"properties\":{\"metricsUrl\":{\"type\":\"string\"}}}}," ++
    "{\"name\":\"zevm_cli_reference\",\"description\":\"Return ZEVM CLI usage, flags, and " ++
    "operational recipes for full-node flat_lsm, light client, dev/fork, Engine API, shadow-diff, " ++
    "and observability.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{" ++
    "\"topic\":{\"type\":\"string\",\"enum\":" ++
    "[\"all\",\"fullnode\",\"light\",\"dev\",\"shadow\",\"observability\"]}}}}" ++
    "]}";

pub const RESOURCES_LIST_JSON =
    "{\"resources\":[" ++
    "{\"uri\":\"zevm://node/health\",\"name\":\"ZEVM Node Health\"," ++
    "\"description\":\"Live node health, chain head, sync status, peers, and txpool\"," ++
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

pub fn cliReferenceForTopic(topic: []const u8) []const u8 {
    if (std.mem.eql(u8, topic, "fullnode")) {
        return "ZEVM Full Node (Nethermind-inspired flat_lsm):\n" ++
            "  zevm --network mainnet --datadir /data/zevm --storage-engine flat_lsm \\\n" ++
            "    --cache-mb 4096 --history-retention 10064 --p2p-port 30303 --snap \\\n" ++
            "    --engine-host 127.0.0.1 --engine-port 8551 --authrpc.jwtsecret /data/jwt.hex \\\n" ++
            "    --metrics-port 6060 --host 127.0.0.1 --port 8545\n";
    }
    if (std.mem.eql(u8, topic, "shadow")) {
        return "ZEVM Live Side-by-Side Geth Fail-Fast Shadow Mode:\n" ++
            "  zevm --datadir /tmp/zevm --storage-engine flat_lsm --engine-port 8551 \\\n" ++
            "    --authrpc.jwtsecret /tmp/jwt.hex --debug-shadow-rpc http://127.0.0.1:18545 \\\n" ++
            "    --debug-shadow-engine http://127.0.0.1:18551 \\\n" ++
            "    --debug-shadow-dump /tmp/zevm-divergence.json\n" ++
            "  Exits immediately with code 134 on the first JSON-RPC or Engine API discrepancy.\n" ++
            "  Pass --debug-shadow-no-abort to log and count divergences without aborting.\n";
    }
    if (std.mem.eql(u8, topic, "observability")) {
        return "ZEVM Observability & Tracing:\n" ++
            "  Flags: --metrics-host 127.0.0.1 --metrics-port 6060\n" ++
            "  Env:   ZEVM_PROFILE=1 ZEVM_TRACE_FILE=/tmp/zevm-trace.json ZEVM_LOG_LEVEL=debug\n" ++
            "  HTTP:  /metrics (Prometheus), /healthz, /readyz, /debug/telemetry,\n" ++
            "         /debug/trace (Chrome/Perfetto), /debug/otel (OTLP/JSON),\n" ++
            "         /debug/storage, /debug/shadow\n" ++
            "  RPC:   zevm_telemetry, zevm_chromeTrace, zevm_otelTrace,\n" ++
            "         zevm_storageStats, zevm_syncStatus, zevm_shadowDiffStatus\n";
    }
    if (std.mem.eql(u8, topic, "light")) {
        return "ZEVM Trustless Helios-style Light Client:\n" ++
            "  zevm --mode light --network mainnet --consensus-rpc-url <beacon-url> \\\n" ++
            "    --execution-rpc-url <el-url> --port 8545\n";
    }
    if (std.mem.eql(u8, topic, "dev")) {
        return "ZEVM Dev / Fork Server:\n" ++
            "  zevm --port 8545 --fork-url <rpc-url> --fork-block-number <num>\n";
    }
    return cli.usage;
}

test "mcp_catalog embeds valid JSON tool and resource schemas" {
    const allocator = std.testing.allocator;
    var tools = try std.json.parseFromSlice(std.json.Value, allocator, TOOLS_LIST_JSON, .{});
    defer tools.deinit();
    try std.testing.expectEqual(@as(usize, 9), tools.value.object.get("tools").?.array.items.len);

    var resources = try std.json.parseFromSlice(std.json.Value, allocator, RESOURCES_LIST_JSON, .{});
    defer resources.deinit();
    try std.testing.expectEqual(@as(usize, 6), resources.value.object.get("resources").?.array.items.len);
}
