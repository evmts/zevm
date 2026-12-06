/**
 * ZEVM Cross-Client Benchmark Observability, Stage-Telemetry Attribution,
 * Parity Failure Reproducer & Agent Debug Artifact Builder.
 */
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import {
  analyzeBytecode,
  buildGitHubIssueMarkdown,
  diffBytecodes,
  diffExecutionOutputs,
  fmtNsShort,
} from "./debug_core.mjs";

const STAGE_LABELS = {
  stateReplay: "State Replay / Prestate Load",
  txDecode: "RLP Transaction Decoding",
  sigRecovery: "secp256k1 Sender Signature Recovery",
  evmExec: "EVM Bytecode & Precompile Execution",
  hostState: "Host State / DB Read-Write Overhead",
  receiptsRoot: "Receipts MPT Root Computation",
  storageRoots: "Per-Account Storage MPT Roots",
  stateRoot: "Global State MPT Root Computation",
  txsRoot: "Transactions MPT Root Computation",
  persist: "Disk Persistence (LSM / WAL / fsync)",
};

const STAGE_OPTIMIZATION_HINTS = {
  evmExec: "Hot inside EVM execution or precompiles (ecrecover/modexp/bn254). Inspect contract bytecode disassembly, JIT/fusion coverage, and native crypto assembly.",
  sigRecovery: "secp256k1 sender recovery dominates block import. Check parallel sender recovery thread pool and libsecp256k1 assembly acceleration.",
  stateRoot: "Global State Trie root hashing dominates. Check PathTrie dirty-node batching, parallel branch hashing, and FlatDB inline leaf reads.",
  storageRoots: "Storage trie recomputation dominates. Check incremental dirty-slot tracking and parallel per-account storage root hashing.",
  receiptsRoot: "Receipts trie & bloom construction dominates. Check pooled RLP buffers and bloom SIMD.",
  hostState: "State DB lookups / overlay hashing dominate. Check flat_lsm block cache hit rate and hot-slot caching.",
  persist: "Disk WAL/LSM flush & fsync dominates. Compare FCU vs newPayload split and check NVMe batching / compaction throttling.",
  txDecode: "RLP transaction decoding overhead. Check zero-copy decoder and batch pre-allocation.",
};

/**
 * Analyze all deployed benchmark contracts from a genesis.json allocation map.
 */
export function analyzeGenesisContracts(genesis) {
  const contracts = [];
  for (const [addrRaw, acct] of Object.entries(genesis?.alloc || {})) {
    const code = acct?.code;
    if (!code || code === "0x" || code.length <= 2) continue;
    const analysis = analyzeBytecode(code, {
      storageSlots: Object.keys(acct.storage || {}).length,
    });
    const addr = addrRaw.startsWith("0x") ? addrRaw : `0x${addrRaw}`;
    contracts.push({
      address: addr,
      bytesLen: analysis.bytesLen,
      fingerprint: analysis.fingerprint,
      totalOps: analysis.totalOps,
      fusedDispatches: analysis.fusedDispatches,
      dispatchReductionPct: analysis.dispatchReductionPct,
      basicBlocks: analysis.basicBlocks,
      loopCount: analysis.loopCount,
      loopProfiles: analysis.loopProfiles,
      precompileCalls: analysis.precompileCalls,
      categoryShares: analysis.categoryShares,
      topOpcodes: analysis.topOpcodes,
      jitProfile: analysis.jitProfile,
      bottleneck: analysis.bottleneck,
      disassemblyPreview: analysis._disassembly.instructions.slice(0, 80).map((ins) => ({
        pc: ins.pc,
        op: ins.name,
        imm: ins.immHex ? `0x${ins.immHex}` : null,
        fusion: ins.fusion?.pattern || null,
        isBackEdge: ins.isBackEdge || false,
        precompile: ins.precompileTarget?.name || null,
      })),
    });
  }
  return contracts;
}

/**
 * Extract per-block stage attribution from a ZEVM profiled run (`zevm-profile` / `zevm-flat-profile`).
 */
