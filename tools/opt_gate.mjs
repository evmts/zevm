#!/usr/bin/env node
/**
 * Diff-aware fast verification & optimization gate for ZEVM.
 *
 * Inspects `jj --no-pager diff --name-only` (or `--files` / `--profile`), maps
 * touched paths to ZEVM subsystems (`flat`, `pathtrie`, `lsm`, `evm`, `rpc`,
 * `telemetry`, `bench`, `factory`, `docs`), and executes only the minimum
 * sufficient cached Smithers / Zig / Node checks for `--tier fast|standard|full`.
 */

import { spawnSync } from "node:child_process";
import path from "node:path";

const ROOT = path.resolve(path.dirname(new URL(import.meta.url).pathname), "..");

export function classifyPaths(paths) {
  const profiles = new Set();
  for (const raw of paths) {
    const p = raw.trim().replace(/^\.\//, "");
    if (!p) continue;
    if (p.startsWith("src/flat/")) profiles.add("flat");
    if (p.startsWith("src/pathtrie/")) profiles.add("pathtrie");
    if (p.startsWith("src/lsm/")) profiles.add("lsm");
    if (p.startsWith("src/rpc/")) profiles.add("rpc");
    if (p.includes("telemetry") || p.includes("metrics") || p.includes("otel") || p.includes("mcp")) profiles.add("telemetry");
    if (p.startsWith("src/evm") || p.startsWith("src/tx_") || p.startsWith("src/block_")) profiles.add("evm");
    if (p.startsWith("bench/") || p.includes("bench_") || p.includes("arch_profile")) profiles.add("bench");
    if (p.startsWith(".smithers/") || p.endsWith("PACKAGE.ts") || p.startsWith("tools/") || p.startsWith("evals/")) profiles.add("factory");
    if (p.startsWith("docs/") || p.endsWith(".md")) profiles.add("docs");
    if (p === "build.zig") profiles.add("bench");
  }
  return profiles;
}

export function buildPlan(profiles, { tier = "fast" } = {}) {
  const active = profiles.size > 0 ? profiles : new Set(["factory"]);
  const steps = [];
  const seen = new Set();
  const add = (label, cmd) => {
    const k = cmd.join(" ");
    if (!seen.has(k)) {
      seen.add(k);
      steps.push({ label, cmd });
    }
  };

  add("observability-lint", ["node", "tools/observability_lint.mjs", "--stats"]);
  add("fast-check", ["sh", ".smithers/checks/fast-check.sh"]);

  if (active.has("docs")) {
    add("docs-mirror", ["node", "tools/docs_mirror.mjs"]);
    add("llms-check", ["node", "tools/generate_llms_txt.mjs", "--check"]);
  }
  if (active.has("factory")) {
    add("bench-deps-check", ["node", "tools/bench_deps_check.mjs"]);
    add("eval-self-check", ["node", "evals/runner.mjs", "--self-check"]);
  }
  if (active.has("bench") || active.has("flat") || active.has("pathtrie") || active.has("lsm") || active.has("telemetry")) {
    add("microarch-tests", ["sh", "scripts/agent-env", "--", "zig", "build", "test-microarch"]);
  }
  if (tier === "standard" || tier === "full") {
    add("zig-fmt", ["sh", "scripts/agent-env", "--", "zig", "fmt", "--check", "build.zig", "src", "tools", "bench"]);
    add("arch-purity", ["sh", "scripts/agent-env", "--", "zig", "run", "tools/arch_purity_check.zig"]);
    add("test-graph", ["sh", "scripts/agent-env", "--", "zig", "run", "tools/test_graph_check.zig"]);
    if (active.has("flat")) add("smthrs-bench-flat", ["sh", "scripts/smthrs", "test", "//bench/flat-db:test"]);
    if (active.has("pathtrie")) add("smthrs-bench-pathtrie", ["sh", "scripts/smthrs", "test", "//bench/pathtrie:test"]);
    if (active.has("lsm")) add("smthrs-bench-lsm", ["sh", "scripts/smthrs", "test", "//bench/lsm:test"]);
    if (active.has("bench")) add("smthrs-bench-microarch", ["sh", "scripts/smthrs", "test", "//bench/microarch:test"]);
  }
  if (tier === "full") {
    add("verify-fast", ["sh", "scripts/agent-env", "--", "zig", "build", "verify-fast", "-j2"]);
  }
  return steps;
}

function detectChangedFiles() {
  const proc = spawnSync("jj", ["--no-pager", "diff", "--name-only"], { cwd: ROOT, encoding: "utf8" });
  if (proc.status !== 0) return [];
  return proc.stdout.split("\n").map((s) => s.trim()).filter(Boolean);
}

function main() {
  const argv = process.argv.slice(2);
  let tier = "fast";
  let dryRun = false;
  const explicitProfiles = [];
  const explicitFiles = [];
  for (let i = 0; i < argv.length; i += 1) {
    if (argv[i] === "--tier") tier = argv[++i];
    else if (argv[i] === "--dry-run") dryRun = true;
    else if (argv[i] === "--profile") explicitProfiles.push(argv[++i]);
    else if (argv[i] === "--file") explicitFiles.push(argv[++i]);
  }
  const profiles = explicitProfiles.length
    ? new Set(explicitProfiles)
    : classifyPaths(explicitFiles.length ? explicitFiles : detectChangedFiles());
  const plan = buildPlan(profiles, { tier });
  console.log(`opt-gate: tier=${tier} profiles=[${[...profiles].sort().join(", ")}] steps=${plan.length}`);
  for (let i = 0; i < plan.length; i += 1) {
    console.log(`  [${i + 1}/${plan.length}] ${plan[i].label}: ${plan[i].cmd.join(" ")}`);
  }
  if (dryRun) return;
  for (const step of plan) {
    const t0 = Date.now();
    console.log(`\n==> ${step.label}`);
    const res = spawnSync(step.cmd[0], step.cmd.slice(1), { cwd: ROOT, stdio: "inherit" });
    if (res.status !== 0) {
      console.error(`opt-gate FAILED at ${step.label} (${Date.now() - t0}ms)`);
      process.exit(res.status || 1);
    }
  }
  console.log("\nopt-gate: ALL STEPS PASSED");
}

if (import.meta.url === `file://${process.argv[1]}`) {
  main();
}
