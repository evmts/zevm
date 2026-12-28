/**
 * Domain metrics collector:
 * - Incremental benchmark suite impact (bench/<suite>/PACKAGE.ts) & baseline/result deltas
 * - Cross-client full-node benchmark context
 * - Artifact & WASM binary size budgets
 * - Uphill 7-category Lighthouse scores & baseline deltas
 * - 4-Layer Formal Verification (SMT model pins, Lean 4 0-sorry, LLVM IR, Zean Zig-AIR, Fuzz targets)
 * - Release qualification assertion map coverage
 * - Governance: protected paths, native upstream pins, Smithers CI target invalidation, trust tier
 */

import { spawnSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { matchAnyGlob, matchGlob, normalizeRelPath } from "./glob.mjs";

function safeReadJson(filePath) {
  try {
    if (!fs.existsSync(filePath)) return null;
    return JSON.parse(fs.readFileSync(filePath, "utf8"));
  } catch {
    return null;
  }
}

function stripLeanCommentsAndStrings(src) {
  let out = "";
  let i = 0;
  let blockDepth = 0;
  let inLineComment = false;
  let inString = false;
  while (i < src.length) {
    const ch = src[i];
    const next = src[i + 1];
    if (inLineComment) {
      if (ch === "\n") {
        inLineComment = false;
        out += "\n";
      }
      i += 1;
      continue;
    }
    if (blockDepth > 0) {
      if (ch === "/" && next === "-") {
        blockDepth += 1;
        i += 2;
      } else if (ch === "-" && next === "/") {
        blockDepth -= 1;
        i += 2;
      } else {
        if (ch === "\n") out += "\n";
        i += 1;
      }
      continue;
    }
    if (inString) {
      if (ch === "\\") {
        i += 2;
      } else if (ch === '"') {
        inString = false;
        i += 1;
      } else {
        if (ch === "\n") out += "\n";
        i += 1;
      }
      continue;
    }
    if (ch === "-" && next === "-") {
      inLineComment = true;
      i += 2;
    } else if (ch === "/" && next === "-") {
      blockDepth = 1;
      i += 2;
    } else if (ch === '"') {
      inString = true;
      out += " ";
      i += 1;
    } else {
      out += ch;
      i += 1;
    }
  }
  return out;
}

function safeReadText(filePath) {
  try {
    if (!fs.existsSync(filePath)) return "";
    return fs.readFileSync(filePath, "utf8");
  } catch {
    return "";
  }
}

export function resolveTrustTier(mode = "auto", repoSlug = "evmts/zevm") {
  const runId = process.env.GITHUB_RUN_ID || null;
  const runUrl =
    runId && /^\d+$/.test(runId) && repoSlug && !repoSlug.startsWith("local/")
      ? `https://github.com/${repoSlug}/actions/runs/${runId}`
      : null;

  if (mode === "controlled-sandbox") {
    return {
      level: "controlled-sandbox",
      label: "Controlled Sandbox",
      gateAuthoritative: true,
      cachePolicy: "read+write (trunk only)",
      summary: "Executed in an attested Smithers Cloud / GitHub Actions main sandbox on exact target SHA.",
      runUrl,
    };
  }
  if (mode === "maintainer") {
    return {
      level: "maintainer",
      label: "Maintainer Host",
      gateAuthoritative: false,
      cachePolicy: "read-only (local)",
      summary: "Generated on a maintainer host with pinned native dependencies; advisory until verified in trunk CI.",
      runUrl: null,
    };
  }
  if (mode === "untrusted") {
    return {
      level: "untrusted",
      label: "Untrusted PR / Fork",
      gateAuthoritative: false,
      cachePolicy: "read-only (PR namespace isolated)",
      summary: "Static diff inspection and untrusted preview run. No write credentials. Check repository merge policy before landing.",
      runUrl,
    };
  }
  if (mode === "local") {
    return {
      level: "local",
      label: "Local Advisory Run",
      gateAuthoritative: false,
      cachePolicy: "read-only (local)",
      summary: "Generated locally for fast pre-review insight. Advisory until verified by controlled CI.",
      runUrl: null,
    };
  }

  const isMainPush =
    process.env.GITHUB_ACTIONS === "true" &&
    process.env.GITHUB_EVENT_NAME === "push" &&
    process.env.GITHUB_REF === "refs/heads/main";
  if (isMainPush) return resolveTrustTier("controlled-sandbox", repoSlug);
  const isUntrustedCi =
    process.env.GITHUB_ACTIONS === "true" ||
    process.env.GITHUB_EVENT_NAME === "pull_request" ||
    process.env.SMITHERS_TRUST === "untrusted";
  if (isUntrustedCi) return resolveTrustTier("untrusted", repoSlug);
  return resolveTrustTier("local", repoSlug);
}

/**
 * Parse every bench/<suite>/PACKAGE.ts to discover exact transitive source mappings.
 */
function discoverBenchSuites(repoRoot) {
  const benchDir = path.join(repoRoot, "bench");
  if (!fs.existsSync(benchDir)) return [];

  const sharedInputs = [
    "build.zig",
    "build.zig.zon",
    "native-dependencies.json",
    "src/root.zig",
    "bench/harness.zig",
  ];

  const suites = [];
  for (const entry of fs.readdirSync(benchDir, { withFileTypes: true })) {
    if (!entry.isDirectory()) continue;
    const pkgPath = path.join(benchDir, entry.name, "PACKAGE.ts");
    if (!fs.existsSync(pkgPath)) continue;
    const text = safeReadText(pkgPath);
    const summaryMatch = text.match(/summary\s*:\s*["'`]([^"'`]+)["'`]/);
    const srcs = new Set([`bench/${entry.name}/main.zig`, `bench/${entry.name}/PACKAGE.ts`]);

    const srcsBlock = text.match(/srcs\s*:\s*\[([\s\S]*?)\]/);
    if (srcsBlock) {
      for (const m of srcsBlock[1].matchAll(/["']([^"']+)["']/g)) {
        srcs.add(normalizeRelPath(m[1]));
      }
    }
    for (const m of text.matchAll(/S\.file\(["']([^"']+)["']\)/g)) {
      const raw = m[1];
      const resolved = raw.startsWith("//")
        ? normalizeRelPath(raw.slice(2))
        : normalizeRelPath(path.posix.join(`bench/${entry.name}`, raw));
      srcs.add(resolved);
    }

    suites.push({
      suite: entry.name,
      target: `//bench/${entry.name}:test`,
      summary: summaryMatch ? summaryMatch[1] : `${entry.name} benchmark suite`,
      srcs: [...srcs].sort(),
      sharedInputs,
    });
  }
  return suites.sort((a, b) => a.suite.localeCompare(b.suite));
}

export function collectBenchmarkMetrics(repoRoot, changedPaths, config, { runBenchmarks = false } = {}) {
  const benchCfg = config.metrics?.benchmarks ?? {};
  if (benchCfg.enabled === false) {
    return {
      enabled: false,
      totalSuites: 0,
      suites: [],
      affectedSuites: [],
      cachedSuites: [],
      metrics: [],
      regressions: [],
      improvements: [],
      crossClient: [],
      fairnessNotes: [],
      observationSource: "disabled",
      noiseThresholdPct: benchCfg.noiseThresholdPct ?? 5,
      regressionThresholdPct: benchCfg.regressionThresholdPct ?? 10,
    };
  }

  const touchedSet = new Set(changedPaths.map(normalizeRelPath));
  const discoveredSuites = discoverBenchSuites(repoRoot);
  const discoveredNames = new Set(discoveredSuites.map((s) => s.suite));

  // Merge config-declared benchmark suite definitions (for repos without per-suite bench/*/PACKAGE.ts, e.g. Guillotine)
  const configuredSuites = (benchCfg.suiteDefinitions ?? [])
    .filter((sd) => sd?.suite && !discoveredNames.has(sd.suite))
    .map((sd) => ({
      suite: sd.suite,
      target: sd.target || `//bench:${sd.suite}`,
      summary: sd.summary || `${sd.suite} benchmark suite`,
      globs: sd.globs || [],
      srcs: [],
      sharedInputs: sd.sharedInputs || [],
      isGlobDefined: true,
    }));
  const allSuiteDefs = [...discoveredSuites, ...configuredSuites].sort((a, b) => a.suite.localeCompare(b.suite));

  // Baseline benchmarks map: suite:name -> entry
  const baselinePath = path.join(repoRoot, benchCfg.baselinePath || "bench/baseline.json");
  const baselineRaw = safeReadJson(baselinePath);
  const baselineMap = new Map();
  const baselineMeta = baselineRaw
    ? {
        arch: baselineRaw.arch || null,
        os: baselineRaw.os || null,
        optimize: baselineRaw.optimize || null,
        zigVersion: baselineRaw.zigVersion || null,
      }
    : null;
  for (const s of baselineRaw?.suites ?? []) {
    for (const b of s.benchmarks ?? []) {
      baselineMap.set(`${s.suite}:${b.name}`, b);
    }
  }

  // Current observations: prefer bench/.results/report.json + per-suite .results/latest.json + cross-client subsystem json
  const observedMap = new Map();
  let observationSource = "baseline-only";
  let observedMeta = null;

  const reportJson = safeReadJson(path.join(repoRoot, benchCfg.reportPath || "bench/.results/report.json"));
  if (reportJson?.suites?.length) {
    observationSource = "cached-report";
    observedMeta = {
      arch: reportJson.arch || null,
      os: reportJson.os || null,
      optimize: reportJson.optimize || null,
      zigVersion: reportJson.zigVersion || null,
    };
    for (const s of reportJson.suites) {
      for (const b of s.benchmarks ?? []) {
        observedMap.set(`${s.suite}:${b.name}`, { ...b, suite: s.suite, source: "cached-report" });
      }
    }
  }

  // Also inspect per-suite latest.json and committed cross-client/results/*/subsystems/*.json
  for (const s of discoveredSuites) {
    const latest = safeReadJson(path.join(repoRoot, "bench", s.suite, ".results", "latest.json"));
    if (latest?.benchmarks?.length) {
      for (const b of latest.benchmarks) {
        observedMap.set(`${s.suite}:${b.name}`, { ...b, suite: s.suite, source: "suite-latest" });
      }
      if (observationSource === "baseline-only") observationSource = "suite-latest";
    }
  }

  // Look for latest committed subsystem results under bench/cross-client/results/*/subsystems/*.json
  const crossClientDir = path.join(repoRoot, benchCfg.crossClientReportDir || "bench/cross-client/results");
  let latestCrossClientRun = null;
  if (fs.existsSync(crossClientDir)) {
    const runDirs = fs
      .readdirSync(crossClientDir, { withFileTypes: true })
      .filter((d) => d.isDirectory())
      .map((d) => d.name)
      .sort()
      .reverse();
    if (runDirs.length > 0) {
      latestCrossClientRun = runDirs[0];
      const subDir = path.join(crossClientDir, latestCrossClientRun, "subsystems");
      if (fs.existsSync(subDir)) {
        for (const f of fs.readdirSync(subDir).filter((x) => x.endsWith(".json"))) {
          const parsed = safeReadJson(path.join(subDir, f));
          if (parsed?.suite && Array.isArray(parsed.benchmarks)) {
            for (const b of parsed.benchmarks) {
              const key = `${parsed.suite}:${b.name}`;
              if (!observedMap.has(key)) {
                observedMap.set(key, { ...b, suite: parsed.suite, source: `committed-snapshot:${latestCrossClientRun}` });
                if (observationSource === "baseline-only") {
                  observationSource = `committed-snapshot:${latestCrossClientRun}`;
                }
              }
            }
          }
        }
      }
    }
  }

  // Optional published evm2 / cross-engine Linux receipt JSON (e.g., Guillotine docs/public/benchmarks/evm2-linux.json)
  if (benchCfg.evm2ReportPath) {
    const evm2Json = safeReadJson(path.join(repoRoot, benchCfg.evm2ReportPath));
    if (evm2Json) {
      const hostTag = evm2Json.host?.hostname || "linux";
      const snapLabel = `evm2-receipt:${hostTag}:${String(evm2Json.started_at || "").slice(0, 10)}`;
      if (!observedMeta && evm2Json.host) {
        observedMeta = {
          arch: evm2Json.host.arch || null,
          os: evm2Json.host.platform || null,
          optimize: "ReleaseFast",
          zigVersion: null,
        };
      }
      if (evm2Json.micro?.cold && typeof evm2Json.micro.cold === "object") {
        for (const [workload, entry] of Object.entries(evm2Json.micro.cold)) {
          const results = entry?.results || {};
          const engineKey = results.guillotine ? "guillotine" : results["evm2-nightly"] ? "evm2-nightly" : results.evm2 ? "evm2" : Object.keys(results)[0];
          const primary = engineKey ? results[engineKey] : null;
          if (primary?.median_ns > 0) {
            const key = `45-workload-compare:${workload}`;
            if (!observedMap.has(key)) {
              const p95 = Array.isArray(primary.runs) && primary.runs.length
                ? Math.max(...primary.runs.map((r) => r.max_ns || r.median_ns || 0))
                : primary.median_ns;
              const isPeerOnly = engineKey !== "guillotine";
              observedMap.set(key, {
                suite: "45-workload-compare",
                name: isPeerOnly ? `${workload} [${engineKey} ref]` : `${workload} (cold)`,
                p50_ns: primary.median_ns,
                p95_ns: p95,
                ops_per_sec: primary.median_ns > 0 ? 1e9 / primary.median_ns : null,
                source: snapLabel,
              });
              if (observationSource === "baseline-only") observationSource = snapLabel;
            }
          }
        }
      }
      if (evm2Json.blocks?.results && typeof evm2Json.blocks.results === "object") {
        for (const [engine, res] of Object.entries(evm2Json.blocks.results)) {
          if (res?.cold > 0) {
            const key = `1000-block-osaka:${engine}_100blk_cold`;
            if (!observedMap.has(key)) {
              observedMap.set(key, {
                suite: "1000-block-osaka",
                name: `${engine} (100-blk cold)`,
                p50_ns: res.cold * 1e6,
                p95_ns: (res.warm || res.cold) * 1e6,
                ops_per_sec: res.gas && res.cold > 0 ? (res.gas / 1e6) / (res.cold / 1e3) : null,
                source: snapLabel,
              });
              if (observationSource === "baseline-only") observationSource = snapLabel;
            }
          }
        }
      }
    }
  }

  // Determine exact invalidated vs cached suites
  const affectedSuites = [];
  const cachedSuites = [];
  for (const s of allSuiteDefs) {
    const triggeredBy = [];
    if (s.isGlobDefined) {
      for (const p of touchedSet) {
        if (matchAnyGlob(p, s.globs)) triggeredBy.push(p);
      }
    } else {
      for (const src of s.srcs) {
        if (touchedSet.has(src)) triggeredBy.push(src);
      }
    }
    const sharedHits = [];
    for (const sh of s.sharedInputs) {
      if (touchedSet.has(sh)) sharedHits.push(sh);
    }
    const isAffected = triggeredBy.length > 0 || sharedHits.length > 0;
    const entry = {
      suite: s.suite,
      target: s.target,
      summary: s.summary,
      status: isAffected ? "invalidated" : "cached",
      triggeredBy: triggeredBy.length > 0 ? triggeredBy : sharedHits,
      triggerKind: triggeredBy.length > 0 ? "direct-source" : sharedHits.length > 0 ? "shared-build-input" : "none",
      sourceCount: s.isGlobDefined ? s.globs.length : s.srcs.length,
    };
    if (isAffected) affectedSuites.push(entry);
    else cachedSuites.push(entry);
  }

  // Optional live benchmark execution (bounded to affected suites when explicitly requested)
  const executedSuites = [];
  if (runBenchmarks && affectedSuites.length > 0 && affectedSuites.length <= 6) {
    const smthrsScript = path.join(repoRoot, "scripts/smthrs");
    if (fs.existsSync(smthrsScript)) {
      const targets = affectedSuites.map((s) => s.target);
      const res = spawnSync("sh", [smthrsScript, "ci", ...targets], {
        cwd: repoRoot,
        encoding: "utf8",
        timeout: 180_000,
      });
      if (res.status === 0) {
        observationSource = "fresh-measured";
        for (const s of affectedSuites) {
          executedSuites.push(s.suite);
          const latest = safeReadJson(path.join(repoRoot, "bench", s.suite, ".results", "latest.json"));
          if (latest?.benchmarks?.length) {
            for (const b of latest.benchmarks) {
              observedMap.set(`${s.suite}:${b.name}`, { ...b, suite: s.suite, source: "fresh-measured" });
            }
          }
        }
      }
    }
  }

  // Build unified benchmark metric table (prioritizing affected suites, plus top regressions/improvements overall)
  const affectedNames = new Set(affectedSuites.map((s) => s.suite));
  const noisePct = benchCfg.noiseThresholdPct ?? 5;
  const warnPct = benchCfg.regressionWarnPct ?? 8;
  const failPct = benchCfg.regressionFailPct ?? 15;

  const allKeys = new Set([...baselineMap.keys(), ...observedMap.keys()]);
  const metrics = [];
  for (const key of allKeys) {
    const [suite, ...rest] = key.split(":");
    const name = rest.join(":");
    const base = baselineMap.get(key) || null;
    const obs = observedMap.get(key) || null;
    const currentP50 = obs?.p50_ns ?? base?.p50_ns ?? null;
    const currentP95 = obs?.p95_ns ?? base?.p95_ns ?? null;
    const baseP50 = base?.p50_ns ?? null;
    const deltaPct =
      obs && base && baseP50 > 0 && obs.p50_ns > 0
        ? Number((((obs.p50_ns - baseP50) / baseP50) * 100).toFixed(2))
        : null;
    let status = "baseline-only";
    if (obs && !base) status = "new-benchmark";
    else if (deltaPct !== null) {
      if (deltaPct >= failPct) status = "regression-severe";
      else if (deltaPct >= warnPct) status = "regression-warn";
      else if (deltaPct <= -warnPct) status = "improvement";
      else if (Math.abs(deltaPct) <= noisePct) status = "noise-band";
      else status = deltaPct > 0 ? "slight-slower" : "slight-faster";
    }
    metrics.push({
      suite,
      name,
      affected: affectedNames.has(suite),
      p50_ns: currentP50,
      p95_ns: currentP95,
      baseline_p50_ns: baseP50,
      ops_per_sec: obs?.ops_per_sec ?? base?.ops_per_sec ?? null,
      cv_pct: obs?.cv_pct ?? base?.cv_pct ?? null,
      delta_pct: deltaPct,
      status,
      source: obs?.source || "baseline-reference",
    });
  }

  metrics.sort((a, b) => {
    if (a.affected !== b.affected) return a.affected ? -1 : 1;
    const aObs = a.source !== "baseline-reference" ? 1 : 0;
    const bObs = b.source !== "baseline-reference" ? 1 : 0;
    if (bObs !== aObs) return bObs - aObs;
    const ad = a.delta_pct !== null ? Math.abs(a.delta_pct) : -1;
    const bd = b.delta_pct !== null ? Math.abs(b.delta_pct) : -1;
    if (bd !== ad) return bd - ad;
    return `${a.suite}:${a.name}`.localeCompare(`${b.suite}:${b.name}`);
  });

  const regressions = metrics.filter((m) => m.status === "regression-severe" || m.status === "regression-warn");
  const improvements = metrics.filter((m) => m.status === "improvement");
  const platformMismatch = Boolean(
    baselineMeta &&
      observedMeta &&
      ((baselineMeta.arch && observedMeta.arch && baselineMeta.arch !== observedMeta.arch) ||
        (baselineMeta.os && observedMeta.os && baselineMeta.os !== observedMeta.os)),
  );

  return {
    enabled: true,
    observationSource,
    executedSuites,
    baselineMeta,
    observedMeta,
    platformMismatch,
    noiseThresholdPct: noisePct,
    regressionWarnPct: warnPct,
    regressionFailPct: failPct,
    totalSuites: allSuiteDefs.length,
    affectedSuites,
    cachedSuites,
    metricsCount: metrics.length,
    metrics: metrics.slice(0, 120),
    regressions,
    improvements,
    latestCrossClientRun,
    crossClientReference: benchCfg.crossClientReference || null,
    fairnessNotes: Array.isArray(benchCfg.fairnessNotes) ? benchCfg.fairnessNotes : [],
  };
}

export function collectArtifactFootprint(repoRoot, config) {
  const artCfg = config.metrics?.artifacts ?? {};
  if (artCfg.enabled === false) return { enabled: false, items: [] };

  const items = [];
  const wasmBaseline = safeReadJson(path.join(repoRoot, artCfg.wasmBaselinePath || "tools/wasm_light_baseline.json"));
  if (wasmBaseline) {
    const livePath = path.join(repoRoot, wasmBaseline.artifact || "zig-out/npm/browser/zevm-light.wasm");
    const liveBytes = fs.existsSync(livePath) ? fs.statSync(livePath).size : null;
    const deltaBytes = liveBytes !== null ? liveBytes - wasmBaseline.bytes : null;
    const deltaPct =
      deltaBytes !== null && wasmBaseline.bytes > 0
        ? Number(((deltaBytes / wasmBaseline.bytes) * 100).toFixed(2))
        : null;
    items.push({
      id: "wasm-light",
      label: "Browser Light-Client WASM",
      path: wasmBaseline.artifact,
      baselineBytes: wasmBaseline.bytes,
      currentBytes: liveBytes,
      deltaBytes,
      deltaPct,
      status: liveBytes === null ? "baseline-only" : deltaPct > (artCfg.maxGrowthPct ?? 5) ? "warn" : "pass",
    });
  }

  const artReport = safeReadJson(path.join(repoRoot, artCfg.artifactsReportPath || "bench/.results/artifacts-final.json"));
  if (artReport?.artifacts) {
    for (const [key, info] of Object.entries(artReport.artifacts)) {
      const livePath = info.path ? path.join(repoRoot, info.path) : null;
      const liveBytes = livePath && fs.existsSync(livePath) ? fs.statSync(livePath).size : null;
      items.push({
        id: key,
        label: key.replace(/_/g, " "),
        path: info.path || key,
        baselineBytes: info.stripped_bytes ?? info.raw_bytes ?? null,
        rawBytes: info.raw_bytes ?? null,
        gzipBytes: info.gzip_bytes ?? null,
        currentBytes: liveBytes,
        deltaBytes: liveBytes !== null && info.raw_bytes ? liveBytes - info.raw_bytes : null,
        deltaPct:
          liveBytes !== null && info.raw_bytes
            ? Number((((liveBytes - info.raw_bytes) / info.raw_bytes) * 100).toFixed(2))
            : null,
        status: liveBytes === null ? "baseline-only" : "pass",
      });
    }
  }

  return {
    enabled: true,
    maxGrowthPct: artCfg.maxGrowthPct ?? 5,
    items,
  };
}

function parseUphillBaselineYaml(yamlText) {
  const map = new Map();
  if (!yamlText) return map;
  let currentCat = null;
  for (const rawLine of yamlText.split("\n")) {
    const catMatch = rawLine.match(/^([a-z0-9_-]+):\s*$/i);
    if (catMatch) {
      currentCat = catMatch[1];
      continue;
    }
    const scoreMatch = rawLine.match(/^\s{2}score:\s*(\d+(?:\.\d+)?)/);
    if (currentCat && scoreMatch) {
      map.set(currentCat, Number(scoreMatch[1]));
    }
  }
  return map;
}

export function collectUphillMetrics(repoRoot, changedPaths, config, { runUphill = false } = {}) {
  const upCfg = config.metrics?.uphill ?? {};
  if (upCfg.enabled === false) return { enabled: false, available: false, categories: [] };

  const reportAbs = path.join(repoRoot, upCfg.reportPath || ".uphill/report.json");
  let source = "cached-report";

  if (runUphill) {
    const candidates = [process.env.UPHILL_BIN, path.join(process.env.HOME || "", ".uphill/bin/uphill"), "uphill"].filter(Boolean);
    const bin = candidates.find((c) => c === "uphill" || fs.existsSync(c));
    if (bin) {
      const zvmDir = path.join(process.env.HOME || "", ".zvm/0.17.1");
      const nextPath = fs.existsSync(zvmDir) ? `${zvmDir}:${process.env.PATH || ""}` : process.env.PATH || "";
      const res = spawnSync(bin, ["--compact"], {
        cwd: repoRoot,
        encoding: "utf8",
        env: { ...process.env, PATH: nextPath },
        timeout: 120_000,
      });
      if (res.status === 0) source = "fresh-measured";
    }
  }

  let report = safeReadJson(reportAbs);
  // If running in a fresh jj workspace without .uphill/, check parent/default checkout only if not fresh
  if (!report && upCfg.reportPath) {
    const alt = path.resolve(repoRoot, "../../zevm", upCfg.reportPath);
    if (fs.existsSync(alt)) {
      report = safeReadJson(alt);
      source = "sibling-snapshot";
    }
  }

  const baselineScores = parseUphillBaselineYaml(
    safeReadText(path.join(repoRoot, upCfg.baselinePath || ".agents/uphill/uphill.baseline.yaml")),
  );

  if (!report || !Array.isArray(report.categories)) {
    return {
      enabled: true,
      available: false,
      source: "unavailable",
      overallScore: null,
      categories: [],
      touchedFileIssues: [],
    };
  }

  const touchedSet = new Set(changedPaths.map(normalizeRelPath));
  const categories = [];
  const touchedFileIssues = [];

  for (const cat of report.categories) {
    const baseScore = baselineScores.has(cat.name) ? baselineScores.get(cat.name) : null;
    const score = Math.round(Number(cat.score ?? 0));
    const metricsSummary = [];
    for (const m of cat.metrics ?? []) {
      const failingItems = [];
      for (const item of m.items ?? []) {
        const itemPath = normalizeRelPath(item.name || "");
        const failed =
          item.value === false ||
          item.value === "fail" ||
          (typeof item.score === "number" && item.score < 90);
        if (failed && touchedSet.has(itemPath)) {
          touchedFileIssues.push({
            category: cat.title || cat.name,
            metric: m.title || m.name,
            file: itemPath,
            value: item.value,
            note: item.note || m.description || "",
          });
        }
        if (failed) failingItems.push(itemPath);
      }
      metricsSummary.push({
        name: m.name,
        title: m.title || m.name,
        score: Math.round(Number(m.score ?? 100)),
        value: m.value,
        unit: m.unit || null,
        failingCount: failingItems.length,
        description: m.description || "",
      });
    }
    categories.push({
      name: cat.name,
      title: cat.title || cat.name,
      description: cat.description || "",
      score,
      baselineScore: baseScore,
      delta: baseScore !== null ? score - baseScore : null,
      metrics: metricsSummary,
    });
  }

  const overallScore = categories.length
    ? Math.round(categories.reduce((s, c) => s + c.score, 0) / categories.length)
    : null;

  return {
    enabled: true,
    available: true,
    source,
    overallScore,
    categories,
    touchedFileIssues: touchedFileIssues.slice(0, 30),
  };
}

export function collectFormalAndQualification(repoRoot, changedFiles, fileMetricsByPath, config) {
  const fCfg = config.metrics?.formalVerification ?? {};
  if (fCfg.enabled === false) {
    return { enabled: false, smtPins: [], lean: null, llvmExports: [], fuzzTargetsTotal: 0, qualificationHits: [] };
  }

  const changedMap = new Map(changedFiles.map((f) => [normalizeRelPath(f.path), f]));

  // 1. SMT Model Pins (file::fnName -> sha) + SMT-LIB2 proof count
  const smtPinsRaw = safeReadJson(path.join(repoRoot, fCfg.smtPinsPath || "verify/smt/model_pins.json")) || {};
  const smtPinsTotal = Object.keys(smtPinsRaw).length;
  const smtProofsDir = path.join(repoRoot, fCfg.smtProofsDir || "verify/smt/proofs");
  let smtProofFilesTotal = 0;
  if (fs.existsSync(smtProofsDir)) {
    smtProofFilesTotal = fs.readdirSync(smtProofsDir).filter((x) => x.endsWith(".smt2")).length;
  }
  const smtPinsTouched = [];
  for (const [pinKey, hash] of Object.entries(smtPinsRaw)) {
    const [pinFile, fnName] = pinKey.split("::");
    const normPinFile = normalizeRelPath(pinFile);
    if (!changedMap.has(normPinFile)) continue;
    const diffFile = changedMap.get(normPinFile);
    const afterMetrics = fileMetricsByPath[normPinFile]?.after;
    const fnInfo = afterMetrics?.functions?.find((fn) => fn.name === fnName);
    let functionBodyTouched = false;
    let pinLine = fnInfo?.startLine || 1;
    if (fnInfo) {
      for (const hunk of diffFile.hunks ?? []) {
        for (const ln of hunk.lines ?? []) {
          if (ln.type === "add" && ln.newLine >= fnInfo.startLine && ln.newLine <= fnInfo.endLine) {
            functionBodyTouched = true;
            pinLine = ln.newLine;
            break;
          }
          if (ln.type === "del" && ln.oldLine >= fnInfo.startLine && ln.oldLine <= fnInfo.endLine) {
            functionBodyTouched = true;
            pinLine = fnInfo.startLine;
            break;
          }
        }
        if (functionBodyTouched) break;
      }
    }
    smtPinsTouched.push({
      key: pinKey,
      file: normPinFile,
      functionName: fnName,
      line: pinLine,
      pinHash: hash,
      status: functionBodyTouched ? "function-modified" : "file-touched",
    });
  }

  // 2. Lean 4 specification count & 0-sorry check
  let lean = null;
  const leanDir = path.join(repoRoot, fCfg.leanDir || "spec/lean");
  if (fs.existsSync(leanDir)) {
    let leanFiles = 0;
    let theoremCount = 0;
    let sorryCount = 0;
    const touchedLeanFiles = [];
    const stack = [leanDir];
    while (stack.length > 0) {
      const dir = stack.pop();
      for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
        if (entry.name.startsWith(".")) continue;
        const full = path.join(dir, entry.name);
        if (entry.isDirectory()) {
          stack.push(full);
        } else if (entry.name.endsWith(".lean")) {
          leanFiles += 1;
          const rel = normalizeRelPath(path.relative(repoRoot, full));
          if (changedMap.has(rel)) touchedLeanFiles.push(rel);
          const txt = safeReadText(full);
          // Strip nested Lean block comments /- ... -/, line comments -- ..., and string literals
          const stripped = stripLeanCommentsAndStrings(txt);
          theoremCount += (stripped.match(/^\s*(?:theorem|lemma)\s+/gm) || []).length;
          sorryCount += (stripped.match(/\bsorry\b/g) || []).length;
        }
      }
    }
    lean = { leanFiles, theoremCount, sorryCount, zeroSorry: sorryCount === 0, touchedLeanFiles };
  }

  // 3. LLVM IR exported kernels (verify/zig/verify_exports.zig)
  const llvmExportsPath = path.join(repoRoot, fCfg.llvmExportsPath || "verify/zig/verify_exports.zig");
  let llvmExportCount = 0;
  const llvmTouched = [];
  if (fs.existsSync(llvmExportsPath)) {
    const txt = safeReadText(llvmExportsPath);
    llvmExportCount = (txt.match(/\bexport\s+fn\s+/g) || []).length;
    for (const m of txt.matchAll(/@import\("([^"]+\.zig)"\)/g)) {
      const resolved = normalizeRelPath(path.posix.join(path.posix.dirname(fCfg.llvmExportsPath || "verify/zig/verify_exports.zig"), m[1]));
      if (changedMap.has(resolved)) llvmTouched.push(resolved);
    }
  }

  // 4. Zean Zig-AIR formal verification units
  let zeanUnitsTotal = 0;
  const zeanTouched = [];
  const zeanDir = path.join(repoRoot, fCfg.zeanDir || "verify/zean");
  if (fs.existsSync(zeanDir)) {
    for (const f of fs.readdirSync(zeanDir).filter((x) => x.endsWith(".zig"))) {
      zeanUnitsTotal += 1;
      const rel = normalizeRelPath(path.relative(repoRoot, path.join(zeanDir, f)));
      if (changedMap.has(rel)) zeanTouched.push(rel);
    }
  }

  // 5. Fuzz targets count (supports ZEVM src/fuzz and Guillotine test/fuzz)
  let fuzzTargetsTotal = 0;
  const fuzzDirs = Array.isArray(fCfg.fuzzDirs) && fCfg.fuzzDirs.length > 0 ? fCfg.fuzzDirs : ["src/fuzz", "test/fuzz"];
  for (const relFuzzDir of fuzzDirs) {
    const fuzzDir = path.join(repoRoot, relFuzzDir);
    if (!fs.existsSync(fuzzDir)) continue;
    for (const f of fs.readdirSync(fuzzDir).filter((x) => x.endsWith(".zig") && x !== "byte_input.zig")) {
      const txt = safeReadText(path.join(fuzzDir, f));
      const stdFuzz = (txt.match(/\b(?:std\.testing|byte_input)\.fuzz\s*\(/g) || []).length;
      const campaignFuzz = stdFuzz > 0 ? 0 : (txt.match(/^\s*pub\s+fn\s+fuzz[A-Za-z0-9_]*\s*\(/gm) || []).length;
      fuzzTargetsTotal += stdFuzz + campaignFuzz;
    }
  }
  const touchedFuzzFiles = [...changedMap.keys()].filter((p) =>
    matchAnyGlob(p, fCfg.fuzzGlobs || ["src/fuzz/**/*.zig", "test/fuzz/**/*.zig", "**/*_fuzz*.zig"]),
  );

  // 6. Release qualification assertion map hits
  const qualPath = path.join(repoRoot, fCfg.qualificationMapPath || "docs/specs/qualification/assertion-map.json");
  const qualJson = safeReadJson(qualPath);
  const qualificationHits = [];
  const totalQualRecords = qualJson?.records?.length ?? 0;
  const coveredQualRecords = (qualJson?.records ?? []).filter((r) => r.coverageStatus === "covered").length;
  for (const rec of qualJson?.records ?? []) {
    const ident = String(rec.assertionIdentifier || "");
    const matchedFiles = [...changedMap.keys()].filter((p) => ident.includes(p) || ident.includes(path.posix.basename(p)));
    if (matchedFiles.length > 0) {
      qualificationHits.push({
        surfaceId: rec.surfaceId,
        section: rec.surfaceSection,
        category: rec.surfaceCategory,
        coverageStatus: rec.coverageStatus,
        expectedOutcome: rec.expectedContractOutcome,
        matchedFiles,
      });
    }
  }

  return {
    enabled: true,
    smtPinsTotal,
    smtProofFilesTotal,
    smtPinsTouched,
    lean,
    llvmExportCount,
    llvmTouched: [...new Set(llvmTouched)],
    zeanUnitsTotal,
    zeanTouched,
    fuzzTargetsTotal,
    touchedFuzzFiles,
    qualificationTotal: totalQualRecords,
    qualificationCovered: coveredQualRecords,
    qualificationHits,
    smtRunCommand: fCfg.smtRunCommand || "python3 verify/smt/run_smt_suite.py",
    leanBuildCommand: fCfg.leanBuildCommand || "(cd spec/lean && lake build --wfail ZevmSpec zevm-spec)",
  };
}

export function collectGovernanceAndCi(repoRoot, changedFiles, baseNativePinsText, headNativePinsText, benchMetrics, config) {
  const govCfg = config.metrics?.governance ?? {};
  const changedPaths = changedFiles.map((f) => normalizeRelPath(f.path));

  // Protected paths from config + .smithers/factory.json
  const factoryJson = safeReadJson(path.join(repoRoot, govCfg.factoryJsonPath || ".smithers/factory.json"));
  const protectedPatterns = [
    ...new Set([...(govCfg.protectedPaths ?? []), ...(factoryJson?.github?.protectedPaths ?? [])]),
  ];
  const protectedHits = [];
  for (const p of changedPaths) {
    const matched = protectedPatterns.filter((pat) => matchGlob(p, pat));
    if (matched.length > 0) {
      protectedHits.push({ file: p, matchedRules: matched });
    }
  }

  // Native upstream dependency pin diffs
  const nativePinDiffs = [];
  if (baseNativePinsText || headNativePinsText) {
    let baseObj = {};
    let headObj = {};
    try {
      baseObj = baseNativePinsText ? JSON.parse(baseNativePinsText) : {};
    } catch {}
    try {
      headObj = headNativePinsText ? JSON.parse(headNativePinsText) : {};
    } catch {}
    const deps = new Set([...Object.keys(baseObj), ...Object.keys(headObj)]);
    for (const dep of deps) {
      const before = baseObj[dep]?.revision || null;
      const after = headObj[dep]?.revision || null;
      const repo = headObj[dep]?.repository || baseObj[dep]?.repository || "";
      if (before !== after) {
        nativePinDiffs.push({
          dependency: dep,
          repository: repo,
          before,
          after,
          compareUrl:
            repo && before && after
              ? `https://github.com/${repo}/compare/${before.slice(0, 12)}...${after.slice(0, 12)}`
              : null,
        });
      }
    }
  }

  // Smithers CI target impact estimation (config-driven first, fallback to PACKAGE.ts defaults)
  const ciTargets = [];
  const addTarget = (label, summary, globs, tier = "fast") => {
    const hits = changedPaths.filter((p) => matchAnyGlob(p, globs));
    ciTargets.push({
      label,
      summary,
      tier,
      status: hits.length > 0 ? "invalidated" : "cached",
      triggeredBy: hits.slice(0, 8),
      triggerCount: hits.length,
    });
  };

  const configuredTargets = config.metrics?.ciTargets;
  if (Array.isArray(configuredTargets) && configuredTargets.length > 0) {
    for (const t of configuredTargets) {
      addTarget(t.label, t.summary || t.label, t.globs || [], t.tier || "fast");
    }
  } else if (fs.existsSync(path.join(repoRoot, "PACKAGE.ts"))) {
    const zigSourceGlobs = ["build.zig", "build.zig.zon", "native-dependencies.json", "src/**", "tools/**", "include/**", "bench/**/*.zig", "npm/zevm/native/**", "npm/platforms/**"];
    addTarget("//:fmt", "Zig formatting check (zig fmt --check)", ["build.zig", "build.zig.zon", "src/**/*.zig", "tools/**/*.zig", "bench/**/*.zig"], "fast");
    addTarget("//:js-check", "Node syntax check for npm JS and tools/*.mjs", ["npm/zevm/src/**", "npm/zevm/scripts/**", "tools/*.mjs", "tools/*.js", "tools/**/*.mjs"], "fast");
    addTarget("//:docs-mirror", "Astro/Starlight docs mirror parity", ["tools/docs_mirror.mjs", "docs/**/*.md", "docs/**/*.mdx"], "fast");
    addTarget("//:llms-check", "docs/public/llms.txt synchronization", ["tools/generate_llms_txt.mjs", "docs/astro.config.mjs", "docs/**/*.md", "docs/**/*.mdx", "docs/public/llms*.txt"], "fast");
    addTarget("//.smithers:factory-check", "Smithers FACTORY.ts -> factory.json projection check", [".smithers/FACTORY.ts", ".smithers/factory.json", ".smithers/flows/**"], "fast");
    addTarget("//.smithers:home-check", "3-audience HOME.mjs -> home.json projection check", [".smithers/HOME.mjs", ".smithers/home.json", "tools/home_projection.mjs"], "fast");
    addTarget("//.smithers:wiki-check", "Obsidian wiki links & mythical history check", [".smithers/wiki/**", ".smithers/history/**", ".smithers/coding-project.json", "tools/wiki_sync.mjs"], "fast");
    addTarget("//:factory-tools-test", "Node unit tests for factory, audit & review tooling", ["tools/*.mjs", "tools/changeset_review/**", ".smithers/HOME.mjs", ".smithers/wiki/**", ".smithers/review.config.json"], "fast");
    addTarget("//bench:deps-check", "Exact transitive Zig source soundness for bench PACKAGE.ts", ["src/**/*.zig", "bench/**/*.zig", "bench/**/PACKAGE.ts", "tools/bench_deps_check.mjs"], "fast");
    addTarget("//:dependency-preflight", "Zig 0.17.1 & build.zig.zon pin validation", zigSourceGlobs, "core");
    addTarget("//:build", "Build ZEVM CLI binary", zigSourceGlobs, "core");
    addTarget("//:test", "Fast Zig unit, startup-smoke & test-graph suite", zigSourceGlobs, "core");
    addTarget("//:c-smoke", "C ABI static-library smoke test", zigSourceGlobs, "core");
    addTarget("//:npm-smoke", "Node-API native addon smoke test", [...zigSourceGlobs, "npm/zevm/**"], "core");
    addTarget("//:qualification-check", "Release qualification assertion map validation", [...zigSourceGlobs, "docs/specs/qualification/**"], "release");
    addTarget("//:release-binaries", "ReleaseSafe ZEVM CLI binary artifact", zigSourceGlobs, "release");
  }

  for (const s of benchMetrics?.affectedSuites ?? []) {
    ciTargets.push({
      label: s.target,
      summary: `Benchmark suite: ${s.summary}`,
      tier: "bench",
      status: "invalidated",
      triggeredBy: s.triggeredBy.slice(0, 8),
      triggerCount: s.triggeredBy.length,
    });
  }
  for (const s of benchMetrics?.cachedSuites ?? []) {
    ciTargets.push({
      label: s.target,
      summary: `Benchmark suite: ${s.summary}`,
      tier: "bench",
      status: "cached",
      triggeredBy: [],
      triggerCount: 0,
    });
  }

  const invalidatedCount = ciTargets.filter((t) => t.status === "invalidated").length;
  const cachedCount = ciTargets.filter((t) => t.status === "cached").length;

  return {
    personOnlyMerge:
      factoryJson?.github?.changes !== "send-upstream" &&
      factoryJson?.policy?.approvals?.approve === "person" &&
      factoryJson?.policy?.approvals?.merge === "person",
    maintainers: factoryJson?.github?.maintainers ?? config.repo?.maintainers ?? [],
    protectedPathsTotal: protectedPatterns.length,
    protectedHits,
    nativePinDiffs,
    ciTargets,
    ciSummary: {
      total: ciTargets.length,
      invalidated: invalidatedCount,
      cached: cachedCount,
      cacheHitRatePct: ciTargets.length ? Math.round((cachedCount / ciTargets.length) * 100) : 100,
    },
  };
}
