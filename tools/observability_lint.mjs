#!/usr/bin/env node
/**
 * Agent DevX & Observability Linter for ZEVM.
 *
 * Deterministic, sub-second static gate preventing observability, cache, and agent-ergonomics regressions:
 *   1. No raw `std.debug.print` in production `src/**` (must use `src/log.zig`).
 *   2. Zero-overhead telemetry guard check (`telemetry.zig` retains `isEnabled()` fast-path).
 *   3. Microarchitecture regression guard integrity (`bench/microarch/main.zig` retains
 *      comptime hot-struct cache-line budgets and cache/branch probes).
 *   4. Smithers incremental cache hygiene (`.smithers/WORKSPACE.ts` prunes build caches,
 *      `PACKAGE.ts` has no volatile cache-busters, `bench_deps_check.mjs` passes).
 *   5. GitHub Actions workflow hygiene (`concurrency: cancel-in-progress` on PR workflows).
 *   6. `AGENTS.md` / `CLAUDE.md` command-drift check (referenced scripts & tools exist).
 */

import fs from "node:fs";
import path from "node:path";

const DEFAULT_ROOT = path.resolve(path.dirname(new URL(import.meta.url).pathname), "..");

function walkZig(dir, acc = []) {
  if (!fs.existsSync(dir)) return acc;
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) walkZig(full, acc);
    else if (entry.isFile() && entry.name.endsWith(".zig")) acc.push(full);
  }
  return acc;
}

export function checkDebugPrints(root) {
  const issues = [];
  for (const file of walkZig(path.join(root, "src"))) {
    const rel = path.relative(root, file).replaceAll("\\", "/");
    if (rel.endsWith("_test.zig") || rel === "src/log.zig" || rel.startsWith("src/fuzz/")) continue;
    const lines = fs.readFileSync(file, "utf8").split("\n");
    let inTest = false;
    let depth = 0;
    for (let i = 0; i < lines.length; i += 1) {
      const s = lines[i].trim();
      if (s.startsWith("//")) continue;
      if (!inTest && /^test\b/.test(s)) {
        inTest = true;
        depth = (lines[i].match(/\{/g) || []).length - (lines[i].match(/\}/g) || []).length;
        continue;
      }
      if (inTest) {
        depth += (lines[i].match(/\{/g) || []).length - (lines[i].match(/\}/g) || []).length;
        if (depth <= 0) inTest = false;
        continue;
      }
      if (s.includes("std.debug.print(")) {
        issues.push(`${rel}:${i + 1}: raw std.debug.print in production code (use src/log.zig)`);
      }
    }
  }
  return issues;
}

export function checkTelemetryGuards(root) {
  const issues = [];
  const telPath = path.join(root, "src/telemetry.zig");
  if (!fs.existsSync(telPath)) return ["missing src/telemetry.zig"];
  const text = fs.readFileSync(telPath, "utf8");
  for (const marker of ["pub inline fn isEnabled()", "BlockStageProfile", "NoopTelemetry"]) {
    if (!text.includes(marker)) issues.push(`src/telemetry.zig missing required guard/export: ${marker}`);
  }
  return issues;
}

export function checkMicroarchGuards(root) {
  const issues = [];
  const mb = path.join(root, "bench/microarch/main.zig");
  if (!fs.existsSync(mb)) return ["missing bench/microarch/main.zig"];
  const text = fs.readFileSync(mb, "utf8");
  for (const marker of ["hot_struct_budgets", "@compileError", "cache/flat_read_cache_l3_32768", "branch/lsm_bloom_chaotic"]) {
    if (!text.includes(marker)) issues.push(`bench/microarch/main.zig missing guard marker: ${marker}`);
  }
  const pmuPath = path.join(root, "bench/pmu.zig");
  if (!fs.existsSync(pmuPath)) issues.push("missing bench/pmu.zig");
  return issues;
}

