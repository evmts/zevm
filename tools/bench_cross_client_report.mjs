#!/usr/bin/env node
// Renders bench/cross-client/engine_gas_bench.mjs result files as Markdown tables.
//
// Every number is the median of the recorded rounds with the min-max spread beside it, and every
// client column carries its storage label (in-RAM or on-disk) so the two are never mixed silently.
//
// Usage:
//   node tools/bench_cross_client_report.mjs <results.json> [more.json ...] [--out report.md]

import fs from "node:fs";
import path from "node:path";
import { analyzeCrossClientResult, writeCrossClientDebugArtifacts } from "../bench/lib/client_debug.mjs";

const argv = process.argv.slice(2);
const inputs = [];
let outPath = null;
let emitArtifactsDir = null;
for (let i = 0; i < argv.length; i += 1) {
  if (argv[i] === "--out") outPath = argv[++i];
  else if (argv[i] === "--emit-artifacts") emitArtifactsDir = argv[++i];
  else inputs.push(argv[i]);
}
if (inputs.length === 0) {
  console.error("usage: node tools/bench_cross_client_report.mjs <results.json> [more.json ...] [--out report.md] [--emit-artifacts <dir>]");
  process.exit(2);
}

const fmtMs = (v) => (v >= 100 ? v.toFixed(0) : v.toFixed(1));
const fmtLoad = (l) => l.map((v) => v.toFixed(1)).join(" / ");

function spreadOf(block, key) {
  const s = block[`${key}Spread`];
  if (s) return s;
  return { median: block[key], min: block[key], max: block[key], samples: [block[key]] };
}

function clientHeader(run) {
  return `${run.client} [${run.storage ?? "unlabeled"}]`;
}

function engineTable(result, key, title) {
  const runs = result.runs.filter((r) => !r.key.endsWith("-profile"));
  if (runs.length === 0) return [];
  const names = runs[0].blocks.slice(1).map((b) => b.name);
  const lines = [
    `#### ${title}`,
    "",
    "Cell: MGas/s at the median, then median ms and (min-max ms) across rounds. Higher MGas/s is better.",
    "",
    `| Workload | Phase | Gas | Txs | ${runs.map(clientHeader).join(" | ")} |`,
    `|---|---|---:|---:|${runs.map(() => "---:").join("|")}|`,
  ];
  for (const name of names) {
    const sample = runs[0].blocks.find((b) => b.name === name);
    const cells = runs.map((run) => {
      const block = run.blocks.find((b) => b.name === name);
      const s = spreadOf(block, key);
      const mgas = block.gasUsed / (s.median * 1000);
      return `**${mgas.toFixed(0)}** · ${fmtMs(s.median)} ms (${fmtMs(s.min)}-${fmtMs(s.max)})`;
    });
    lines.push(
      `| \`${name}\` | ${sample.phase ?? "pre-restart"} | ${(sample.gasUsed / 1e6).toFixed(1)}M | ${sample.txCount} | ${cells.join(" | ")} |`,
    );
  }
  lines.push("");
  return lines;
}

function restartTable(result) {
  const runs = result.runs.filter((r) => r.restart);
  if (runs.length === 0) return [];
  const mib = (v) => (v == null ? "n/a" : `${(v / (1024 * 1024)).toFixed(1)} MiB`);
  const lines = [
    `#### Cold restart after \`${result.restartAfter}\``,
    "",
    "Ready = process start until JSON-RPC answers on the reopened data directory (median, min-max).",
    "Blocks lost = blocks the client had answered VALID for and no longer had after a graceful stop.",
    "",
    "| Client | Data location | Page cache dropped | Graceful stop | Ready after restart | Blocks lost | Data size at stop |",
    "|---|---|---|---:|---:|---:|---:|",
  ];
  for (const run of runs) {
    const r = run.restart;
    const ready = r.readyMsSpread ?? { median: r.readyMs, min: r.readyMs, max: r.readyMs };
    const lost = (r.blocksLostSamples ?? [r.blocksLost]).join(", ");
    lines.push(
      `| ${run.client} | ${run.dataLocation} | ${r.pageCacheDropped ? "yes" : "no"} | ${fmtMs(r.stopMs)} ms | ` +
        `${fmtMs(ready.median)} ms (${fmtMs(ready.min)}-${fmtMs(ready.max)}) | ${lost} | ${mib(r.dataBytes)} |`,
    );
  }
  lines.push("");
  return lines;
}

function rpcTable(result) {
  const runs = result.runs.filter((r) => r.rpc && Object.keys(r.rpc).length > 0);
  if (runs.length === 0) return [];
  const methods = Object.keys(runs[0].rpc);
  const lines = [
    "#### JSON-RPC concurrent load (8 keep-alive connections)",
    "",
    "Cell: median requests per second (min-max across rounds), then median p50 latency.",
    "",
    `| Method | ${runs.map(clientHeader).join(" | ")} |`,
    `|---|${runs.map(() => "---:").join("|")}|`,
  ];
  for (const method of methods) {
    const cells = runs.map((run) => {
      const s = run.rpc[method];
      if (!s) return "-";
      const sp = s.rpsSpread ?? { min: s.rps, max: s.rps };
      return `**${s.rps.toLocaleString("en-US")}** (${Math.round(sp.min).toLocaleString("en-US")}-${Math.round(sp.max).toLocaleString("en-US")}) · ${Math.round(s.p50Us)} µs`;
    });
    lines.push(`| \`${method}\` | ${cells.join(" | ")} |`);
  }
  lines.push("");
  return lines;
}

