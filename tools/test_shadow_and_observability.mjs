#!/usr/bin/env node
/**
 * Live end-to-end verification of:
 *   1. Side-by-side live Geth v1.17.12 shadow mode (`--debug-shadow-rpc` + `--debug-shadow-engine`)
 *      across JSON-RPC queries, reordered/filtered batches, and a FULL Engine API block build
 *      round-trip (`forkchoiceUpdatedV3` with payloadAttributes -> translated `getPayloadV3` ->
 *      `newPayloadV3` -> `forkchoiceUpdatedV3` canonizing Block 1) with 0 divergences!
 *   2. Fail-fast violent abort (`exit(134)`) + redacted 0600 JSON divergence artifact dump on a
 *      1-wei mismatch, plus `--debug-shadow-no-abort` continuation mode.
 *   3. Observability HTTP server (`/metrics`, `/healthz`, `/readyz`, `/debug/telemetry`,
 *      `/debug/trace`, `/debug/otel` with non-empty parent/child spans & stable IDs across scrapes,
 *      `/debug/storage`, `/debug/shadow`) + RPC methods.
 *   4. Native `zevm mcp` stdio MCP JSON-RPC 2.0 server live against the running node including
 *      JWT Engine calls, negative error codes (-32600/-32602/-32002), SSRF & JWT-exfiltration blocks.
 */
import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import net from "node:net";
import os from "node:os";
import path from "node:path";

function argValue(flag, fallback = null) {
  const i = process.argv.indexOf(flag);
  return i >= 0 && i + 1 < process.argv.length ? process.argv[i + 1] : fallback;
}

const zevmBin = path.resolve(argValue("--zevm-bin", "./zig-out/bin/zevm"));
const gethBin = argValue("--geth-bin", null);
const gethImage = argValue("--geth-image", "docker.io/ethereum/client-go:latest");
const containerBin = argValue("--container-bin", "podman");

function hasCommand(cmd) {
  return spawnSync("sh", ["-c", `command -v "${cmd}" >/dev/null 2>&1`]).status === 0;
}

function sendWsRpc(port, payload) {
  return new Promise((resolve, reject) => {
    const key = crypto.randomBytes(16).toString("base64");
    const sock = net.connect(port, "127.0.0.1", () => {
      sock.write(
        `GET / HTTP/1.1\r\nHost: 127.0.0.1:${port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n` +
          `Sec-WebSocket-Key: ${key}\r\nSec-WebSocket-Version: 13\r\n\r\n`,
      );
    });
    let upgraded = false;
    let buf = Buffer.alloc(0);
    const timer = setTimeout(() => { sock.destroy(); reject(new Error("ws timeout")); }, 5000);
    sock.on("error", (e) => { clearTimeout(timer); reject(e); });
    sock.on("data", (chunk) => {
      buf = Buffer.concat([buf, chunk]);
      if (!upgraded) {
        const hdrEnd = buf.indexOf("\r\n\r\n");
        if (hdrEnd < 0) return;
        const head = buf.subarray(0, hdrEnd).toString("utf8");
        if (!head.includes("101")) {
          clearTimeout(timer);
          sock.destroy();
          reject(new Error(`ws upgrade failed: ${head}`));
          return;
        }
        upgraded = true;
        buf = buf.subarray(hdrEnd + 4);
        const data = Buffer.from(payload, "utf8");
        const mask = crypto.randomBytes(4);
        const header = data.length < 126
          ? Buffer.from([0x81, 0x80 | data.length])
          : Buffer.from([0x81, 0x80 | 126, (data.length >> 8) & 0xff, data.length & 0xff]);
        const masked = Buffer.alloc(data.length);
        for (let i = 0; i < data.length; i++) masked[i] = data[i] ^ mask[i & 3];
        sock.write(Buffer.concat([header, mask, masked]));
      }
      if (upgraded && buf.length >= 2) {
        let len = buf[1] & 0x7f;
        let off = 2;
        if (len === 126) {
          if (buf.length < 4) return;
          len = (buf[2] << 8) | buf[3];
          off = 4;
        }
        if (buf.length >= off + len) {
          clearTimeout(timer);
          const msg = buf.subarray(off, off + len).toString("utf8");
          sock.end();
          resolve(JSON.parse(msg));
        }
      }
    });
  });
}

async function freePort() {
  return new Promise((resolve, reject) => {
    const srv = net.createServer();
    srv.listen(0, "127.0.0.1", () => {
      const { port } = srv.address();
      srv.close(() => resolve(port));
    });
    srv.on("error", reject);
  });
}

function makeJwt(secretHex) {
  const header = Buffer.from(JSON.stringify({ alg: "HS256", typ: "JWT" })).toString("base64url");
  const payload = Buffer.from(JSON.stringify({ iat: Math.floor(Date.now() / 1000) })).toString("base64url");
  const sig = crypto.createHmac("sha256", Buffer.from(secretHex, "hex")).update(`${header}.${payload}`).digest("base64url");
  return `${header}.${payload}.${sig}`;
}

async function rpcCall(url, method, params = [], jwtHex = null) {
  const headers = { "content-type": "application/json" };
  if (jwtHex) headers.authorization = `Bearer ${makeJwt(jwtHex)}`;
  const res = await fetch(url, {
    method: "POST",
    headers,
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }),
  });
  assert.equal(res.status, 200, `${method} HTTP ${res.status}`);
  return res.json();
}

