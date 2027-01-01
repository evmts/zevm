// ZEVM_ADDON=<win32-arm64 zevm.node> ZEVM_BRIDGE=<bridge.dll> [ZEVM_X64_ADDON=...] node --test bind.test.mjs
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { bind, imports, parse } from "../bridge/bind.mjs";

const addon = readFileSync(process.env.ZEVM_ADDON), bridge = readFileSync(process.env.ZEVM_BRIDGE);
const dlls = (bytes) => imports(parse(bytes)).map((d) => d.dll.toLowerCase());

test("removes exactly the two dependencies and is reproducible", () => {
  const before = Buffer.from(addon), out = bind(addon, bridge);
  assert.deepEqual(dlls(out), dlls(addon).filter((d) => !["node.exe", "vcruntime140.dll"].includes(d)));
  assert.ok(out.equals(bind(addon, bridge)));
  assert.ok(before.equals(addon), "input buffer is not modified");
});

test("refuses inputs it cannot bind safely", () => {
  assert.throws(() => bind(bind(addon, bridge), bridge), /nothing to bind/);
  assert.throws(() => bind(Buffer.from("MZ".padEnd(128, "\0")), bridge), /not a PE image/);
  assert.throws(() => bind(addon, addon), /bridge must have no imports/);
  const signed = Buffer.from(addon), { opt } = parse(signed);
  signed.writeUInt32LE(8, opt + 112 + 4 * 8 + 4);
  assert.throws(() => bind(signed, bridge), /bind before signing/);
  const foreign = Buffer.from(addon.toString("latin1").replaceAll("napi_typeof\0", "napi_typeoF\0"), "latin1");
  assert.throws(() => bind(foreign, bridge), /does not provide: napi_typeoF/);
});

test("refuses other architectures", { skip: !process.env.ZEVM_X64_ADDON }, () => {
  assert.throws(() => bind(readFileSync(process.env.ZEVM_X64_ADDON), bridge), /not an ARM64 image/);
});
