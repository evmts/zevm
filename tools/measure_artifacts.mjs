#!/usr/bin/env node
// Measures ZEVM binary sizes, Mach-O/ELF section breakdowns, WASM raw/gzip/brotli sizes,
// CLI cold-start latency, devnet boot-to-RPC latency, and peak RSS.
// Supports --out-json, --baseline, and --compare for before/after tracking.

import { execFileSync, spawn, spawnSync } from "node:child_process";
import fs from "node:fs";
import http from "node:http";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import zlib from "node:zlib";

const args = process.argv.slice(2);
let outJson = null;
let baselinePath = null;
let fastBin = "zig-out/meas-fast/bin/zevm";
let safeBin = "zig-out/meas-safe/bin/zevm";
let smallBin = "zig-out/meas-small/bin/zevm";
let cffiDir = "zig-out/meas-cffi/lib";
let wasmPath = "zig-out/meas-wasm/npm/browser/zevm.wasm";
// Default: zevm-light.wasm beside --wasm. Measured when present.
let wasmLightPath = null;
// --wasm-only measures the browser reactors alone: no native binaries are read or started.
let wasmOnly = false;

for (let i = 0; i < args.length; i++) {
  const a = args[i];
  if (a === "--out-json") outJson = args[++i];
  else if (a === "--baseline") baselinePath = args[++i];
  else if (a === "--fast-bin") fastBin = args[++i];
  else if (a === "--safe-bin") safeBin = args[++i];
  else if (a === "--small-bin") smallBin = args[++i];
  else if (a === "--cffi-dir") cffiDir = args[++i];
  else if (a === "--wasm") wasmPath = args[++i];
  else if (a === "--wasm-light") wasmLightPath = args[++i];
  else if (a === "--wasm-only") wasmOnly = true;
}
wasmLightPath ??= path.join(path.dirname(wasmPath), "zevm-light.wasm");

function fmtBytes(n) {
  if (n == null) return "n/a";
  if (n >= 1024 * 1024) return `${(n / (1024 * 1024)).toFixed(2)} MiB (${n})`;
  if (n >= 1024) return `${(n / 1024).toFixed(1)} KiB (${n})`;
  return `${n} B`;
}

function fmtDeltaBytes(cur, base) {
  if (cur == null || base == null || base === 0) return "";
  const diff = cur - base;
  const pct = (diff / base) * 100;
  const sign = diff > 0 ? "+" : "";
  return `${sign}${pct.toFixed(1)}% (${sign}${(diff / 1024).toFixed(1)} KiB)`;
}

function measureBinary(filePath) {
  if (!fs.existsSync(filePath)) return null;
  const rawBytes = fs.statSync(filePath).size;
  const buf = fs.readFileSync(filePath);
  const gzipBytes = zlib.gzipSync(buf, { level: 9 }).length;

  let strippedBytes = null;
  if (process.platform === "darwin" || process.platform === "linux") {
    const tmp = path.join(os.tmpdir(), `zevm-strip-${process.pid}-${Math.random().toString(16).slice(2)}`);
    try {
      fs.copyFileSync(filePath, tmp);
      execFileSync("strip", [tmp], { stdio: "ignore" });
      strippedBytes = fs.statSync(tmp).size;
    } catch {
      strippedBytes = null;
    } finally {
      try { fs.unlinkSync(tmp); } catch {}
    }
  }

  const sections = {};
  if (process.platform === "darwin") {
    try {
      const out = execFileSync("size", ["-m", filePath], { encoding: "utf8" });
      for (const line of out.split("\n")) {
        const seg = line.match(/^Segment (__\w+): (\d+)/);
        if (seg && seg[1] !== "__PAGEZERO") sections[`seg:${seg[1]}`] = Number(seg[2]);
        const sec = line.match(/^\tSection (__\w+): (\d+)/);
        if (sec) sections[sec[1]] = (sections[sec[1]] ?? 0) + Number(sec[2]);
      }
    } catch {}
  }

  return { path: filePath, raw_bytes: rawBytes, stripped_bytes: strippedBytes, gzip_bytes: gzipBytes, sections };
}

function measureFile(filePath, includeBrotli = false) {
  if (!fs.existsSync(filePath)) return null;
  const buf = fs.readFileSync(filePath);
  const res = {
    path: filePath,
    raw_bytes: buf.length,
    gzip_bytes: zlib.gzipSync(buf, { level: 9 }).length,
  };
  if (includeBrotli) {
    res.brotli_bytes = zlib.brotliCompressSync(buf).length;
  }
  return res;
}

