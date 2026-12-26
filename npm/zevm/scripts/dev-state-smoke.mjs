import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { test } from "node:test";
import { NativeNode, abiVersion, version } from "@evmts/zevm";

const address = "0x" + "ab".repeat(20);
const code = "0x60005460005260206000f3"; // return storage slot zero
const word = n => "0x" + n.toString(16).padStart(64, "0");

function rpc(node, method, params = []) {
  const reply = JSON.parse(node.rpc(JSON.stringify({ jsonrpc: "2.0", id: 1, method, params })));
  assert.equal(reply.error, undefined, method);
  return reply.result;
}

function assertFixture(node, block = "0x0") {
  assert.equal(rpc(node, "eth_chainId"), "0x22b8");
  assert.equal(rpc(node, "eth_blockNumber"), block);
  const info = rpc(node, "zevm_nodeInfo");
  assert.equal(info.hardFork, "shanghai");
  assert.deepEqual(info.postQuantum, { enableEip8141: false, enablePqPrecompiles: true });
  assert.equal(rpc(node, "eth_getBalance", [address, "latest"]), "0x2a");
  assert.equal(rpc(node, "eth_getTransactionCount", [address, "latest"]), "0x11");
  assert.equal(rpc(node, "eth_getCode", [address, "latest"]), code);
  assert.equal(rpc(node, "eth_getStorageAt", [address, "0x5", "latest"]), word(99));
  assert.equal(rpc(node, "eth_call", [{ to: address }, "latest"]), word(7));
}

function writeFixture(path) {
  const source = new NativeNode({ chainId: 8888, hardfork: "shanghai", postQuantum: { enablePqPrecompiles: true } });
  try {
    rpc(source, "anvil_setBalance", [address, "0x2a"]);
    rpc(source, "anvil_setNonce", [address, "0x11"]);
    rpc(source, "anvil_setCode", [address, code]);
    rpc(source, "anvil_setStorageAt", [address, "0x0", word(7)]);
    rpc(source, "anvil_setStorageAt", [address, "0x5", word(99)]);
    rpc(source, "evm_mine");
    const branch = source.branch();
    try {
      assertFixture(branch);
      rpc(branch, "anvil_setNonce", [address, "0x12"]);
      assert.equal(rpc(branch, "eth_getTransactionCount", [address, "latest"]), "0x12");
      assertFixture(source, "0x1");
    } finally {
      branch.close();
    }
    writeFileSync(path, source.exportDevState(), { flag: "wx", mode: 0o600 });
  } finally {
    source.close();
  }
}

function verifyFixture(bytes) {
  const reopened = NativeNode.fromDevState(bytes.toString("utf8"));
  try {
    assertFixture(reopened);
    const branch = reopened.branch();
    try {
      assertFixture(branch);
      rpc(branch, "anvil_setStorageAt", [address, "0x0", word(8)]);
      rpc(branch, "anvil_setBalance", [address, "0x1"]);
      assert.equal(rpc(branch, "eth_call", [{ to: address }, "latest"]), word(8));
      assert.equal(rpc(branch, "eth_getBalance", [address, "latest"]), "0x1");
      assertFixture(reopened);
      reopened.close();
      assert.throws(() => reopened.branch(), /closed/);
      rpc(branch, "evm_mine");
      assert.equal(rpc(branch, "eth_blockNumber"), "0x1");
    } finally {
      branch.close();
    }
  } finally {
    reopened.close();
  }
}

if (process.argv.length > 2) {
  const [, , action, path] = process.argv;
  if (process.argv.length !== 4 || !path || !["write", "verify"].includes(action)) {
    throw new Error("Usage: node npm/zevm/scripts/dev-state-smoke.mjs [write|verify FILE]");
  }
  if (action === "write") writeFixture(path);
  const bytes = readFileSync(path);
  if (action === "verify") verifyFixture(bytes);
  const sha256 = createHash("sha256").update(bytes).digest("hex");
  const report = { action, platform: process.platform, arch: process.arch, version: version(), abi: abiVersion(), sha256 };
  writeFileSync(1, JSON.stringify(report) + "\n");
  process.exit(0);
}

