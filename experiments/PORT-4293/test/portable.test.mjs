// ZEVM_DIR=<installed @evmts/zevm> ZEVM_ADDON=<zevm.node for this host> node --test test/*.test.mjs
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { test } from "node:test";
import { compareVersions, currentHost, incompatibilities, inspectAddon } from "../src/elf-floor.mjs";
import { openNode } from "../src/open.mjs";
import { PortableNode, compileRuntime, decodeImage, encodeImage, imageabilityProblems } from "../src/portable-node.mjs";
import { EPOCH, address, branch, client, contract, openNative, send, warm } from "../bench/workload.mjs";

const { ZEVM_DIR, ZEVM_ADDON, ZEVM_ARM64_ADDON } = process.env;
if (!ZEVM_DIR || !ZEVM_ADDON) throw new Error("set ZEVM_DIR and ZEVM_ADDON");
const wasm = readFileSync(join(ZEVM_DIR, "src/zevm.wasm"));
const runtime = await compileRuntime(wasm);
const small = { accounts: 50, blocks: 20 };

// Same requests on two nodes must give byte-identical responses.
function agree(a, b, from, first) {
  const x = client(a), y = client(b);
  for (let i = 0; i < 25; i++) {
    const at = EPOCH + (first + i) * 12;
    const hash = send(x, from, at);
    assert.equal(send(y, from, at), hash);
    for (const [method, params] of [
      ["eth_getBlockByNumber", ["latest", true]], ["eth_getTransactionReceipt", [hash]],
      ["eth_getProof", [contract, ["0x0"], "latest"]], ["eth_call", [{ from, to: contract }, "latest"]],
      ["eth_getBalance", [address(0x100000 + i), "latest"]], ["eth_getLogs", [{ fromBlock: "0x0", toBlock: "latest" }]],
      ["debug_traceTransaction", [hash]],
    ]) assert.equal(y.raw(method, params), x.raw(method, params), method);
  }
}

test("portable node matches the native addon byte for byte", () => {
  const native = openNative(ZEVM_ADDON), node = new PortableNode(runtime);
  const from = warm(client(native), small);
  warm(client(node), small);
  agree(native, node, from, small.blocks);
  native.close();
});

test("a thawed file continues exactly where the frozen node stopped", () => {
  const node = new PortableNode(runtime), call = client(node);
  const from = warm(call, small);
  const snapshot = call("evm_snapshot"), filter = call("eth_newBlockFilter");
  const file = encodeImage(node.freeze());
  const thawed = PortableNode.thaw(runtime, decodeImage(file)), resumed = client(thawed);
  assert.equal(resumed("eth_blockNumber"), "0x14");
  assert.equal(resumed("eth_getLogs", [{ fromBlock: "0x0", toBlock: "latest" }]).length, 20);
  agree(node, thawed, from, small.blocks);
  assert.equal(resumed("eth_getFilterChanges", [filter]).length, 25);
  assert.equal(resumed("evm_revert", [snapshot]), true);
  assert.equal(resumed("eth_blockNumber"), "0x14");
  assert.equal(call("eth_blockNumber"), "0x2d", "the original is unaffected");
});

test("clones of one image are isolated and support branching", () => {
  const node = new PortableNode(runtime), from = warm(client(node), small), image = node.freeze();
  const clones = Array.from({ length: 5 }, () => client(PortableNode.thaw(runtime, image)));
  clones.forEach((call, i) => call("anvil_setBalance", [address(1), `0x${i + 1}`]));
  clones.forEach((call, i) => assert.equal(call("eth_getBalance", [address(1), "latest"]), `0x${i + 1}`));
  for (let n = 0; n < 40; n++) assert.equal(branch(clones[n % 5], from, n), n * 1000 + 1);
  assert.equal(client(node)("eth_getBalance", [address(1), "latest"]), "0x0");
});

test("images grow past their frozen memory after thaw", () => {
  const node = new PortableNode(runtime);
  const call = client(PortableNode.thaw(runtime, node.freeze()));
  warm(call, { accounts: 3000, blocks: 5 });
  assert.equal(call("eth_getBalance", [address(0x100000 + 2999), "latest"]), "0xbb8");
});