// Byte size of each WebAssembly section, keyed by section name (custom sections by their own name).
// Returns null for a file that is not a complete WebAssembly module.
function wasmSections(buf) {
  const names = ["custom", "type", "import", "function", "table", "memory", "global", "export", "start",
    "element", "code", "data", "data_count"];
  // Returns null at the end of the buffer, so a truncated file cannot loop forever.
  const leb = (offset) => {
    let value = 0;
    for (let shift = 0; shift < 35; shift += 7) {
      if (offset >= buf.length) return null;
      const byte = buf[offset++];
      value += (byte & 0x7f) * 2 ** shift;
      if (byte < 0x80) return [value, offset];
    }
    return null;
  };
  if (buf.length < 8 || buf.readUInt32LE(0) !== 0x6d736100) return null;
  const sections = {};
  let offset = 8;
  while (offset < buf.length) {
    const id = buf[offset];
    const header = leb(offset + 1);
    if (!header || header[1] + header[0] > buf.length) return null;
    const [size, body] = header;
    let name = names[id] ?? `section_${id}`;
    if (id === 0) {
      const label = leb(body);
      if (!label || label[1] + label[0] > body + size) return null;
      name = `custom:${buf.toString("utf8", label[1], label[1] + label[0])}`;
    }
    sections[name] = (sections[name] ?? 0) + size;
    offset = body + size;
  }
  return sections;
}

// Browser reactor: raw, gzip -9 and brotli -q11 sizes plus the section split.
function measureWasm(filePath) {
  if (!fs.existsSync(filePath)) return null;
  const buf = fs.readFileSync(filePath);
  return {
    path: filePath,
    raw_bytes: buf.length,
    gzip_bytes: zlib.gzipSync(buf, { level: 9 }).length,
    brotli_bytes: zlib.brotliCompressSync(buf, {
      params: { [zlib.constants.BROTLI_PARAM_QUALITY]: 11, [zlib.constants.BROTLI_PARAM_SIZE_HINT]: buf.length },
    }).length,
    wasm_sections: wasmSections(buf),
  };
}

function measureStartup(filePath, runs = 15) {
  if (!fs.existsSync(filePath)) return null;
  // Warmup once (also amortizes macOS AMFI first-launch scan)
  execFileSync(filePath, ["--version"], { stdio: "ignore" });
  const timesMs = [];
  for (let i = 0; i < runs; i++) {
    const t0 = process.hrtime.bigint();
    execFileSync(filePath, ["--version"], { stdio: "ignore" });
    timesMs.push(Number(process.hrtime.bigint() - t0) / 1e6);
  }
  timesMs.sort((a, b) => a - b);

  let maxRssBytes = null;
  if (process.platform === "darwin") {
    try {
      const res = spawnSync("/usr/bin/time", ["-l", filePath, "--version"], {
        encoding: "utf8",
        stdio: ["ignore", "ignore", "pipe"],
      });
      if (res.status === 0 && typeof res.stderr === "string") {
        const m = res.stderr.match(/(\d+)\s+maximum resident set size/);
        if (m) maxRssBytes = Number(m[1]);
      }
    } catch {}
  }

  return {
    min_ms: Number(timesMs[0].toFixed(2)),
    p50_ms: Number(timesMs[Math.floor(timesMs.length / 2)].toFixed(2)),
    p95_ms: Number(timesMs[Math.min(timesMs.length - 1, Math.floor(timesMs.length * 0.95))].toFixed(2)),
    version_max_rss_bytes: maxRssBytes,
  };
}

function getFreePort() {
  return new Promise((resolve, reject) => {
    const srv = net.createServer();
    srv.listen(0, "127.0.0.1", () => {
      const addr = srv.address();
      srv.close(() => resolve(addr.port));
    });
    srv.on("error", reject);
  });
}

function rpcCall(port, bodyStr) {
  return new Promise((resolve, reject) => {
    const req = http.request(
      {
        hostname: "127.0.0.1",
        port,
        path: "/",
        method: "POST",
        agent: false,
        headers: {
          "content-type": "application/json",
          "content-length": Buffer.byteLength(bodyStr),
          connection: "close",
        },
      },
      (res) => {
        let data = "";
        res.on("data", (c) => (data += c));
        res.on("end", () => resolve({ status: res.statusCode, body: data }));
      }
    );
    req.on("error", reject);
    req.write(bodyStr);
    req.end();
  });
}