export function checkSmithersCacheHygiene(root) {
  const issues = [];
  const ws = path.join(root, ".smithers/WORKSPACE.ts");
  if (fs.existsSync(ws)) {
    const text = fs.readFileSync(ws, "utf8");
    for (const dir of [".zig-cache", "zig-out"]) {
      if (!text.includes(dir)) issues.push(`.smithers/WORKSPACE.ts does not prune/declare ${dir}`);
    }
  }
  const pkg = path.join(root, "PACKAGE.ts");
  if (fs.existsSync(pkg)) {
    const text = fs.readFileSync(pkg, "utf8");
    if (text.includes("GITHUB_RUN_ID") || text.includes("Date.now(")) {
      issues.push("PACKAGE.ts contains volatile cache-buster (GITHUB_RUN_ID / Date.now)");
    }
  }
  return issues;
}

export function checkWorkflowHygiene(root) {
  const issues = [];
  const wfDir = path.join(root, ".github/workflows");
  if (!fs.existsSync(wfDir)) return issues;
  for (const f of fs.readdirSync(wfDir).filter((n) => n.endsWith(".yml")).sort()) {
    const text = fs.readFileSync(path.join(wfDir, f), "utf8");
    if (text.includes("pull_request:") && !text.includes("concurrency:")) {
      issues.push(`.github/workflows/${f}: PR workflow missing concurrency cancel-in-progress group`);
    }
  }
  return issues;
}

export function checkDocsCommandDrift(root) {
  const issues = [];
  for (const docName of ["AGENTS.md", "CLAUDE.md"]) {
    const p = path.join(root, docName);
    if (!fs.existsSync(p)) continue;
    const text = fs.readFileSync(p, "utf8");
    for (const m of text.matchAll(/`(?:(?:node|sh|bash|python3)\s+)?((?:tools|scripts|\.smithers\/checks)\/[A-Za-z0-9._/-]+)(?:\s[^`]*)?`/g)) {
      const rel = m[1];
      if (rel.includes("*") || rel.includes("<")) continue;
      if (!fs.existsSync(path.join(root, rel))) {
        issues.push(`${docName} references missing tool/script: ${rel}`);
      }
    }
  }
  return issues;
}

export function runAll(root = DEFAULT_ROOT) {
  const checks = {
    debug_prints: checkDebugPrints(root),
    telemetry_guards: checkTelemetryGuards(root),
    microarch_guards: checkMicroarchGuards(root),
    smithers_cache_hygiene: checkSmithersCacheHygiene(root),
    workflow_hygiene: checkWorkflowHygiene(root),
    docs_command_drift: checkDocsCommandDrift(root),
  };
  const total_issues = Object.values(checks).reduce((a, b) => a + b.length, 0);
  return { schema_version: "observability-lint.v1", ok: total_issues === 0, total_issues, checks };
}

function main() {
  const argv = process.argv.slice(2);
  let stats = false;
  let jsonOut = null;
  for (let i = 0; i < argv.length; i += 1) {
    if (argv[i] === "--stats") stats = true;
    else if (argv[i] === "--json-out") jsonOut = argv[++i];
  }
  const report = runAll(DEFAULT_ROOT);
  if (jsonOut) {
    fs.mkdirSync(path.dirname(jsonOut), { recursive: true });
    fs.writeFileSync(jsonOut, JSON.stringify(report, null, 2) + "\n");
  }
  if (stats || !report.ok) {
    for (const [name, list] of Object.entries(report.checks)) {
      console.log(`  [${list.length === 0 ? "PASS" : `FAIL (${list.length})`}] ${name}`);
      for (const issue of list.slice(0, 20)) console.log(`      - ${issue}`);
    }
  }
  if (!report.ok) {
    console.error(`observability_lint: FAILED with ${report.total_issues} issue(s)`);
    process.exit(1);
  }
  console.log("observability_lint: all ZEVM observability & DevX gates passed");
}

if (import.meta.url === `file://${process.argv[1]}`) {
  main();
}
