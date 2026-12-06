#!/usr/bin/env node
// Aggregates zevm benchmark suite JSON outputs, compares against bench/baseline.json,
// prints a clear summary table, and optionally updates the baseline or enforces regression limits.

import fs from "node:fs";
import path from "node:path";
import { bootstrapMedianCiPct, mannWhitneyUPValue } from "./arch_profile.mjs";

const args = process.argv.slice(2);
let baselinePath = "bench/baseline.json";
let outJsonPath = null;
let outMdPath = null;
let emitArtifactsDir = null;
let updateBaseline = false;
let failRegressionPct = null;
let suiteFilter = null;
const inputFiles = [];

for (let i = 0; i < args.length; i += 1) {
  const arg = args[i];
  if (arg === "--baseline") {
    baselinePath = args[++i];
  } else if (arg === "--out-json") {
    outJsonPath = args[++i];
  } else if (arg === "--out-md") {
    outMdPath = args[++i];
  } else if (arg === "--emit-artifacts") {
    emitArtifactsDir = args[++i];
  } else if (arg === "--update-baseline") {
    updateBaseline = true;
  } else if (arg === "--fail-regression-pct") {
    failRegressionPct = Number(args[++i]);
  } else if (arg === "--suite") {
    suiteFilter = args[++i];
  } else if (arg === "--input") {
    inputFiles.push(args[++i]);
  } else {
    inputFiles.push(arg);
  }
}

function discoverResultFiles() {
  if (inputFiles.length > 0) return inputFiles;
  const benchDir = "bench";
  const entries = fs.readdirSync(benchDir, { withFileTypes: true });
  const files = [];
  for (const entry of entries) {
    if (!entry.isDirectory()) continue;
    if (suiteFilter && entry.name !== suiteFilter) continue;
    const candidate = path.join(benchDir, entry.name, ".results", "latest.json");
    if (fs.existsSync(candidate)) files.push(candidate);
  }
  return files.sort();
}

function formatDuration(ns) {
  if (ns >= 1e9) return `${(ns / 1e9).toFixed(3)} s`;
  if (ns >= 1e6) return `${(ns / 1e6).toFixed(3)} ms`;
  if (ns >= 1e3) return `${(ns / 1e3).toFixed(2)} us`;
  return `${ns.toFixed(1)} ns`;
}

function formatOps(ops) {
  if (ops >= 1e6) return `${(ops / 1e6).toFixed(2)}M/s`;
  if (ops >= 1e3) return `${(ops / 1e3).toFixed(2)}K/s`;
  return `${ops.toFixed(1)}/s`;
}

function formatDelta(currentNs, baseNs) {
  if (baseNs == null || baseNs <= 0) return "new";
  const pct = ((currentNs - baseNs) / baseNs) * 100;
  const ratio = baseNs / currentNs;
  if (Math.abs(pct) < 1.5) return "~0.0%";
  if (pct < 0) {
    return ratio >= 1.5
      ? `${pct.toFixed(1)}% (${ratio.toFixed(2)}x faster)`
      : `${pct.toFixed(1)}% faster`;
  }
  const slowRatio = currentNs / baseNs;
  return slowRatio >= 1.5
    ? `+${pct.toFixed(1)}% (${slowRatio.toFixed(2)}x slower)`
    : `+${pct.toFixed(1)}% slower`;
}

const files = discoverResultFiles();
if (files.length === 0) {
  console.error("error: no benchmark result files found under bench/*/.results/latest.json");
  process.exit(1);
}

let baselineMap = new Map();
let baselineMeta = null;
const baselineSuites = new Set();
if (fs.existsSync(baselinePath)) {
  try {
    const raw = JSON.parse(fs.readFileSync(baselinePath, "utf8"));
    baselineMeta = {
      arch: raw.arch ?? null,
      os: raw.os ?? null,
      optimize: raw.optimize ?? null,
      zigVersion: raw.zigVersion ?? null,
    };
    for (const suite of raw.suites ?? []) {
      baselineSuites.add(suite.suite);
      for (const b of suite.benchmarks ?? []) {
        baselineMap.set(`${suite.suite}:${b.name}`, b);
      }
    }
  } catch (err) {
    console.error(`warning: failed to parse baseline ${baselinePath}: ${err.message}`);
  }
}

