import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

const checker = fileURLToPath(new URL("./bench_deps_check.mjs", import.meta.url));

function fixture(t) {
  const dir = mkdtempSync(join(tmpdir(), "zevm-bench-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  function write(file, content) {
    mkdirSync(dirname(join(dir, file)), { recursive: true });
    writeFileSync(join(dir, file), content);
  }
  function run(args = []) {
    const result = spawnSync(process.execPath, [...args, checker], {
      cwd: dir, encoding: "utf8", timeout: 15000, maxBuffer: 4 * 1024 * 1024,
    });
    if (result.error) throw result.error;
    assert.ok([0, 1].includes(result.status), result.stderr);
    const missing = {};
    let suite;
    for (const line of result.stderr.trimEnd().split("\n").filter(Boolean)) {
      const header = /^FAIL \[([^\]]+)\].+missing transitive src inputs:$/.exec(line);
      if (header) {
        suite = header[1];
        missing[suite] = [];
      } else {
        const file = /^ +S\.file\("\/\/(.+)"\),$/.exec(line);
        assert.ok(file && suite, line);
        missing[suite].push(file[1]);
      }
    }
    assert.equal(result.status, Object.keys(missing).length ? 1 : 0);
    return { missing, stdout: result.stdout };
  }
  return { dir, write, run };
}

for (const [revision, main, files] of [
  ["f5d5443", 'const p = @import("precompiles");', ["src/native_precompiles.zig"]],
  ["9af6658", 'const k = @import("kzg_verification");', ["src/kzg_verification.zig"]],
  ["0acdb53", "const e = zevm.engine;", ["src/engine.zig"]],
  ["dda5f7c", 'const gate = @import("gate.zig");', ["src/log.zig"]],
]) {
  test(revision + " picks up dependencies outside a direct root export", (t) => {
    const { write, run } = fixture(t);
    write("src/root.zig", [
      'const logging = @import("log.zig"); pub const log = logging;',
      'pub const engine = if (isWasm) struct {} else @import("engine.zig");',
    ].join("\n"));
    for (const file of files) write(file, "");
    write("bench/parity/main.zig", main);
    write("bench/parity/gate.zig", "const l = zevm.log;");
    write("bench/parity/PACKAGE.ts", "const srcs = [];");
    assert.deepEqual(run().missing, { parity: files });
  });
}

test("removing historical benchmark inputs from real packages reports each affected suite", (t) => {
  const { dir, write, run } = fixture(t);
  const repo = join(dirname(checker), "..");
  symlinkSync(join(repo, "src"), join(dir, "src"), "junction");
  const cases = {
    "block-builder": ["src/console_log.zig"], // 137fe13
    "c-ffi": ["src/browser_alloc.zig", "src/database/kv/db.zig", "src/embedded_node_plan.zig"], // c3158c7, 8990ccd, 63ae40f
    "consensus-light": ["src/blob_kzg.zig", "src/log.zig"], // 1cedc49, 34acb02
    parity: ["src/modexp256.zig", "src/pathtrie/stack_trie.zig", "src/platform/native/http_plain.zig"], // 029c2ee
    rpc: ["src/network_presets.zig", "src/rebase_fork.zig"], // 4a55691, 402dd1e
  };
  for (const suite of Object.keys(cases)) {
    cpSync(join(repo, "bench", suite), join(dir, "bench", suite), { recursive: true });
  }
  assert.deepEqual(run().missing, {});
  for (const [suite, files] of Object.entries(cases)) {
    const file = "bench/" + suite + "/PACKAGE.ts";
    let text = readFileSync(join(dir, file), "utf8");
    for (const path of files) text = text.replace(JSON.stringify(path) + ",", "");
    write(file, text);
  }
  assert.deepEqual(run().missing, cases);
});

