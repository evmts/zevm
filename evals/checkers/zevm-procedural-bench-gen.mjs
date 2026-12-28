import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { FAMILIES, generateSuite } from "../../tools/bench_gen.mjs";

const workdir = process.argv[2];
const d = JSON.parse(fs.readFileSync(path.join(workdir, "diagnosis.json"), "utf8"));
const gen = generateSuite(2026, 6, FAMILIES, 24);
const expected = JSON.stringify(gen, null, 2) + "\n";
assert.ok(fs.readFileSync(path.join(workdir, "generated.json"), "utf8") === expected,
  "generated.json differs from the seed 2026 workload suite");
assert.equal(d.deterministic, true);
assert.equal(d.count, 6);
assert.equal(gen.schema_version, "zevm-procedural-bench.v1");
assert.equal(gen.workloads.length, 6);
assert.match(gen.workloads[0].sha256, /^[a-f0-9]{16}$/);
assert.equal(d.first_sha256, gen.workloads[0].sha256);
