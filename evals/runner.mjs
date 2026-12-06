#!/usr/bin/env node
/**
 * Deterministic Agent Productivity Eval Runner for ZEVM.
 * Supports `--self-check` (runs deterministic reference solutions against real tools & checkers)
 * and `--agent-cmd "<cli>"` (scores live coding agents in clean workspaces).
 */

import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const EVALS_DIR = path.dirname(new URL(import.meta.url).pathname);
const REPO_ROOT = path.resolve(EVALS_DIR, "..");

function parseArgs(argv) {
  const opts = { selfCheck: false, agentCmd: null, caseFilter: null, output: null };
  for (let i = 0; i < argv.length; i += 1) {
    if (argv[i] === "--self-check") opts.selfCheck = true;
    else if (argv[i] === "--agent-cmd") opts.agentCmd = argv[++i];
    else if (argv[i] === "--case") opts.caseFilter = argv[++i];
    else if (argv[i] === "--output") opts.output = argv[++i];
  }
  return opts;
}

function runReference(c, workdir) {
  switch (c.id) {
    case "zevm-cache-knee": {
      const p = spawnSync(
        process.execPath,
        [path.join(REPO_ROOT, "tools/arch_profile.mjs"), "compare", path.join(workdir, "fixtures/base_bench.json"), path.join(workdir, "fixtures/regressed_cache_bench.json")],
        { encoding: "utf8" }
      );
      fs.writeFileSync(
        path.join(workdir, "diagnosis.json"),
        JSON.stringify({ regressed_probe: "cache/flat_read_cache_l3_32768", regressed_pair: "knee/flat_read_cache_l3_vs_l1", exit_code: p.status })
      );
      return;
    }
    case "zevm-branch-penalty": {
      const p = spawnSync(
        process.execPath,
        [path.join(REPO_ROOT, "tools/arch_profile.mjs"), "compare", path.join(workdir, "fixtures/base_bench.json"), path.join(workdir, "fixtures/regressed_branch_bench.json")],
        { encoding: "utf8" }
      );
      fs.writeFileSync(
        path.join(workdir, "diagnosis.json"),
        JSON.stringify({ regressed_probe: "branch/lsm_bloom_chaotic", regressed_pair: "penalty/lsm_bloom_branch_mispredict", exit_code: p.status })
      );
      return;
    }
    case "zevm-static-icache-audit": {
      const baseJson = path.join(workdir, "base_static.json");
      const candJson = path.join(workdir, "cand_static.json");
      spawnSync(process.execPath, [path.join(REPO_ROOT, "tools/arch_profile.mjs"), "static", "--disasm", path.join(workdir, "fixtures/base_disasm.txt"), "--no-mca", "--write-baseline", baseJson]);
      const gate = spawnSync(process.execPath, [path.join(REPO_ROOT, "tools/arch_profile.mjs"), "static", "--disasm", path.join(workdir, "fixtures/regressed_disasm.txt"), "--no-mca", "--baseline", baseJson, "--json-out", candJson]);
      const cand = JSON.parse(fs.readFileSync(candJson, "utf8"));
      fs.writeFileSync(
        path.join(workdir, "diagnosis.json"),
        JSON.stringify({ arch: cand.arch, regressed_symbol: cand.symbols[0].short_name, cand_spills: cand.symbols[0].spills, gate_exit_code: gate.status })
      );
      return;
    }
    case "zevm-procedural-bench-gen": {
      const o1 = path.join(workdir, "generated.json");
      const o2 = path.join(workdir, "generated2.json");
      spawnSync(process.execPath, [path.join(REPO_ROOT, "tools/bench_gen.mjs"), "--seed", "2026", "--count", "6", "--steps", "24", "--out", o1]);
      spawnSync(process.execPath, [path.join(REPO_ROOT, "tools/bench_gen.mjs"), "--seed", "2026", "--count", "6", "--steps", "24", "--out", o2]);
      const r1 = fs.readFileSync(o1, "utf8");
      const r2 = fs.readFileSync(o2, "utf8");
      const parsed = JSON.parse(r1);
      fs.writeFileSync(path.join(workdir, "diagnosis.json"), JSON.stringify({ deterministic: r1 === r2, count: parsed.count, first_sha256: parsed.workloads[0].sha256 }));
      return;
    }
    case "zevm-observability-and-env": {
      const doc = spawnSync("bash", [path.join(REPO_ROOT, "scripts/agent-env"), "--doctor"], { encoding: "utf8" });
      const docJ = JSON.parse(doc.stdout);
      const obsOut = path.join(workdir, "obs.json");
      spawnSync(process.execPath, [path.join(REPO_ROOT, "tools/observability_lint.mjs"), "--json-out", obsOut], { cwd: REPO_ROOT });
      const obsJ = JSON.parse(fs.readFileSync(obsOut, "utf8"));
      fs.writeFileSync(path.join(workdir, "diagnosis.json"), JSON.stringify({ pinned_zig: docJ.pinned_zig, observability_ok: obsJ.ok, check_count: Object.keys(obsJ.checks).length }));
      return;
    }
    case "zevm-opt-gate-and-smithers": {
      const og = spawnSync(process.execPath, [path.join(REPO_ROOT, "tools/opt_gate.mjs"), "--file", "src/flat/read_cache.zig", "--tier", "standard", "--dry-run"], { cwd: REPO_ROOT, encoding: "utf8" });
      const pkg = fs.readFileSync(path.join(REPO_ROOT, "PACKAGE.ts"), "utf8");
      fs.writeFileSync(
        path.join(workdir, "diagnosis.json"),
        JSON.stringify({
          microarch_bench_target: "//bench/microarch:test",
          observability_target: pkg.includes('"observability-lint"') ? "//:observability-lint" : "missing",
          opt_gate_ran_flat: og.stdout.includes("smthrs-bench-flat"),
        })
      );
      return;
    }
    default:
      throw new Error(`unknown case ${c.id}`);
  }
}