export function extractZevmStageBreakdown(blockResult) {
  const s = blockResult?.telemetry?.summary?.stagesNs;
  const c = blockResult?.telemetry?.summary?.counters || {};
  if (!s || !(s.total > 0)) return null;
  const stages = [];
  let sumMeasured = 0;
  for (const [key, label] of Object.entries(STAGE_LABELS)) {
    const ns = Number(s[key] || 0);
    sumMeasured += ns;
    if (ns <= 0) continue;
    stages.push({
      stage: key,
      label,
      ns,
      ms: Number((ns / 1e6).toFixed(3)),
      pct: Number(((ns * 100) / s.total).toFixed(1)),
      hint: STAGE_OPTIMIZATION_HINTS[key] || "",
    });
  }
  const unattributedNs = Math.max(0, Number(s.total) - sumMeasured);
  if (unattributedNs > s.total * 0.1) {
    const evmMissing = Number(s.evmExec || 0) === 0;
    stages.push({
      stage: evmMissing ? "uninstrumentedEvmExec" : "unattributed",
      label: evmMissing
        ? "EVM Execution & Uninstrumented Core (evmExec counter=0)"
        : "Unattributed / Parallel Wait Overhead",
      ns: unattributedNs,
      ms: Number((unattributedNs / 1e6).toFixed(3)),
      pct: Number(((unattributedNs * 100) / s.total).toFixed(1)),
      hint: evmMissing
        ? "Note: evmExec telemetry stage reported 0 ns in this build; remaining wall time is EVM/precompile execution + per-tx overhead. Wire evmExec timing in fullnode block_commit for granular attribution."
        : "Remaining wall time outside named telemetry stages (lock wait, thread sync, or uninstrumented paths).",
    });
  }
  stages.sort((a, b) => b.ns - a.ns);
  const dominant = stages[0] || null;
  return {
    totalMs: Number((s.total / 1e6).toFixed(3)),
    dominantStage: dominant?.stage || null,
    dominantLabel: dominant?.label || null,
    dominantPct: dominant?.pct || 0,
    optimizationHint: dominant?.hint || "",
    stages,
    counters: {
      evmCreated: c.evmCreated ?? null,
      evmReused: c.evmReused ?? null,
      blocksRecorded: blockResult.telemetry?.totalBlocksRecorded ?? null,
    },
  };
}

/**
 * Analyze a cross-client Engine API result JSON (`disk-r3.json`, `cross-client-latest.json`, etc.)
 * producing pairwise client diffs, stage bottlenecks, anomalies/issues, and evidence-grounded
 * "why" explanations for every workload.
 */
