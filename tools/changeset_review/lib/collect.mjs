/**
 * Deterministic Changeset Telemetry Collector (`changeset-telemetry.v1`).
 *
 * Combines VCS diffs, behavioral history, static import graph & blast radius,
 * before/after TigerStyle & cognitive complexity deltas, benchmark impact,
 * Uphill Lighthouse metrics, 4-layer formal verification, governance/CI impact,
 * and 7-axis risk assessment into one verifiable JSON bundle.
 */

import crypto from "node:crypto";
import path from "node:path";
import {
  analyzeSourceMetrics,
  buildRepoImportGraph,
  classifyFileCategory,
  classifySubsystem,
  computeBlastRadius,
  computeFunctionDiff,
  detectLanguage,
  findTestAndFuzzPairing,
  scanDiffHazards,
} from "./code_analysis.mjs";
import { loadReviewConfig } from "./config.mjs";
import { matchAnyGlob, normalizeRelPath } from "./glob.mjs";
import {
  collectArtifactFootprint,
  collectBenchmarkMetrics,
  collectFormalAndQualification,
  collectGovernanceAndCi,
  collectUphillMetrics,
  resolveTrustTier,
} from "./metrics.mjs";
import { computeRiskAssessment } from "./risk.mjs";
import {
  collectBehavioralHistory,
  detectVcsKind,
  getRawUnifiedDiff,
  listCommitsInRange,
  parseUnifiedDiff,
  readFileAtRev,
  resolveRange,
} from "./vcs.mjs";

export const TELEMETRY_SCHEMA_VERSION = "changeset-telemetry.v1";