async function rpcBatch(url, batch) {
  const res = await fetch(url, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(batch),
  });
  assert.equal(res.status, 200, `batch HTTP ${res.status}`);
  return res.json();
}

async function waitForRpc(url, timeoutMs = 30_000, probeMethod = "eth_chainId") {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    try {
      const r = await rpcCall(url, probeMethod);
      if (r && r.result) return;
    } catch {}
    await new Promise((r) => setTimeout(r, 200));
  }
  throw new Error(`timeout waiting for ${url}`);
}

const GENESIS = {
  config: {
    chainId: 1337,
    homesteadBlock: 0,
    eip150Block: 0,
    eip155Block: 0,
    eip158Block: 0,
    byzantiumBlock: 0,
    constantinopleBlock: 0,
    petersburgBlock: 0,
    istanbulBlock: 0,
    berlinBlock: 0,
    londonBlock: 0,
    terminalTotalDifficulty: 0,
    terminalTotalDifficultyPassed: true,
    shanghaiTime: 0,
    cancunTime: 0,
    blobSchedule: {
      cancun: { target: 3, max: 6, baseFeeUpdateFraction: 3338477 },
    },
  },
  difficulty: "0x0",
  gasLimit: "0x1c9c380",
  extraData: "0x",
  timestamp: "0x66000000",
  alloc: {
    "0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266": { balance: "0x3635c9adc5dea00000" },
    "0x70997970c51812dc3a010c7d01b50e0d17dc79c8": { balance: "0x1bc16d674ec80000" },
  },
};

function makeZevmConfig({ rpcPort, enginePort, genesisPath }) {
  return {
    rpc: { host: "127.0.0.1", port: rpcPort },
    engineRpc: { host: "127.0.0.1", port: enginePort },
    mode: {
      trusted: {
        chainId: 1337,
        blobBaseFee: "1",
        mining: { type: "manual" },
        genesis: genesisPath,
        hardfork: {
          homesteadBlock: 0,
          tangerineWhistleBlock: 0,
          spuriousDragonBlock: 0,
          byzantiumBlock: 0,
          constantinopleBlock: 0,
          petersburgBlock: 0,
          istanbulBlock: 0,
          muirGlacierBlock: 0,
          berlinBlock: 0,
          londonBlock: 0,
          arrowGlacierBlock: 0,
          grayGlacierBlock: 0,
          mergeBlock: 0,
          shanghaiTimestamp: 0,
          cancunTimestamp: 0,
        },
      },
    },
  };
}

