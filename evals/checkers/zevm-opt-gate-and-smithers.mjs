import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
const d = JSON.parse(fs.readFileSync(path.join(process.argv[2], "diagnosis.json"), "utf8"));
assert.equal(d.microarch_bench_target, "//bench/microarch:test");
assert.equal(d.observability_target, "//:observability-lint");
assert.equal(d.opt_gate_ran_flat, true);
