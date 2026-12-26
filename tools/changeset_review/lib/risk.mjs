/**
 * Transparent 7-Axis Risk, Impact, Review Effort & Readiness Verdict Engine.
 *
 * Every score (0-100) publishes exact contributing factors so reviewers can audit
 * *why* a changeset was scored Low / Moderate / Elevated / Critical.
 */

import { DEFAULT_RISK_WEIGHTS, DEFAULT_THRESHOLDS } from "./config.mjs";

const clamp = (v, lo = 0, hi = 100) => Math.max(lo, Math.min(hi, Math.round(v)));

export function computeRiskAssessment(telemetry, config) {
  const weightsRaw = { ...DEFAULT_RISK_WEIGHTS, ...(config.riskModel?.weights ?? {}) };
  const weightSum = Object.values(weightsRaw).reduce((s, v) => s + Number(v || 0), 0) || 1;
  const weights = {};
  for (const [k, v] of Object.entries(weightsRaw)) {
    weights[k] = Number(v || 0) / weightSum;
  }
  const thresholds = { ...DEFAULT_THRESHOLDS, ...(config.riskModel?.thresholds ?? {}) };

  const files = telemetry.files ?? [];
  const totalFiles = files.length;
  const prodFiles = files.filter((f) => f.category === "prod" || f.category === "abi");
  const totalChurn = telemetry.diffStats.additions + telemetry.diffStats.deletions;
  const prodChurn = prodFiles.reduce((s, f) => s + f.additions + f.deletions, 0);

  // Axis 1: Scope & Churn
  const scopeFactors = [];
  let scopeScore = Math.min(45, totalFiles * 1.4) + Math.min(35, Math.log10(Math.max(1, totalChurn)) * 11) + Math.min(20, prodFiles.length * 1.6);
  if (totalFiles > 25) scopeFactors.push(`Large file spread (${totalFiles} files modified)`);
  if (prodChurn > 500) scopeFactors.push(`${prodChurn} production/ABI lines modified`);
  if (telemetry.diffStats.categories.prod === 0 && telemetry.diffStats.categories.abi === 0) {
    scopeScore = Math.min(scopeScore, 22);
    scopeFactors.push("No production or ABI source files modified");
  }
  scopeScore = clamp(scopeScore);

  // Axis 2: Blast Radius & Architecture Spread
  const br = telemetry.blastRadius.summary;
  const brFactors = [];
  let brScore =
    Math.min(30, br.subsystems.length * 6) +
    Math.min(35, br.directCallersCount * 2.2) +
    Math.min(20, br.publicSurfaces.length * 3.5) +
    Math.min(15, br.touchedLayers.length * 4);
  if (br.directCallersCount > 0) brFactors.push(`${br.directCallersCount} direct callers (${br.transitiveDependentsCount} transitive dependents)`);
  if (br.publicSurfaces.length > 0) brFactors.push(`Reaches ${br.publicSurfaces.length} public surface(s): ${br.publicSurfaces.slice(0, 4).join(", ")}`);
  if (br.subsystems.length > 3) brFactors.push(`Spans ${br.subsystems.length} subsystems`);
  brScore = clamp(brScore);

  // Axis 3: Safety & Consensus Criticality
  const safetyFactors = [];
  let safetyScore = 0;
  const maxSubRisk = br.subsystems.reduce((m, s) => Math.max(m, s.riskWeight ?? 1), 0);
  if (maxSubRisk >= 1.3) {
    safetyScore += 28;
    safetyFactors.push("Touches consensus/execution-critical subsystem");
  } else if (maxSubRisk >= 1.15) {
    safetyScore += 18;
    safetyFactors.push("Touches core runtime or storage subsystem");
  }
  const newForbidden = files.reduce((s, f) => s + (f.healthDelta?.forbiddenAddedCount || 0), 0);
  if (newForbidden > 0) {
    safetyScore += Math.min(45, newForbidden * 18);
    safetyFactors.push(`Introduces ${newForbidden} forbidden safety pattern hit(s)`);
  }
  const allocFlagged = files.filter((f) => f.allocatorSignals?.flagged).length;
  if (allocFlagged > 0) {
    safetyScore += Math.min(25, allocFlagged * 12);
    safetyFactors.push(`${allocFlagged} Zig file(s) allocate without matching defer/errdefer in added hunks`);
  }
  const smtModified = (telemetry.formal?.smtPinsTouched ?? []).filter((p) => p.status === "function-modified").length;
  if (smtModified > 0) {
    safetyScore += Math.min(35, smtModified * 20);
    safetyFactors.push(`Modifies ${smtModified} SMT-pinned formally verified function(s)`);
  }
  const abiTouched = files.some((f) => f.category === "abi");
  if (abiTouched) {
    safetyScore += 18;
    safetyFactors.push("Touches C ABI / N-API native boundary");
  }
  safetyScore = clamp(safetyScore);

  // Axis 4: Performance & Footprint
  const perfFactors = [];
  let perfScore = 0;
  const affectedSuites = telemetry.benchmarks?.affectedSuites?.length || 0;
  const severeRegs = (telemetry.benchmarks?.regressions ?? []).filter((r) => r.status === "regression-severe").length;
  const warnRegs = (telemetry.benchmarks?.regressions ?? []).filter((r) => r.status === "regression-warn").length;
  const perfHazards = files.reduce((s, f) => s + (f.perfHazards?.length || 0), 0);
  if (affectedSuites > 0) {
    perfScore += Math.min(28, affectedSuites * 4);
    perfFactors.push(`Invalidates ${affectedSuites}/${telemetry.benchmarks.totalSuites} benchmark suite(s)`);
  }
  if (severeRegs > 0) {
    perfScore += Math.min(45, severeRegs * 22);
    perfFactors.push(`${severeRegs} severe benchmark regression(s) (> ${telemetry.benchmarks.regressionFailPct}%)`);
  }
  if (warnRegs > 0) {
    perfScore += Math.min(20, warnRegs * 8);
    perfFactors.push(`${warnRegs} benchmark warning(s) (> ${telemetry.benchmarks.regressionWarnPct}%)`);
  }
  if (perfHazards > 0) {
    perfScore += Math.min(25, perfHazards * 9);
    perfFactors.push(`${perfHazards} static hot-path perf hazard(s) flagged`);
  }
  const wasmWarn = (telemetry.artifacts?.items ?? []).some((a) => a.status === "warn");
  if (wasmWarn) {
    perfScore += 20;
    perfFactors.push("Binary/WASM artifact exceeded growth threshold");
  }
  perfScore = clamp(perfScore);

  // Axis 5: Code Health & TigerStyle
  const healthFactors = [];
  let healthScore = 0;
  const prodComplexityFiles = prodFiles.filter((f) => (f.healthDelta?.complexityDelta || 0) > 12);
  const complexityDelta = prodFiles.reduce((s, f) => s + Math.max(0, f.healthDelta?.complexityDelta || 0), 0);
  const oversizedAdded = prodFiles.filter((f) => (f.healthDelta?.maxFnLinesAfter || 0) > (config.metrics?.codeHealth?.maxFunctionLines ?? 70) && (f.healthDelta?.maxFnLinesDelta || 0) > 0).length;
  const filesOver500 = prodFiles.filter((f) => (f.healthDelta?.locAfter || 0) > (config.metrics?.codeHealth?.maxFileLines ?? 500) && (f.healthDelta?.locDelta || 0) > 0).length;
  const privateAliasesAdded = prodFiles.reduce((s, f) => s + Math.max(0, f.healthDelta?.privateAliasDelta || 0), 0);
  const longLinesAdded = prodFiles.reduce((s, f) => s + Math.max(0, f.healthDelta?.longLinesDelta || 0), 0);
  if (prodComplexityFiles.length > 0) {
    healthScore += Math.min(28, prodComplexityFiles.length * 9 + Math.min(10, complexityDelta * 0.15));
    healthFactors.push(`${prodComplexityFiles.length} prod file(s) increased cognitive complexity by >12 (+${complexityDelta} total prod)`);
  } else if (complexityDelta > 0) {
    healthScore += Math.min(12, Math.round(complexityDelta * 0.25));
    healthFactors.push(`+${complexityDelta} modest cognitive complexity across production files`);
  }
  if (oversizedAdded > 0) {
    healthScore += Math.min(24, oversizedAdded * 12);
    healthFactors.push(`${oversizedAdded} file(s) grew functions beyond ${config.metrics?.codeHealth?.maxFunctionLines ?? 70}-line TigerStyle bound`);
  }
  if (filesOver500 > 0) {
    healthScore += Math.min(18, filesOver500 * 7);
    healthFactors.push(`${filesOver500} production file(s) grew beyond ${config.metrics?.codeHealth?.maxFileLines ?? 500} lines`);
  }
  if (privateAliasesAdded > 0) {
    healthScore += Math.min(20, privateAliasesAdded * 10);
    healthFactors.push(`Added ${privateAliasesAdded} private top-level import alias(es) (CLAUDE.md rule)`);
  }
  if (longLinesAdded > 5) {
    healthScore += Math.min(12, longLinesAdded);
    healthFactors.push(`Added ${longLinesAdded} lines over ${config.metrics?.codeHealth?.maxLineLength ?? 120} chars`);
  }
  const hotspotThreshold = config.metrics?.history?.hotspotHighChurnCommits ?? 6;
  const hotTouched = prodFiles.filter((f) => (f.history?.churnCommits || 0) >= hotspotThreshold).length;
  if (hotTouched > 0) {
    healthScore += Math.min(18, hotTouched * 6);
    healthFactors.push(`Touches ${hotTouched} high-churn historical hotspot file(s)`);
  }
  healthScore = clamp(healthScore);

  // Axis 6: Verification & Test Coverage Gap (higher = higher verification risk!)
  const verifyFactors = [];
  let verifyScore = 0;
  const prodWithoutModifiedTests = prodFiles.filter(
    (f) =>
      f.testPairing?.applicable &&
      !f.testPairing.siblingTestModified &&
      (f.testPairing.modifiedTestCallers?.length || 0) === 0 &&
      (f.healthDelta?.inlineTestDelta || 0) <= 0,
  );
  if (prodFiles.length > 0 && prodWithoutModifiedTests.length > 0) {
    const ratio = prodWithoutModifiedTests.length / prodFiles.length;
    verifyScore += Math.round(ratio * 42);
    verifyFactors.push(`${prodWithoutModifiedTests.length}/${prodFiles.length} production file(s) have no co-modified test changes`);
  }
  const missingCoupled = telemetry.history?.missingCoupledFiles?.length || 0;
  if (missingCoupled > 0) {
    verifyScore += Math.min(24, missingCoupled * 7);
    verifyFactors.push(`${missingCoupled} historically co-changed companion file(s) not updated`);
  }
  if (telemetry.formal?.lean && !telemetry.formal.lean.zeroSorry) {
    verifyScore += 35;
    verifyFactors.push(`Lean 4 spec contains ${telemetry.formal.lean.sorryCount} sorry declaration(s)`);
  }
  if ((telemetry.formal?.qualificationHits?.length || 0) > 0) {
    verifyScore += 10;
    verifyFactors.push(`Touches ${telemetry.formal.qualificationHits.length} release qualification assertion surface(s)`);
  }
  verifyScore = clamp(verifyScore);

  // Axis 7: Governance & Trust Boundary
  const govFactors = [];
  let govScore = 0;
  const protectedCount = telemetry.governance?.protectedHits?.length || 0;
  if (protectedCount > 0) {
    govScore += Math.min(48, 22 + protectedCount * 7);
    govFactors.push(`Modifies ${protectedCount} protected path(s) requiring independent review`);
  }
  const pinChanges = telemetry.governance?.nativePinDiffs?.length || 0;
  if (pinChanges > 0) {
    govScore += Math.min(35, pinChanges * 20);
    govFactors.push(`Updates ${pinChanges} native upstream dependency pin(s)`);
  }
  if (telemetry.trust?.level === "untrusted") {
    govScore += 18;
    govFactors.push("Untrusted external PR context (advisory-only execution)");
  }
  govScore = clamp(govScore);

  const axes = [
    { id: "scope", label: "Scope & Churn", score: scopeScore, weight: weights.scope, color: "#38bdf8", factors: scopeFactors.length ? scopeFactors : ["Compact, focused diff footprint"] },
    { id: "blastRadius", label: "Blast Radius", score: brScore, weight: weights.blastRadius, color: "#f97316", factors: brFactors.length ? brFactors : ["Contained module boundary with low caller fan-out"] },
    { id: "safetyConsensus", label: "Safety & Consensus", score: safetyScore, weight: weights.safetyConsensus, color: "#f43f5e", factors: safetyFactors.length ? safetyFactors : ["No safety regressions or consensus-critical hazards flagged"] },
    { id: "performance", label: "Performance", score: perfScore, weight: weights.performance, color: "#facc15", factors: perfFactors.length ? perfFactors : ["No benchmark regressions or hot-path hazards detected"] },
    { id: "codeHealth", label: "Code Health", score: healthScore, weight: weights.codeHealth, color: "#10b981", factors: healthFactors.length ? healthFactors : ["Clean complexity and TigerStyle bounds maintained"] },
    { id: "verification", label: "Verification Gap", score: verifyScore, weight: weights.verification, color: "#a855f7", factors: verifyFactors.length ? verifyFactors : ["Strong test & formal verification alignment"] },
    { id: "governance", label: "Governance & Trust", score: govScore, weight: weights.governance, color: "#14b8a6", factors: govFactors.length ? govFactors : ["No protected paths or trust-boundary modifications"] },
  ];

  const composite = clamp(axes.reduce((sum, a) => sum + a.score * a.weight, 0));
  let band = "low";
  if (composite >= thresholds.elevated) band = "critical";
  else if (composite >= thresholds.moderate) band = "elevated";
  else if (composite >= thresholds.low) band = "moderate";

  // Estimated human review time in minutes (calibrated from prod churn + complexity + file count)
  const reviewMinutes = Math.max(
    3,
    Math.min(
      60,
      Math.round(3 + prodFiles.length * 1.3 + Math.min(30, prodChurn / 35) + (totalFiles - prodFiles.length) * 0.35 + protectedCount * 1.5),
    ),
  );

  // Readiness verdict
  let verdict = { code: "approve-ready", label: "Approve Ready", tone: "emerald", rationale: "Low risk, clean safety telemetry, and no unresolved blockers." };
  if (newForbidden > 0 || (telemetry.formal?.lean && !telemetry.formal.lean.zeroSorry) || severeRegs > 0) {
    verdict = {
      code: "changes-requested",
      label: "Changes Requested",
      tone: "danger",
      rationale: "Hard safety, formal zero-sorry, or severe benchmark regression signal detected.",
    };
  } else if (smtModified > 0 || protectedCount > 0 || composite >= thresholds.moderate || prodWithoutModifiedTests.length >= 3) {
    verdict = {
      code: "needs-verification",
      label: "Needs Verification",
      tone: "orange",
      rationale: "Touches protected, formally pinned, or high-impact paths; run listed verification gates before maintainer merge.",
    };
  } else if (composite >= thresholds.low || warnRegs > 0 || missingCoupled > 0) {
    verdict = {
      code: "approve-with-notes",
      label: "Approve With Notes",
      tone: "amber",
      rationale: "Solid overall change with targeted review notes and companion checks to confirm.",
    };
  }

  return {
    composite,
    band,
    reviewMinutes,
    verdict,
    axes,
    formula: "Weighted average of 7 normalized 0-100 axes (Scope, Blast Radius, Safety/Consensus, Performance, Code Health, Verification Gap, Governance/Trust).",
  };
}