async function testLiveGethShadowAndObservability() {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "zevm-shadow-live-"));
  const gethDir = path.join(tmpDir, "geth");
  const zevmDir = path.join(tmpDir, "zevm");
  fs.mkdirSync(gethDir, { recursive: true });
  fs.mkdirSync(zevmDir, { recursive: true });

  const genesisPath = path.join(tmpDir, "genesis.json");
  const zevmCfgPath = path.join(tmpDir, "zevm-config.json");
  const jwtPath = path.join(tmpDir, "jwt.hex");
  const dumpPath = path.join(tmpDir, "shadow-dump.json");
  const jwtHex = crypto.randomBytes(32).toString("hex");
  fs.writeFileSync(genesisPath, JSON.stringify(GENESIS, null, 2));
  fs.writeFileSync(jwtPath, jwtHex);

  const gethRpcPort = await freePort();
  const gethEngPort = await freePort();
  const zevmRpcPort = await freePort();
  const zevmEngPort = await freePort();
  const metricsPort = await freePort();
  const containerName = `zevm-shadow-geth-${process.pid}`;
  fs.writeFileSync(zevmCfgPath, JSON.stringify(makeZevmConfig({ rpcPort: zevmRpcPort, enginePort: zevmEngPort, genesisPath }), null, 2));

  const resolvedGethBin = gethBin || (hasCommand("geth") ? "geth" : null);
  const useNativeGeth = resolvedGethBin !== null && argValue("--container-bin", null) === null && argValue("--geth-image", null) === null;

  let gethProc;
  if (useNativeGeth) {
    const initRes = spawnSync(resolvedGethBin, ["--datadir", gethDir, "init", genesisPath], { encoding: "utf8" });
    assert.equal(initRes.status, 0, `native geth init failed: ${initRes.stderr}`);
    gethProc = spawn(
      resolvedGethBin,
      [
        "--datadir", gethDir,
        "--networkid", "1337",
        "--syncmode", "full",
        "--history.state", "0",
        "--nodiscover", "--maxpeers", "0", "--port", "0",
        "--http", "--http.addr", "127.0.0.1", "--http.port", String(gethRpcPort),
        "--http.api", "eth,net,web3,debug,txpool",
        "--authrpc.addr", "127.0.0.1", "--authrpc.port", String(gethEngPort),
        "--authrpc.jwtsecret", jwtPath,
      ],
      { stdio: ["ignore", "pipe", "pipe"] },
    );
  } else {
    const initRes = spawnSync(
      containerBin,
      ["run", "--rm", "-v", `${tmpDir}:/work:Z`, gethImage, "--datadir", "/work/geth", "init", "/work/genesis.json"],
      { encoding: "utf8" },
    );
    assert.equal(initRes.status, 0, `geth init failed: ${initRes.stderr}`);
    gethProc = spawn(
      containerBin,
      [
        "run", "--rm", "--name", containerName, "--network", "host",
        "-v", `${tmpDir}:/work:Z`,
        gethImage,
        "--datadir", "/work/geth",
        "--networkid", "1337",
        "--syncmode", "full",
        "--history.state", "0",
        "--nodiscover", "--maxpeers", "0", "--port", "0",
        "--http", "--http.addr", "127.0.0.1", "--http.port", String(gethRpcPort),
        "--http.api", "eth,net,web3,debug,txpool",
        "--authrpc.addr", "127.0.0.1", "--authrpc.port", String(gethEngPort),
        "--authrpc.jwtsecret", "/work/jwt.hex",
      ],
      { stdio: ["ignore", "pipe", "pipe"] },
    );
  }

  let zevmProc = null;
  try {
    await waitForRpc(`http://127.0.0.1:${gethRpcPort}`);

    zevmProc = spawn(
      zevmBin,
      [
        "--config", zevmCfgPath,
        "--datadir", zevmDir,
        "--storage-engine", "flat_lsm",
        "--cache-mb", "128",
        "--authrpc.jwtsecret", jwtPath,
        "--metrics-host", "localhost", "--metrics-port", String(metricsPort),
        "--debug-shadow-rpc", `http://127.0.0.1:${gethRpcPort}`,
        "--debug-shadow-engine", `http://127.0.0.1:${gethEngPort}`,
        "--debug-shadow-dump", dumpPath,
      ],
      {
        env: { ...process.env, ZEVM_PROFILE: "1" },
        stdio: ["ignore", "pipe", "pipe"],
      },
    );
    let zevmErr = "";
    zevmProc.stderr.on("data", (d) => {
      const s = d.toString();
      zevmErr += s;
      if (s.includes("FATAL SHADOW-DIFF") || s.includes("SHADOW_DIFF_DIVERGENCE")) process.stderr.write(s);
    });

    const zevmRpcUrl = `http://127.0.0.1:${zevmRpcPort}`;
    const zevmEngUrl = `http://127.0.0.1:${zevmEngPort}`;
    const metricsUrl = `http://127.0.0.1:${metricsPort}`;
    try {
      // Probe ZEVM with skipped `web3_clientVersion` so shadow comparison counts are exact.
      await waitForRpc(zevmRpcUrl, 30_000, "web3_clientVersion");
    } catch (e) {
      throw new Error(`${e.message}\nzevm stderr:\n${zevmErr}`);
    }

    // 1. Live single RPCs mirrored to Geth with fail-fast shadow verification
    const methods = [
      ["eth_chainId", []],
      ["net_version", []],
      ["eth_blockNumber", []],
      ["eth_getBalance", ["0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266", "latest"]],
      ["eth_getBalance", ["0x000000000000000000000000000000000000dead", "latest"]],
      ["eth_getTransactionCount", ["0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266", "latest"]],
      ["eth_getCode", ["0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266", "latest"]],
      ["eth_getStorageAt", ["0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266", "0x0", "latest"]],
      ["eth_call", [{ to: "0x0000000000000000000000000000000000000001", data: "0x" }, "latest"]],
      ["eth_getBlockByNumber", ["0x0", false]],
      ["eth_getBlockByNumber", ["latest", true]],
      ["eth_getProof", ["0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266", ["0x0"], "latest"]],
      ["eth_getProof", ["0x000000000000000000000000000000000000dead", ["0x0"], "latest"]],
      ["eth_feeHistory", ["0x1", "latest", [50]]],
      ["debug_getRawHeader", ["0x0"]],
      ["debug_getRawBlock", ["0x0"]],
    ];
    for (const [m, p] of methods) {
      let r;
      try {
        r = await rpcCall(zevmRpcUrl, m, p);
      } catch (e) {
        const dump = fs.existsSync(dumpPath) ? fs.readFileSync(dumpPath, "utf8") : "(no dump)";
        throw new Error(`${m} failed: ${e.message}\ndump:\n${dump}\nzevm stderr:\n${zevmErr}`);
      }
      assert.equal(r.error, undefined, `${m} failed: ${JSON.stringify(r)}`);
    }

    // 2. Batch request containing a skipped client-specific method (web3_clientVersion) + deterministic calls
    const batchResp = await rpcBatch(zevmRpcUrl, [
      { jsonrpc: "2.0", id: 101, method: "web3_clientVersion", params: [] },
      { jsonrpc: "2.0", id: 102, method: "eth_chainId", params: [] },
      { jsonrpc: "2.0", id: 103, method: "eth_blockNumber", params: [] },
    ]);
    assert.equal(batchResp.length, 3);

    // 3. FULL Engine API block build round-trip mirrored to Geth:
    //    FCU(payloadAttributes) -> translated getPayloadV3 -> newPayloadV3 -> FCU(canonize Block 1)
    const genBlock = (await rpcCall(zevmRpcUrl, "eth_getBlockByNumber", ["0x0", false])).result;
    const fcuBuild = await rpcCall(
      zevmEngUrl,
      "engine_forkchoiceUpdatedV3",
      [
        { headBlockHash: genBlock.hash, safeBlockHash: genBlock.hash, finalizedBlockHash: genBlock.hash },
        {
          timestamp: "0x6600000c",
          prevRandao: "0x" + "11".repeat(32),
          suggestedFeeRecipient: "0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266",
          withdrawals: [],
          parentBeaconBlockRoot: "0x" + "22".repeat(32),
        },
      ],
      jwtHex,
    );
    assert.equal(fcuBuild.result.payloadStatus.status, "VALID");
    assert.ok(fcuBuild.result.payloadId, "expected non-null payloadId from FCU build");

    const built = await rpcCall(zevmEngUrl, "engine_getPayloadV3", [fcuBuild.result.payloadId], jwtHex);
    assert.equal(built.error, undefined, `getPayloadV3 failed: ${JSON.stringify(built)}`);
    const payload = built.result.executionPayload;
    assert.equal(payload.blockNumber, "0x1");

    const np = await rpcCall(
      zevmEngUrl,
      "engine_newPayloadV3",
      [payload, [], "0x" + "22".repeat(32)],
      jwtHex,
    );
    assert.equal(np.result.status, "VALID", `newPayloadV3 failed: ${JSON.stringify(np)}`);

    const fcuCanon = await rpcCall(
      zevmEngUrl,
      "engine_forkchoiceUpdatedV3",
      [{ headBlockHash: payload.blockHash, safeBlockHash: payload.blockHash, finalizedBlockHash: payload.blockHash }, null],
      jwtHex,
    );
    assert.equal(fcuCanon.result.payloadStatus.status, "VALID");

    // Verify Block 1 matches identically on both ZEVM and Geth!
    const blk1 = await rpcCall(zevmRpcUrl, "eth_getBlockByNumber", ["0x1", true]);
    assert.equal(blk1.result.hash, payload.blockHash);

    // 3b. Batched Engine API FCU(2 payloads) -> batched getPayloadV3(2 translated IDs)!
    const fcuBatchRes = await fetch(zevmEngUrl, {
      method: "POST",
      headers: { "content-type": "application/json", authorization: `Bearer ${makeJwt(jwtHex)}` },
      body: JSON.stringify([
        {
          jsonrpc: "2.0", id: 201, method: "engine_forkchoiceUpdatedV3",
          params: [
            { headBlockHash: payload.blockHash, safeBlockHash: payload.blockHash, finalizedBlockHash: payload.blockHash },
            {
              timestamp: "0x66000018",
              prevRandao: "0x" + "33".repeat(32),
              suggestedFeeRecipient: "0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266",
              withdrawals: [],
              parentBeaconBlockRoot: "0x" + "44".repeat(32),
            },
          ],
        },
        {
          jsonrpc: "2.0", id: 202, method: "engine_forkchoiceUpdatedV3",
          params: [
            { headBlockHash: payload.blockHash, safeBlockHash: payload.blockHash, finalizedBlockHash: payload.blockHash },
            {
              timestamp: "0x66000024",
              prevRandao: "0x" + "55".repeat(32),
              suggestedFeeRecipient: "0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266",
              withdrawals: [],
              parentBeaconBlockRoot: "0x" + "66".repeat(32),
            },
          ],
        },
      ]),
    });
    assert.equal(fcuBatchRes.status, 200);
    const fcuBatch = await fcuBatchRes.json();
    assert.equal(fcuBatch.length, 2);
    assert.ok(fcuBatch[0].result.payloadId && fcuBatch[1].result.payloadId);

    const gpBatchRes = await fetch(zevmEngUrl, {
      method: "POST",
      headers: { "content-type": "application/json", authorization: `Bearer ${makeJwt(jwtHex)}` },
      body: JSON.stringify([
        { jsonrpc: "2.0", id: 203, method: "engine_getPayloadV3", params: [fcuBatch[0].result.payloadId] },
        { jsonrpc: "2.0", id: 204, method: "engine_getPayloadV3", params: [fcuBatch[1].result.payloadId] },
      ]),
    });
    assert.equal(gpBatchRes.status, 200);
    const gpBatch = await gpBatchRes.json();
    assert.equal(gpBatch.length, 2);
    assert.equal(gpBatch[0].result.executionPayload.blockNumber, "0x2");
    assert.equal(gpBatch[1].result.executionPayload.blockNumber, "0x2");

    // 3c. Concurrent multi-connection burst + WebSocket JSON-RPC shadow mirroring!
    const burst = await Promise.all(
      Array.from({ length: 8 }, (_, idx) =>
        rpcCall(zevmRpcUrl, idx % 2 === 0 ? "eth_blockNumber" : "eth_chainId"),
      ),
    );
    assert.equal(burst.length, 8);
    const wsResp = await sendWsRpc(zevmRpcPort, JSON.stringify({ jsonrpc: "2.0", id: 301, method: "eth_chainId", params: [] }));
    assert.equal(wsResp.result, "0x539");

    // 3d. Trigger two distinct bogus unknown methods to verify `_unknown` metric collapsing (cardinality guard)!
    await rpcCall(zevmRpcUrl, "bogus_unknown_method_alpha", []);
    await rpcCall(zevmRpcUrl, "bogus_unknown_method_beta", []);

    // 4. Verify shadow-diff live counters via observability HTTP endpoint (exact count!)
    //    16 single RPCs + 1 filtered batch + 6 single Engine/block calls + 2 batched Engine calls
    //    + 8 concurrent burst calls + 1 WS call + 2 unknown method calls = 36 exact comparisons.
    const expectedComparisons = methods.length + 20;
    const sd = await (await fetch(`${metricsUrl}/debug/shadow`)).json();
    assert.equal(sd.active, true);
    assert.equal(sd.failFast, true);
    assert.equal(sd.divergedTotal, 0, `unexpected divergence: ${JSON.stringify(sd)}`);
    assert.equal(sd.transportErrors, 0);
    assert.equal(sd.comparedTotal, expectedComparisons, `expected exact comparedTotal=${expectedComparisons}, got ${sd.comparedTotal}`);
    assert.equal(sd.matchedTotal, expectedComparisons, `expected exact matchedTotal=${expectedComparisons}, got ${sd.matchedTotal}`);
    console.log(`[PASS] Live Geth shadow-diff + Engine single/batch + WS + concurrent burst: exact ${sd.matchedTotal}/${sd.comparedTotal} matched, 0 diverged!`);

    // 5. Verify ALL observability HTTP endpoints (/metrics, /healthz, /readyz, /debug/*)
    const promText = await (await fetch(`${metricsUrl}/metrics`)).text();
    assert.ok(promText.includes("# HELP zevm_chain_id"));
    assert.ok(promText.includes("zevm_chain_id 1337"));
    assert.ok(promText.includes("zevm_chain_head_block 1"));
    assert.ok(promText.includes("zevm_shadow_diff_matched_total "));
    assert.ok(promText.includes("# TYPE zevm_rpc_errors_total counter"));
    assert.ok(promText.includes("# TYPE zevm_rpc_latency_seconds histogram"));
    assert.ok(promText.includes("zevm_rpc_latency_seconds_bucket{"));
    assert.ok(promText.includes("zevm_rpc_latency_seconds_count{"));
    const all16Stages = [
      "header_check", "state_replay", "tx_decode", "sig_recovery",
      "system_calls_pre", "tx_validate", "evm_exec", "host_state",
      "withdrawals", "system_calls_post", "prune_empty", "txs_root",
      "receipts_root", "storage_roots", "state_root", "persist",
    ];
    for (const stage of all16Stages) {
      assert.ok(
        promText.includes(`zevm_telemetry_stage_seconds_total{stage="${stage}"}`),
        `missing stage "${stage}" in /metrics`,
      );
    }
    assert.ok(promText.includes('method="_unknown"'), "missing _unknown collapsed metric");
    assert.ok(!promText.includes("bogus_unknown_method_alpha"), "raw unknown method leaked into Prometheus!");

    const health = await (await fetch(`${metricsUrl}/healthz`)).json();
    assert.equal(health.status, "ok");
    assert.equal(health.ready, true);
    assert.equal(health.storageEngine, "flat_lsm");
    assert.equal(health.headBlock, 1);

    const readyRes = await fetch(`${metricsUrl}/readyz`);
    assert.equal(readyRes.status, 200);
    const readyBody = await readyRes.json();
    assert.equal(readyBody.status, "ok");
    assert.equal(readyBody.ready, true);

    const tel = await (await fetch(`${metricsUrl}/debug/telemetry`)).json();
    assert.equal(tel.enabled, true);
    assert.ok(tel.totalBlocksRecorded >= 1, "expected profiled blocks");
    assert.ok(Object.keys(tel.rpcMethods).length >= 5, "expected recorded RPC methods");
    assert.ok(tel.rpcMethods.eth_call && tel.rpcMethods.eth_call.dispatchNs > 0, `expected eth_call.dispatchNs > 0, got ${JSON.stringify(tel.rpcMethods.eth_call)}`);
    assert.ok(tel.rpcMethods._unknown && tel.rpcMethods._unknown.count >= 2, `expected _unknown count >= 2, got ${JSON.stringify(tel.rpcMethods._unknown)}`);
    assert.equal(tel.rpcMethods.bogus_unknown_method_alpha, undefined, "unknown method was not collapsed into _unknown!");
    assert.equal(tel.rpcMethods.bogus_unknown_method_beta, undefined, "unknown method was not collapsed into _unknown!");

    const chrome = await (await fetch(`${metricsUrl}/debug/trace`)).json();
    assert.ok(chrome.traceEvents.some((e) => e.cat === "block"), "missing block span in /debug/trace");
    assert.ok(chrome.traceEvents.some((e) => e.cat === "stage"), "missing child stage span in /debug/trace");
    assert.ok(chrome.traceEvents.some((e) => e.cat === "rpc"), "missing RPC span in /debug/trace");

    const otel1 = await (await fetch(`${metricsUrl}/debug/otel`)).json();
    const spans1 = otel1.resourceSpans[0].scopeSpans[0].spans;
    assert.ok(spans1.length >= 3, `expected >= 3 OTLP spans, got ${spans1.length}`);
    assert.ok(spans1.some((s) => s.parentSpanId), "expected child stage spans with parentSpanId");
    // Trigger one more RPC and re-scrape /debug/otel to verify capture-time ID invariance!
    await rpcCall(zevmRpcUrl, "eth_chainId");
    const otel2 = await (await fetch(`${metricsUrl}/debug/otel`)).json();
    const spans2 = otel2.resourceSpans[0].scopeSpans[0].spans;
    assert.equal(spans2[0].traceId, spans1[0].traceId, "OTLP traceId shifted across scrapes!");
    assert.equal(spans2[0].spanId, spans1[0].spanId, "OTLP spanId shifted across scrapes!");

    const storage = await (await fetch(`${metricsUrl}/debug/storage`)).json();
    assert.equal(storage.storageEngine, "flat_lsm");
    assert.ok(storage.flatDb && storage.lsmBlockCache);
    console.log(`[PASS] Observability HTTP: /metrics (histogram + 16 stages + _unknown), /healthz, /readyz, /debug/telemetry (dispatchNs=${tel.rpcMethods.eth_call.dispatchNs}), /debug/trace, /debug/otel (stable IDs), /debug/storage verified!`);

    // 6. Verify native `zevm mcp` stdio server live against the running node (positive + negative + security)!
    const mcpInput = [
      JSON.stringify({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2024-11-05", capabilities: {}, clientInfo: { name: "zevm-live-test", version: "0.2.0" } } }),
      JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized" }),
      JSON.stringify({ jsonrpc: "2.0", id: 2, method: "tools/list" }),
      JSON.stringify({ jsonrpc: "2.0", id: 3, method: "tools/call", params: { name: "zevm_node_health", arguments: {} } }),
      JSON.stringify({ jsonrpc: "2.0", id: 4, method: "tools/call", params: { name: "zevm_storage_stats", arguments: {} } }),
      JSON.stringify({ jsonrpc: "2.0", id: 5, method: "tools/call", params: { name: "zevm_shadow_diff", arguments: {} } }),
      JSON.stringify({ jsonrpc: "2.0", id: 6, method: "tools/call", params: { name: "zevm_trace", arguments: { format: "otel" } } }),
      JSON.stringify({ jsonrpc: "2.0", id: 7, method: "tools/call", params: { name: "zevm_rpc", arguments: { method: "eth_chainId", params: [] } } }),
      JSON.stringify({ jsonrpc: "2.0", id: 8, method: "tools/call", params: { name: "zevm_engine_rpc", arguments: { method: "engine_exchangeCapabilities", params: [[]] } } }),
      JSON.stringify({ jsonrpc: "2.0", id: 9, method: "resources/read", params: { uri: "zevm://node/metrics" } }),
      // Security & protocol negative tests:
      JSON.stringify({ jsonrpc: "1.0", id: {}, method: "ping" }),
      JSON.stringify({ jsonrpc: "2.0", id: 11, method: "tools/call", params: { name: "zevm_engine_rpc", arguments: { method: "engine_exchangeCapabilities", engineUrl: "http://evil.invalid" } } }),
      JSON.stringify({ jsonrpc: "2.0", id: 12, method: "tools/call", params: { name: "zevm_rpc", arguments: { method: "eth_chainId", rpcUrl: "http://169.254.169.254/latest" } } }),
      JSON.stringify({ jsonrpc: "2.0", id: 13, method: "tools/call", params: { name: "nonexistent_tool", arguments: {} } }),
      JSON.stringify({ jsonrpc: "2.0", id: 14, method: "resources/read", params: { uri: "zevm://does/not/exist" } }),
      JSON.stringify({ jsonrpc: "2.0", id: 15, method: "tools/call", params: { name: "zevm_rpc", arguments: { method: "eth_definitelyDoesNotExist", params: [] } } }),
      JSON.stringify({ jsonrpc: "2.0", id: 16, method: "tools/call", params: { name: "zevm_metrics", arguments: { metricsUrl: "http://127.0.0.1:2375/containers/json?x=" } } }),
      JSON.stringify({ jsonrpc: "2.0", id: 17, method: "initialize", params: {} }),
      JSON.stringify({ jsonrpc: "2.0", id: 18, method: "tools/call", params: { name: "zevm_cli_reference", arguments: { topic: 123 } } }),
    ].join("\n") + "\n";

    const mcpRes = spawnSync(
      zevmBin,
      ["mcp", "--rpc-url", zevmRpcUrl, "--engine-url", zevmEngUrl, "--metrics-url", metricsUrl, "--jwt-secret", jwtPath],
      { input: mcpInput, encoding: "utf8", timeout: 15_000 },
    );
    assert.equal(mcpRes.status, 0, `zevm mcp exited ${mcpRes.status}: ${mcpRes.stderr}`);
    const lines = mcpRes.stdout.trim().split("\n").map((l) => JSON.parse(l));
    assert.equal(lines.length, 18);
    assert.equal(lines[0].result.protocolVersion, "2024-11-05");
    assert.equal(lines[0].result.serverInfo.version, "0.3.0");
    assert.equal(lines[1].result.tools.length, 10);
    assert.ok(lines[2].result.content[0].text.includes('"storageEngine":"flat_lsm"'));
    assert.ok(lines[3].result.content[0].text.includes('"lsmBlockCache"'));
    assert.ok(lines[4].result.content[0].text.includes('"divergedTotal":0'));
    assert.ok(lines[5].result.content[0].text.includes('"parentSpanId"'));
    assert.ok(lines[6].result.content[0].text.includes('"0x539"'));
    assert.equal(lines[7].result.isError, false, `zevm_engine_rpc failed: ${JSON.stringify(lines[7])}`);
    assert.ok(lines[8].result.contents[0].text.includes("zevm_chain_id 1337"));
    // Negative & security assertions:
    assert.equal(lines[9].id, null, "non-scalar id must not be echoed");
    assert.equal(lines[9].error.code, -32600, "expected -32600 for invalid envelope/id");
    assert.equal(lines[10].error.code, -32602, "expected -32602 blocking engineUrl override");
    assert.equal(lines[11].error.code, -32602, "expected -32602 blocking SSRF rpcUrl");
    assert.equal(lines[12].error.code, -32602, "expected -32602 for unknown tool");
    assert.equal(lines[13].error.code, -32002, "expected -32002 for unknown resource");
    assert.equal(lines[14].result.isError, true, "expected isError:true for upstream JSON-RPC error");
    assert.equal(lines[15].error.code, -32602, "expected -32602 blocking unconfigured loopback Docker port");
    assert.equal(lines[16].error.code, -32602, "expected -32602 rejecting empty initialize params");
    assert.equal(lines[17].error.code, -32602, "expected -32602 for wrong-typed topic arg");

    // 6b. Verify `zevm mcp --read-only` disables mutating tools and `resources/read` returns -32000 on backend failure!
    const roInput = [
      JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "zevm_rpc", arguments: { method: "eth_chainId" } } }),
      JSON.stringify({ jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "zevm_engine_rpc", arguments: { method: "engine_exchangeCapabilities" } } }),
      JSON.stringify({ jsonrpc: "2.0", id: 3, method: "tools/call", params: { name: "zevm_node_health", arguments: {} } }),
    ].join("\n") + "\n";
    const roRes = spawnSync(
      zevmBin,
      ["mcp", "--read-only", "--rpc-url", zevmRpcUrl, "--engine-url", zevmEngUrl, "--metrics-url", metricsUrl, "--jwt-secret", jwtPath],
      { input: roInput, encoding: "utf8", timeout: 15_000 },
    );
    assert.equal(roRes.status, 0, `zevm mcp --read-only exited ${roRes.status}: ${roRes.stderr}`);
    const roLines = roRes.stdout.trim().split("\n").map((l) => JSON.parse(l));
    assert.equal(roLines.length, 3);
    assert.equal(roLines[0].error.code, -32602, "expected -32602 blocking zevm_rpc under --read-only");
    assert.equal(roLines[1].error.code, -32602, "expected -32602 blocking zevm_engine_rpc under --read-only");
    assert.equal(roLines[2].result.isError, false, "expected zevm_node_health to succeed under --read-only");

    const unreachRes = spawnSync(
      zevmBin,
      ["mcp", "--rpc-url", "http://127.0.0.1:1", "--metrics-url", "http://127.0.0.1:1"],
      {
        input: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "resources/read", params: { uri: "zevm://node/metrics" } }) + "\n",
        encoding: "utf8",
        timeout: 15_000,
      },
    );
    assert.equal(unreachRes.status, 0, `zevm mcp unreachable test exited ${unreachRes.status}: ${unreachRes.stderr}`);
    const unreachLine = JSON.parse(unreachRes.stdout.trim());
    assert.equal(unreachLine.error.code, -32000, "expected -32000 when resources/read backend fails");
    console.log(`[PASS] Native \`zevm mcp\` stdio server: all 22 live MCP positive, negative, --read-only & security checks passed!`);

    assert.equal(zevmProc.exitCode, null, `zevm unexpectedly exited: ${zevmErr}`);
  } finally {
    if (zevmProc && zevmProc.exitCode === null) zevmProc.kill("SIGTERM");
    if (!useNativeGeth) spawnSync(containerBin, ["rm", "-f", containerName], { stdio: "ignore" });
    if (gethProc.exitCode === null) gethProc.kill("SIGTERM");
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
}