export function analyzeCrossClientResult(resultJson, options = {}) {
  const runs = resultJson?.runs || [];
  const nonProfile = runs.filter((r) => !String(r.key || "").endsWith("-profile"));
  const profileRun = runs.find((r) => String(r.key || "").endsWith("-profile")) || null;
  const workloadNames = nonProfile[0]?.blocks?.slice(1)?.map((b) => b.name) || [];

  const workloads = [];
  const issues = [];
  let seq = 1;
  const pushIssue = (item) => issues.push({ id: `XC-${String(seq++).padStart(3, "0")}`, ...item });

  // Check host load average noise
  const startLoad1 = resultJson?.loadavgStart?.[0] ?? null;
  const cpus = resultJson?.cpus ?? null;
  if (startLoad1 !== null && cpus && startLoad1 > cpus * 0.5) {
    pushIssue({
      severity: "medium",
      category: "host_load_noise",
      title: `High host load average during benchmark (${startLoad1.toFixed(1)} on ${cpus} CPUs)`,
      workload: "all",
      client: "host",
      metric: `loadavg=${(resultJson.loadavgStart || []).map((v) => v.toFixed(1)).join("/")}`,
      why: "High concurrent host load increases round-to-round spread (min/max variance) and distorts multi-threaded clients like Reth/Nethermind/ZEVM.",
      reproCmd: "node bench/cross-client/engine_gas_bench.mjs --max-load=4 --rounds=3",
    });
  }

  for (const wName of workloadNames) {
    const clients = [];
    for (const run of nonProfile) {
      const b = (run.blocks || []).find((x) => x.name === wName);
      if (!b) continue;
      const npSpread = b.newPayloadMsSpread || { median: b.newPayloadMs, min: b.newPayloadMs, max: b.newPayloadMs };
      const totSpread = b.totalMsSpread || { median: b.totalMs, min: b.totalMs, max: b.totalMs };
      const npMgas = b.gasUsed / (npSpread.median * 1000);
      const totMgas = b.gasUsed / (totSpread.median * 1000);
      const spreadRatio = npSpread.min > 0 ? npSpread.max / npSpread.min : 1;
      clients.push({
        key: run.key,
        client: run.client,
        storage: run.storage || resultJson.storageMode || "unknown",
        version: run.version || "unknown",
        newPayloadMs: Number(npSpread.median.toFixed(2)),
        newPayloadMinMs: Number(npSpread.min.toFixed(2)),
        newPayloadMaxMs: Number(npSpread.max.toFixed(2)),
        fcuMs: Number((b.fcuMs ?? 0).toFixed(2)),
        totalMs: Number(totSpread.median.toFixed(2)),
        newPayloadMgasS: Number(npMgas.toFixed(1)),
        endToEndMgasS: Number(totMgas.toFixed(1)),
        spreadRatio: Number(spreadRatio.toFixed(2)),
      });
      if (spreadRatio >= 2.2) {
        pushIssue({
          severity: "low",
          category: "high_variance",
          title: `High round spread (${spreadRatio.toFixed(1)}×) for ${run.client} on ${wName}`,
          workload: wName,
          client: run.key,
          metric: `min=${npSpread.min.toFixed(1)}ms, median=${npSpread.median.toFixed(1)}ms, max=${npSpread.max.toFixed(1)}ms`,
          why: "Large min-to-max spread suggests background GC/compaction, page-cache state, or host CPU contention.",
          reproCmd: `node bench/cross-client/engine_gas_bench.mjs --clients=${run.key} --rounds=3 --max-load=4`,
        });
      }
    }

    clients.sort((a, b) => b.newPayloadMgasS - a.newPayloadMgasS);
    const fastest = clients[0] || null;
    const slowest = clients[clients.length - 1] || null;
    const zevmFlat = clients.find((c) => c.key.includes("zevm-flat")) || clients.find((c) => c.key.includes("zevm"));
    const reth = clients.find((c) => c.key === "reth");
    const geth = clients.find((c) => c.key === "geth");
    const nethermind = clients.find((c) => c.key === "nethermind");

    const profBlock = profileRun?.blocks?.find((b) => b.name === wName) || null;
    const stageBreakdown = extractZevmStageBreakdown(profBlock);

    // Flag ZEVM speed gaps against fastest peer
    if (zevmFlat && fastest && zevmFlat.key !== fastest.key) {
      const gap = fastest.newPayloadMgasS / Math.max(0.1, zevmFlat.newPayloadMgasS);
      if (gap >= 1.5) {
        pushIssue({
          severity: gap >= 2.2 ? "high" : "medium",
          category: "speed_outlier",
          title: `${zevmFlat.client} trails ${fastest.client} by ${gap.toFixed(2)}× on ${wName}`,
          workload: wName,
          client: zevmFlat.key,
          compareClient: fastest.key,
          metric: `${zevmFlat.newPayloadMgasS} vs ${fastest.newPayloadMgasS} MGas/s (${zevmFlat.newPayloadMs}ms vs ${fastest.newPayloadMs}ms)`,
          why: stageBreakdown
            ? `ZEVM profiler shows ${stageBreakdown.dominantLabel} consumes ${stageBreakdown.dominantPct}% of block time (${stageBreakdown.totalMs} ms). ${stageBreakdown.optimizationHint}`
            : `Inspect Engine API stage breakdown with --clients=${zevmFlat.key},zevm-profile.`,
          reproCmd: `node bench/cross-client/engine_gas_bench.mjs --clients=${zevmFlat.key},${fastest.key},zevm-profile --storage=${resultJson.storageMode || "disk"} --rounds=3`,
        });
      }
    }

    // Check FCU / persistence overhead (FCU > 25% of totalMs)
    for (const c of clients) {
      if (c.totalMs > 5 && c.fcuMs / c.totalMs >= 0.3) {
        pushIssue({
          severity: "medium",
          category: "fcu_persistence_overhead",
          title: `High forkchoiceUpdated/commit share (${Math.round((c.fcuMs / c.totalMs) * 100)}%) on ${c.client} / ${wName}`,
          workload: wName,
          client: c.key,
          metric: `FCU=${c.fcuMs}ms out of ${c.totalMs}ms total (newPayload=${c.newPayloadMs}ms)`,
          why: "Significant time is spent in canonical head commit, persistence fsync, or post-execution trie flush during engine_forkchoiceUpdatedV3.",
          reproCmd: `node bench/cross-client/engine_gas_bench.mjs --clients=${c.key} --storage=${c.storage}`,
        });
      }
    }

    const sampleBlock = nonProfile[0]?.blocks?.find((x) => x.name === wName) || {};
    const whySummary = buildCrossClientWhy({ wName, fastest, slowest, zevmFlat, reth, geth, nethermind, stageBreakdown });

    workloads.push({
      name: wName,
      phase: sampleBlock.phase || "pre-restart",
      gasUsed: sampleBlock.gasUsed || 0,
      txCount: sampleBlock.txCount || 0,
      fastest: fastest ? { client: fastest.client, key: fastest.key, mgas: fastest.newPayloadMgasS, ms: fastest.newPayloadMs } : null,
      slowest: slowest ? { client: slowest.client, key: slowest.key, mgas: slowest.newPayloadMgasS, ms: slowest.newPayloadMs } : null,
      zevmVsReth: zevmFlat && reth ? Number((zevmFlat.newPayloadMgasS / Math.max(0.1, reth.newPayloadMgasS)).toFixed(2)) : null,
      zevmVsGeth: zevmFlat && geth ? Number((zevmFlat.newPayloadMgasS / Math.max(0.1, geth.newPayloadMgasS)).toFixed(2)) : null,
      zevmVsNethermind: zevmFlat && nethermind ? Number((zevmFlat.newPayloadMgasS / Math.max(0.1, nethermind.newPayloadMgasS)).toFixed(2)) : null,
      clients,
      zevmStageBreakdown: stageBreakdown,
      whyExplanation: whySummary,
    });
  }

  // Check cold restart durability issues
  for (const run of nonProfile) {
    if (run.restart && run.restart.blocksLost > 0) {
      pushIssue({
        severity: "critical",
        category: "durability_loss",
        title: `${run.client} lost ${run.restart.blocksLost} block(s) across cold restart`,
        workload: "cold_restart",
        client: run.key,
        metric: `blocksLost=${run.restart.blocksLost}, readyMs=${run.restart.readyMs}`,
        why: "A block previously acknowledged as VALID was missing after graceful stop + page-cache drop + reopen.",
        reproCmd: `node bench/cross-client/engine_gas_bench.mjs --clients=${run.key} --storage=disk --restart-after=${resultJson.restartAfter || "storage_cold_1200slots"}`,
      });
    }
  }

  return {
    schemaVersion: "zevm-cross-client-debug.v1",
    generatedAt: new Date().toISOString(),
    sourceTimestamp: resultJson.timestamp || null,
    environment: {
      arch: resultJson.arch,
      platform: resultJson.platform,
      cpus: resultJson.cpus,
      cpuModel: resultJson.cpuModel,
      storageMode: resultJson.storageMode,
      rounds: resultJson.rounds,
      extraAccounts: resultJson.extraAccounts,
      extraHolders: resultJson.extraHolders,
      loadavgStart: resultJson.loadavgStart,
      loadavgEnd: resultJson.loadavgEnd,
    },
    contracts: options.genesis ? analyzeGenesisContracts(options.genesis) : (resultJson.workloadBytecodeDebug || []),
    workloads,
    issues,
  };
}