function loadTable(result) {
  const lines = [
    "#### Clients, versions, and machine load per round",
    "",
    "Load is the host 1 / 5 / 15 minute load average when each round started.",
    "",
    "| Client | Storage | Version | Rounds | Load at round start |",
    "|---|---|---|---:|---|",
  ];
  for (const run of result.runs) {
    const rounds = Array.isArray(run.loadavg) ? run.loadavg : [run.loadavg].filter(Boolean);
    const loads = rounds.map((l) => l.start[0].toFixed(1)).join(", ");
    lines.push(
      `| ${run.client} | ${run.storage ?? "unlabeled"} (${run.dataLocation ?? "n/a"}) | ${run.clientVersion ?? "n/a"} | ${run.rounds ?? 1} | ${loads} |`,
    );
  }
  lines.push("");
  return lines;
}

function telemetryTable(result) {
  const runs = result.runs.filter((r) => r.key.endsWith("-profile"));
  if (runs.length === 0) return [];
  const stages = ["stateReplay", "sigRecovery", "evmExec", "hostState", "txsRoot", "receiptsRoot", "storageRoots", "stateRoot", "persist"];
  const lines = [];
  for (const run of runs) {
    lines.push(
      `#### ${run.client} stage breakdown (\`zevm_telemetry\`, first profiled round)`,
      "",
      "Milliseconds inside `engine_newPayloadV3` block import. Stages are not exclusive of worker threads.",
      "",
      `| Workload | Total | ${stages.join(" | ")} |`,
      `|---|---:|${stages.map(() => "---:").join("|")}|`,
    );
    for (const block of run.blocks.slice(1)) {
      const s = block.telemetry?.summary?.stagesNs;
      if (!s || !s.total) continue;
      lines.push(`| \`${block.name}\` | ${(s.total / 1e6).toFixed(1)} | ${stages.map((k) => ((s[k] ?? 0) / 1e6).toFixed(1)).join(" | ")} |`);
    }
    lines.push("");
  }
  return lines;
}

const out = [];
for (const input of inputs) {
  const result = JSON.parse(fs.readFileSync(input, "utf8"));
  const mode = result.storageMode ?? "ram";
  out.push(`### ${input}`);
  out.push("");
  out.push(
    `Recorded ${result.timestamp} · ${result.arch}/${result.platform ?? "?"} · ${result.cpus} CPUs · ` +
      `storage mode \`${mode}\` · ${result.rounds ?? 1} rounds per client · ` +
      `prestate ${result.extraAccounts ?? 0} extra accounts, ${result.extraHolders ?? 0} extra token holders · ` +
      `load average at start ${result.loadavgStart ? fmtLoad(result.loadavgStart) : "n/a"}, at end ${result.loadavgEnd ? fmtLoad(result.loadavgEnd) : "n/a"}.`,
  );
  out.push("");
  out.push(...loadTable(result));
  out.push(...engineTable(result, "newPayloadMs", "`engine_newPayloadV3` only"));
  out.push(...engineTable(result, "totalMs", "`engine_newPayloadV3` + `engine_forkchoiceUpdatedV3`"));
  out.push(...restartTable(result));
  out.push(...rpcTable(result));
  out.push(...telemetryTable(result));

  const debugReport = analyzeCrossClientResult(result);
  if (debugReport.workloads.length > 0) {
    out.push("#### Why Each Client Performs Where It Does (Stage & Bottleneck Attribution)", "");
    for (const w of debugReport.workloads) {
      out.push(`- **\`${w.name}\`**: ${w.whyExplanation}`);
    }
    out.push("");
  }
  if (debugReport.issues.length > 0) {
    out.push(`#### Flagged Benchmark Issues & Optimization Targets (${debugReport.issues.length})`, "");
    out.push("| ID | Severity | Category | Workload | Client | Observed | Diagnosis |");
    out.push("|---|---|---|---|---|---|---|");
    for (const iss of debugReport.issues) {
      out.push(`| \`${iss.id}\` | **${iss.severity.toUpperCase()}** | \`${iss.category}\` | \`${iss.workload}\` | \`${iss.client}\` | ${iss.metric} | ${iss.why} |`);
    }
    out.push("");
  }
  if (emitArtifactsDir) {
    const subDir = inputs.length === 1 ? emitArtifactsDir : path.join(emitArtifactsDir, path.basename(input, ".json"));
    writeCrossClientDebugArtifacts(subDir, debugReport);
  }
}

const text = out.join("\n");
if (outPath) fs.writeFileSync(outPath, text);
else process.stdout.write(text);