test("write and verify the same fixture in separate processes", t => {
  const dir = mkdtempSync(join(tmpdir(), "zevm-fixture-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const path = join(dir, "test setup.json");
  const run = action => JSON.parse(execFileSync(process.execPath, [fileURLToPath(import.meta.url), action, path]));
  const written = run("write");
  const verified = run("verify");
  assert.equal(written.action, "write");
  assert.equal(verified.action, "verify");
  for (const report of [written, verified]) {
    assert.equal(report.version, version());
    assert.equal(report.abi, abiVersion());
    assert.equal(report.platform, process.platform);
    assert.equal(report.arch, process.arch);
  }
  assert.equal(written.sha256, verified.sha256);
  assert.equal(verified.sha256, createHash("sha256").update(readFileSync(path)).digest("hex"));
  t.diagnostic(JSON.stringify(verified));
});

test("reject incompatible, damaged and malformed fixtures before loading them", t => {
  const source = new NativeNode();
  t.after(() => source.close());
  rpc(source, "anvil_setBalance", [address, "0x2a"]);
  const saved = source.exportDevState();
  const open = text => NativeNode.fromDevState(text);
  assert.throws(() => open(null), TypeError);
  assert.throws(() => open(" ".repeat(8 * 1024 * 1024 + 1)), /exceeds/);
  assert.throws(() => open(saved.slice(0, -1)), /Invalid/);
  assert.throws(() => open(saved.replace('"balance":"0x2a"', '"balance":"0x2b"')), /Corrupt/);
  assert.throws(() => open(saved.replace('"abi":1', '"abi":1,"abi":1')), /Corrupt/);
  assert.throws(() => open(saved.replace('"chainId":31337', '"chainId":31338')), /Corrupt/);
  for (const patch of [{ version: "0.0.0" }, { format: "future" }, { abi: 99 }]) {
    const image = JSON.parse(saved);
    Object.assign(image.payload, patch);
    assert.throws(() => open(JSON.stringify(image)), /Incompatible/);
  }
  // Even with an internally consistent checksum, no extra fields, host
  // options or malformed account data may reach the native constructor.
  for (const mutate of [
    p => { p.config.fork = { url: "http://127.0.0.1:1" }; },
    p => { p.config.datadir = "/tmp"; },
    p => { p.config.chainId = 0; },
    p => { p.config.postQuantum.enablePqPrecompiles = "true"; },
    p => { p.state.version = 2; },
    p => { p.state.accounts[address].nonce = "0x10000000000000000"; },
    p => { p.state.accounts[address].balance = "0x1" + "0".repeat(64); },
    p => { p.state.accounts[address].code = "0xabc"; },
    p => { p.state.accounts[address].storage[word(1)] = "0x1"; },
    p => { p.state.accounts.bad = p.state.accounts[address]; },
  ]) {
    const { payload } = JSON.parse(saved);
    mutate(payload);
    const checksum = createHash("sha256").update(JSON.stringify(payload)).digest("hex");
    assert.throws(() => open(JSON.stringify({ payload, checksum })), /Invalid/);
  }
  assert.equal(rpc(source, "eth_getBalance", [address, "latest"]), "0x2a");
});

test("reject host-dependent state, runtime forks, manual mining and nonempty pools", t => {
  const dir = mkdtempSync(join(tmpdir(), "zevm-datadir-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const disk = new NativeNode({ datadir: dir, storageEngine: "legacy_disk" });
  try {
    assert.throws(() => disk.exportDevState(), /in-memory/);
  } finally {
    disk.close();
  }
  const node = new NativeNode();
  t.after(() => node.close());
  const [from, to] = rpc(node, "eth_accounts");
  rpc(node, "evm_setAutomine", [false]);
  assert.throws(() => node.branch(), /automatic mining/);
  const txHash = rpc(node, "eth_sendTransaction", [{ from, to, value: "0x1" }]);
  rpc(node, "evm_setAutomine", [true]);
  assert.throws(() => node.exportDevState(), /pending/);
  rpc(node, "evm_mine");
  const copy = node.branch();
  try {
    assert.equal(rpc(copy, "eth_getBalance", [to, "latest"]), rpc(node, "eth_getBalance", [to, "latest"]));
    assert.equal(rpc(copy, "eth_getTransactionCount", [from, "latest"]), "0x1");
    assert.equal(rpc(node, "eth_getTransactionReceipt", [txHash]).status, "0x1");
    assert.equal(rpc(copy, "eth_getTransactionReceipt", [txHash]), null);
  } finally {
    copy.close();
  }
  rpc(node, "anvil_reset", [{ forking: { jsonRpcUrl: "http://127.0.0.1:1/private", blockNumber: 1 } }]);
  assert.throws(() => node.exportDevState(), /forked/);
});
