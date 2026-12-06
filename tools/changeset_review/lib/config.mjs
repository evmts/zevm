/**
 * Generalized Changeset Review Configuration schema, validator, repo auto-detector,
 * and AI-ready configuration synthesizer (`init`).
 *
 * Works across any repository (Zig, Rust, TypeScript/JS, Go, Python, C/C++), while
 * supporting deep, custom AI-generated configurations like `.smithers/review.config.json`
 * for evmts/zevm and evmts/guillotine.
 */

import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { normalizeRelPath } from "./glob.mjs";

export const CONFIG_SCHEMA_VERSION = "smithers-changeset-review-config.v1";
export const DEFAULT_CONFIG_REL_PATH = ".smithers/review.config.json";

const LIB_DIR = path.dirname(fileURLToPath(import.meta.url));
const PRESETS_DIR = path.resolve(LIB_DIR, "..", "presets");

export const DEFAULT_RISK_WEIGHTS = {
  scope: 0.12,
  blastRadius: 0.18,
  safetyConsensus: 0.22,
  performance: 0.14,
  codeHealth: 0.12,
  verification: 0.12,
  governance: 0.1,
};

export const DEFAULT_THRESHOLDS = {
  low: 25,
  moderate: 50,
  elevated: 75,
};

const COLOR_PALETTE = [
  "#f97316",
  "#38bdf8",
  "#a855f7",
  "#10b981",
  "#facc15",
  "#14b8a6",
  "#f43f5e",
  "#60a5fa",
  "#c084fc",
  "#fb923c",
];

function safeReadJson(filePath) {
  try {
    if (!fs.existsSync(filePath)) return null;
    return JSON.parse(fs.readFileSync(filePath, "utf8"));
  } catch {
    return null;
  }
}

function safeReadText(filePath) {
  try {
    if (!fs.existsSync(filePath)) return "";
    return fs.readFileSync(filePath, "utf8");
  } catch {
    return "";
  }
}

