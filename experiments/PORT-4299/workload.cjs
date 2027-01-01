// One developer session against one addon in the current process:
//   <host> workload.cjs <zevm.node | zevm.wasm> <browser.js | -> <result.json> [calls]
// Results go to a file: GUI hosts such as electron.exe have no usable stdout.
"use strict";
const fs = require("node:fs");
const path = require("node:path");
const { createHash } = require("node:crypto");
const { pathToFileURL } = require("node:url");
const [, , addon, browser, output, callsText = "200"] = process.argv;
const calls = Number(callsText);
const now = () => performance.now();
const versions = process.versions;
const result = {
  host: versions.electron ? "electron" : versions.bun ? "bun" : versions.deno ? "deno" : "node",
  exe: path.basename(process.execPath),
  stage: "load",
};
const save = () => fs.writeFileSync(output, JSON.stringify(result));
save(); // A crash leaves the stage it died in.

async function open() {
  if (addon.endsWith(".wasm")) {
    const { createWasmBackend } = await import(pathToFileURL(browser).href);
    return createWasmBackend({ wasm: fs.readFileSync(addon) });
  }
  const module = { exports: {} };
  process.dlopen(module, addon);
  const native = module.exports;
  const handle = native.nodeCreate('{"chain_id":31337}');
  return {
    rpc: (json) => native.nodeRpc(handle, json),
    rpcAsync: (json) => native.nodeRpcAsync(handle, json),
    close: () => native.nodeDestroy(handle),
  };
}

// acc = 7; for (; n; n--) acc = acc * 31 + n   (mod 2^256)
const loop = (n) => `0x600762${n.toString(16).padStart(6, "0")}5b8091601f0201906001900380600657506000526020` + "6000f3";
function expected(n) {
  let acc = 7n;
  for (; n; n--) acc = BigInt.asUintN(256, acc * 31n + BigInt(n));
  return `0x${acc.toString(16).padStart(64, "0")}`;
}
const median = (values) => values.sort((a, b) => a - b)[values.length >> 1];

async function main() {
  const digest = createHash("sha256");
  let started = now();
  const node = await open();
  const encode = (method, params = []) => JSON.stringify({ jsonrpc: "2.0", id: 1, method, params });
  const rpc = (method, params) => {
    const reply = JSON.parse(node.rpc(encode(method, params)));
    if (reply.error) throw new Error(`${method}: ${reply.error.message}`);
    return reply.result;
  };
  if (rpc("eth_chainId") !== "0x7a69") throw new Error("wrong chain");
  result.readyMs = now() - started;

  result.stage = "session"; save();
  const [from] = rpc("eth_accounts");
  const to = "0x0000000000000000000000000000000000004299";
  started = now();
  const snapshot = rpc("evm_snapshot");
  for (let i = 1; i <= 100; i++) {
    const hash = rpc("eth_sendTransaction", [{ from, to, value: "0x1" }]);
    const receipt = rpc("eth_getTransactionReceipt", [hash]);
    if (receipt.status !== "0x1") throw new Error("transfer failed");
    digest.update(hash + receipt.gasUsed);
  }
  if (BigInt(rpc("eth_getBalance", [to, "latest"])) !== 100n) throw new Error("wrong balance");
  if (rpc("evm_revert", [snapshot]) !== true) throw new Error("revert failed");
  if (BigInt(rpc("eth_getBalance", [to, "latest"])) !== 0n) throw new Error("revert kept state");
  result.transferMs = (now() - started) / 100;

  result.stage = "calls"; save();
  const small = [], large = [];
  const sum = expected(100), bigSum = expected(20000);
  for (let i = 0; i < calls; i++) {
    started = now();
    if (rpc("eth_call", [{ from, data: loop(100) }, "latest"]) !== sum) throw new Error("wrong small result");
    small.push(now() - started);
  }
  for (let i = 0; i < 15; i++) {
    started = now();
    if (rpc("eth_call", [{ from, data: loop(20000) }, "latest"]) !== bigSum) throw new Error("wrong large result");
    large.push(now() - started);
  }
  digest.update(sum + bigSum);
  result.callUs = median(small) * 1000;
  result.computeMs = median(large);

  // Failures must be reported as failures, not absorbed.
  result.stage = "errors"; save();
  const failure = JSON.parse(node.rpc(encode("eth_call", [{ from, data: "0xfe" }, "latest"])));
  if (!failure.error) throw new Error("INVALID opcode did not fail");
  digest.update(String(failure.error.code));
  if (JSON.parse(node.rpc("{")).error?.code !== -32700) throw new Error("malformed JSON was accepted");

  result.stage = "async"; save();
  if (node.rpcAsync) result.async = JSON.parse(await node.rpcAsync(encode("eth_chainId"))).result === "0x7a69";
  node.close();
  result.digest = digest.digest("hex").slice(0, 16);
  result.stage = "done";
}

main().catch((error) => { result.error = String(error?.message ?? error).split(/\r?\n/)[0].slice(0, 200); })
  .finally(() => { save(); process.exit(result.error ? 1 : 0); });