const suites = [];
const rows = [];
const regressions = [];
const seenKeys = new Set();
const seenSuites = new Set();

for (const file of files) {
  const data = JSON.parse(fs.readFileSync(file, "utf8"));
  if (data.schemaVersion !== "zevm-bench.v1") {
    console.error(`error: unexpected schemaVersion in ${file}: ${data.schemaVersion}`);
    process.exit(1);
  }
  if (!Array.isArray(data.benchmarks) || data.benchmarks.length === 0) {
    console.error(`error: empty benchmarks array in ${file}`);
    process.exit(1);
  }
  suites.push(data);
  seenSuites.add(data.suite);
  for (const b of data.benchmarks) {
    const key = `${data.suite}:${b.name}`;
    seenKeys.add(key);
    const prev = baselineMap.get(key);
    const deltaPct = prev && prev.p50_ns > 0 ? ((b.p50_ns - prev.p50_ns) / prev.p50_ns) * 100 : null;
    const baseSamples = Array.isArray(prev?.samples_ns) ? prev.samples_ns.map(Number) : [];
    const curSamples = Array.isArray(b.samples_ns) ? b.samples_ns.map(Number) : [];
    const pValue = baseSamples.length > 0 && curSamples.length > 0 ? mannWhitneyUPValue(baseSamples, curSamples) : null;
    const [ciLowPct, ciHighPct] = baseSamples.length > 0 && curSamples.length > 0 ? bootstrapMedianCiPct(baseSamples, curSamples) : [null, null];
    let deltaStr = formatDelta(b.p50_ns, prev?.p50_ns ?? null);
    if (pValue !== null && deltaPct !== null && Math.abs(deltaPct) >= 1.5) {
      deltaStr = pValue < 0.05 ? `${deltaStr} [p=${pValue.toFixed(3)}]` : `${deltaStr} [noisy p=${pValue.toFixed(2)}]`;
    }
    const statConfirmed = pValue === null || (pValue < 0.05 && (ciLowPct === null || ciLowPct > 0));
    if (failRegressionPct !== null && deltaPct !== null && deltaPct > failRegressionPct && statConfirmed) {
      regressions.push({ suite: data.suite, name: b.name, prevNs: prev.p50_ns, curNs: b.p50_ns, deltaPct, pValue });
    }
    rows.push({
      suite: data.suite,
      name: b.name,
      p50_ns: b.p50_ns,
      p95_ns: b.p95_ns,
      cv_pct: b.cv_pct ?? null,
      ops_per_sec: b.ops_per_sec,
      baseline_p50_ns: prev?.p50_ns ?? null,
      delta_pct: deltaPct,
      p_value: pValue,
      ci_low_pct: ciLowPct,
      ci_high_pct: ciHighPct,
      delta: deltaStr,
    });
  }
}

const warnings = [];
const currentArch = suites[0]?.arch ?? "unknown";
const currentOs = suites[0]?.os ?? "unknown";
const currentOptimize = suites[0]?.optimize ?? "unknown";
if (baselineMeta) {
  if (
    (baselineMeta.arch && baselineMeta.arch !== currentArch) ||
    (baselineMeta.os && baselineMeta.os !== currentOs)
  ) {
    warnings.push(
      `platform mismatch against baseline: current ${currentArch}-${currentOs} vs baseline ${baselineMeta.arch ?? "unknown"}-${baselineMeta.os ?? "unknown"}`
    );
  }
  if (baselineMeta.optimize && baselineMeta.optimize !== currentOptimize) {
    warnings.push(
      `optimize mismatch against baseline: current ${currentOptimize} vs baseline ${baselineMeta.optimize}`
    );
  }
}

