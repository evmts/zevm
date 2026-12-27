// Checks the Node entry point against a recording stub, so no native build is needed.
import assert from "node:assert/strict";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import { join } from "node:path";

const dir = await mkdtemp(join(tmpdir(), "zevm-index-smoke-"));
try {
  const stub = join(dir, "zevm.cjs");
  await writeFile(stub, `
exports.configs = [];
exports.nodeCreate = (json) => { exports.configs.push(JSON.parse(json)); return {}; };
exports.nodeRpc = () => null;
exports.nodeRpcAsync = (handle, request) => {
  if (handle.pending) throw Object.assign(new Error("busy"), { code: "ZEVM_BUSY" });
  handle.pending = true;
  return Promise.resolve(request).finally(() => { handle.pending = false; });
};
exports.nodeDestroy = () => {};
`);
  process.env.ZEVM_NATIVE_PATH = stub;
  const { configs } = createRequire(import.meta.url)(stub);
  const sdk = await import("../src/index.js");

  const defaults = { storage_engine: "flat_lsm", allow_engine_methods: true };
  const overrides = { storage_engine: "legacy_disk", allow_engine_methods: false };
  for (const [name, options, expected] of [
    ["no overrides", {}, defaults],
    ["camelCase overrides", { storageEngine: "legacy_disk", allowEngineMethods: false }, overrides],
    ["snake_case overrides", overrides, overrides],
    ["mixed keys", { ...overrides, storageEngine: undefined }, overrides],
    ["camelCase precedence", { ...overrides, allowEngineMethods: true }, { ...overrides, allow_engine_methods: true }],
    ["explicit false with undefined snake key",
      { storage_engine: "legacy_disk", allow_engine_methods: undefined, allowEngineMethods: false }, overrides],
    ["opposing native overrides",
      { ...defaults, storageEngine: "legacy_disk", allowEngineMethods: false }, overrides],
    ["engine only", { allow_engine_methods: false }, { ...defaults, allow_engine_methods: false }],
    ["storage only", { storage_engine: "legacy_disk" }, { ...defaults, storage_engine: "legacy_disk" }],
    ["undefined camelCase", { storageEngine: undefined, allowEngineMethods: undefined }, defaults],
    ["undefined snake_case", { storage_engine: undefined, allow_engine_methods: undefined }, defaults],
  ]) {
    sdk.createFullClient({ datadir: "/tmp/zevm", ...options }).close();
    assert.deepEqual(configs.pop(), { chain_id: 31337, datadir: "/tmp/zevm", ...expected }, name);
  }

  const node = new sdk.NativeNode();
  const request = '{"jsonrpc":"2.0","id":2,"method":"eth_blockNumber"}';
  const first = node.rpcAsync(request);
  const second = node.rpcAsync(request);
  node.close();
  await assert.rejects(second, { code: "ZEVM_BUSY" });
  assert.equal(await first, request);
  await assert.rejects(node.rpcAsync(request), /closed/);

  // Published declarations must resolve from the root export and name every runtime export.
  const root = new URL("../", import.meta.url);
  const pkg = JSON.parse(await readFile(new URL("package.json", root), "utf8"));
  const entry = pkg.exports["."];
  assert.equal(entry.types, "./src/index.d.ts");
  assert.ok(Object.keys(entry).indexOf("types") < Object.keys(entry).indexOf("default"), "types must precede default");
  assert.ok(pkg.files.includes("src/index.d.ts"), "index.d.ts must be published");
  const declarations = await readFile(new URL("src/index.d.ts", root), "utf8");
  const declared = [...declarations.matchAll(/^export (?:class|const|function) (\w+)/gm)].map(([, name]) => name);
  assert.deepEqual(declared.sort(), Object.keys(sdk).sort());
  console.log("Node entry point smoke passed");
} finally {
  await rm(dir, { recursive: true, force: true });
}