async function rawTcpKeepAliveBench(port, reqBuf, concurrency, requestsPerConn) {
  const runWorker = () =>
    new Promise((resolve, reject) => {
      const sock = net.createConnection({ host: "127.0.0.1", port }, () => {
        sock.setNoDelay(true);
        let done = 0;
        let buf = "";
        sock.on("data", (chunk) => {
          buf += chunk.toString("latin1");
          // Wait for complete HTTP response (ends with "}\n" or "}")
          while (true) {
            const hdrEnd = buf.indexOf("\r\n\r\n");
            if (hdrEnd === -1) break;
            const m = /content-length:\s*(\d+)/i.exec(buf.slice(0, hdrEnd));
            const cl = m ? Number(m[1]) : 0;
            const total = hdrEnd + 4 + cl;
            if (buf.length < total) break;
            buf = buf.slice(total);
            done++;
            if (done < requestsPerConn) {
              sock.write(reqBuf);
            } else {
              sock.end();
              resolve(done);
              return;
            }
          }
        });
        sock.write(reqBuf);
      });
      sock.on("error", reject);
    });

  // Warmup
  await rawTcpWarmup(port, reqBuf);
  await new Promise((r) => setTimeout(r, 15));
  const t0 = process.hrtime.bigint();
  await Promise.all(Array.from({ length: concurrency }, () => runWorker()));
  const elapsedS = Number(process.hrtime.bigint() - t0) / 1e9;
  return Math.round((concurrency * requestsPerConn) / elapsedS);
}

function rawTcpWarmup(port, reqBuf) {
  return new Promise((resolve, reject) => {
    const sock = net.createConnection({ host: "127.0.0.1", port }, () => {
      sock.setNoDelay(true);
      let done = 0;
      let buf = "";
      sock.on("data", (chunk) => {
        buf += chunk.toString("latin1");
        while (true) {
          const hdrEnd = buf.indexOf("\r\n\r\n");
          if (hdrEnd === -1) break;
          const m = /content-length:\s*(\d+)/i.exec(buf.slice(0, hdrEnd));
          const cl = m ? Number(m[1]) : 0;
          const total = hdrEnd + 4 + cl;
          if (buf.length < total) break;
          buf = buf.slice(total);
          done++;
          if (done < 50) sock.write(reqBuf);
          else {
            sock.end();
            resolve();
            return;
          }
        }
      });
      sock.write(reqBuf);
    });
    sock.on("error", reject);
  });
}

async function measureLiveNode(filePath) {
  if (!fs.existsSync(filePath)) return null;
  const port = await getFreePort();
  const t0 = process.hrtime.bigint();
  const child = spawn(filePath, ["--host", "127.0.0.1", "--port", String(port)], {
    stdio: "ignore",
  });

  const chainIdBody = JSON.stringify({ jsonrpc: "2.0", id: 1, method: "eth_chainId", params: [] });
  let readyMs = null;
  const deadline = Date.now() + 5000;
  while (Date.now() < deadline) {
    try {
      const r = await rpcCall(port, chainIdBody);
      if (r.status === 200) {
        readyMs = Number(process.hrtime.bigint() - t0) / 1e6;
        break;
      }
    } catch {
      await new Promise((r) => setTimeout(r, 2));
    }
  }

  let rssKb = null;
  let httpRps = null;
  let tcp1Rps = null;
  let tcp16Rps = null;
  if (readyMs != null) {
    // Raw TCP keep-alive: 1-conn serial RTT & 16-conn concurrent peak RPS
    const rawHttpReq = Buffer.from(
      `POST / HTTP/1.1\r\nHost: 127.0.0.1:${port}\r\nContent-Type: application/json\r\nContent-Length: ${Buffer.byteLength(chainIdBody)}\r\nConnection: keep-alive\r\n\r\n${chainIdBody}`
    );
    tcp1Rps = await rawTcpKeepAliveBench(port, rawHttpReq, 1, 1000);
    tcp16Rps = await rawTcpKeepAliveBench(port, rawHttpReq, 16, 500);

    // Measure live HTTP keep-alive throughput (Node http.Agent serial for baseline continuity)
    const agent = new http.Agent({ keepAlive: true, maxSockets: 1 });
    const reqOnce = () =>
      new Promise((resolve, reject) => {
        const req = http.request(
          {
            hostname: "127.0.0.1",
            port,
            path: "/",
            method: "POST",
            agent,
            headers: {
              "content-type": "application/json",
              "content-length": Buffer.byteLength(chainIdBody),
            },
          },
          (res) => {
            res.resume();
            res.on("end", resolve);
          }
        );
        req.on("error", reject);
        req.write(chainIdBody);
        req.end();
      });
    for (let i = 0; i < 20; i++) await reqOnce();
    const n = 200;
    const ht0 = process.hrtime.bigint();
    for (let i = 0; i < n; i++) await reqOnce();
    const elapsedS = Number(process.hrtime.bigint() - ht0) / 1e9;
    httpRps = Math.round(n / elapsedS);
    agent.destroy();

    try {
      const psOut = execFileSync("ps", ["-o", "rss=", "-p", String(child.pid)], { encoding: "utf8" }).trim();
      rssKb = Number(psOut);
    } catch {}
  }

  child.kill("SIGTERM");
  await new Promise((r) => child.once("exit", r));

  return {
    boot_to_rpc_ms: readyMs != null ? Number(readyMs.toFixed(2)) : null,
    idle_rss_bytes: rssKb != null ? rssKb * 1024 : null,
    loopback_http_chainid_rps: httpRps,
    loopback_tcp1_chainid_rps: tcp1Rps,
    loopback_tcp16_chainid_rps: tcp16Rps,
  };
}

