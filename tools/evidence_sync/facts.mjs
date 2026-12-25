// Counts the verification evidence in a checkout. Every number is read from the
// artifact that owns it, so a published figure can be checked without a solver,
// Lean, Zig, or the network.
import { existsSync, readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";

const THEOREM = /^\s*(?:@\[.*\] )?(?:private |protected )?(?:theorem|lemma) /gm;
const count = (text, pattern) => (text.match(pattern) ?? []).length;

export function walk(dir, keep, out = []) {
  if (!existsSync(dir)) return out;
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const path = join(dir, entry.name);
    if (entry.isDirectory()) walk(path, keep, out);
    else if (entry.isFile() && keep(path)) out.push(path);
  }
  return out.sort();
}

const sum = (files, pattern) => files.reduce((n, file) => n + count(readFileSync(file, "utf8"), pattern), 0);

function leanTheorems(dir) {
  const files = walk(dir, (path) => path.endsWith(".lean"));
  return files.length === 0 ? undefined : sum(files, THEOREM);
}

/** Mirrors discover_targets() in tools/fuzz_ubuntu.sh. */
function listedFuzzTargets(root) {
  const read = (rel) => (existsSync(join(root, rel)) ? readFileSync(join(root, rel), "utf8") : "");
  const dir = join(root, "src/fuzz");
  const direct = existsSync(dir) ? readdirSync(dir).filter((name) => name.endsWith(".zig")) : [];
  return (
    direct.reduce((n, name) => n + count(read(`src/fuzz/${name}`), /^test "fuzz: /gm), 0) +
    count(read("tools/c_abi_fuzz_test.zig"), /^test "fuzz: /gm) +
    count(read("src/safety_rpc_fuzz_test.zig"), /^test "fuzz /gm) +
    count(read("src/console_log_fuzz_test.zig"), /^test "console fuzz: .*\(std\.testing\.fuzz\)"/gm)
  );
}

/** A fact is `undefined` when its source is absent. Claims about it are then left alone. */
export function collectFacts(root) {
  const facts = {};
  const notes = [];
  facts.leanSpec = leanTheorems(join(root, "spec/lean/ZevmSpec"));
  facts.zean = leanTheorems(join(root, "verify/lean/ZevmZean"));
  if (facts.leanSpec !== undefined && facts.zean !== undefined) facts.leanTotal = facts.leanSpec + facts.zean;

  const proofs = join(root, "verify/smt/proofs");
  if (existsSync(proofs)) {
    const smt = walk(proofs, (path) => path.endsWith(".smt2"));
    facts.smtVacuity = smt.filter((path) => path.endsWith(".vacuity.smt2")).length;
    facts.smtTheorems = smt.length - facts.smtVacuity;
    facts.smtQueries = smt.length;
  }
  const pins = join(root, "verify/smt/model_pins.json");
  if (existsSync(pins)) facts.smtPins = Object.keys(JSON.parse(readFileSync(pins, "utf8"))).length;

  const zig = (dir) => walk(join(root, dir), (path) => path.endsWith(".zig"));
  if (existsSync(join(root, "src/fuzz"))) {
    const [src, tools] = [zig("src"), zig("tools")];
    const std = /std\.testing\.fuzz\(/g;
    const local = /\bt\.fuzz\(/g;
    facts.fuzzStd = sum(src, std) + sum(tools, std);
    facts.fuzzLocal = sum(src, local) + sum(tools, local);
    facts.fuzzSrc = sum(src, std) + sum(src, local);
    facts.fuzzTools = sum(tools, std) + sum(tools, local);
    facts.fuzzTargets = facts.fuzzSrc + facts.fuzzTools;
    facts.fuzzListed = listedFuzzTargets(root);
    // Test names do not depend on the fuzz API. When the call-site count is far
    // from the name count, the call syntax changed (the Zig 0.17 branch did
    // this) and the call-site numbers mean nothing.
    if (Math.abs(facts.fuzzListed - facts.fuzzTargets) > facts.fuzzListed / 10) {
      notes.push(`found ${facts.fuzzTargets} fuzz call sites but ${facts.fuzzListed} fuzz tests; call-site claims were not checked`);
      for (const fact of ["fuzzStd", "fuzzLocal", "fuzzSrc", "fuzzTools", "fuzzTargets"]) delete facts[fact];
    }
  }

  const ledger = join(root, "MEMORY.md");
  if (existsSync(ledger)) {
    const text = readFileSync(ledger, "utf8");
    const cell = (label) => {
      const at = text.indexOf(label);
      const match = at === -1 ? null : /\|\s*(\d+)\s*\|/.exec(text.slice(at + label.length, at + label.length + 40));
      return match ? Number(match[1]) : undefined;
    };
    facts.auditedScopes = cell("| Audited `(file, scope)` entries");
    facts.ffiSymbols = cell("| FFI boundary symbols (C ABI, WASM ABI, Node-API)");
  }
  return { facts: Object.fromEntries(Object.entries(facts).filter(([, value]) => value !== undefined)), notes };
}
