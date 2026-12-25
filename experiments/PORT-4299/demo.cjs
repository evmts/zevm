// A whole Ethereum dev node in one .exe. README.md shows how to build it with
// Bun and with Node's single-executable support.
"use strict";
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

function loadNative() {
  let sea;
  try { sea = require("node:sea"); } catch { /* host without SEA support */ }
  if (!sea?.isSea?.()) return require("./zevm.node"); // Bun embeds this file at build time.
  // Windows maps DLLs from files, so unpack the addon first.
  const file = path.join(fs.mkdtempSync(path.join(os.tmpdir(), "zevm-")), "zevm.node");
  fs.writeFileSync(file, Buffer.from(sea.getRawAsset("zevm.node")));
  const loaded = { exports: {} };
  process.dlopen(loaded, file);
  return loaded.exports;
}

const lines = [];
try {
  const native = loadNative();
  const node = native.nodeCreate('{"chain_id":31337}');
  const rpc = (method, params = []) =>
    JSON.parse(native.nodeRpc(node, JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }))).result;
  const [from] = rpc("eth_accounts");
  const to = "0x0000000000000000000000000000000000004299";
  const hash = rpc("eth_sendTransaction", [{ from, to, value: "0x2a" }]);
  lines.push(`${path.basename(process.execPath)}: zevm ${native.version()}, chain ${rpc("eth_chainId")}`);
  lines.push(`transfer ${rpc("eth_getTransactionReceipt", [hash]).status}, balance ${rpc("eth_getBalance", [to, "latest"])}`);
  native.nodeDestroy(node);
} catch (error) {
  lines.push(`failed: ${String(error.message).split(/\r?\n/)[0]}`);
  process.exitCode = 1;
}
if (process.env.ZEVM_DEMO_OUT) fs.writeFileSync(process.env.ZEVM_DEMO_OUT, lines.join("\n") + "\n");
else console.log(lines.join("\n"));
