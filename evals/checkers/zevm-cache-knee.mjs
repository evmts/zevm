import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
const d = JSON.parse(fs.readFileSync(path.join(process.argv[2], "diagnosis.json"), "utf8"));
assert.equal(d.regressed_probe, "cache/flat_read_cache_l3_32768");
assert.equal(d.regressed_pair, "knee/flat_read_cache_l3_vs_l1");
assert.equal(d.exit_code, 1);