function main() {
  const opts = parseArgs(process.argv.slice(2));
  if (!opts.selfCheck && !opts.agentCmd) {
    console.error("Usage: node evals/runner.mjs --self-check | --agent-cmd '<cmd>' [--case <id>] [--output <path>]");
    process.exit(2);
  }
  const suite = fs
    .readFileSync(path.join(EVALS_DIR, "suite.jsonl"), "utf8")
    .split("\n")
    .filter((l) => l.trim())
    .map((l) => JSON.parse(l))
    .filter((c) => !opts.caseFilter || c.id === opts.caseFilter);

  const results = [];
  let passed = 0;
  for (const c of suite) {
    const workdir = fs.mkdtempSync(path.join(os.tmpdir(), `zevm-eval-${c.id}-`));
    const t0 = Date.now();
    try {
      for (const fx of c.fixtures) {
        const dst = path.join(workdir, fx);
        fs.mkdirSync(path.dirname(dst), { recursive: true });
        fs.copyFileSync(path.join(EVALS_DIR, fx), dst);
      }
      if (opts.selfCheck) {
        runReference(c, workdir);
      } else {
        const res = spawnSync("sh", ["-c", `${opts.agentCmd} ${JSON.stringify(c.prompt)}`], {
          cwd: workdir,
          env: { ...process.env, ZEVM_REPO_ROOT: REPO_ROOT },
          encoding: "utf8",
          timeout: 300_000,
        });
        if (res.status !== 0) {
          results.push({ id: c.id, status: "FAIL", ms: Date.now() - t0, error: res.stderr.slice(-400) });
          console.log(`FAIL ${c.id}`);
          continue;
        }
      }
      const chk = spawnSync(process.execPath, [path.join(EVALS_DIR, c.checker), workdir], { encoding: "utf8" });
      if (chk.status === 0) {
        passed += 1;
        results.push({ id: c.id, status: "PASS", ms: Date.now() - t0 });
        console.log(`PASS ${c.id} (${Date.now() - t0}ms)`);
      } else {
        results.push({ id: c.id, status: "FAIL", ms: Date.now() - t0, error: chk.stderr.trim() });
        console.log(`FAIL ${c.id}: ${chk.stderr.trim()}`);
      }
    } finally {
      fs.rmSync(workdir, { recursive: true, force: true });
    }
  }
  const report = { schema_version: "agent-eval-report.v1", mode: opts.selfCheck ? "self-check" : "agent", passed, total: suite.length, pass_rate: suite.length ? passed / suite.length : 0, results };
  if (opts.output) {
    fs.mkdirSync(path.dirname(opts.output), { recursive: true });
    fs.writeFileSync(opts.output, JSON.stringify(report, null, 2) + "\n");
  }
  console.log(`\nZEVM agent evals: ${passed}/${suite.length} passed (${(report.pass_rate * 100).toFixed(1)}%)`);
  process.exit(passed === suite.length ? 0 : 1);
}

main();
