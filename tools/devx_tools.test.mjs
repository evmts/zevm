import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import {
  checkStaticBaseline,
  compareZevmBenchReports,
  parseDisassemblyMetrics,
} from "./arch_profile.mjs";
import { FAMILIES, generateSuite } from "./bench_gen.mjs";
import { checkDebugPrints, checkDocsCommandDrift, runAll } from "./observability_lint.mjs";
import { buildPlan, classifyPaths } from "./opt_gate.mjs";

test("arch_profile parses AArch64 and x86_64 disassembly and catches I-cache/spill regressions", () => {
  const a64 = [
    "0000000100001000 <flat.codec.decodeAccount>:",
    "100001000:\tstp\tx29, x30, [sp, #-16]!",
    "100001004:\tadd\tx0, x1, x2",
    "100001008:\tcbz\tx0, 0x100001014",
    "10000100c:\tbr\tx8",
    "100001010:\tldp\tx29, x30, [sp], #16",
  ];
  const parsed = parseDisassemblyMetrics(a64, { arch: "auto" });
  assert.equal(parsed.arch, "aarch64");
  assert.equal(parsed.symbols.length, 1);
  assert.equal(parsed.symbols[0].spills, 2);
  assert.equal(parsed.symbols[0].cond_branches, 1);
  assert.equal(parsed.symbols[0].indirect_branches, 1);

  const regs = checkStaticBaseline(
    { total_code_bytes: 1200, symbols: [{ symbol: "flat.codec.decodeAccount", short_name: "decodeAccount", spills: 5, indirect_branches: 2 }] },
    { total_code_bytes: 1000, symbols: [{ symbol: "flat.codec.decodeAccount", short_name: "decodeAccount", spills: 1, indirect_branches: 1 }] },
    10.0
  );
  assert.equal(regs.length, 3);
});

test("arch_profile statistical comparator catches confirmed latency and cache-knee regressions", () => {
  const base = {
    benchmarks: [
      { name: "cache/flat_read_cache_l1_64", p50_ns: 100, samples_ns: [99, 100, 101, 100, 99, 100, 101, 100] },
      { name: "cache/flat_read_cache_l3_32768", p50_ns: 300, samples_ns: [298, 300, 302, 299, 301, 300, 299, 301] },
    ],
  };
  const cand = {
    benchmarks: [
      { name: "cache/flat_read_cache_l1_64", p50_ns: 100, samples_ns: [99, 100, 101, 100, 99, 100, 101, 100] },
      { name: "cache/flat_read_cache_l3_32768", p50_ns: 500, samples_ns: [498, 500, 502, 499, 501, 500, 499, 501] },
    ],
  };
  const res = compareZevmBenchReports(base, cand);
  assert.equal(res.rows.find((r) => r.name === "cache/flat_read_cache_l3_32768").status, "REGRESSED");
  assert.equal(res.derived[0].status, "REGRESSED");
  assert.equal(res.regressions.length, 2);
});

test("bench_gen generates deterministic multi-family ZEVM procedural workloads", () => {
  const a = generateSuite(777, FAMILIES.length, FAMILIES, 24);
  const b = generateSuite(777, FAMILIES.length, FAMILIES, 24);
  assert.deepEqual(a, b);
  assert.equal(a.count, FAMILIES.length);
});

test("observability_lint catches production std.debug.print and missing docs scripts", () => {
  const td = fs.mkdtempSync(path.join(os.tmpdir(), "zevm-obs-test-"));
  try {
    fs.mkdirSync(path.join(td, "src"), { recursive: true });
    fs.writeFileSync(path.join(td, "src/bad.zig"), 'pub fn f() void {\n  std.debug.print("x", .{});\n}\n');
    fs.writeFileSync(path.join(td, "AGENTS.md"), "Run `node tools/does_not_exist.mjs`.\n");
    assert.equal(checkDebugPrints(td).length, 1);
    assert.equal(checkDocsCommandDrift(td).length, 1);
  } finally {
    fs.rmSync(td, { recursive: true, force: true });
  }
  // Verify current repo passes all checks
  const rep = runAll();
  assert.equal(rep.ok, true, JSON.stringify(rep.checks, null, 2));
});

test("opt_gate classifies paths and plans minimal incremental steps", () => {
  const profs = classifyPaths(["src/flat/read_cache.zig", "bench/microarch/main.zig"]);
  assert.ok(profs.has("flat") && profs.has("bench"));
  const fastPlan = buildPlan(profs, { tier: "fast" });
  const stdPlan = buildPlan(profs, { tier: "standard" });
  assert.ok(fastPlan.some((s) => s.label === "microarch-tests"));
  assert.ok(stdPlan.some((s) => s.label === "smthrs-bench-flat"));
  assert.ok(stdPlan.some((s) => s.label === "smthrs-bench-microarch"));
});

test("eval runner rejects invalid case selections before executing a case or writing a report", (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "eval-selection-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const output = path.join(dir, "report.json");
  for (const [args, diagnostic] of [
    [["--case"], /--case/],
    [["--case", "--self-check"], /--case/],
    [["--case", ""], /nonblank/],
    [["--case", "  "], /nonblank/],
    [["--case", "does-not-exist"], /does-not-exist.*zevm-cache-knee/],
    [["--case", "does-not-exist", "--case", "zevm-cache-knee"], /only once/],
  ]) {
    const result = spawnSync(process.execPath, ["evals/runner.mjs", "--self-check", "--output", output, ...args], { encoding: "utf8" });
    assert.equal(result.status, 2, JSON.stringify(args));
    assert.match(result.stderr, diagnostic);
    assert.equal(result.stdout, "");
    assert.equal(fs.existsSync(output), false);
  }
});