function buildCrossClientWhy({ wName, fastest, slowest, zevmFlat, reth, geth, nethermind, stageBreakdown }) {
  const parts = [];
  if (fastest && slowest) {
    const spread = fastest.newPayloadMgasS / Math.max(0.1, slowest.newPayloadMgasS);
    parts.push(
      `${fastest.client} leads ${wName} at ${fastest.newPayloadMgasS} MGas/s (${fastest.newPayloadMs} ms), ${spread.toFixed(2)}× ahead of ${slowest.client} (${slowest.newPayloadMgasS} MGas/s).`,
    );
  }
  if (stageBreakdown?.dominantLabel) {
    const top2 = stageBreakdown.stages
      .slice(0, 2)
      .map((s) => `${s.label} (${s.pct}%)`)
      .join(" + ");
    parts.push(`ZEVM per-stage profiler attributes ${wName} primarily to ${top2}. ${stageBreakdown.optimizationHint}`);
  }
  if (zevmFlat && reth && zevmFlat.key !== reth.key) {
    const r = zevmFlat.newPayloadMgasS / Math.max(0.1, reth.newPayloadMgasS);
    parts.push(
      r >= 1
        ? `${zevmFlat.client} beats Reth by ${r.toFixed(2)}× (${zevmFlat.newPayloadMgasS} vs ${reth.newPayloadMgasS} MGas/s).`
        : `${zevmFlat.client} is ${(1 / r).toFixed(2)}× slower than Reth (${zevmFlat.newPayloadMgasS} vs ${reth.newPayloadMgasS} MGas/s; note Reth runs parallel prewarming + precompile caching unless --disable-prewarming is set).`,
    );
  }
  if (nethermind && wName.startsWith("precompile_")) {
    parts.push("Precompile-heavy blocks are governed by native crypto assembly (libsecp256k1/GMP/BLST) and parallel prewarming rather than EVM opcode dispatch.");
  }
  return parts.join(" ");
}

