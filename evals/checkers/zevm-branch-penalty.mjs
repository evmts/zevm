import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
const d = JSON.parse(fs.readFileSync(path.join(process.argv[2], "diagnosis.json"), "utf8"));
assert.equal(d.regressed_probe, "branch/lsm_bloom_chaotic");
assert.equal(d.regressed_pair, "penalty/lsm_bloom_branch_mispredict");
assert.equal(d.exit_code, 1);
