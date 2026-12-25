// ZEVM_ADDON=<published win32-x64 zevm.node> node --test test.mjs
//
// Set ZEVM_HOST to a Windows x64 node.exe to also run the addon. Off Windows,
// set ZEVM_RUNNER to a Wine loader too. Without a host those tests are skipped.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { copyFileSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { graft, inspect } from "./graft.mjs";
import { Pe } from "./pe.mjs";

const here = dirname(fileURLToPath(import.meta.url));
const original = readFileSync(process.env.ZEVM_ADDON);
const grafted = graft(original);
const dir = mkdtempSync(join(tmpdir(), "zevm-test-"));
const { ZEVM_HOST: host, ZEVM_RUNNER: runner } = process.env;
/** File offset of the import name the loader and the shim read. */
const importName = (name) => {
  const pe = new Pe(original);
  return pe.offset(Number(pe.imports().flatMap((m) => m.entries).find((e) => e.name === name).value) + 2);
};
const edit = (bytes, change) => { const copy = Buffer.from(bytes); change(copy); return copy; };

test("the published addon needs node.exe and VCRUNTIME140, the grafted one neither", () => {
  assert.match(inspect(original).join("\n"), /named node\.exe[\s\S]*VCRUNTIME140\.dll/);
  assert.deepEqual(inspect(grafted), []);
  assert.match(inspect(graft(original, { crtOnly: true })).join("\n"), /^loads only when the running program is named node\.exe$/);
});

test("the addon's own bytes change only in the headers and one export address", () => {
  const before = new Pe(original), after = new Pe(grafted);
  const header = Math.min(...before.sections.map((s) => s.raw));
  const { at } = before.exports().napi_register_module_v1;
  assert.ok(original.subarray(header, at).equals(grafted.subarray(header, at)));
  assert.ok(original.subarray(at + 4).equals(grafted.subarray(at + 4, original.length)));
  for (const name of Object.keys(before.exports()).filter((n) => n !== "napi_register_module_v1"))
    assert.equal(after.exports()[name].rva, before.exports()[name].rva);
});

test("no appended section is both writable and executable", () => {
  for (const s of new Pe(grafted).sections) assert.ok(!((s.flags & 0x20000000) && (s.flags >>> 31)), s.name);
});

test("unwind records stay sorted and cover the added code", () => {
  const pe = new Pe(grafted), { rva, size } = pe.directory(3);
  const starts = Array.from({ length: size / 12 }, (_, i) => pe.u32(rva + i * 12));
  assert.ok(starts.every((start, i) => i === 0 || starts[i - 1] < start));
  const entry = pe.exports().napi_register_module_v1.rva;
  assert.ok(starts.at(-1) <= entry && entry < pe.u32(rva + size - 8));
});

test("the same input gives the same output", () => assert.ok(graft(original).equals(grafted)));

test("unsupported input is refused", () => {
  const pe = new Pe(original);
  assert.throws(() => graft(grafted), /already grafted/);
  assert.throws(() => graft(Buffer.from("not a DLL, but long enough to look at the header")), /not a PE file/);
  assert.throws(() => graft(original.subarray(0, 0xc00000)));
  assert.throws(() => graft(edit(original, (b) => b.writeUInt16LE(0xaa64, pe.pe + 4))), /not an x64/);
  assert.throws(() => graft(edit(original, (b) => b.writeUInt32LE(1, pe.directory(4).at))), /signed/);
  assert.throws(() => graft(edit(original, (b) => b.writeUInt16LE(0x4160, pe.optional + 70))), /Control Flow Guard/);
  assert.throws(() => graft(edit(original, (b) => b.write("uv_x", importName("napi_typeof")))), /more than Node-API: uv_x/);
});

function run(bytes, { name = "app.exe", script = "workload.cjs", extra = [] } = {}) {
  const path = (file) => (runner ? `Z:${file.replaceAll("/", "\\")}` : file);
  const base = mkdtempSync(join(dir, "run-"));
  const exe = join(base, name), addon = join(base, "zevm.node"), output = join(base, "out.json");
  copyFileSync(host, exe);
  writeFileSync(addon, bytes);
  const args = [path(join(here, script)), path(addon), ...extra, path(output)];
  const child = spawnSync(runner ?? exe, runner ? [exe, ...args] : args, { stdio: "ignore", timeout: 120_000, cwd: base });
  let result = {};
  try { result = JSON.parse(readFileSync(output, "utf8")); } catch { /* reported through status */ }
  return { status: child.status, ...result };
}
const skip = !host && "ZEVM_HOST is not set";

test("published addon fails when node.exe has another name", { skip }, () => {
  const result = run(original, { extra: ["-"] });
  assert.notEqual(result.status, 0);
  assert.equal(result.stage, "load");
});

test("grafted addon runs whatever the program is called", { skip }, () => {
  const results = ["node.exe", "app.exe"].map((name) => run(grafted, { name, extra: ["-"] }));
  for (const result of results) assert.equal(result.stage, "done", result.error);
  assert.equal(results[0].digest, results[1].digest);
  assert.equal(results[1].async, true);
});

test("16 threads can register the grafted addon at once", { skip }, () => {
  const result = run(grafted, { script: "workers.cjs" });
  assert.deepEqual([result.right, result.errors], [16, []]);
});

test("a host without a needed Node-API function gets an exception, not a crash", { skip }, () => {
  const broken = edit(grafted, (b) => b.write("napi_typeoX", importName("napi_typeof")));
  const result = run(broken, { extra: ["-"] });
  assert.equal(result.status, 1);
  assert.match(result.error, /does not export every Node-API function/);
});