/**
 * Write a complete consensus/parity failure reproducer bundle when a client
 * returns INVALID or diverges on genesisHash / blockHash / stateRoot.
 */
export function writeCrossClientFailureArtifact(artifactsDir, failure) {
  const issuesDir = path.join(artifactsDir, "issues");
  fs.mkdirSync(issuesDir, { recursive: true });
  const slug = `${Date.now()}-${String(failure.client || "client").replace(/[^a-z0-9_-]/gi, "_")}-${String(failure.workload || "block").replace(/[^a-z0-9_-]/gi, "_")}`;
  const jsonPath = path.join(issuesDir, `${slug}.json`);
  const mdPath = path.join(issuesDir, `${slug}.md`);

  const payload = {
    schemaVersion: "zevm-bench-failure.v1",
    timestamp: new Date().toISOString(),
    ...failure,
    diff:
      failure.expected && failure.actual
        ? {
            expected: failure.expected,
            actual: failure.actual,
            parityDiff:
              failure.expected.output_hex || failure.actual.output_hex
                ? diffExecutionOutputs(failure.actual, failure.expected)
                : null,
          }
        : null,
  };
  fs.writeFileSync(jsonPath, JSON.stringify(payload, null, 2) + "\n");

  const md = buildGitHubIssueMarkdown({
    title: `Consensus / Benchmark Failure: ${failure.client} on ${failure.workload}`,
    issue: {
      severity: "critical",
      category: failure.category || "consensus_mismatch",
      workload: failure.workload,
      engine: failure.client,
      metric: failure.reason,
      why: `Expected ${JSON.stringify(failure.expected)} but got ${JSON.stringify(failure.actual)}. Full artifact saved at ${jsonPath}.`,
      reproCmd: failure.reproCmd || `node bench/cross-client/engine_gas_bench.mjs --clients=${failure.client}`,
    },
    environment: failure.environment,
  });
  fs.writeFileSync(mdPath, md + "\n");
  return { jsonPath, mdPath };
}

/**
 * Emit agent-readable JSON + llms.txt debug artifacts for cross-client results.
 */
export function writeCrossClientDebugArtifacts(artifactsDir, debugReport) {
  fs.mkdirSync(artifactsDir, { recursive: true });
  const jsonPath = path.join(artifactsDir, "cross-client-debug.json");
  const llmsPath = path.join(artifactsDir, "cross-client-llms.txt");
  const issuesPath = path.join(artifactsDir, "cross-client-issues.json");

  fs.writeFileSync(jsonPath, JSON.stringify(debugReport, null, 2) + "\n");
  fs.writeFileSync(issuesPath, JSON.stringify({ generatedAt: debugReport.generatedAt, count: debugReport.issues.length, issues: debugReport.issues }, null, 2) + "\n");

  const lines = [
    "# ZEVM Cross-Client Benchmark Debug & Observability Index (Agent Artifact)",
    "",
    `Generated: ${debugReport.generatedAt}`,
    `Environment: ${debugReport.environment.arch}/${debugReport.environment.platform} · ${debugReport.environment.cpus} CPUs · storage=${debugReport.environment.storageMode} · rounds=${debugReport.environment.rounds}`,
    `Artifacts: cross-client-debug.json | cross-client-issues.json`,
    "",
    `## Flagged Issues & Optimization Opportunities (${debugReport.issues.length})`,
    ...debugReport.issues.map(
      (i) => `- [${i.severity.toUpperCase()}] (${i.id} · ${i.category}) ${i.title} — ${i.metric} | Why: ${i.why} | Repro: \`${i.reproCmd}\``,
    ),
    "",
    "## Per-Workload Speed & Stage Attribution",
    ...debugReport.workloads.map((w) => {
      const top = w.fastest ? `${w.fastest.client} ${w.fastest.mgas} MGas/s` : "n/a";
      const stage = w.zevmStageBreakdown
        ? ` | ZEVM dominant stage: ${w.zevmStageBreakdown.dominantLabel} (${w.zevmStageBreakdown.dominantPct}%)`
        : "";
      return `- \`${w.name}\` (${(w.gasUsed / 1e6).toFixed(1)}M gas, ${w.txCount} txs): leader=${top}${stage}\n  Why: ${w.whyExplanation}`;
    }),
    "",
  ];
  fs.writeFileSync(llmsPath, lines.join("\n"));
  return { jsonPath, issuesPath, llmsPath };
}

export { analyzeBytecode, diffBytecodes, diffExecutionOutputs, fmtNsShort };