const report = {
  schemaVersion: "zevm-artifacts.v1",
  timestamp: new Date().toISOString(),
  platform: `${process.arch}-${process.platform}`,
  artifacts: wasmOnly ? {
    browser_wasm: measureWasm(wasmPath),
    browser_wasm_light: measureWasm(wasmLightPath),
  } : {
    cli_release_fast: measureBinary(fastBin),
    cli_release_safe: measureBinary(safeBin),
    cli_release_small: measureBinary(smallBin),
    libzevm_static: measureFile(path.join(cffiDir, "libzevm.a")),
    libzevm_dynamic: measureBinary(path.join(cffiDir, process.platform === "darwin" ? "libzevm.dylib" : "libzevm.so")),
    browser_wasm: measureWasm(wasmPath),
    browser_wasm_light: measureWasm(wasmLightPath),
  },
  runtime: wasmOnly ? {} : {
    cli_fast_startup: measureStartup(fastBin),
    cli_safe_startup: measureStartup(safeBin),
    live_devnet_fast: await measureLiveNode(fastBin),
    live_devnet_safe: await measureLiveNode(safeBin),
  },
};

let baseline = null;
if (baselinePath && fs.existsSync(baselinePath)) {
  baseline = JSON.parse(fs.readFileSync(baselinePath, "utf8"));
}

console.log("\n=== ZEVM Artifact Size & Runtime Telemetry ===");
for (const [k, v] of Object.entries(report.artifacts)) {
  if (!v) continue;
  const b = baseline?.artifacts?.[k];
  const rawDelta = fmtDeltaBytes(v.raw_bytes, b?.raw_bytes);
  const stripStr = v.stripped_bytes != null ? ` | stripped: ${fmtBytes(v.stripped_bytes)}` : "";
  const gzStr = v.gzip_bytes != null ? ` | gz: ${fmtBytes(v.gzip_bytes)}` : "";
  const brStr = v.brotli_bytes != null ? ` | br: ${fmtBytes(v.brotli_bytes)}` : "";
  console.log(`  ${k.padEnd(20)} raw: ${fmtBytes(v.raw_bytes)}${stripStr}${gzStr}${brStr} ${rawDelta}`);
  if (v.wasm_sections === null) console.log("    sections: not a complete WebAssembly module");
  if (v.wasm_sections) {
    const gzDelta = fmtDeltaBytes(v.gzip_bytes, b?.gzip_bytes);
    const brDelta = fmtDeltaBytes(v.brotli_bytes, b?.brotli_bytes);
    if (gzDelta) console.log(`    vs baseline: gz ${gzDelta}  br ${brDelta}`);
    const split = ["code", "data"].map((name) => `${name}=${fmtBytes(v.wasm_sections[name] ?? 0)}`).join("  ");
    console.log(`    sections: ${split}`);
  }
  if (v.sections && Object.keys(v.sections).length > 0) {
    const s = v.sections;
    console.log(
      `    sections: __text=${((s.__text ?? 0) / 1024).toFixed(0)}K  __const=${((s.__const ?? 0) / 1024).toFixed(0)}K  __cstring=${((s.__cstring ?? 0) / 1024).toFixed(0)}K  __eh_frame=${((s.__eh_frame ?? 0) / 1024).toFixed(0)}K  __LINKEDIT=${((s["seg:__LINKEDIT"] ?? 0) / 1024).toFixed(0)}K`
    );
  }
}
console.log("\n=== Startup, RSS & Live Loopback RPC ===");
for (const [k, v] of Object.entries(report.runtime)) {
  if (!v) continue;
  console.log(`  ${k.padEnd(22)} ${JSON.stringify(v)}`);
}

if (outJson) {
  fs.mkdirSync(path.dirname(outJson), { recursive: true });
  fs.writeFileSync(outJson, `${JSON.stringify(report, null, 2)}\n`);
  console.log(`\nWrote ${outJson}`);
}
