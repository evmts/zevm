// ZEVM_APP=<dir with @evmts/zevm installed> node --test open-node.test.mjs
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { openNode } from "../loader/open-node.mjs";
import { workload } from "./workload.mjs";

const from = process.env.ZEVM_APP;
assert.ok(from, "set ZEVM_APP");
const dir = mkdtempSync(join(process.env.ZEVM_TEST_TMP ?? tmpdir(), "open-node-"));
const broken = join(dir, "broken.node");
writeFileSync(broken, "not a library"); // the OS loader refuses it, as Windows does with a missing DLL

// The import result is cached per process, so a failed load needs its own process.
function withBrokenAddon(body) {
  const script = `import { openNode } from ${JSON.stringify(new URL("../loader/open-node.mjs", import.meta.url).href)};
    const from = ${JSON.stringify(from)}; ${body}`;
  return JSON.parse(execFileSync(process.execPath, ["--input-type=module", "-e", script],
    { env: { ...process.env, ZEVM_NATIVE_PATH: broken }, encoding: "utf8" }));
}

test("native and wasm give identical answers to the whole workload", async () => {
  const nodes = [await openNode({}, { from }), await openNode({}, { from, engine: "wasm" })];
  assert.deepEqual(nodes.map((n) => n.engine), ["native", "wasm"]);
  for (const line of workload()) {
    const [a, b] = await Promise.all(nodes.map((n) => n.rpc(line)));
    assert.equal(a, b, line);
  }
  await Promise.all(nodes.map((n) => n.close()));
});

test("an addon the OS refuses falls back, says why, and still executes", () => {
  const got = withBrokenAddon(`
    let told; const n = await openNode({}, { from, onFallback: (e) => { told = e.code } });
    const r = JSON.parse(await n.rpc('{"jsonrpc":"2.0","id":1,"method":"eth_call","params":[{"data":"0x602a60005260206000f3"},"latest"]}'));
    console.log(JSON.stringify([n.engine, told, n.fallbackReason.code, r.result]))`);
  assert.deepEqual(got, ["wasm", "ERR_DLOPEN_FAILED", "ERR_DLOPEN_FAILED", "0x" + "2a".padStart(64, "0")]);
});

test("persistence is never silently dropped", () => {
  for (const options of [`{ datadir: "x" }`, `{ allow_engine_methods: true }`]) {
    const got = withBrokenAddon(`try { await openNode(${options}, { from }); console.log("0") } catch (e) { console.log(JSON.stringify([e.message, e.cause.code])) }`);
    assert.match(got[0], /native addon, which is not available/);
    assert.equal(got[1], "ERR_DLOPEN_FAILED");
  }
});

test("engine: native refuses to fall back", () => {
  assert.equal(withBrokenAddon(`await openNode({}, { from, engine: "native" }).catch((e) => console.log(JSON.stringify(e.code)))`), "ERR_DLOPEN_FAILED");
});

test("bad options are reported, not hidden behind a fallback", async () => {
  await assert.rejects(openNode({ chainId: -1 }, { from }), /chainId/);
  await assert.rejects(openNode({}, { from, engine: "gpu" }), TypeError);
});

test("concurrent requests keep order and close waits for them", async () => {
  for (const engine of ["native", "wasm"]) {
    const n = await openNode({}, { from, engine });
    const ids = Array.from({ length: 50 }, (_, id) => n.rpc(JSON.stringify({ jsonrpc: "2.0", id, method: "eth_chainId", params: [] })));
    const closing = n.close();
    assert.deepEqual((await Promise.all(ids)).map((r) => JSON.parse(r).id), [...Array(50).keys()]);
    await closing;
    await assert.rejects(n.rpc("{}"), /closed/);
  }
});
