import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
const d = JSON.parse(fs.readFileSync(path.join(process.argv[2], "diagnosis.json"), "utf8"));
assert.equal(d.arch, "aarch64");
assert.equal(d.regressed_symbol, "decodeAccount");
assert.equal(d.cand_spills, 4);
assert.equal(d.gate_exit_code, 1);
