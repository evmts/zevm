// Run with the binary built from tools/test_graph_check.zig, Zig 0.15.2 and Z3.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import test from "node:test";

const binary = resolve(process.argv[2] ?? "graph-check");
const roots = ["root", "c_bindings", "fuzz_tests", "native_precompiles", "kzg_verification"];

function tree(t) {
  const dir = mkdtempSync(join(tmpdir(), "zevm-graph-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  return dir;
}

function missing(cwd) {
  const run = spawnSync(binary, [], { cwd, encoding: "utf8", timeout: 10_000 });
  if (run.error) throw run.error;
  const paths = [...run.stderr.matchAll(/^orphan test file .*?: (src\/.*\.zig)$/gm)].map(m => m[1]);
  assert.equal(run.status, paths.length ? 1 : 0, run.stderr);
  if (paths.length) assert.match(run.stderr, /error: OrphanTestFile/);
  else assert.match(run.stderr, /test graph: all/);
  return paths.sort();
}

test("#42 default qualification keeps the core runners and explicit fuzz runner", () => {
  const build = readFileSync("build.zig", "utf8").replace(/\/\/.*/g, "");
  const edges = new Set([...build.matchAll(/^\s*(\w+)\.dependOn\(&?(\w+)(?:\.step)?\);/gm)]
    .map(([, step, dependency]) => step + "/" + dependency));
  for (const name of ["test_graph_check", "mod_tests", "precompiles_tests", "kzg_tests",
    "c_bindings_tests", "c_abi_fuzz_tests", "external_verify_tests", "rlp_tests_unit",
    "abi_tests_tests", "trie_tests_unit", "blockchain_tests_unit"]) {
    assert.ok(edges.has("test_step/run_" + name), "missing default dependency " + name);
  }
  assert.ok(edges.has("verify_fast_step/test_step"));
  assert.ok(edges.has("test_step/startup_smoke_step"));
  // The standalone fuzz suite is intentionally selected with zig build fuzz.
  assert.ok(edges.has("fuzz_step/run_fuzz_tests"));
});

test("#42 disconnecting the real node and RPC test imports fails qualification", (t) => {
  const cwd = tree(t);
  cpSync("src", join(cwd, "src"), { recursive: true });
  assert.deepEqual(missing(cwd), []);
  const removed = [];
  for (const [dir, suites] of [
    ["src", ["genesis", "log_index", "main", "node", "receipt_index"]],
    ["src/rpc", ["listener_smoke", "server", "block_queries", "handlers/tx_submission", "handlers/block_spec"]],
  ]) {
    const path = join(cwd, dir, "root.zig");
    let source = readFileSync(path, "utf8");
    for (const suite of suites) {
      const file = suite + "_test.zig";
      const line = '_ = @import("' + file + '");';
      assert.ok(source.includes(line), "missing wired import " + file);
      source = source.replace(line, "// " + line);
      removed.push(dir + "/" + file);
    }
    writeFileSync(path, source);
  }
  assert.deepEqual(missing(cwd), removed.sort());
});

test("the checker sees the same escaped import as zig test", (t) => {
  const cwd = tree(t);
  mkdirSync(join(cwd, "src"));
  for (const root of roots) writeFileSync(join(cwd, "src", root + ".zig"), "");
  writeFileSync(join(cwd, "src/root.zig"), 'test { _ = @import("history_test\\x2ezig"); }\n');
  writeFileSync(join(cwd, "src/history_test.zig"), 'test "reachable" {}\n');
  const run = spawnSync("zig", ["test", "src/root.zig", "-OReleaseSmall"], { cwd, encoding: "utf8" });
  assert.equal(run.status, 0, run.stderr);
  assert.match(run.stderr, /history_test\.test\.reachable.*OK/);
  assert.deepEqual(missing(cwd), []);
});

test("all five-root edge masks agree with reachability through a shared cycle", (t) => {
  const cwd = tree(t);
  const put = (file, source) => writeFileSync(join(cwd, "src", file + ".zig"), source);
  mkdirSync(join(cwd, "src/nested"), { recursive: true });
  put("noise", 'const text = "test"; // test {}\n');
  put("loop", 'test { _ = @import("shared_test.zig"); }\n');
  put("shared_test", 'test { _ = @import("loop.zig"); }\n');
  const paths = ["genesis_test", "envelope", "router", "listener_test", "runtime"];
  for (const name of paths) put("nested/" + name, 'test { _ = @import("../shared_test.zig"); }\n');
  const universe = [...paths.map(name => "nested/" + name), "shared_test", "loop"]
    .map(name => "src/" + name + ".zig");
  const observed = [];
  for (let mask = 0; mask < 32; mask++) {
    for (const [i, root] of roots.entries()) {
      const prefix = ["nested/", "./nested/", "nested/../nested/", "nested\\x2f"][(mask + i) % 4];
      const edge = 'test { _ = @import ("' + prefix + paths[i] + '.zig"); }\n';
      put(root, (mask & (1 << i) ? "" : "// ") + edge);
    }
    const orphans = missing(cwd);
    assert.ok(orphans.every(p => universe.includes(p)));
    const bits = universe.reduce((v, path, i) => orphans.includes(path) ? v | (1 << i) : v, 0);
    assert.equal(orphans.length, new Set(orphans).size);
    observed.push("(and (= edges (_ bv" + mask + " 5)) (= reported (_ bv" + bits + " 7)))");
  }
  // Total measured relation over the five edge bits. A branch is absent iff
  // its edge is absent. Both cycle nodes are absent iff no branch is live.
  const input = [
    "(set-logic QF_BV)",
    "(declare-const edges (_ BitVec 5))",
    "(declare-const reported (_ BitVec 7))",
    "(assert (or " + observed.join(" ") + "))",
    "(assert (distinct reported (concat (ite (= edges #b00000) #b11 #b00) (bvnot edges))))",
    "(check-sat)",
  ].join("\n");
  const proof = spawnSync("z3", ["-in"], { input, encoding: "utf8" });
  assert.equal(proof.status, 0, proof.stderr);
  assert.equal(proof.stdout.trim(), "unsat");
});