async function testShadowFailFastAndNoAbort() {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "zevm-shadow-abort-"));
  const dumpPath = path.join(tmpDir, "divergence.json");
  // Pre-create dump file with loose 0644 permissions to prove atomic replacement tightens to 0600!
  fs.writeFileSync(dumpPath, "preexisting", { mode: 0o644 });
  fs.chmodSync(dumpPath, 0o644);
  const zevmRpcPort = await freePort();
  const zevmNoAbortPort = await freePort();
  const zevmTransportPort = await freePort();
  const deadGethPort = await freePort();
  const noAbortMetricsPort = await freePort();

  // Mock Geth intentionally returns a sensitive string mismatch so we can verify redaction!
  const SECRET_MARKER = "SENSITIVE_GETH_SECRET_999";
  const mockServer = http.createServer((req, res) => {
    let body = "";
    req.on("data", (c) => { body += c; });
    req.on("end", () => {
      let parsed;
      try {
        parsed = JSON.parse(body);
      } catch {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ jsonrpc: "2.0", id: null, error: { code: -32700, message: "Parse error" } }));
        return;
      }
      const reply = parsed.method === "eth_chainId"
        ? { jsonrpc: "2.0", id: parsed.id, result: "0x7a69" }
        : { jsonrpc: "2.0", id: parsed.id, result: SECRET_MARKER };
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify(reply));
    });
  });
  await new Promise((r) => mockServer.listen(0, "127.0.0.1", r));
  const mockPort = mockServer.address().port;

  // A. Fail-fast violent abort (exit 134 + atomic 0600 dump replacing 0644 + redacted summary/bodies)
  const zevmProc = spawn(
    zevmBin,
    [
      "--host", "127.0.0.1", "--port", String(zevmRpcPort),
      "--debug-shadow-rpc", `http://127.0.0.1:${mockPort}`,
      "--debug-shadow-dump", dumpPath,
    ],
    { stdio: ["ignore", "pipe", "pipe"] },
  );
  let stderr = "";
  zevmProc.stderr.on("data", (d) => { stderr += d.toString(); });
  const exitPromise = new Promise((resolve) => zevmProc.on("exit", (code) => resolve(code)));

  // B. --debug-shadow-no-abort continuation mode
  const noAbortProc = spawn(
    zevmBin,
    [
      "--host", "127.0.0.1", "--port", String(zevmNoAbortPort),
      "--metrics-host", "localhost", "--metrics-port", String(noAbortMetricsPort),
      "--debug-shadow-rpc", `http://127.0.0.1:${mockPort}`,
      "--debug-shadow-no-abort",
    ],
    { stdio: ["ignore", "pipe", "pipe"] },
  );

  // C. Reference Geth transport failure (exit 135)
  const transportProc = spawn(
    zevmBin,
    [
      "--host", "127.0.0.1", "--port", String(zevmTransportPort),
      "--debug-shadow-rpc", `http://127.0.0.1:${deadGethPort}`,
    ],
    { stdio: ["ignore", "pipe", "pipe"] },
  );
  const transportExitPromise = new Promise((resolve) => transportProc.on("exit", (code) => resolve(code)));

  try {
    await waitForRpc(`http://127.0.0.1:${zevmRpcPort}`);
    try {
      await fetch(`http://127.0.0.1:${zevmRpcPort}`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({
          jsonrpc: "2.0", id: 7, method: "eth_getBalance",
          params: ["0x000000000000000000000000000000000000dead", "latest"],
        }),
      });
    } catch {}
    const code = await Promise.race([
      exitPromise,
      new Promise((_, rej) => setTimeout(() => rej(new Error("zevm did not abort on divergence")), 10_000)),
    ]);
    assert.equal(code, 134, `expected violent exit code 134, got ${code}\nstderr:\n${stderr}`);
    assert.ok(stderr.includes("ZEVM FATAL SHADOW-DIFF DIVERGENCE"), "missing fatal banner on stderr");
    assert.ok(!stderr.includes(SECRET_MARKER), "sensitive marker leaked into stderr banner!");
    assert.ok(fs.existsSync(dumpPath), "missing divergence JSON artifact");
    const mode = fs.statSync(dumpPath).mode & 0o777;
    assert.equal(mode, 0o600, `expected 0600 permissions after replacing 0644 dump file, got 0${mode.toString(8)}`);
    const dumpRaw = fs.readFileSync(dumpPath, "utf8");
    assert.ok(!dumpRaw.includes(SECRET_MARKER), "sensitive marker leaked into redacted dump!");
    const dump = JSON.parse(dumpRaw);
    assert.equal(dump.method, "eth_getBalance");
    assert.equal(dump.redacted, true);
    assert.ok(dump.summary.includes("sha256="), `expected redacted sha256 summary, got: ${dump.summary}`);
    console.log(`[PASS] Shadow fail-fast violent abort verified: exit=${code}, 0644->0600 atomic, redacted=true (zero secret leak)`);

    await waitForRpc(`http://127.0.0.1:${zevmNoAbortPort}`);
    const r1 = await rpcCall(`http://127.0.0.1:${zevmNoAbortPort}`, "eth_getBalance", [
      "0x000000000000000000000000000000000000dead", "latest",
    ]);
    assert.equal(r1.result, "0x0");
    assert.equal(noAbortProc.exitCode, null, "no-abort mode should keep serving after divergence");
    const sd = await (await fetch(`http://127.0.0.1:${noAbortMetricsPort}/debug/shadow`)).json();
    assert.equal(sd.failFast, false);
    assert.equal(sd.divergedTotal, 1);
    assert.ok(sd.comparedTotal >= sd.divergedTotal);
    assert.ok(!String(sd.lastDiff || "").includes(SECRET_MARKER), "sensitive marker leaked into /debug/shadow lastDiff!");
    // Also verify malformed JSON request is tracked under `_parse_error` in /metrics!
    await fetch(`http://127.0.0.1:${zevmNoAbortPort}`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: "{bad_json",
    });
    const noAbortProm = await (await fetch(`http://127.0.0.1:${noAbortMetricsPort}/metrics`)).text();
    assert.ok(noAbortProm.includes('zevm_rpc_requests_total{method="_parse_error"}'), "missing _parse_error metric in /metrics!");
    console.log(`[PASS] Shadow --debug-shadow-no-abort continuation + _parse_error metric verified: divergedTotal=${sd.divergedTotal}`);

    // Wait using skipped `web3_clientVersion` so readiness probe does not trigger shadow transport abort early.
    for (let i = 0; i < 50; i++) {
      try {
        const r = await rpcCall(`http://127.0.0.1:${zevmTransportPort}`, "web3_clientVersion");
        if (r && r.result) break;
      } catch {}
      await new Promise((r) => setTimeout(r, 100));
    }
    try {
      await fetch(`http://127.0.0.1:${zevmTransportPort}`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ jsonrpc: "2.0", id: 9, method: "eth_blockNumber", params: [] }),
      });
    } catch {}
    const tCode = await Promise.race([
      transportExitPromise,
      new Promise((_, rej) => setTimeout(() => rej(new Error("zevm did not exit 135 on transport error")), 10_000)),
    ]);
    assert.equal(tCode, 135, `expected transport exit code 135, got ${tCode}`);
    console.log(`[PASS] Shadow fail-fast transport error verified: exit=${tCode}`);
  } finally {
    if (zevmProc.exitCode === null) zevmProc.kill("SIGKILL");
    if (noAbortProc.exitCode === null) noAbortProc.kill("SIGTERM");
    if (transportProc.exitCode === null) transportProc.kill("SIGKILL");
    mockServer.close();
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
}

await testLiveGethShadowAndObservability();
await testShadowFailFastAndNoAbort();
console.log("ALL SHADOW-DIFF, OBSERVABILITY, AND MCP LIVE TESTS PASSED!");
