import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { once } from "node:events";
import { mkdtempSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { Core, assertImageable, decodeImage, encodeImage, findCore, loadImage, saveImage } from "./chain-image.mjs";
import { address, build, observe, word } from "./workload.mjs";

const core = Core.load();
const size = { contracts: 2, blocks: 12, accounts: 20 };
const caller = (chain) => (method, params) => chain.call(method, params);
const scratch = () => mkdtempSync(join(tmpdir(), "zevm-image-"));
function prepared() {
  const chain = core.boot();
  const fixture = build(caller(chain), size);
  return { chain, fixture, before: observe(caller(chain), fixture, size) };
}

test("a resumed chain has the same state, blocks, receipts and logs", () => {
  const { chain, fixture, before } = prepared();
  assert.equal(before.height, 14);
  assert.equal(before.logs, 12);
  assert.equal(before.totals[0], word(1 + 3 + 5 + 7 + 9 + 11));
  const copy = core.resume(decodeImage(encodeImage(chain.image())));
  assert.deepEqual(observe(caller(copy), fixture, size), before);
});

test("a changed byte in an image changes what the resumed chain reports", () => {
  const chain = core.boot();
  const balance = Buffer.from("1122334455667788", "hex");
  chain.call("anvil_setBalance", [address(1), "0x" + balance.toString("hex")]);
  const image = chain.image();
  const needle = Buffer.from(balance).reverse();
  let hits = 0;
  for (let at = image.data.indexOf(needle); at >= 0; at = image.data.indexOf(needle, at + 8), hits++) image.data[at] = 0x89;
  assert.ok(hits > 0);
  assert.equal(core.resume(image).call("eth_getBalance", [address(1), "latest"]), "0x1122334455667789");
  assert.equal(chain.call("eth_getBalance", [address(1), "latest"]), "0x1122334455667788");
});

test("copies are independent of each other and of the original", () => {
  const { chain, fixture, before } = prepared();
  const image = chain.image();
  const copies = Array.from({ length: 4 }, () => core.resume(image));
  copies.forEach((copy, i) => {
    copy.call("eth_sendTransaction", [{ from: fixture.from, to: fixture.deployed[0], data: word(100 * (i + 1)), gas: "0x100000" }]);
  });
  copies.forEach((copy, i) => {
    assert.equal(copy.call("eth_getStorageAt", [fixture.deployed[0], "0x0", "latest"]), word(36 + 100 * (i + 1)));
    assert.equal(Number(copy.call("eth_blockNumber")), 15);
  });
  assert.deepEqual(observe(caller(chain), fixture, size), before);
  assert.deepEqual(observe(caller(core.resume(image)), fixture, size), before);
});

test("pending transactions and snapshots survive", () => {
  const { chain, fixture } = prepared();
  const snapshot = chain.call("evm_snapshot");
  chain.call("anvil_setBalance", [address(0), "0x999"]);
  chain.call("evm_setAutomine", [false]);
  const hash = chain.call("eth_sendTransaction", [{ from: fixture.from, to: fixture.deployed[1], data: word(5), gas: "0x100000" }]);
  const copy = core.resume(chain.image());
  assert.equal(copy.call("eth_getTransactionByHash", [hash]).blockNumber, null);
  copy.call("evm_mine");
  assert.equal(copy.call("eth_getTransactionReceipt", [hash]).status, "0x1");
  assert.equal(copy.call("evm_revert", [snapshot]), true);
  assert.equal(copy.call("eth_getBalance", [address(0), "latest"]), "0x1");
});

test("a chain that outgrew the initial memory resumes, repeatedly", () => {
  let chain = core.boot();
  const code = "0x" + "5b".repeat(24000);
  for (let round = 0; round < 3; round++) {
    for (let i = 0; i < 400; i++) chain.call("anvil_setCode", [address(round * 400 + i), code]);
    chain = core.resume(decodeImage(encodeImage(chain.image())));
  }
  assert.ok(chain.image().size > core.pristine.length);
  for (const i of [0, 399, 800, 1199]) assert.equal(chain.call("eth_getCode", [address(i), "latest"]), code);
});

test("another process resumes a saved file", () => {
  const { chain, fixture, before } = prepared();
  const dir = scratch();
  const file = join(dir, "chain.zimg");
  saveImage(file, chain.image());
  assert.deepEqual(readdirSync(dir), ["chain.zimg"]);
  const script = `
    import { Core, loadImage } from ${JSON.stringify(new URL("./chain-image.mjs", import.meta.url).href)};
    import { observe } from ${JSON.stringify(new URL("./workload.mjs", import.meta.url).href)};
    const chain = Core.load().resume(loadImage(process.argv[1]));
    const [fixture, size] = JSON.parse(process.argv[2]);
    console.log(JSON.stringify(observe((m, p) => chain.call(m, p), fixture, size)));`;
  const output = execFileSync(process.execPath, ["--input-type=module", "-e", script, file, JSON.stringify([fixture, size])]);
  assert.deepEqual(JSON.parse(output), before);
});

test("damaged, truncated, foreign and mismatched images are refused", () => {
  const { chain } = prepared();
  const image = chain.image();
  const bytes = encodeImage(image);
  const damaged = Buffer.from(bytes);
  damaged[bytes.length >> 1] ^= 1;
  assert.throws(() => decodeImage(damaged), /damaged/);
  assert.throws(() => decodeImage(bytes.subarray(0, -1)), /damaged/);
  assert.throws(() => decodeImage(Buffer.from("not an image at all, but long enough to have a header")), /not a ZEVM/);
  const outside = encodeImage({ ...image, pages: image.pages.map((page) => page + 1e6) });
  assert.throws(() => decodeImage(outside), /malformed/);
  assert.throws(() => core.resume({ ...image, coreId: "00".repeat(32) }), /needs core/);
});

test("a core whose state is not all in linear memory is refused", () => {
  assert.doesNotThrow(() => assertImageable(readFileSync(findCore())));
  const header = [0, 0x61, 0x73, 0x6d, 1, 0, 0, 0];
  const two = Buffer.from([...header, 6, 11, 2, 0x7f, 1, 0x41, 0, 0x0b, 0x7f, 1, 0x41, 0, 0x0b]);
  assert.throws(() => assertImageable(two), /2 mutable globals/);
});

test("RPC errors, notifications and unreachable forks do not stop the chain", () => {
  const chain = core.boot();
  assert.throws(() => chain.call("missing_method"), { code: -32601 });
  assert.equal(JSON.parse(chain.rpc("{")).error.code, -32700);
  assert.equal(chain.rpc(JSON.stringify({ jsonrpc: "2.0", method: "eth_chainId", params: [] })), null);
  chain.call("anvil_reset", [{ forking: { jsonRpcUrl: "http://127.0.0.1:1", blockNumber: 1 } }]);
  assert.throws(() => chain.call("eth_getBalance", [address(7), "latest"]));
  assert.equal(chain.call("eth_chainId"), "0x7a69");
  chain.close();
  assert.throws(() => chain.call("eth_chainId"), /closed/);
  assert.throws(() => chain.image(), /closed/);
});

// Optional differential check against a native addon that runs on this host.
test("matches the native addon", { skip: !process.env.ZEVM_NATIVE_PATH }, () => {
  const native = createRequire(import.meta.url)(process.env.ZEVM_NATIVE_PATH);
  const handle = native.nodeCreate('{"chain_id":31337}');
  const nativeCall = (method, params = []) => {
    const reply = JSON.parse(native.nodeRpc(handle, JSON.stringify({ jsonrpc: "2.0", id: 1, method, params })));
    if (reply.error) throw new Error(reply.error.message);
    return reply.result;
  };
  const chain = core.boot();
  // Pin block times so that hashes can be compared.
  for (const call of [nativeCall, caller(chain)]) call("anvil_setBlockTimestampInterval", [1]);
  const time = "0x" + (Math.floor(Date.now() / 1000) + 1000).toString(16);
  for (const call of [nativeCall, caller(chain)]) call("evm_setNextBlockTimestamp", [time]);
  const a = build(nativeCall, size);
  const b = build(caller(chain), size);
  assert.deepEqual(b, a);
  assert.deepEqual(observe(caller(core.resume(chain.image())), b, size), observe(nativeCall, a, size));
  native.nodeDestroy(handle);
});

test("the server keeps its chain across restarts and refuses web-page posts", async () => {
  const file = join(scratch(), "chain.zimg");
  const start = async () => {
    const child = spawn(process.execPath, [fileURLToPath(new URL("./serve.mjs", import.meta.url)), "--port", "0", "--image", file]);
    const [line] = await once(child.stdout, "data");
    const url = String(line).match(/http:\S+/)[0];
    const post = (method, params = [], type = "application/json") =>
      fetch(url, { method: "POST", headers: { "content-type": type }, body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }) });
    return { child, post, call: async (...args) => (await (await post(...args)).json()).result };
  };
  const first = await start();
  let second;
  try {
    assert.equal((await first.post("eth_chainId", [], "text/plain")).status, 415);
    await first.call("anvil_setBalance", [address(1), "0x2a"]);
    await first.call("evm_mine");
    first.child.kill("SIGTERM");
    assert.deepEqual(await once(first.child, "exit"), [0, null]);
    second = await start();
    assert.equal(await second.call("eth_getBalance", [address(1), "latest"]), "0x2a");
    assert.equal(await second.call("eth_blockNumber"), "0x1");
    assert.ok((await second.call("experiment_saveImage")).bytes > 0);
  } finally {
    first.child.kill("SIGKILL");
    second?.child.kill("SIGKILL");
  }
  const cut = readFileSync(file).subarray(0, -10);
  writeFileSync(file, cut);
  assert.throws(() => loadImage(file), /damaged/);
});
