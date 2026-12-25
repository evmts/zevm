import assert from "node:assert/strict";
import { test } from "node:test";
import { readFileSync } from "node:fs";
import { locateNative, locateWasm, openNative } from "./locate.mjs";
import { runCases } from "./pool.mjs";
import { client, holder, prepare, runCase } from "./scenario.mjs";
import { assertCapturable, createUniverse, decodeImage, encodeImage, loadEngine, openUniverse } from "./universe.mjs";

const engine = loadEngine(locateWasm());
const parent = createUniverse(engine);
const send = (universe) => (request) => universe.rpc(request);
const chain = prepare(send(parent), 40);
const image = parent.capture();
const file = encodeImage(image);

test("a file image reproduces the uncaptured chain, history included", () => {
  const reopened = openUniverse(engine, decodeImage(file));
  assert.equal(runCase(send(reopened), chain, 3), runCase(send(openUniverse(engine, image)), chain, 3));
  assert.equal(runCase(send(parent), chain, 3), runCase(send(openUniverse(engine, image)), chain, 3));
});

test("branches are isolated from each other and from the image", () => {
  const [a, b] = [openUniverse(engine, image), openUniverse(engine, image)];
  const before = Buffer.from(image.data).toString("base64");
  client(send(a)).call("anvil_setBalance", [holder(0), "0x99"]);
  assert.equal(client(send(b)).call("eth_getBalance", [holder(0), "latest"]), "0x0");
  assert.equal(Buffer.from(image.data).toString("base64"), before);
});

test("a branch can be captured again, with its own snapshots and pending pool", () => {
  const first = openUniverse(engine, image);
  const a = client(send(first));
  const id = a.call("evm_snapshot");
  a.call("evm_setAutomine", [false]);
  const pending = a.call("eth_sendTransaction", [{ from: chain.from, to: holder(1), value: "0x5" }]);
  const b = client(send(openUniverse(engine, decodeImage(encodeImage(first.capture())))));
  assert.equal(b.call("eth_getTransactionByHash", [pending]).blockHash, null);
  b.call("evm_mine");
  assert.equal(b.call("eth_getBalance", [holder(1), "latest"]), "0x5");
  assert.equal(b.call("evm_revert", [id]), true);
  assert.equal(b.call("eth_getBalance", [holder(1), "latest"]), "0x0");
});

test("a chain that grew its memory survives a round trip", () => {
  const big = createUniverse(engine);
  const { call } = client(send(big));
  const code = `0x${"5b".repeat(24000)}`;
  for (let i = 0; i < 1500; i += 1) call("anvil_setCode", [holder(i), code]);
  const captured = big.capture();
  assert.ok(captured.size > 40e6, `memory is only ${captured.size}`);
  const copy = client(send(openUniverse(engine, decodeImage(encodeImage(captured)))));
  for (const i of [0, 750, 1499]) assert.equal(copy.call("eth_getCode", [holder(i), "latest"]), code);
  copy.call("anvil_setCode", [holder(5000), code]);
  assert.equal(copy.call("eth_getCode", [holder(5000), "latest"]), code);
});

test("threads agree with one thread", async () => {
  const digests = await runCases({ mode: "image", engine, image, chain, cases: 12, threads: 3 });
  assert.deepEqual(digests, digests.map((_, i) => runCase(send(openUniverse(engine, image)), chain, i)));
});

test("the native addon produces the same digests", { skip: !locateNative() && "no addon for this host" }, () => {
  const node = openNative(locateNative());
  const own = prepare(node.rpc, 40);
  assert.deepEqual(own, chain);
  assert.equal(runCase(node.rpc, own, 9), runCase(send(openUniverse(engine, image)), chain, 9));
});

test("negative control: contaminated state is detected", () => {
  const dirty = openUniverse(engine, image);
  runCase(send(dirty), chain, 2);
  assert.throws(() => runCase(send(dirty), chain, 2), /contaminated/);
});

test("negative control: account-only state fails the history check", () => {
  const partial = createUniverse(engine);
  client(send(partial)).call("anvil_loadState", [client(send(parent)).call("anvil_dumpState")]);
  assert.throws(() => runCase(send(partial), { ...chain, transfers: 40 }, 11), /history is missing/);
});

test("damaged, truncated and foreign images are refused", () => {
  assert.throws(() => decodeImage(file.subarray(0, 6)), /not a ZEVM image/);
  assert.throws(() => decodeImage(file.subarray(0, 40)), /truncated/);
  assert.throws(() => decodeImage(file.subarray(0, file.length - 500)), /damaged/);
  for (const at of [Math.floor(file.length / 2), file.length - 6]) {
    const flipped = Buffer.from(file);
    flipped[at] ^= 0x10;
    assert.throws(() => decodeImage(flipped), /damaged/);
  }
  assert.throws(() => openUniverse({ ...engine, digest: "0".repeat(64) }, image), /captured by engine/);
});

test("modules with state outside linear memory are refused", () => {
  assertCapturable(readFileSync(locateWasm()));
  const header = [0, 0x61, 0x73, 0x6d, 1, 0, 0, 0];
  const twoGlobals = [6, 11, 2, 0x7f, 1, 0x41, 0, 0x0b, 0x7f, 1, 0x41, 0, 0x0b];
  assert.throws(() => assertCapturable(Uint8Array.from([...header, ...twoGlobals])), /2 globals/);
  assert.throws(() => assertCapturable(Uint8Array.from([...header, 8, 1, 0])), /start function/);
});

test("a request that needs upstream data fails loudly and blocks capture", () => {
  const forked = openUniverse(engine, image);
  client(send(forked)).raw("anvil_reset", [{ forking: { jsonRpcUrl: "http://127.0.0.1:1", blockNumber: 1 } }]);
  assert.throws(() => client(send(forked)).raw("eth_getBalance", [holder(0), "latest"]), /upstream/);
  assert.throws(() => forked.capture(), /unusable/);
});

test("closed universes refuse work", () => {
  const closed = openUniverse(engine, image);
  closed.close();
  closed.close();
  assert.throws(() => closed.rpc("{}"), /closed/);
  assert.throws(() => closed.capture(), /closed/);
});
