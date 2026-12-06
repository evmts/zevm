/**
 * Secondary output renderers:
 * - GitHub PR / Smithers Change Markdown Summary (`review-comment.md`)
 * - Smithers Cloud Factory Feed JSON (`review-feed.json`)
 * - Complete Provenance Evidence Bundle JSON (`review-bundle.json`)
 */

function fmtNs(ns) {
  if (ns == null || !Number.isFinite(ns)) return "—";
  if (ns >= 1e9) return `${(ns / 1e9).toFixed(2)} s`;
  if (ns >= 1e6) return `${(ns / 1e6).toFixed(2)} ms`;
  if (ns >= 1e3) return `${(ns / 1e3).toFixed(2)} µs`;
  return `${ns.toFixed(1)} ns`;
}

function riskBar(score) {
  const filled = Math.max(0, Math.min(10, Math.round(score / 10)));
  return "█".repeat(filled) + "░".repeat(10 - filled);
}

export function renderMarkdownSummary(telemetry, narrative, config, { artifactUrl = null } = {}) {
  const ds = telemetry.diffStats;
  const br = telemetry.blastRadius.summary;
  const risk = telemetry.risk;
  const findings = narrative.findings ?? [];
  const blockers = findings.filter((f) => f.severity === "blocker").length;
  const highs = findings.filter((f) => f.severity === "high").length;
  const mediums = findings.filter((f) => f.severity === "medium").length;
  const wins = findings.filter((f) => f.severity === "praise").length;
  const smtMod = (telemetry.formal?.smtPinsTouched ?? []).filter((p) => p.status === "function-modified").length;

  const lines = [
    `## Smithers Changeset Review — ${config.repo.name} (\`${telemetry.vcs.base.shortSha}..${telemetry.vcs.head.shortSha}\`)`,
    "",
    `> **${risk.verdict.label}** · Risk \`${riskBar(risk.composite)}\` **${risk.composite}/100 (${risk.band.toUpperCase()})** · Est. Review **~${risk.reviewMinutes} min** · Trust: **${telemetry.trust.label}** · Synthesis: \`${narrative.engine.model}\``,
    "",
    `### ${narrative.executive.headline}`,
    "",
    narrative.executive.tldr,
    "",
  ];

  if (artifactUrl) {
    lines.push(`**Interactive Review Artifact:** ${artifactUrl}`, "");
  }

  lines.push(
    "### Impact Summary",
    "",
    "| Metric | Value |",
    "| --- | --- |",
    `| Diff Footprint | **+${ds.additions} / -${ds.deletions}** across **${ds.filesChanged}** file(s) (${ds.categories.prod + ds.categories.abi} prod/ABI, ${ds.categories.test} test, ${ds.categories.bench} bench, ${ds.categories.formal} formal, ${ds.categories.docs} docs) |`,
    `| Blast Radius | **${br.subsystems.length}** subsystem(s), **${br.directCallersCount}** direct caller(s), **${br.transitiveDependentsCount}** transitive dependent(s) |`,
    `| Public Surfaces | ${br.publicSurfaces.length ? br.publicSurfaces.map((s) => `\`${s}\``).join(", ") : "None directly exposed"} |`,
    `| Benchmark Suites | **${telemetry.benchmarks.affectedSuites.length}/${telemetry.benchmarks.totalSuites}** invalidated (${telemetry.benchmarks.cachedSuites.length} cached · source: \`${telemetry.benchmarks.observationSource}\`) |`,
    `| Uphill Lighthouse | ${telemetry.uphill.available ? `**${telemetry.uphill.overallScore}/100** (${telemetry.uphill.source})` : "Not measured"} |`,
    `| Formal & SMT Pins | **${smtMod}** modified pin(s) of ${telemetry.formal?.smtPinsTotal || 0}${telemetry.formal?.smtProofFilesTotal ? ` (${telemetry.formal.smtProofFilesTotal} proofs)` : ""} · Lean 4: ${telemetry.formal?.lean ? `${telemetry.formal.lean.theoremCount} theorems (${telemetry.formal.lean.zeroSorry ? "0 sorry" : `${telemetry.formal.lean.sorryCount} sorry!`})` : "n/a"}${telemetry.formal?.zeanUnitsTotal ? ` · Zean: ${telemetry.formal.zeanUnitsTotal} units` : ""} |`,
    `| Governance & CI | **${telemetry.governance.protectedHits.length}** protected path(s) · CI cache hit **${telemetry.governance.ciSummary.cacheHitRatePct}%** (${telemetry.governance.ciSummary.invalidated}/${telemetry.governance.ciSummary.total} invalidated) |`,
    `| Findings | **${blockers}** blocker · **${highs}** high · **${mediums}** medium · **${wins}** engineering win(s)${narrative.verification ? ` (grounding: ${narrative.verification.verifiedExact} exact, ${narrative.verification.prunedUngrounded} pruned)` : ""} |`,
    "",
    "### 7-Axis Risk Scorecard",
    "",
    "| Axis | Bar | Score | Primary Driver |",
    "| --- | --- | ---: | --- |",
    ...risk.axes.map((a) => `| ${a.label} | \`${riskBar(a.score)}\` | ${a.score}/100 | ${a.factors[0]} |`),
    "",
  );

  if (telemetry.benchmarks.affectedSuites.length > 0) {
    const affectedMetrics = telemetry.benchmarks.metrics.filter((m) => m.affected).slice(0, 10);
    lines.push(
      "### Affected Performance Suites",
      "",
      `Invalidated suites: ${telemetry.benchmarks.affectedSuites.map((s) => `\`${s.suite}\``).join(", ")}.`,
      "",
    );
    if (affectedMetrics.length > 0) {
      lines.push(
        "| Suite | Benchmark | p50 | Baseline p50 | Delta | Source |",
        "| --- | --- | ---: | ---: | ---: | --- |",
        ...affectedMetrics.map(
          (m) =>
            `| \`${m.suite}\` | \`${m.name}\` | ${fmtNs(m.p50_ns)} | ${fmtNs(m.baseline_p50_ns)} | ${m.delta_pct !== null ? `${m.delta_pct > 0 ? "+" : ""}${m.delta_pct}%` : m.status === "new-benchmark" ? "new" : "baseline"} | ${m.source} |`,
        ),
        "",
      );
    }
  }

  const symbolRows = [];
  for (const f of telemetry.files ?? []) {
    if (!["prod", "abi"].includes(f.category) || !f.functionChanges?.items?.length) continue;
    for (const fn of f.functionChanges.items) {
      symbolRows.push({
        file: f.path,
        name: fn.name,
        status: fn.status,
        startLine: fn.startLine || 1,
        linesBefore: fn.linesBefore || 0,
        linesAfter: fn.linesAfter || 0,
        linesDelta: fn.linesDelta || 0,
        complexityDelta: fn.complexityDelta || 0,
      });
    }
  }
  symbolRows.sort(
    (a, b) =>
      Math.abs(b.linesDelta) + Math.abs(b.complexityDelta) * 3 - (Math.abs(a.linesDelta) + Math.abs(a.complexityDelta) * 3),
  );

  if (symbolRows.length > 0) {
    lines.push(
      "### Key Production Function Deltas",
      "",
      "| Function | File | Change | Lines | Complexity Δ |",
      "| --- | --- | --- | ---: | ---: |",
      ...symbolRows.slice(0, 10).map((s) => {
        const sym = s.status === "added" ? "+added" : s.status === "removed" ? "-removed" : "~modified";
        const cStr = s.complexityDelta > 0 ? `+${s.complexityDelta}` : String(s.complexityDelta);
        return `| \`${s.name}\` | \`${s.file}:${s.startLine}\` | ${sym} | ${s.linesBefore}L → ${s.linesAfter}L | ${cStr} |`;
      }),
      "",
    );
  }

  if (findings.length > 0) {
    lines.push("### Top Specialist Findings & Wins", "");
    for (const f of findings.slice(0, 10)) {
      const icon =
        f.severity === "blocker"
          ? "[BLOCKER]"
          : f.severity === "high"
            ? "[HIGH]"
            : f.severity === "medium"
              ? "[MEDIUM]"
              : f.severity === "praise"
                ? "[WIN]"
                : "[LOW]";
      lines.push(`- **${icon} ${f.title}** (\`${f.file}:${f.line}\`, *${f.lensTitle}*): ${f.explanation}`);
    }
    lines.push("");
  }

  lines.push(
    "### Guided Reading Order",
    "",
    ...(narrative.tourSteps ?? []).map(
      (s) => `${s.order}. **${s.title}** (~${s.estimatedMinutes}m) — ${s.files.slice(0, 4).map((fp) => `\`${fp}\``).join(", ")}${s.files.length > 4 ? ` (+${s.files.length - 4} more)` : ""}`,
    ),
    "",
    `_${narrative.executive.disclosure}_`,
  );

  return lines.join("\n");
}

export function buildFactoryFeedPayload(telemetry, narrative, config, { artifactUrl = null } = {}) {
  let functionsAdded = 0;
  let functionsModified = 0;
  let functionsRemoved = 0;
  for (const f of telemetry.files ?? []) {
    functionsAdded += f.functionChanges?.addedCount || 0;
    functionsModified += f.functionChanges?.modifiedCount || 0;
    functionsRemoved += f.functionChanges?.removedCount || 0;
  }

  return {
    schemaVersion: "smithers-changeset-review-feed.v1",
    generatedAt: telemetry.generatedAt,
    repo: config.repo.slug,
    vcs: {
      kind: telemetry.vcs.kind,
      base: telemetry.vcs.base.commitId,
      head: telemetry.vcs.head.commitId,
      shortRange: `${telemetry.vcs.base.shortSha}..${telemetry.vcs.head.shortSha}`,
      diffDigest: telemetry.vcs.diffDigest,
      commits: telemetry.vcs.commitCount,
    },
    trust: telemetry.trust,
    verdict: telemetry.risk.verdict,
    risk: {
      composite: telemetry.risk.composite,
      band: telemetry.risk.band,
      reviewMinutes: telemetry.risk.reviewMinutes,
      axes: telemetry.risk.axes.map((a) => ({ id: a.id, label: a.label, score: a.score })),
    },
    headline: narrative.executive.headline,
    tldr: narrative.executive.tldr,
    engine: narrative.engine,
    artifactUrl,
    counts: {
      filesChanged: telemetry.diffStats.filesChanged,
      additions: telemetry.diffStats.additions,
      deletions: telemetry.diffStats.deletions,
      functionsAdded,
      functionsModified,
      functionsRemoved,
      directCallers: telemetry.blastRadius.summary.directCallersCount,
      affectedBenchSuites: telemetry.benchmarks.affectedSuites.length,
      protectedPathsHit: telemetry.governance.protectedHits.length,
      smtPinsModified: (telemetry.formal?.smtPinsTouched ?? []).filter((p) => p.status === "function-modified").length,
      blockers: (narrative.findings ?? []).filter((f) => f.severity === "blocker").length,
      highs: (narrative.findings ?? []).filter((f) => f.severity === "high").length,
      wins: (narrative.findings ?? []).filter((f) => f.severity === "praise").length,
    },
    ciCacheHitRatePct: telemetry.governance.ciSummary.cacheHitRatePct,
    uphillOverallScore: telemetry.uphill.overallScore,
  };
}
