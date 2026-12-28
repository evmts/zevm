// f675cdf. An inlined bundle can have no usable base URL. Supplied bytes and
// precompiled modules must work without even resolving the default asset.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { runInNewContext } from "node:vm";

// Minimal real WASM reactor for initialization and shutdown only. All functions
// alias (func (result i32) i32.const 1), giving a non-null handle and pointer.
function reactor() {
  const names = ["_initialize", "zevm_alloc", "zevm_free", "zevm_node_create",
    "zevm_node_destroy", "zevm_light_create", "zevm_light_destroy"];
  const entry = (name, kind) => [name.length, ...Buffer.from(name), kind, 0];
  const exports = [...entry("memory", 2), ...names.flatMap(name => entry(name, 0))];
  const size = 1 + exports.length;
  assert.ok(size >= 128 && size < 256);
  return Uint8Array.from([
    0, 97, 115, 109, 1, 0, 0, 0, // magic, version
    1, 5, 1, 96, 0, 1, 127, // () -> i32
    3, 2, 1, 0, // one function
    5, 3, 1, 0, 1, // one page
    7, size, 1, names.length + 1, ...exports,
    10, 6, 1, 4, 0, 65, 1, 11, // i32.const 1
  ]);
}

const originalURL = globalThis.URL;
const resolved = [];
const fetched = [];
const steps = [];
let invalidBase = false;

function record(needsAsset, asset, resolvable = true) {
  const urls = resolved.splice(0);
  const requests = fetched.splice(0);
  steps.push({ needsAsset, resolvable, resolutions: urls.length, fetches: requests.length });
  assert.deepEqual(urls, needsAsset ? [asset] : []);
  const expected = needsAsset && resolvable ? [new originalURL("../src/" + asset, import.meta.url).href] : [];
  assert.deepEqual(requests, expected);
}

const bytes = reactor();
const module = await WebAssembly.compile(bytes);
// A module from another window has a different WebAssembly.Module constructor.
const foreignModule = runInNewContext("new WebAssembly.Module(bytes)", { bytes });
assert.equal(foreignModule instanceof WebAssembly.Module, false);
const fetch = async url => {
  fetched.push(url.href);
  return new Response(bytes);
};
try {
  globalThis.URL = class extends originalURL {
    constructor(value, base) {
      if (String(value).endsWith(".wasm")) {
        resolved.push(value);
        if (invalidBase) throw new TypeError("unusable bundle base");
      }
      super(value, base);
    }
  };
  const { createWasmBackend, createWasmLightClient } = await import("../src/browser.js");
  const startup = resolved.length;
  assert.deepEqual(resolved, [], "module evaluation must be asset-free");
  const endpoints = { consensusRpcUrl: "https://beacon.invalid", executionRpcUrl: "https://rpc.invalid" };
  // 4691a117. A rejected numeric option must not start a download or
  // allocate a reactor. A valid higher-priority override still starts one.
  for (const [native, override] of [
    [{ cache_mb: 2 ** 32 }, { cacheMb: 16 }],
    [{ history_retention: NaN }, { historyRetention: 0n }],
    [{ fork_block_number: Infinity }, { fork: { url: "https://rpc.invalid", blockNumber: 0n } }],
  ]) {
    await assert.rejects(createWasmBackend({ ...native, fetch }), RangeError);
    record(false, "./zevm.wasm");
    const backend = await createWasmBackend({ ...native, ...override, fetch });
    backend.close();
    record(true, "./zevm.wasm");
  }
  for (const [create, options, asset] of [
    [createWasmBackend, {}, "./zevm.wasm"],
    [createWasmLightClient, endpoints, "./zevm-light.wasm"],
  ]) {
    for (const wasm of [bytes, bytes.buffer, module, foreignModule]) {
      const client = await create({ ...options, wasm, fetch });
      client.close();
      record(false, asset);
    }
    // A bad supplied module must never silently fall back to the network.
    let seed = 0xf675cdf;
    for (let i = 0; i < 128; i++) {
      seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
      const wasm = bytes.slice(0, 1 + seed % bytes.length);
      wasm[0] = 1 + (seed >>> 8) % 255; // break the magic, even at section boundaries
      await assert.rejects(create({ ...options, wasm, fetch }), WebAssembly.CompileError);
    }
    record(false, asset);
    for (const wasm of [null, false, 0, ""]) {
      await assert.rejects(create({ ...options, wasm, fetch }), TypeError);
      record(false, asset);
    }
    for (const input of [{}, { wasm: undefined }]) {
      const client = await create({ ...options, ...input, fetch });
      client.close();
      record(true, asset);
    }
    invalidBase = true;
    await assert.rejects(create({ ...options, fetch }), /unusable bundle base/);
    record(true, asset, false);
    invalidBase = false;
    const offline = async url => {
      fetched.push(url.href);
      return new Response(null, { status: 503 });
    };
    await assert.rejects(create({ ...options, fetch: offline }), /HTTP 503/);
    record(true, asset);
  }
  if (process.argv.includes("--prove")) proveBudget(startup, steps);
} finally {
  globalThis.URL = originalURL;
}
console.log("Lazy asset resolution passed for execution and light reactors");

// Trace abstraction of f675cdf. Each measured initialization is a repeatable
// transition. For arbitrary nonnegative multiplicities (any order), resolutions
// equal calls without WASM and fetches equal the subset with a usable base.
// This assumes history-independent transitions and excludes user fetch internals.
function proveBudget(startup, steps) {
  const counts = steps.map((_, i) => "n" + i);
  const sum = field => "(+ " + steps.map((s, i) => "(* " + Number(field(s)) + " " + counts[i] + ")").join(" ") + ")";
  const proof = `
(set-logic QF_LIA)
${counts.map(n => `(declare-const ${n} Int) (assert (>= ${n} 0))`).join("\n")}
(define-fun resolutions () Int ${sum(s => s.resolutions)})
(define-fun fetches () Int ${sum(s => s.fetches)})
(define-fun omitted () Int ${sum(s => s.needsAsset)})
(define-fun usable () Int ${sum(s => s.needsAsset && s.resolvable)})
(define-fun violation ((boot Int)) Bool
  (or (distinct (+ boot resolutions) omitted) (distinct fetches usable) (> fetches resolutions)))
; Witness a mixed schedule with failures.
(push)
(assert (and (> fetches 0) (> omitted fetches)))
(check-sat)
(pop)
; Original regression: one eager URL resolution on import, no calls.
(push)
(assert (= (+ ${counts.join(" ")}) 0))
(assert (violation 1))
(check-sat)
(pop)
(assert (violation ${startup}))
(check-sat)`;
  const result = execFileSync("z3", ["-in", "-T:10"], { input: proof, encoding: "utf8" });
  assert.deepEqual(result.trim().split(/\s+/), ["sat", "sat", "unsat"]);
  console.log("Z3 proved the asset budget over " + steps.length + " measured transition classes");
}
