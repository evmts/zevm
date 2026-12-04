#!/usr/bin/env node
/**
 * Guards `zevm-light.wasm` against accidental full-node code or byte growth.
 *
 * Compares the built light-only WASM reactor's exact byte size and SHA-256
 * against `tools/wasm_light_baseline.json`. Pass `--update` only when an
 * intentional light-mode change is reviewed.
 */
import { createHash } from "node:crypto";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";

const root = resolve(import.meta.dirname, "..");
const baselinePath = resolve(root, "tools/wasm_light_baseline.json");
const args = new Set(process.argv.slice(2));
const update = args.has("--update");
const allowSmaller = args.has("--allow-smaller");

const baseline = JSON.parse(readFileSync(baselinePath, "utf8"));
const artifactPath = resolve(root, baseline.artifact);

if (!existsSync(artifactPath)) {
  console.error(`wasm-light-guard: missing ${baseline.artifact}; build it first (zig build wasm-light)`);
  process.exit(1);
}

const data = readFileSync(artifactPath);
const sha256 = createHash("sha256").update(data).digest("hex");
const bytes = data.length;

if (update) {
  const next = { artifact: baseline.artifact, bytes, sha256 };
  writeFileSync(baselinePath, `${JSON.stringify(next, null, 2)}\n`);
  console.log(`wasm-light-guard: updated baseline (${bytes} bytes, sha256=${sha256})`);
  process.exit(0);
}

if (bytes === baseline.bytes && sha256 === baseline.sha256) {
  console.log(`wasm-light-guard: ok (${bytes} bytes, sha256=${sha256})`);
  process.exit(0);
}

if (allowSmaller && bytes < baseline.bytes) {
  console.log(
    `wasm-light-guard: ok (shrunk ${baseline.bytes} -> ${bytes} bytes, delta=${bytes - baseline.bytes}, sha256=${sha256})`,
  );
  process.exit(0);
}

console.error(
  `wasm-light-guard: FAIL\n` +
    `  expected: ${baseline.bytes} bytes (${baseline.sha256})\n` +
    `  actual:   ${bytes} bytes (${sha256})\n` +
    `  delta:    ${bytes - baseline.bytes >= 0 ? "+" : ""}${bytes - baseline.bytes} bytes`,
);
process.exit(1);