test("negative: damaged, foreign and mismatched images are rejected", async () => {
  const node = new PortableNode(runtime), file = encodeImage(node.freeze());
  for (const at of [9, 50, file.length - 1]) {
    const bad = Buffer.from(file);
    bad[at] ^= 1;
    assert.throws(() => decodeImage(bad), /corrupt/);
  }
  assert.throws(() => decodeImage(file.subarray(0, file.length - 10)), /corrupt/);
  assert.throws(() => decodeImage(Buffer.from("nope")), /not a ZEVM image/);
  // A custom section changes identity without changing behavior.
  const other = await compileRuntime(Buffer.concat([wasm, Buffer.from([0, 2, 1, 120])]));
  assert.throws(() => PortableNode.thaw(other, decodeImage(file)), /different ZEVM build/);
});

test("negative: closed nodes, bad configs and modules with hidden state", () => {
  const node = new PortableNode(runtime);
  assert.throws(() => node.rpc({}), /JSON string/);
  node.close();
  assert.throws(() => node.rpc("{}"), /closed/);
  assert.throws(() => node.freeze(), /closed/);
  assert.throws(() => new PortableNode(runtime, { no_such_key: 1 }), /rejected/);
  assert.deepEqual(imageabilityProblems(wasm), []);
  const twoGlobals = Buffer.from([0, 0x61, 0x73, 0x6d, 1, 0, 0, 0, 6, 11, 2, 0x7f, 1, 0x41, 0, 11, 0x7f, 1, 0x41, 0, 11]);
  assert.equal(imageabilityProblems(twoGlobals).length, 1);
});

test("open: loads native when possible, explains and falls back when not", async () => {
  const host = currentHost();
  const best = await openNode({ zevmDir: ZEVM_DIR, addonPath: ZEVM_ADDON });
  if (process.platform === "linux") {
    assert.equal(best.backend, incompatibilities(inspectAddon(ZEVM_ADDON), host).length ? "portable" : "native");
    const old = await openNode({ zevmDir: ZEVM_DIR, addonPath: ZEVM_ADDON, host: { ...host, glibc: "2.17" } });
    assert.equal(old.backend, "portable");
    assert.match(old.reasons[0], /addon needs glibc 2\.\d+/);
    assert.equal(client(old.node)("eth_chainId"), "0x7a69");
    old.node.close();
  } else {
    // The Linux loader must explain why it cannot open a non-ELF addon.
    assert.equal(best.backend, "portable");
    assert.match(best.reasons[0], /ELF64/);
  }
  assert.equal(client(best.node)("eth_chainId"), "0x7a69");
  best.node.close();
  const missing = await openNode({ zevmDir: ZEVM_DIR, addonPath: "/nonexistent/zevm.node" });
  assert.equal(missing.backend, "portable");
  missing.node.close();
  await assert.rejects(openNode({ zevmDir: ZEVM_DIR, addonPath: "/nonexistent/zevm.node", config: { datadir: "/x" } }), /datadir needs the native addon/);
});

test("glibc comparison is numeric", () => {
  assert.equal(compareVersions("2.4", "2.28"), -1);
  assert.equal(compareVersions("2.31", "2.31"), 0);
  assert.throws(() => inspectAddon(Buffer.from("MZ")), /ELF64/);
});

test("arm64 addon: floor, page sizes and wrong-arch detection", { skip: !ZEVM_ARM64_ADDON }, () => {
  const addon = inspectAddon(ZEVM_ARM64_ADDON);
  assert.equal(addon.arch, "arm64");
  assert.ok(addon.maxPageSize >= 65536);
  assert.match(incompatibilities(addon, { arch: "x64", glibc: "2.39" })[0], /host is x64/);
  assert.deepEqual(incompatibilities(addon, { arch: "arm64", glibc: "2.39", pageSize: 65536 }), []);
  // Node 22 itself runs from glibc 2.28.
  const reasons = incompatibilities(addon, { arch: "arm64", glibc: "2.28" });
  if (compareVersions(addon.glibcFloor, "2.28") > 0) assert.match(reasons[0], /gettid/);
  else assert.deepEqual(reasons, []);
});
