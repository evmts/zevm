import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { test } from "node:test";
import pkg from "../package.json" with { type: "json" };

function finish(message, code = 1) {
  writeFileSync(code ? 2 : 1, message + "\n");
  process.exit(code);
}

const command = "node npm/zevm/scripts/dev-state-smoke.mjs";
const [, , action, path] = process.argv;
if (process.argv.slice(2).some(arg => arg === "--help" || arg === "-h")) {
  finish(`Test a synthetic ZEVM account fixture from the repository root.
  ${command}                     Run local checks in separate processes
  ${command} write FILE          Create a new fixture without overwriting
  ${command} verify FILE         Check a fixture created by write

Use Node.js 22.12+ and a matching native addon. See npm/zevm/README.md for setup.
Copy FILE unchanged between machines. Compare sha256, version and abi in the JSON reports.
Only verify trusted files. Open your own setups with NativeNode.fromDevState(text).`, 0);
}
if (process.argv.length > 2 && (process.argv.length !== 4 || !path || !["write", "verify"].includes(action))) {
  finish(`Expected write FILE or verify FILE. Run ${command} --help for examples.`);
}

const addonHint = `Set ZEVM_NATIVE_PATH to the absolute path of zevm.node for ${process.platform}-${process.arch} and SDK ${pkg.version}. See npm/zevm/README.md.`;
const { NativeNode, abiVersion, version } = await import("@evmts/zevm").catch(() =>
  finish("Could not load the ZEVM native addon. " + addonHint));
if (typeof version !== "function" || typeof abiVersion !== "function") finish("Unsupported ZEVM native addon. " + addonHint);
if (version() !== pkg.version) finish("SDK and addon versions differ. " + addonHint);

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

// Never echo parser messages or assertion diffs. They can contain account data.
function recovery(error) {
  switch (error.code) {
    case "EEXIST": return "File already exists. Choose a new filename to keep the original.";
    case "ENOENT": return action === "write" ? "Create the parent directory first." : "File missing. Check the path or run write FILE first.";
    case "EACCES": case "EPERM": case "EROFS": return "Permission denied. Choose an accessible path.";
    case "EISDIR": case "ENOTDIR": return "Expected a file path in an existing directory.";
    case "ENOSPC": return "Disk full. Free space and retry with a new filename.";
    case "ERR_ASSERTION":
      if (action === "verify") return "Unexpected test state. Verify the file produced by write. For your own setup use NativeNode.fromDevState(text).";
  }
  if (/^Incompatible ZEVM/.test(error.message)) return "Incompatible fixture. Use the same ZEVM revision and matching addon on both machines.";
  if (/^(Invalid|Corrupt) ZEVM/.test(error.message)) return "Invalid or damaged fixture. Copy the original bytes again without reformatting.";
  return "Fixture check failed. Run the script without arguments to test the local SDK and addon.";
}

if (action) {
  try {
    if (action === "write") writeFixture(path);
    const file = statSync(path);
    if (!file.isFile()) finish("Expected a regular fixture file. Check the path.");
    if (file.size > 8 * 1024 * 1024) finish("File exceeds 8 MiB. Choose the fixture created by write.");
    const bytes = readFileSync(path);
    if (action === "verify") verifyFixture(bytes);
    const sha256 = createHash("sha256").update(bytes).digest("hex");
    const report = { action, platform: process.platform, arch: process.arch, version: version(), abi: abiVersion(), sha256 };
    finish(JSON.stringify(report), 0);
  } catch (error) {
    finish(`ZEVM ${action} failed. ${recovery(error)}`);
  }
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

test("CLI help works without an addon and recovery keeps fixture contents private", t => {
  const dir = mkdtempSync(join(tmpdir(), "zevm-cli-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const path = join(dir, "setup.json");
  const run = (args, env = process.env) => spawnSync(process.execPath, [fileURLToPath(import.meta.url), ...args], { env, encoding: "utf8" });
  const missing = { ...process.env, ZEVM_NATIVE_PATH: join(dir, "missing.node") };
  for (const args of [["--help"], ["write", "-h"]]) {
    const help = run(args, missing);
    assert.equal(help.status, 0);
    assert.match(help.stdout, /verify FILE/);
  }
  function fails(args, message, env) {
    const result = run(args, env);
    assert.equal(result.status, 1);
    assert.equal(result.stdout, "");
    assert.match(result.stderr, message);
    assert.doesNotMatch(result.stderr, /0xfeedface|AssertionError|\n\s+at /);
  }
  fails(["write"], /--help/, missing);
  fails(["write", path], /ZEVM_NATIVE_PATH/, missing);
  fails(["verify", path], /File missing/);
  const custom = new NativeNode({ chainId: 8888, hardfork: "shanghai", postQuantum: { enablePqPrecompiles: true } });
  t.after(() => custom.close());
  rpc(custom, "anvil_setBalance", [address, "0xfeedface"]);
  const saved = custom.exportDevState();
  writeFileSync(path, saved);
  fails(["write", path], /already exists/);
  assert.equal(readFileSync(path, "utf8"), saved);
  fails(["verify", path], /NativeNode.fromDevState/);
  writeFileSync(path, saved + "\n");
  fails(["verify", path], /original bytes/);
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