const missingSuites = [];
const missingMetrics = [];
if (baselineMap.size > 0 && inputFiles.length === 0) {
  for (const s of baselineSuites) {
    if (suiteFilter && s !== suiteFilter) continue;
    if (!seenSuites.has(s)) missingSuites.push(s);
  }
  for (const key of baselineMap.keys()) {
    const [suiteName] = key.split(":", 1);
    if (suiteFilter && suiteName !== suiteFilter) continue;
    if (!seenKeys.has(key)) missingMetrics.push(key);
  }
  if (missingSuites.length > 0) {
    warnings.push(`missing/renamed benchmark suite(s) vs baseline: ${missingSuites.join(", ")}`);
  }
  if (missingMetrics.length > 0) {
    warnings.push(
      `missing/renamed benchmark metric(s) vs baseline (${missingMetrics.length}): ${missingMetrics.slice(0, 10).join(", ")}${missingMetrics.length > 10 ? ", ..." : ""}`
    );
  }
}

const report = {
  schemaVersion: "zevm-bench-report.v1",
  suiteCount: suites.length,
  benchmarkCount: rows.length,
  zigVersion: suites[0]?.zigVersion ?? "unknown",
  optimize: currentOptimize,
  arch: currentArch,
  os: currentOs,
  warnings,
  missingSuites,
  missingMetrics,
  suites,
};

// Print crisp terminal table
console.log("");
for (const w of warnings) {
  console.warn(`warning: ${w}`);
}
console.log(
  `ZEVM Benchmarks (${report.suiteCount} suite${report.suiteCount === 1 ? "" : "s"}, ${report.benchmarkCount} benchmarks, ${report.optimize}, zig ${report.zigVersion}, ${report.arch}-${report.os})`
);
console.log("=".repeat(118));
console.log(
  `${"Suite".padEnd(18)} ${"Benchmark".padEnd(40)} ${"p50".padStart(12)} ${"p95".padStart(12)} ${"ops/s".padStart(11)} ${"vs baseline".padStart(20)}`
);
console.log("-".repeat(118));
for (const r of rows) {
  console.log(
    `${r.suite.padEnd(18)} ${r.name.padEnd(40)} ${formatDuration(r.p50_ns).padStart(12)} ${formatDuration(r.p95_ns).padStart(12)} ${formatOps(r.ops_per_sec).padStart(11)} ${r.delta.padStart(20)}`
  );
}
console.log("=".repeat(118));

if (outJsonPath) {
  fs.mkdirSync(path.dirname(outJsonPath), { recursive: true });
  fs.writeFileSync(outJsonPath, `${JSON.stringify(report, null, 2)}\n`);
}

if (outMdPath) {
  fs.mkdirSync(path.dirname(outMdPath), { recursive: true });
  const md = [
    `# ZEVM Performance Benchmarks`,
    ``,
    `- **Suites:** ${report.suiteCount} | **Benchmarks:** ${report.benchmarkCount} | **Optimize:** \`${report.optimize}\` | **Zig:** \`${report.zigVersion}\` | **Host:** \`${report.arch}-${report.os}\``,
    ``,
    `| Suite | Benchmark | p50 | p95 | ops/s | vs baseline |`,
    `| --- | --- | ---: | ---: | ---: | ---: |`,
    ...rows.map(
      (r) =>
        `| \`${r.suite}\` | \`${r.name}\` | ${formatDuration(r.p50_ns)} | ${formatDuration(r.p95_ns)} | ${formatOps(r.ops_per_sec)} | ${r.delta} |`
    ),
    ``,
  ].join("\n");
  fs.writeFileSync(outMdPath, md);
}