export function collectChangesetTelemetry(
  repoRoot,
  {
    base = null,
    head = null,
    rev = null,
    configPath = null,
    trustMode = "auto",
    runUphill = false,
    runBenchmarks = false,
  } = {},
) {
  const startedAt = Date.now();
  const { config, configPath: resolvedConfigPath, source: configSource, warnings: configWarnings } = loadReviewConfig(
    repoRoot,
    configPath,
  );

  const vcs = detectVcsKind(repoRoot, config.repo?.vcs || "auto");
  const range = resolveRange(repoRoot, vcs, {
    base,
    head,
    rev,
    defaultBase: config.repo?.defaultBase || "main",
  });
  const commits = listCommitsInRange(repoRoot, vcs, range.base, range.head);
  const rawDiff = getRawUnifiedDiff(repoRoot, vcs, range.base, range.head);
  const diffFiles = parseUnifiedDiff(rawDiff);
  const diffDigest = crypto.createHash("sha256").update(rawDiff).digest("hex").slice(0, 16);

  const touchedPaths = diffFiles.map((f) => normalizeRelPath(f.path));
  const touchedSet = new Set(touchedPaths);

  // Build static import graph & compute blast radius
  const importGraph = buildRepoImportGraph(repoRoot);
  const blastRadius = computeBlastRadius(importGraph, diffFiles, config);

  // CodeScene behavioral history (churn, ownership, co-change coupling)
  const historyCfg = config.metrics?.history ?? {};
  const history = collectBehavioralHistory(repoRoot, vcs, range.base, touchedPaths, historyCfg);

  // Per-file before/after static analysis, TigerStyle deltas, perf hazards, test pairing
  const fileMetricsByPath = {};
  const enrichedFiles = [];
  const categoryTotals = { prod: 0, test: 0, bench: 0, formal: 0, docs: 0, "ci-config": 0, abi: 0, tooling: 0, other: 0 };
  const categoryLines = { prod: 0, test: 0, bench: 0, formal: 0, docs: 0, "ci-config": 0, abi: 0, tooling: 0, other: 0 };

  let totalAdditions = 0;
  let totalDeletions = 0;

  for (const df of diffFiles) {
    const rel = normalizeRelPath(df.path);
    const category = classifyFileCategory(rel);
    const subsystem = classifySubsystem(rel, config);
    const lang = detectLanguage(rel);

    totalAdditions += df.additions;
    totalDeletions += df.deletions;
    categoryTotals[category] = (categoryTotals[category] || 0) + 1;
    categoryLines[category] = (categoryLines[category] || 0) + df.additions + df.deletions;

    const shouldAnalyzeCode =
      !df.isBinary &&
      ["zig", "typescript", "javascript", "c", "rust", "go", "python", "lean"].includes(lang) &&
      df.additions + df.deletions < 15_000;

    let beforeMetrics = null;
    let afterMetrics = null;
    if (shouldAnalyzeCode) {
      const beforeText = df.status === "A" ? null : readFileAtRev(repoRoot, vcs, range.base, df.oldPath || rel);
      const afterText = df.status === "D" ? null : readFileAtRev(repoRoot, vcs, range.head, rel);
      beforeMetrics = analyzeSourceMetrics(beforeText, df.oldPath || rel, config);
      afterMetrics = analyzeSourceMetrics(afterText, rel, config);
    }

    fileMetricsByPath[rel] = { before: beforeMetrics, after: afterMetrics };

    const beforeForbiddenCount = beforeMetrics?.forbiddenHits?.length || 0;
    const afterForbiddenCount = afterMetrics?.forbiddenHits?.length || 0;
    const beforeHitKeys = new Set((beforeMetrics?.forbiddenHits ?? []).map((h) => `${h.ruleId}:${h.snippet}`));
    const newlyAddedForbidden = (afterMetrics?.forbiddenHits ?? []).filter(
      (h) => !beforeHitKeys.has(`${h.ruleId}:${h.snippet}`),
    );

    const healthDelta =
      afterMetrics || beforeMetrics
        ? {
            locBefore: beforeMetrics?.loc || 0,
            locAfter: afterMetrics?.loc || 0,
            locDelta: (afterMetrics?.loc || 0) - (beforeMetrics?.loc || 0),
            maxFnLinesBefore: beforeMetrics?.maxFnLines || 0,
            maxFnLinesAfter: afterMetrics?.maxFnLines || 0,
            maxFnLinesDelta: (afterMetrics?.maxFnLines || 0) - (beforeMetrics?.maxFnLines || 0),
            complexityBefore: beforeMetrics?.cognitiveComplexity || 0,
            complexityAfter: afterMetrics?.cognitiveComplexity || 0,
            complexityDelta: (afterMetrics?.cognitiveComplexity || 0) - (beforeMetrics?.cognitiveComplexity || 0),
            maxNestingBefore: beforeMetrics?.maxNestingDepth || 0,
            maxNestingAfter: afterMetrics?.maxNestingDepth || 0,
            longLinesBefore: beforeMetrics?.longLines || 0,
            longLinesAfter: afterMetrics?.longLines || 0,
            longLinesDelta: (afterMetrics?.longLines || 0) - (beforeMetrics?.longLines || 0),
            assertionBefore: beforeMetrics?.assertionCount || 0,
            assertionAfter: afterMetrics?.assertionCount || 0,
            assertionDelta: (afterMetrics?.assertionCount || 0) - (beforeMetrics?.assertionCount || 0),
            assertionDensityAfter: afterMetrics?.assertionDensityPerKloc || 0,
            privateAliasBefore: beforeMetrics?.privateImportAliases || 0,
            privateAliasAfter: afterMetrics?.privateImportAliases || 0,
            privateAliasDelta: (afterMetrics?.privateImportAliases || 0) - (beforeMetrics?.privateImportAliases || 0),
            inlineTestBefore: beforeMetrics?.inlineTestCount || 0,
            inlineTestAfter: afterMetrics?.inlineTestCount || 0,
            inlineTestDelta: (afterMetrics?.inlineTestCount || 0) - (beforeMetrics?.inlineTestCount || 0),
            forbiddenBeforeCount: beforeForbiddenCount,
            forbiddenAfterCount: afterForbiddenCount,
            forbiddenAddedCount: newlyAddedForbidden.length,
            newlyAddedForbidden: newlyAddedForbidden.slice(0, 10),
            oversizedFunctionsAfter: (afterMetrics?.oversizedFunctions ?? []).slice(0, 5),
          }
        : null;

    const { perfHazards, allocatorSignals } = scanDiffHazards(df, config);
    const functionChanges = shouldAnalyzeCode ? computeFunctionDiff(beforeMetrics, afterMetrics, df) : null;
    const testPairing = findTestAndFuzzPairing(repoRoot, rel, touchedSet, importGraph);

    // Match triggered specialist lenses
    const triggeredLenses = (config.lenses ?? [])
      .filter((l) => matchAnyGlob(rel, l.triggerPatterns))
      .map((l) => l.id);

    enrichedFiles.push({
      path: rel,
      oldPath: df.oldPath,
      basename: path.posix.basename(rel),
      status: df.status,
      isBinary: df.isBinary,
      language: lang,
      category,
      subsystemId: subsystem.id,
      subsystemTitle: subsystem.title,
      layerId: subsystem.layer,
      color: subsystem.color,
      riskWeight: subsystem.riskWeight ?? 1.0,
      additions: df.additions,
      deletions: df.deletions,
      changedLines: df.additions + df.deletions,
      hunkCount: df.hunks.length,
      hunksTruncated: df.hunksTruncated,
      hunks: df.hunks,
      blast: blastRadius.perFile[rel] || {
        directImportsCount: 0,
        directImports: [],
        directCallersCount: 0,
        directCallers: [],
        transitiveDependentsCount: 0,
        transitiveSample: [],
      },
      history: history.perFile[rel] || {
        churnCommits: 0,
        distinctAuthors: 0,
        topAuthor: "new file",
        topAuthorSharePct: 100,
        lastTouchedDate: null,
      },
      healthDelta,
      functionChanges,
      perfHazards,
      allocatorSignals,
      testPairing,
      triggeredLenses,
    });
  }

  // Benchmarks, artifacts, Uphill, Formal verification, Governance & CI
  const benchmarks = collectBenchmarkMetrics(repoRoot, touchedPaths, config, { runBenchmarks });
  const artifacts = collectArtifactFootprint(repoRoot, config);
  const uphill = collectUphillMetrics(repoRoot, touchedPaths, config, { runUphill });
  const formal = collectFormalAndQualification(repoRoot, diffFiles, fileMetricsByPath, config);

  const nativePinsRel = config.metrics?.governance?.nativePinsPath || "native-dependencies.json";
  const basePins = touchedSet.has(nativePinsRel) ? readFileAtRev(repoRoot, vcs, range.base, nativePinsRel) : null;
  const headPins = touchedSet.has(nativePinsRel) ? readFileAtRev(repoRoot, vcs, range.head, nativePinsRel) : null;
  const governance = collectGovernanceAndCi(repoRoot, diffFiles, basePins, headPins, benchmarks, config);
  const trust = resolveTrustTier(trustMode, config.repo?.slug);

  // Active lenses summary (which lenses were triggered by this changeset)
  const activeLenses = (config.lenses ?? [])
    .map((lens) => {
      const matched = enrichedFiles.filter((f) => f.triggeredLenses.includes(lens.id));
      return {
        id: lens.id,
        title: lens.title,
        color: lens.color,
        priority: lens.priority ?? 5,
        focus: lens.focus,
        mustCheck: lens.mustCheck ?? [],
        verificationCommand: lens.verificationCommand || "",
        matchedFiles: matched.map((f) => f.path),
        matchedCount: matched.length,
        active: matched.length > 0,
      };
    })
    .sort((a, b) => (a.active !== b.active ? (a.active ? -1 : 1) : a.priority - b.priority));

  // Diff concentration (Shannon entropy normalized 0-100: 100 = spread evenly, 0 = concentrated in 1 file)
  const totalMod = totalAdditions + totalDeletions || 1;
  let entropy = 0;
  for (const f of enrichedFiles) {
    const p = (f.additions + f.deletions) / totalMod;
    if (p > 0) entropy -= p * Math.log2(p);
  }
  const maxEntropy = enrichedFiles.length > 1 ? Math.log2(enrichedFiles.length) : 1;
  const spreadIndex = enrichedFiles.length <= 1 ? 0 : Math.round((entropy / maxEntropy) * 100);

  const telemetry = {
    schemaVersion: TELEMETRY_SCHEMA_VERSION,
    generatedAt: new Date().toISOString(),
    durationMs: Date.now() - startedAt,
    configMeta: {
      path: resolvedConfigPath,
      source: configSource,
      schemaVersion: config.schemaVersion,
      generatedBy: config.generatedBy,
      warnings: configWarnings,
    },
    repo: config.repo,
    trust,
    vcs: {
      kind: vcs,
      baseExpr: range.baseExpr,
      headExpr: range.headExpr,
      base: range.baseInfo,
      head: range.headInfo,
      commitCount: commits.length || 1,
      commits: commits.length > 0 ? commits : [range.headInfo],
      diffDigest,
    },
    diffStats: {
      filesChanged: enrichedFiles.length,
      addedFiles: enrichedFiles.filter((f) => f.status === "A").length,
      modifiedFiles: enrichedFiles.filter((f) => f.status === "M").length,
      deletedFiles: enrichedFiles.filter((f) => f.status === "D").length,
      renamedFiles: enrichedFiles.filter((f) => f.status === "R").length,
      additions: totalAdditions,
      deletions: totalDeletions,
      netLines: totalAdditions - totalDeletions,
      spreadIndex,
      categories: categoryTotals,
      categoryLines,
    },
    blastRadius,
    history,
    benchmarks,
    artifacts,
    uphill,
    formal,
    governance,
    activeLenses,
    files: enrichedFiles,
  };

  telemetry.risk = computeRiskAssessment(telemetry, config);
  return { telemetry, config };
}