test("exhaust every three-module dependency graph without self-edges and seed set, then fuzz larger cycles", (t) => {
  const { write, run } = fixture(t);
  const roots = [];
  const expected = {};
  let reads = 0;

  function graph(name, edges, masks) {
    const ids = edges.map((_, i) => name + "_" + i);
    for (const [i, id] of ids.entries()) {
      roots.push('pub const ' + id + ' = @import("' + id + '.zig");');
      const imports = edges[i].map(j => 'const d' + j + ' = @import("' + ids[j] + '.zig");');
      write("src/" + id + ".zig", imports.join("\n"));
    }
    // Warshall closure is independent of the checker's work queue. Include each
    // seed even if there is no path back to it. Self-imports add no new vertices.
    const reach = edges.map((out, i) => ids.map((_, j) => i === j || out.includes(j)));
    for (const k of ids.keys()) {
      for (const i of ids.keys()) {
        for (const j of ids.keys()) reach[i][j] ||= reach[i][k] && reach[k][j];
      }
    }
    for (const mask of masks) {
      const suite = name + "_" + mask;
      const selected = i => Boolean(mask & (1 << i));
      const seeds = ids.filter((_, i) => selected(i));
      write("bench/" + suite + "/main.zig", seeds.map(id => "const " + id + " = zevm." + id + ";").join("\n"));
      write("bench/" + suite + "/PACKAGE.ts", "const srcs = [];");
      const files = ids.filter((_, j) => reach.some((row, i) => selected(i) && row[j]));
      if (files.length) expected[suite] = files.map(id => "src/" + id + ".zig").sort();
      reads += files.length;
    }
  }

  // 2^6 directed non-self edges times 2^3 possible seed sets.
  for (let bits = 0; bits < 64; bits++) {
    let next = 0;
    const ids = [0, 1, 2];
    graph("g" + bits, ids.map(i => ids.filter(j => i !== j && (bits & (1 << next++)))), [0, 1, 2, 3, 4, 5, 6, 7]);
  }
  let seed = 0x029c2ee;
  const random = () => (seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0);
  for (let n = 0; n < 32; n++) {
    const ids = Array.from({ length: 12 }, (_, i) => i);
    graph("f" + n, ids.map(() => ids.filter(() => random() % 5 === 0)), [1 + random() % 4095]);
  }
  write("src/root.zig", roots.join("\n"));
  // Bound real source reads even on diamonds and cycles. The scanner runs in
  // a child so instrumentation cannot affect any other tests.
  write("reads.mjs", `
    import fs from "node:fs";
    import path from "node:path";
    const read = fs.readFileSync;
    let count = 0;
    fs.readFileSync = function (file, ...args) {
      if (typeof file === "string" && path.dirname(file) === path.resolve("src") &&
          path.basename(file) !== "root.zig") count++;
      return read.call(this, file, ...args);
    };
    process.on("exit", () => console.log(count));
  `);
  const { missing, stdout } = run(["--import", "./reads.mjs"]);
  assert.deepEqual(missing, expected);
  assert.equal(Number(stdout.trim()), reads);
});

test("three-node reachability stabilizes in two expansions at the least closed set", (t) => {
  // Same finite model as the exhaustive CLI check, also allowing self-edges.
  // Each bitset is a set of modules. A/B/C are arbitrary outgoing adjacency rows.
  const model = `
(set-logic QF_BV)
(define-sort Set3 () (_ BitVec 3))
(declare-const A Set3)
(declare-const B Set3)
(declare-const C Set3)
(declare-const seeds Set3)
(declare-const bound Set3)
(define-fun subset ((x Set3) (y Set3)) Bool (= (bvand x y) x))
(define-fun step ((x Set3)) Set3
  (bvor x (ite (subset #b001 x) A #b000)
          (ite (subset #b010 x) B #b000)
          (ite (subset #b100 x) C #b000)))
(define-fun closure () Set3 (step (step seeds)))
; Any closed superset of the seeds must contain their closure.
(assert (and (subset seeds bound) (= (step bound) bound)))
; A real two-hop path exists, so one expansion would be insufficient.
(push)
(assert (distinct (step seeds) closure))
(check-sat)
(pop)
(assert (not (and (subset seeds closure) (= (step closure) closure) (subset closure bound))))
(check-sat)`;
  const result = spawnSync("z3", ["-in", "-T:10"], { input: model, encoding: "utf8" });
  if (result.error?.code === "ENOENT") return t.skip("Z3 unavailable");
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(result.stdout.trim().split(/\s+/), ["sat", "unsat"]);
});

test("a failing benchmark check drains pending stderr diagnostics", (t) => {
  const { write, run } = fixture(t);
  write("src/root.zig", 'pub const engine = @import("engine.zig");');
  write("src/engine.zig", "");
  write("bench/example/main.zig", "const e = zevm.engine;");
  write("bench/example/PACKAGE.ts", "const srcs = [];");
  // Emulate writes queued behind a slow pipe, independent of OS buffer sizes.
  write("defer.mjs", `
    const write = process.stderr.write.bind(process.stderr);
    process.stderr.write = (...args) => {
      setImmediate(() => write(...args));
      return true;
    };
  `);
  assert.deepEqual(run(["--import", "./defer.mjs"]).missing, { example: ["src/engine.zig"] });
});