if (emitArtifactsDir) {
  fs.mkdirSync(emitArtifactsDir, { recursive: true });
  const issues = [];
  let seq = 1;
  for (const r of rows) {
    if (r.delta_pct !== null && r.delta_pct >= 10) {
      issues.push({
        id: `MB-${String(seq++).padStart(3, "0")}`,
        severity: r.delta_pct >= 25 ? "high" : "medium",
        category: "microbench_regression",
        suite: r.suite,
        benchmark: r.name,
        metric: `${formatDuration(r.baseline_p50_ns)} -> ${formatDuration(r.p50_ns)} (+${r.delta_pct.toFixed(1)}%)`,
        reproCmd: `zig build bench-${r.suite} -Doptimize=ReleaseFast -- --filter ${r.name}`,
      });
    }
    if (r.cv_pct !== null && r.cv_pct >= 15) {
      issues.push({
        id: `MB-${String(seq++).padStart(3, "0")}`,
        severity: "low",
        category: "high_variance",
        suite: r.suite,
        benchmark: r.name,
        metric: `CV=${r.cv_pct.toFixed(1)}%, p50=${formatDuration(r.p50_ns)}, p95=${formatDuration(r.p95_ns)}`,
        reproCmd: `zig build bench-${r.suite} -Doptimize=ReleaseFast -- --filter ${r.name} --samples 50`,
      });
    } else if (r.p50_ns > 0 && r.p95_ns / r.p50_ns >= 1.8) {
      issues.push({
        id: `MB-${String(seq++).padStart(3, "0")}`,
        severity: "low",
        category: "tail_latency_spike",
        suite: r.suite,
        benchmark: r.name,
        metric: `p95/p50=${(r.p95_ns / r.p50_ns).toFixed(2)}x (${formatDuration(r.p95_ns)} vs ${formatDuration(r.p50_ns)})`,
        reproCmd: `zig build bench-${r.suite} -Doptimize=ReleaseFast -- --filter ${r.name} --samples 50`,
      });
    }
  }
  const artifactPayload = {
    schemaVersion: "zevm-microbench-debug.v1",
    generatedAt: new Date().toISOString(),
    environment: { arch: report.arch, os: report.os, optimize: report.optimize, zigVersion: report.zigVersion },
    warnings,
    missingSuites,
    missingMetrics,
    issueCount: issues.length,
    issues,
    rows,
  };
  fs.writeFileSync(path.join(emitArtifactsDir, "microbench-debug.json"), JSON.stringify(artifactPayload, null, 2) + "\n");
  fs.writeFileSync(path.join(emitArtifactsDir, "microbench-issues.json"), JSON.stringify({ generatedAt: artifactPayload.generatedAt, count: issues.length, issues }, null, 2) + "\n");
  const llms = [
    "# ZEVM Microbenchmark Debug & Regression Index (Agent Artifact)",
    "",
    `Suites: ${report.suiteCount} | Benchmarks: ${report.benchmarkCount} | Optimize: ${report.optimize} | Zig: ${report.zigVersion} | Host: ${report.arch}-${report.os}`,
    `Flagged issues: ${issues.length}`,
    "",
    ...issues.map((i) => `- [${i.severity.toUpperCase()}] ${i.id} (${i.category}) ${i.suite}/${i.benchmark}: ${i.metric} | Repro: \`${i.reproCmd}\``),
    "",
  ].join("\n");
  fs.writeFileSync(path.join(emitArtifactsDir, "microbench-llms.txt"), llms);
}

if (updateBaseline) {
  fs.mkdirSync(path.dirname(baselinePath), { recursive: true });
  fs.writeFileSync(baselinePath, `${JSON.stringify(report, null, 2)}\n`);
  console.log(`Updated baseline: ${baselinePath}`);
}

if (regressions.length > 0) {
  console.error(`\nDetected ${regressions.length} regression(s) exceeding +${failRegressionPct}%:`);
  for (const reg of regressions) {
    console.error(
      `  - ${reg.suite}/${reg.name}: ${formatDuration(reg.prevNs)} -> ${formatDuration(reg.curNs)} (+${reg.deltaPct.toFixed(1)}%)`
    );
  }
  process.exit(1);
}