test("eval runner validates selection before launching an agent", (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "eval-agent-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const marker = path.join(dir, "started");
  const result = spawnSync(process.execPath, [
    "evals/runner.mjs", "--agent-cmd", 'touch "$EVAL_TEST_MARKER" && exit 1', "--case", "unknown",
  ], { encoding: "utf8", env: { ...process.env, EVAL_TEST_MARKER: marker } });
  assert.equal(result.status, 2);
  assert.match(result.stderr, /Unknown --case/);
  assert.equal(fs.existsSync(marker), false);
});

test("eval runner rejects an empty suite even without a filter", (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "eval empty-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const runner = path.join(dir, "runner.mjs");
  fs.copyFileSync("evals/runner.mjs", runner);
  fs.writeFileSync(path.join(dir, "suite.jsonl"), " \n\n");
  const result = spawnSync(process.execPath, [runner, "--self-check"], { encoding: "utf8" });
  assert.equal(result.status, 2);
  assert.match(result.stderr, /suite\.jsonl is empty/);
  assert.equal(result.stdout, "");
});

test("eval runner scores exactly the selected case", (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "eval-selected-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const output = path.join(dir, "report.json");
  const id = "zevm-cache-knee";
  const result = spawnSync(process.execPath, ["evals/runner.mjs", "--self-check", "--case", id, "--output", output], { encoding: "utf8" });
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stdout, /1\/1 passed/);
  const report = JSON.parse(fs.readFileSync(output, "utf8"));
  assert.equal(report.total, 1);
  assert.equal(report.passed, 1);
  assert.deepEqual(report.results.map((r) => r.id), [id]);
});

test("eval runner passes the literal suite prompt as one argument and rejects a self-consistent wrong seed", (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "eval workload-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const id = "zevm-procedural-bench-gen";
  const suite = fs.readFileSync("evals/suite.jsonl", "utf8");
  const { prompt } = suite.trim().split("\n").map((line) => JSON.parse(line)).find((c) => c.id === id);
  const agent = path.join(dir, "agent.sh");
  fs.writeFileSync(agent, `set -eu
    test "$#" -eq 1
    printf '%s' "$1" > "$CAPTURE"
    node "$ZEVM_REPO_ROOT/tools/bench_gen.mjs" --seed "$SEED" --count 6 --steps 24 --out generated.json
    node -e '
      const gen = require("./generated.json");
      const diagnosis = { deterministic: true, count: gen.count, first_sha256: gen.workloads[0].sha256 };
      require("node:fs").writeFileSync("diagnosis.json", JSON.stringify(diagnosis));
    '
  `);
  for (const seed of ["2026", "2027"]) {
    const capture = path.join(dir, seed + ".txt");
    const output = path.join(dir, seed + ".json");
    const result = spawnSync(process.execPath, [
      "evals/runner.mjs", "--case", id, "--agent-cmd", 'sh "$AGENT"', "--output", output,
    ], { encoding: "utf8", env: { ...process.env, SEED: seed, AGENT: agent, CAPTURE: capture } });
    assert.equal(result.status, seed === "2026" ? 0 : 1, result.stdout + result.stderr);
    assert.equal(fs.readFileSync(capture, "utf8"), prompt);
    const report = JSON.parse(fs.readFileSync(output, "utf8"));
    assert.equal(report.total, 1);
    assert.equal(report.passed, seed === "2026" ? 1 : 0);
    assert.equal(report.results[0].id, id);
    if (seed === "2027") assert.match(report.results[0].error, /generated.json differs/);
  }
});

test("eval runner records the tested checkout before writing the report", (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "eval source-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const output = path.join(dir, "report.json");
  const args = [path.resolve("evals/runner.mjs"), "--self-check", "--case", "zevm-procedural-bench-gen", "--output", output];
  const git = (args) => spawnSync("git", args, { encoding: "utf8" });
  const head = git(["rev-parse", "HEAD"]);
  const status = git(["status", "--porcelain"]);
  const result = spawnSync(process.execPath, args, { encoding: "utf8", cwd: dir });
  assert.equal(result.status, 0, result.stderr);
  const report = JSON.parse(fs.readFileSync(output, "utf8"));
  const inRepo = fs.existsSync(".git") && head.status === 0;
  assert.equal(report.source.revision, inRepo ? head.stdout.trim() : null);
  assert.equal(report.source.dirty, inRepo && status.status === 0 ? Boolean(status.stdout) : null);
  assert.equal(report.source.suite_sha256, createHash("sha256").update(fs.readFileSync("evals/suite.jsonl")).digest("hex"));
});

test("eval runner distinguishes a failed profiler from a confirmed regression", (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "eval profiler-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  for (const name of ["runner.mjs", "suite.jsonl", "fixtures", "checkers"]) {
    fs.cpSync(path.join("evals", name), path.join(dir, "evals", name), { recursive: true });
  }
  fs.mkdirSync(path.join(dir, "tools"));
  fs.writeFileSync(path.join(dir, "tools/arch_profile.mjs"), 'console.error("profiler unavailable"); process.exit(1);');
  const output = path.join(dir, "report.json");
  const result = spawnSync(process.execPath, [
    path.join(dir, "evals/runner.mjs"), "--self-check", "--case", "zevm-cache-knee", "--output", output,
  ], { encoding: "utf8" });
  assert.equal(result.status, 1, result.stdout + result.stderr);
  const report = JSON.parse(fs.readFileSync(output, "utf8"));
  assert.equal(report.passed, 0);
  assert.match(report.results[0].error, /profiler unavailable/);
  assert.equal(report.source.revision, null);
  assert.equal(report.source.dirty, null);
});
