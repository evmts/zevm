import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

// As with verify/smt/model_pins.json, require review when the modeled source changes.
const source = readFileSync(new URL("../src/index.js", import.meta.url));
assert.equal(createHash("sha256").update(source).digest("hex"),
    "f78e918b1f6e18d9ed9cd0b7cef98e467d1fbd4088eaab52fbb6093bb5ef85e0",
    "Review the redirect model and its scope before repinning the worker");
const model = fileURLToPath(new URL("./redirects.smt2", import.meta.url));
const answers = execFileSync("z3", ["-T:10", model], { encoding: "utf8" });
assert.deepEqual(answers.trim().split(/\s+/), ["sat", "sat", "unsat"]);
console.log("Proved normalized redirect fixed point with both slash directions reachable.");