export function detectRepoProfile(repoRoot) {
  const has = (rel) => fs.existsSync(path.join(repoRoot, rel));
  const ecosystems = [];
  if (has("build.zig") || has("build.zig.zon")) ecosystems.push("zig");
  if (has("Cargo.toml")) ecosystems.push("rust");
  if (has("tsconfig.json") || has("package.json")) ecosystems.push("typescript");
  if (has("go.mod")) ecosystems.push("go");
  if (has("pyproject.toml") || has("setup.py")) ecosystems.push("python");
  if (ecosystems.length === 0) ecosystems.push("generic");

  const pkgJson = safeReadJson(path.join(repoRoot, "package.json"));
  const factoryJson = safeReadJson(path.join(repoRoot, ".smithers/factory.json"));
  const workspaceTs = safeReadText(path.join(repoRoot, ".smithers/WORKSPACE.ts"));
  const agentsMd = safeReadText(path.join(repoRoot, "AGENTS.md"));
  const claudeMd = safeReadText(path.join(repoRoot, "CLAUDE.md"));
  const readmeMd = safeReadText(path.join(repoRoot, "README.md"));

  let repoSlug = null;
  const wsRepoMatch = workspaceTs.match(/repository\s*:\s*["']([^"']+)["']/);
  if (wsRepoMatch) repoSlug = wsRepoMatch[1];
  if (!repoSlug && pkgJson?.repository) {
    const raw = typeof pkgJson.repository === "string" ? pkgJson.repository : pkgJson.repository.url || "";
    const m = raw.match(/github\.com[/:]([^/]+\/[^/.]+)/i);
    if (m) repoSlug = m[1];
  }
  if (!repoSlug) {
    repoSlug = `local/${path.basename(repoRoot)}`;
  }

  const vcs = has(".jj") ? "jj" : "git";
  const hasSmithers = has(".smithers/WORKSPACE.ts") || has(".smithers/FACTORY.ts") || has(".smithers/PACKAGE.ts") || has("PACKAGE.ts");
  const hasUphill = has(".agents/uphill/uphill.yaml") || has(".uphill/report.json");
  const hasBenchBaseline = has("bench/baseline.json") || has("docs/public/benchmarks/evm2-linux.json");
  const hasSmtPins = has("verify/smt/model_pins.json");
  const hasLean = has("spec/lean") || has("verify/lean");
  const hasZean = has("verify/zean");
  const hasQualificationMap = has("docs/specs/qualification/assertion-map.json");
  const hasNativePins = has("native-dependencies.json");
  const hasWiki = has(".smithers/wiki");

  const topSrcDirs = [];
  const srcRoot = path.join(repoRoot, "src");
  if (fs.existsSync(srcRoot)) {
    for (const entry of fs.readdirSync(srcRoot, { withFileTypes: true })) {
      if (entry.isDirectory() && !entry.name.startsWith(".")) {
        topSrcDirs.push(entry.name);
      }
    }
    topSrcDirs.sort();
  }

  const protectedPaths = Array.isArray(factoryJson?.github?.protectedPaths)
    ? [...factoryJson.github.protectedPaths]
    : [];
  const maintainers = Array.isArray(factoryJson?.github?.maintainers)
    ? [...factoryJson.github.maintainers]
    : [];

  let detectedPreset = "generic";
  if (repoSlug.toLowerCase().endsWith("/zevm") || (has("src/tx_processor.zig") && has("src/flat") && has("src/pathtrie"))) {
    detectedPreset = "zevm";
  } else if (
    repoSlug.toLowerCase().endsWith("/guillotine") ||
    (has("src/evm.zig") && has("src/bytecode") && has("src/frame"))
  ) {
    detectedPreset = "guillotine";
  }

  return {
    repoRoot,
    repoSlug,
    repoName: pkgJson?.name || path.basename(repoRoot),
    ecosystems,
    primaryLanguage: ecosystems[0],
    vcs,
    detectedPreset,
    hasSmithers,
    hasUphill,
    hasBenchBaseline,
    hasSmtPins,
    hasLean,
    hasZean,
    leanDir: has("spec/lean") ? "spec/lean" : has("verify/lean") ? "verify/lean" : "spec/lean",
    hasQualificationMap,
    hasNativePins,
    hasWiki,
    topSrcDirs,
    protectedPaths,
    maintainers,
    hasAgentsMd: Boolean(agentsMd),
    hasClaudeMd: Boolean(claudeMd),
    readmeFirstLine: readmeMd.split("\n").find((l) => l.trim().length > 0)?.replace(/^#+\s*/, "").trim() || "",
  };
}

export function loadPresetConfig(presetName) {
  const candidate = path.join(PRESETS_DIR, `${presetName}.review.config.json`);
  if (!fs.existsSync(candidate)) return null;
  return safeReadJson(candidate);
}

export function synthesizeGenericConfig(profile) {
  const layers = [
    {
      id: "interfaces",
      rank: 0,
      title: "Entrypoints & Public Interfaces",
      color: "#38bdf8",
      summary: "CLI, HTTP/RPC handlers, public libraries, and external bindings.",
      firstTimeExplainer: "Start here to see how users and external systems invoke this repository.",
      patterns: ["bin/**", "cli/**", "api/**", "include/**", "sdk/**", "src/main.*", "src/cli.*", "src/index.*"],
      keyFiles: [],
      connectsTo: ["core"],
    },
    {
      id: "core",
      rank: 1,
      title: "Core Domain Logic",
      color: "#f97316",
      summary: "Primary domain modules under src/.",
      firstTimeExplainer: "This layer implements the core algorithms, state machines, and business invariants.",
      patterns: ["src/**"],
      keyFiles: [],
      connectsTo: ["verification", "tooling"],
    },
    {
      id: "verification",
      rank: 2,
      title: "Tests, Benchmarks & Verification",
      color: "#10b981",
      summary: "Automated tests, benchmarks, fuzzers, and formal specifications.",
      firstTimeExplainer: "Guards correctness and performance regressions before changes land.",
      patterns: ["test/**", "tests/**", "bench/**", "spec/**", "verify/**", "**/*_test.*", "**/*.test.*", "**/*.spec.*"],
      keyFiles: [],
      connectsTo: [],
    },
    {
      id: "tooling",
      rank: 3,
      title: "Build Graph, CI & Documentation",
      color: "#a855f7",
      summary: "Build definitions, Smithers workflows, CI pipelines, and docs.",
      firstTimeExplainer: "Defines how code is built, verified, cached, and documented.",
      patterns: [".smithers/**", ".github/**", "docs/**", "tools/**", "scripts/**", "PACKAGE.ts", "build.*", "package.json"],
      keyFiles: [],
      connectsTo: [],
    },
  ];

  const subsystems = profile.topSrcDirs.slice(0, 10).map((dir, idx) => ({
    id: dir.toLowerCase().replace(/[^a-z0-9]+/g, "-"),
    title: `src/${dir}`,
    layer: "core",
    color: COLOR_PALETTE[idx % COLOR_PALETTE.length],
    riskWeight: 1.0,
    summary: `Core module directory src/${dir}/.`,
    firstTimeWhy: `Holds implementation files for the ${dir} subsystem.`,
    patterns: [`src/${dir}/**`],
    publicSurfaces: [dir],
    benchmarks: [],
    formalLayers: [],
    invariants: ["Preserve existing unit/integration tests and public contracts."],
  }));

  subsystems.push(
    {
      id: "core-src",
      title: "Root Source Modules",
      layer: "core",
      color: "#f97316",
      riskWeight: 1.05,
      summary: "Top-level source files directly under src/.",
      firstTimeWhy: "Shared core modules and entrypoints.",
      patterns: ["src/**"],
      publicSurfaces: ["Core API"],
      benchmarks: [],
      formalLayers: [],
      invariants: ["Keep error handling explicit and avoid regressions on hot paths."],
    },
    {
      id: "tests-bench",
      title: "Tests & Benchmarks",
      layer: "verification",
      color: "#10b981",
      riskWeight: 0.7,
      summary: "Test suites, fixtures, and performance benchmarks.",
      firstTimeWhy: "Automated verification protecting against functional and performance regressions.",
      patterns: ["test/**", "tests/**", "bench/**", "**/*_test.*", "**/*.test.*", "**/*.spec.*"],
      publicSurfaces: ["Verification"],
      benchmarks: [],
      formalLayers: [],
      invariants: ["Never skip, delete, or weaken assertions to hide failures."],
    },
    {
      id: "ci-docs",
      title: "Build, CI & Docs",
      layer: "tooling",
      color: "#a855f7",
      riskWeight: 0.85,
      summary: "Repository automation, Smithers workflows, CI config, and documentation.",
      firstTimeWhy: "Controls build reproducibility, trust boundaries, and developer onboarding.",
      patterns: [".smithers/**", ".github/**", "docs/**", "tools/**", "scripts/**", "PACKAGE.ts", "README.md", "AGENTS.md", "CLAUDE.md"],
      publicSurfaces: ["CI & Docs"],
      benchmarks: [],
      formalLayers: [],
      invariants: ["Never expose write secrets to untrusted pull requests."],
    },
  );

  const forbiddenPatterns =
    profile.primaryLanguage === "zig"
      ? [
          {
            id: "zig-panic",
            label: "Runtime @panic or unreachable",
            regex: "(?:@panic\\s*\\(|\\bunreachable\\b)",
            fileGlobs: ["src/**/*.zig"],
            excludeGlobs: ["**/*_test.zig", "src/fuzz/**"],
            severity: "high",
          },
          {
            id: "zig-empty-catch",
            label: "Swallowed error (empty catch {})",
            regex: "\\bcatch\\s*\\{\\s*\\}",
            fileGlobs: ["src/**/*.zig"],
            excludeGlobs: ["**/*_test.zig", "src/fuzz/**"],
            severity: "high",
          },
          {
            id: "zig-debug-print",
            label: "Raw std.debug.print in production",
            regex: "std\\.debug\\.print\\s*\\(",
            fileGlobs: ["src/**/*.zig"],
            excludeGlobs: ["**/*_test.zig", "src/fuzz/**"],
            severity: "medium",
          },
        ]
      : [
          {
            id: "empty-catch",
            label: "Swallowed exception in empty catch block",
            regex: "\\bcatch\\s*(?:\\([^)]*\\))?\\s*\\{\\s*\\}",
            fileGlobs: ["src/**"],
            excludeGlobs: ["**/*.test.*", "**/*.spec.*"],
            severity: "medium",
          },
          {
            id: "todo-fixme",
            label: "Deferred TODO / FIXME / HACK marker",
            regex: "\\b(TODO|FIXME|XXX|HACK)\\b",
            fileGlobs: ["src/**"],
            excludeGlobs: ["**/*.test.*", "**/*.spec.*"],
            severity: "low",
          },
        ];

  return {
    schemaVersion: CONFIG_SCHEMA_VERSION,
    generatedBy: "changeset-review init (generic static profile)",
    repo: {
      slug: profile.repoSlug,
      name: profile.repoName,
      tagline: profile.readmeFirstLine || `${profile.repoName} (${profile.primaryLanguage})`,
      primaryLanguage: profile.primaryLanguage,
      vcs: profile.vcs,
      homepageUrl: "",
      docsUrl: "",
      factoryUrl: `https://smithers.sh/${profile.repoSlug}`,
      benchmarksUrl: "https://benchmarks.smithers.sh",
      githubUrl: profile.repoSlug.startsWith("local/") ? "" : `https://github.com/${profile.repoSlug}`,
      defaultBase: "main",
      maintainers: profile.maintainers,
    },
    onboarding: {
      elevatorPitch: `${profile.repoName} is a ${profile.primaryLanguage} repository. Run the AI config enrichment workflow (.smithers/flows/changeset-review-init) to populate bespoke architecture primers and domain glossary terms.`,
      howItWorksSummary: "Review the highlighted architecture layers below to see how this changeset fits into the repository, then step through the guided walkthrough tour in logical dependency order.",
      quickStartCommands: [
        { label: "Run changeset review", command: "node tools/changeset_review.mjs run" },
      ],
      readingTips: [
        "Start with the System Architecture Map to see which layers changed before opening individual diffs.",
        "Check Blast Radius and Missing Coupled Files before approving refactors.",
        "Use the Guided Tour (j/k keys) instead of reading files alphabetically.",
      ],
      architectureLayers: layers,
      glossary: [
        {
          term: "Blast Radius",
          aliases: ["dependents", "callers", "ripple"],
          category: "Review",
          short: "The set of downstream files and public surfaces that transitively depend on modified code.",
          detail: "Computed from static imports across the repository so reviewers immediately see hidden callers affected by a change.",
        },
        {
          term: "Co-Change Coupling",
          aliases: ["temporal coupling", "coupled files"],
          category: "Review",
          short: "Files that historically change together in the same commits.",
          detail: "If file A changed without file B when they co-changed in >45% of past commits, file B may be a forgotten test, doc, or mirror update.",
        },
      ],
    },
    subsystems,
    lenses: [
      {
        id: "correctness",
        title: "Correctness & Invariants",
        color: "#f43f5e",
        priority: 1,
        focus: "Check edge cases, error propagation, state transitions, boundary conditions, and invariant preservation.",
        triggerPatterns: ["src/**"],
        mustCheck: ["Verify error paths return typed errors instead of crashing or swallowing failures."],
        verificationCommand: profile.hasSmithers ? "scripts/smthrs ci '//...'" : "npm test",
      },
      {
        id: "security-trust",
        title: "Security & Trust Boundaries",
        color: "#a855f7",
        priority: 2,
        focus: "Validate untrusted inputs, auth/secret isolation, CI permissions, and protected paths.",
        triggerPatterns: [".github/**", ".smithers/**", "src/**"],
        mustCheck: ["Confirm untrusted PRs never receive write credentials or bypass merge gates."],
        verificationCommand: "",
      },
      {
        id: "performance",
        title: "Performance & Footprint",
        color: "#f97316",
        priority: 3,
        focus: "Check hot-path allocations, algorithmic complexity, benchmark deltas, and binary/artifact growth.",
        triggerPatterns: ["src/**", "bench/**"],
        mustCheck: ["Inspect affected benchmark suites and confirm no unexplained p50/p95 regression."],
        verificationCommand: profile.hasBenchBaseline ? "scripts/smthrs ci '//bench/...'" : "",
      },
      {
        id: "verification",
        title: "Tests & Maintainability",
        color: "#10b981",
        priority: 4,
        focus: "Verify modified production logic has focused regression tests, clean modularity, and up-to-date docs.",
        triggerPatterns: ["**"],
        mustCheck: ["Confirm every modified production module has corresponding test coverage."],
        verificationCommand: "",
      },
    ],
    metrics: {
      codeHealth: {
        maxFunctionLines: 70,
        maxFileLines: 500,
        maxLineLength: 120,
        targetAssertionDensityPerKloc: 10,
        forbiddenPatterns,
        perfHazardPatterns: [],
      },
      uphill: {
        enabled: profile.hasUphill,
        configPath: ".agents/uphill/uphill.yaml",
        baselinePath: ".agents/uphill/uphill.baseline.yaml",
        reportPath: ".uphill/report.json",
      },
      benchmarks: {
        enabled: profile.hasBenchBaseline,
        baselinePath: "bench/baseline.json",
        reportPath: "bench/.results/report.json",
        suitesGlob: "bench/*/PACKAGE.ts",
        noiseThresholdPct: 5,
        regressionWarnPct: 8,
        regressionFailPct: 15,
        crossClientReportDir: "bench/cross-client/results",
      },
      artifacts: {
        enabled: false,
        wasmBaselinePath: "tools/wasm_light_baseline.json",
        artifactsReportPath: "bench/.results/artifacts-final.json",
        maxGrowthPct: 5,
      },
      formalVerification: {
        enabled: profile.hasSmtPins || profile.hasLean || profile.hasZean,
        smtPinsPath: "verify/smt/model_pins.json",
        smtProofsDir: "verify/smt/proofs",
        leanDir: profile.leanDir || "spec/lean",
        llvmExportsPath: "verify/zig/verify_exports.zig",
        zeanDir: "verify/zean",
        fuzzDirs: ["src/fuzz", "test/fuzz"],
        fuzzGlobs: ["src/fuzz/**/*.zig", "test/fuzz/**/*.zig", "**/*_fuzz_test.zig"],
        qualificationMapPath: "docs/specs/qualification/assertion-map.json",
      },
      governance: {
        factoryPath: ".smithers/FACTORY.ts",
        factoryJsonPath: ".smithers/factory.json",
        nativePinsPath: "native-dependencies.json",
        wikiDir: ".smithers/wiki",
        protectedPaths: profile.protectedPaths,
      },
      history: {
        lookbackCommits: 120,
        coChangeMinCommits: 3,
        coChangeMinConfidence: 0.45,
        hotspotHighChurnCommits: 6,
      },
    },
    riskModel: {
      weights: { ...DEFAULT_RISK_WEIGHTS },
      thresholds: { ...DEFAULT_THRESHOLDS },
    },
    walkthrough: {
      stageOrder: [
        {
          id: "contracts",
          title: "Contracts, Configuration & Pins",
          description: "Public headers, schemas, build configuration, and upstream dependency pins.",
          patterns: ["include/**", "build.zig*", "PACKAGE.ts", "native-dependencies.json", "package.json", ".smithers/review.config.json"],
        },
        {
          id: "core",
          title: "Core Implementation & State Transitions",
          description: "Primary source modules implementing the behavioral change.",
          patterns: ["src/**"],
        },
        {
          id: "verification",
          title: "Tests, Fuzzers, Formal Specs & Benchmarks",
          description: "Proofs, regression tests, fuzz targets, and performance suites validating the change.",
          patterns: ["**/*_test.*", "**/*.test.*", "**/*.spec.*", "src/fuzz/**", "bench/**", "spec/**", "verify/**"],
        },
        {
          id: "docs-ci",
          title: "Documentation, Wiki & CI Automation",
          description: "Docs, wiki pages, Smithers flows, and CI workflows.",
          patterns: ["docs/**", ".smithers/**", ".github/**", "README.md", "AGENTS.md", "CLAUDE.md", "tools/**"],
        },
      ],
    },
  };
}

export function generateConfigForRepo(repoRoot, { preset = "auto" } = {}) {
  const profile = detectRepoProfile(repoRoot);
  const chosenPreset = preset === "auto" ? profile.detectedPreset : preset;
  if (chosenPreset && chosenPreset !== "generic") {
    const presetCfg = loadPresetConfig(chosenPreset);
    if (presetCfg) {
      return {
        profile,
        presetUsed: chosenPreset,
        config: {
          ...presetCfg,
          repo: {
            ...presetCfg.repo,
            vcs: profile.vcs,
          },
        },
      };
    }
  }
  return {
    profile,
    presetUsed: "generic",
    config: synthesizeGenericConfig(profile),
  };
}

export function validateConfig(config) {
  const errors = [];
  const warnings = [];

  if (!config || typeof config !== "object" || Array.isArray(config)) {
    return { valid: false, errors: ["config must be a JSON object"], warnings };
  }
  if (config.schemaVersion !== CONFIG_SCHEMA_VERSION) {
    errors.push(`schemaVersion must be "${CONFIG_SCHEMA_VERSION}", received "${String(config.schemaVersion)}"`);
  }
  if (!config.repo || typeof config.repo.slug !== "string" || !config.repo.slug.trim()) {
    errors.push("repo.slug is required");
  }
  if (!config.repo || typeof config.repo.name !== "string" || !config.repo.name.trim()) {
    errors.push("repo.name is required");
  }
  if (!config.onboarding || typeof config.onboarding.elevatorPitch !== "string" || !config.onboarding.elevatorPitch.trim()) {
    errors.push("onboarding.elevatorPitch is required for first-time reader explanations");
  }
  if (!Array.isArray(config.onboarding?.architectureLayers) || config.onboarding.architectureLayers.length < 2) {
    errors.push("onboarding.architectureLayers must define at least 2 layers");
  }
  const layerIds = new Set();
  for (const layer of config.onboarding?.architectureLayers ?? []) {
    if (!layer.id || !layer.title) {
      errors.push("every architectureLayer requires id and title");
    } else if (layerIds.has(layer.id)) {
      errors.push(`duplicate architectureLayer id: ${layer.id}`);
    } else {
      layerIds.add(layer.id);
    }
  }
  for (const layer of config.onboarding?.architectureLayers ?? []) {
    for (const target of layer.connectsTo ?? []) {
      if (!layerIds.has(target)) {
        errors.push(`architectureLayer "${layer.id}" connectsTo unknown layer "${target}"`);
      }
    }
  }

  if (!Array.isArray(config.subsystems) || config.subsystems.length === 0) {
    errors.push("subsystems must contain at least 1 subsystem definition");
  } else {
    const subIds = new Set();
    for (const sub of config.subsystems) {
      if (!sub.id || !sub.title) errors.push("every subsystem requires id and title");
      if (subIds.has(sub.id)) errors.push(`duplicate subsystem id: ${sub.id}`);
      subIds.add(sub.id);
      if (sub.layer && !layerIds.has(sub.layer)) {
        errors.push(`subsystem "${sub.id}" references unknown architectureLayer "${sub.layer}"`);
      }
      if (!Array.isArray(sub.patterns) || sub.patterns.length === 0) {
        warnings.push(`subsystem "${sub.id}" has no file patterns`);
      }
    }
  }

  if (!Array.isArray(config.lenses) || config.lenses.length === 0) {
    errors.push("lenses must contain at least 1 review lens");
  } else {
    const lensIds = new Set();
    for (const lens of config.lenses) {
      if (!lens.id || !lens.title || !lens.focus) {
        errors.push(`lens "${lens?.id ?? "unknown"}" requires id, title, and focus`);
      }
      if (lensIds.has(lens.id)) errors.push(`duplicate lens id: ${lens.id}`);
      lensIds.add(lens.id);
    }
  }

  for (const pat of config.metrics?.codeHealth?.forbiddenPatterns ?? []) {
    try {
      new RegExp(pat.regex);
    } catch (err) {
      errors.push(`forbiddenPattern "${pat.id}" has invalid regex: ${err.message}`);
    }
  }
  for (const pat of config.metrics?.codeHealth?.perfHazardPatterns ?? []) {
    try {
      new RegExp(pat.regex);
    } catch (err) {
      errors.push(`perfHazardPattern "${pat.id}" has invalid regex: ${err.message}`);
    }
  }
  for (const t of config.metrics?.ciTargets ?? []) {
    if (!t?.label || !Array.isArray(t.globs) || t.globs.length === 0) {
      errors.push(`metrics.ciTargets entry "${t?.label ?? "unknown"}" requires label and non-empty globs`);
    }
  }
  for (const s of config.metrics?.benchmarks?.suiteDefinitions ?? []) {
    if (!s?.suite || !Array.isArray(s.globs) || s.globs.length === 0) {
      errors.push(`metrics.benchmarks.suiteDefinitions entry "${s?.suite ?? "unknown"}" requires suite and non-empty globs`);
    }
  }

  const weights = config.riskModel?.weights;
  if (weights) {
    const sum = Object.values(weights).reduce((acc, v) => acc + Number(v || 0), 0);
    if (Math.abs(sum - 1.0) > 0.05) {
      warnings.push(`riskModel.weights sums to ${sum.toFixed(2)} (normalized to 1.0 at runtime)`);
    }
  }

  return { valid: errors.length === 0, errors, warnings };
}

export function loadReviewConfig(repoRoot, explicitConfigPath = null) {
  const candidates = explicitConfigPath
    ? [path.resolve(repoRoot, explicitConfigPath)]
    : [path.join(repoRoot, DEFAULT_CONFIG_REL_PATH)];

  for (const candidate of candidates) {
    if (fs.existsSync(candidate)) {
      const parsed = safeReadJson(candidate);
      if (!parsed) {
        throw new Error(`Failed to parse review config JSON at ${candidate}`);
      }
      const validation = validateConfig(parsed);
      if (!validation.valid) {
        throw new Error(`Invalid review config at ${candidate}:\n- ${validation.errors.join("\n- ")}`);
      }
      return {
        config: parsed,
        configPath: normalizeRelPath(path.relative(repoRoot, candidate)),
        source: "file",
        warnings: validation.warnings,
      };
    }
  }

  const generated = generateConfigForRepo(repoRoot, { preset: "auto" });
  return {
    config: generated.config,
    configPath: null,
    source: `auto:${generated.presetUsed}`,
    warnings: [],
  };
}

export function buildConfigInitPrompt(profile, starterConfig) {
  return [
    "# AI Configuration Synthesizer for Smithers Changeset Review",
    "",
    `Repository: ${profile.repoSlug} (${profile.primaryLanguage}, VCS: ${profile.vcs})`,
    `Detected preset: ${profile.detectedPreset}`,
    `Top-level src/ directories: ${profile.topSrcDirs.join(", ") || "(none)"}`,
    "",
    "## Task",
    "Inspect this repository's AGENTS.md, CLAUDE.md, README.md, .smithers/FACTORY.ts, .smithers/wiki/, PACKAGE.ts, bench/, spec/, and verify/ directories.",
    `Produce a rich, deeply accurate \`${DEFAULT_CONFIG_REL_PATH}\` conforming to \`${CONFIG_SCHEMA_VERSION}\` that empowers BOTH first-time readers and veteran maintainers.`,
    "",
    "## Quality Bar",
    "1. `onboarding.architectureLayers`: Map the full layered architecture (4-8 layers) with plain-English first-time explainers and accurate `connectsTo` edges.",
    "2. `onboarding.glossary`: Define 15-35 repository-specific technical terms so a smart engineer opening the repo for the first time never has to guess jargon.",
    "3. `subsystems`: Cover 100% of production, verification, benchmark, formal-spec, and CI paths with real invariants, public surfaces, and mapped benchmark suites.",
    "4. `lenses`: Define 5-10 specialist code review lenses (domain safety, performance, ABI/API contracts, memory/resource ownership, formal/fuzzing, build/trust).",
    "5. `metrics`: Wire real Uphill paths, benchmark baselines & suite PACKAGE.ts maps, artifact size budgets, formal verification pins, and protected paths.",
    "",
    "## Starter Skeleton (statically detected)",
    "```json",
    JSON.stringify(starterConfig, null, 2),
    "```",
  ].join("\n");
}
