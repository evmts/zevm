/**
 * Multi-language static code analyzer, import-graph blast-radius engine,
 * TigerStyle / cognitive complexity delta engine, and hot-path perf hazard scanner.
 *
 * Zero external dependencies; supports Zig, TypeScript/JS, C/H, Rust, Go, Python, Lean 4.
 */

import fs from "node:fs";
import path from "node:path";
import { matchAnyGlob, normalizeRelPath } from "./glob.mjs";

const SKIP_DIRS = new Set([
  ".git",
  ".jj",
  ".zig-cache",
  "zig-out",
  "zig-cache",
  "zig-pkg",
  ".deps",
  "lib",
  "node_modules",
  "dist",
  "target",
  ".astro",
  ".smithers/cache",
  ".smithers/pg",
  ".smithers/reports",
  ".uphill",
  ".worktrees",
  ".flows",
  "docs/dist",
  "docs/src/content/docs",
  "docs/public",
  "spec/lean/.lake",
]);

const SOURCE_EXTS = new Set([
  ".zig",
  ".ts",
  ".tsx",
  ".js",
  ".mjs",
  ".cjs",
  ".c",
  ".h",
  ".rs",
  ".go",
  ".py",
  ".lean",
]);

export function detectLanguage(filePath) {
  const ext = path.extname(filePath).toLowerCase();
  const map = {
    ".zig": "zig",
    ".ts": "typescript",
    ".tsx": "typescript",
    ".js": "javascript",
    ".mjs": "javascript",
    ".cjs": "javascript",
    ".c": "c",
    ".h": "c",
    ".rs": "rust",
    ".go": "go",
    ".py": "python",
    ".lean": "lean",
    ".md": "markdown",
    ".mdx": "markdown",
    ".json": "json",
    ".yaml": "yaml",
    ".yml": "yaml",
    ".sh": "shell",
    ".zon": "zig",
  };
  return map[ext] || "text";
}

export function classifyFileCategory(filePath) {
  const rel = normalizeRelPath(filePath);
  if (
    rel.startsWith("spec/") ||
    rel.startsWith("verify/") ||
    rel.endsWith(".lean") ||
    rel.endsWith(".smt2")
  ) {
    return "formal";
  }
  if (rel.startsWith("bench/")) return "bench";
  if (
    rel.includes("_fuzz_test.") ||
    rel.startsWith("src/fuzz/") ||
    rel.includes("_test.") ||
    rel.includes(".test.") ||
    rel.includes(".spec.") ||
    rel.startsWith("test/") ||
    rel.startsWith("tests/")
  ) {
    return "test";
  }
  if (
    rel.startsWith("docs/") ||
    rel.startsWith(".smithers/wiki/") ||
    rel.endsWith(".md") ||
    rel.endsWith(".mdx")
  ) {
    return "docs";
  }
  if (
    rel.startsWith(".github/") ||
    rel.startsWith(".smithers/") ||
    rel.startsWith(".agents/") ||
    rel === "PACKAGE.ts" ||
    rel === "build.zig" ||
    rel === "build.zig.zon" ||
    rel === "native-dependencies.json" ||
    rel.endsWith("PACKAGE.ts")
  ) {
    return "ci-config";
  }
  if (rel.startsWith("include/") || rel.includes("c_bindings") || rel.includes("napi")) {
    return "abi";
  }
  if (rel.startsWith("tools/") || rel.startsWith("scripts/")) {
    return "tooling";
  }
  if (rel.startsWith("src/") || rel.startsWith("npm/") || rel.startsWith("sdks/")) {
    return "prod";
  }
  return "other";
}

export function classifySubsystem(filePath, config) {
  const rel = normalizeRelPath(filePath);
  for (const sub of config.subsystems ?? []) {
    if (matchAnyGlob(rel, sub.patterns)) {
      return sub;
    }
  }
  return {
    id: "other",
    title: "Other / Root",
    layer: config.onboarding?.architectureLayers?.[config.onboarding.architectureLayers.length - 1]?.id || "tooling",
    color: "#94a3b8",
    riskWeight: 0.8,
    summary: "Repository files outside named subsystems.",
    firstTimeWhy: "Supporting repository configuration or assets.",
    publicSurfaces: [],
    benchmarks: [],
    formalLayers: [],
    invariants: [],
  };
}

function walkRepoSources(repoRoot) {
  const results = [];
  const stack = [""];
  while (stack.length > 0) {
    const relDir = stack.pop();
    const absDir = relDir ? path.join(repoRoot, relDir) : repoRoot;
    let entries;
    try {
      entries = fs.readdirSync(absDir, { withFileTypes: true });
    } catch {
      continue;
    }
    for (const entry of entries) {
      const rel = relDir ? `${relDir}/${entry.name}` : entry.name;
      if (entry.isDirectory()) {
        if (SKIP_DIRS.has(entry.name) || SKIP_DIRS.has(rel)) continue;
        stack.push(rel);
      } else if (entry.isFile()) {
        if (SOURCE_EXTS.has(path.extname(entry.name).toLowerCase())) {
          results.push(rel);
        }
      }
    }
  }
  return results.sort();
}

function parseZigRootExports(repoRoot) {
  const rootPath = path.join(repoRoot, "src/root.zig");
  const exports = new Map();
  if (!fs.existsSync(rootPath)) return exports;
  const text = fs.readFileSync(rootPath, "utf8");
  const re = /pub const (\w+)\s*=\s*(?:if\s*\([^)]*\)\s*struct\s*\{\s*\}\s*else\s*)?@import\("([^"]+\.zig)"\)/g;
  for (const m of text.matchAll(re)) {
    exports.set(m[1], normalizeRelPath(path.posix.join("src", m[2])));
  }
  const aliasImports = new Map();
  for (const m of text.matchAll(/const (\w+)\s*=\s*@import\("([^"]+\.zig)"\)/g)) {
    aliasImports.set(m[1], normalizeRelPath(path.posix.join("src", m[2])));
  }
  for (const m of text.matchAll(/pub const (\w+)\s*=\s*(\w+)\s*;/g)) {
    if (aliasImports.has(m[2])) exports.set(m[1], aliasImports.get(m[2]));
  }
  return exports;
}

function extractFileImports(relFile, text, existingSet, zigRootExports) {
  const lang = detectLanguage(relFile);
  const dir = path.posix.dirname(relFile);
  const found = new Set();

  if (lang === "zig") {
    for (const m of text.matchAll(/@import\("([^"]+\.zig)"\)/g)) {
      const target = normalizeRelPath(path.posix.join(dir, m[1]));
      if (existingSet.has(target)) found.add(target);
    }
    if (text.includes('@import("precompiles")') && existingSet.has("src/native_precompiles.zig")) {
      found.add("src/native_precompiles.zig");
    }
    if (zigRootExports.size > 0 && /\bzevm\./.test(text)) {
      for (const m of text.matchAll(/\bzevm\.(\w+)\b/g)) {
        const exp = zigRootExports.get(m[1]);
        if (exp && existingSet.has(exp)) found.add(exp);
      }
    }
  } else if (lang === "javascript" || lang === "typescript") {
    const jsRe = /(?:import|export)\s+(?:[^"']*?\s+from\s+)?["'](\.[^"']+)["']|require\s*\(\s*["'](\.[^"']+)["']\s*\)/g;
    for (const m of text.matchAll(jsRe)) {
      const spec = m[1] || m[2];
      const base = normalizeRelPath(path.posix.join(dir, spec));
      const candidates = [
        base,
        `${base}.ts`,
        `${base}.tsx`,
        `${base}.mjs`,
        `${base}.js`,
        `${base}.cjs`,
        `${base}/index.ts`,
        `${base}/index.mjs`,
        `${base}/index.js`,
      ];
      for (const c of candidates) {
        if (existingSet.has(c)) {
          found.add(c);
          break;
        }
      }
    }
  } else if (lang === "c") {
    for (const m of text.matchAll(/#include\s+"([^"]+)"/g)) {
      const cands = [
        normalizeRelPath(path.posix.join(dir, m[1])),
        normalizeRelPath(path.posix.join("include", m[1])),
      ];
      for (const c of cands) {
        if (existingSet.has(c)) {
          found.add(c);
          break;
        }
      }
    }
  } else if (lang === "rust") {
    for (const m of text.matchAll(/\bmod\s+(\w+)\s*;/g)) {
      const cands = [
        normalizeRelPath(path.posix.join(dir, `${m[1]}.rs`)),
        normalizeRelPath(path.posix.join(dir, m[1], "mod.rs")),
      ];
      for (const c of cands) {
        if (existingSet.has(c)) {
          found.add(c);
          break;
        }
      }
    }
  }

  found.delete(relFile);
  return [...found].sort();
}

export function buildRepoImportGraph(repoRoot) {
  const allFiles = walkRepoSources(repoRoot);
  const existingSet = new Set(allFiles);
  const zigRootExports = parseZigRootExports(repoRoot);
  const forward = new Map();
  const reverse = new Map();

  for (const rel of allFiles) {
    forward.set(rel, []);
    reverse.set(rel, []);
  }

  for (const rel of allFiles) {
    let text = "";
    try {
      const st = fs.statSync(path.join(repoRoot, rel));
      if (st.size > 1_500_000) continue;
      text = fs.readFileSync(path.join(repoRoot, rel), "utf8");
    } catch {
      continue;
    }
    const deps = extractFileImports(rel, text, existingSet, zigRootExports);
    forward.set(rel, deps);
    for (const dep of deps) {
      reverse.get(dep)?.push(rel);
    }
  }

  return { allFiles, forward, reverse };
}

export function computeBlastRadius(graph, changedFiles, config) {
  const changedSet = new Set(changedFiles.map((f) => normalizeRelPath(f.path)));
  const perFile = {};
  const hop1Set = new Set();
  const hop2Set = new Set();
  const upstreamSet = new Set();
  const publicSurfaces = new Set();
  const touchedLayers = new Set();
  const impactedLayers = new Set();
  const touchedSubsystems = new Map();

  for (const cf of changedFiles) {
    const rel = normalizeRelPath(cf.path);
    const sub = classifySubsystem(rel, config);
    touchedLayers.add(sub.layer);
    for (const ps of sub.publicSurfaces ?? []) publicSurfaces.add(ps);

    const existingSub = touchedSubsystems.get(sub.id) || {
      id: sub.id,
      title: sub.title,
      layer: sub.layer,
      color: sub.color,
      riskWeight: sub.riskWeight ?? 1.0,
      files: 0,
      additions: 0,
      deletions: 0,
      publicSurfaces: sub.publicSurfaces ?? [],
      invariants: sub.invariants ?? [],
    };
    existingSub.files += 1;
    existingSub.additions += cf.additions;
    existingSub.deletions += cf.deletions;
    touchedSubsystems.set(sub.id, existingSub);

    const directImports = (graph.forward.get(rel) || []).filter((d) => !changedSet.has(d));
    const directCallers = (graph.reverse.get(rel) || []).filter((d) => !changedSet.has(d));
    const transitive = new Set();
    const queue = directCallers.map((c) => ({ node: c, depth: 1 }));
    const visited = new Set([rel, ...directCallers]);
    while (queue.length > 0) {
      const { node, depth } = queue.shift();
      if (depth === 1) hop1Set.add(node);
      else hop2Set.add(node);
      transitive.add(node);

      const depSub = classifySubsystem(node, config);
      impactedLayers.add(depSub.layer);
      for (const ps of depSub.publicSurfaces ?? []) publicSurfaces.add(ps);

      if (depth < 3) {
        for (const next of graph.reverse.get(node) || []) {
          if (!visited.has(next) && !changedSet.has(next)) {
            visited.add(next);
            queue.push({ node: next, depth: depth + 1 });
          }
        }
      }
    }
    for (const imp of directImports) upstreamSet.add(imp);

    const callerWeight = (p) => {
      const cat = classifyFileCategory(p);
      return cat === "prod" || cat === "abi" ? 0 : cat === "tooling" ? 1 : cat === "bench" ? 2 : 3;
    };
    const sortedCallers = [...directCallers].sort((a, b) => callerWeight(a) - callerWeight(b) || a.localeCompare(b));
    const prodCallersCount = directCallers.filter((c) => ["prod", "abi"].includes(classifyFileCategory(c))).length;
    const testCallersCount = directCallers.filter((c) => ["test", "bench", "formal"].includes(classifyFileCategory(c))).length;

    perFile[rel] = {
      directImportsCount: directImports.length,
      directImports: directImports.slice(0, 14),
      directCallersCount: directCallers.length,
      prodCallersCount,
      testCallersCount,
      directCallers: sortedCallers.slice(0, 18),
      transitiveDependentsCount: transitive.size,
      transitiveSample: [...transitive].slice(0, 20),
    };
  }

  for (const h1 of hop1Set) hop2Set.delete(h1);

  // Build bounded interactive graph nodes/edges for SVG visualization
  const graphNodes = [];
  const graphEdges = [];
  const nodeIds = new Set();
  const addNode = (id, role, extra = {}) => {
    if (nodeIds.has(id)) return;
    nodeIds.add(id);
    const sub = classifySubsystem(id, config);
    graphNodes.push({
      id,
      label: path.posix.basename(id),
      role,
      subsystem: sub.id,
      subsystemTitle: sub.title,
      layer: sub.layer,
      color: sub.color,
      ...extra,
    });
  };

  const codeCandidates = changedFiles.filter((cf) => {
    const lang = detectLanguage(cf.path);
    return !cf.isBinary && !["json", "markdown", "yaml", "text"].includes(lang);
  });
  const graphPool = codeCandidates.length > 0 ? codeCandidates : changedFiles;

  const sortedChanged = [...graphPool]
    .sort((a, b) => {
      const aSub = classifySubsystem(a.path, config);
      const bSub = classifySubsystem(b.path, config);
      const aCatBoost = ["prod", "abi"].includes(classifyFileCategory(a.path)) ? 120 : 0;
      const bCatBoost = ["prod", "abi"].includes(classifyFileCategory(b.path)) ? 120 : 0;
      const aScore =
        aCatBoost +
        (perFile[a.path]?.directCallersCount || 0) * 35 +
        (perFile[a.path]?.directImportsCount || 0) * 12 +
        (aSub.riskWeight ?? 1) * 30 +
        Math.min(180, a.additions + a.deletions);
      const bScore =
        bCatBoost +
        (perFile[b.path]?.directCallersCount || 0) * 35 +
        (perFile[b.path]?.directImportsCount || 0) * 12 +
        (bSub.riskWeight ?? 1) * 30 +
        Math.min(180, b.additions + b.deletions);
      return bScore - aScore;
    })
    .slice(0, 14);

  for (const cf of sortedChanged) {
    addNode(cf.path, "modified", {
      additions: cf.additions,
      deletions: cf.deletions,
      callers: perFile[cf.path]?.directCallersCount || 0,
    });
  }

  // Pick highest-connectivity upstream & downstream nodes, weighting production callers 3x over test callers
  const upRank = new Map();
  const downRank = new Map();
  for (const cf of sortedChanged) {
    for (const imp of perFile[cf.path]?.directImports || []) {
      const w = ["prod", "abi"].includes(classifyFileCategory(imp)) ? 3 : 1;
      upRank.set(imp, (upRank.get(imp) || 0) + w);
    }
    for (const caller of perFile[cf.path]?.directCallers || []) {
      const cat = classifyFileCategory(caller);
      const w = cat === "prod" || cat === "abi" ? 4 : cat === "tooling" ? 2 : 1;
      downRank.set(caller, (downRank.get(caller) || 0) + w);
    }
  }
  const topUpstream = [...upRank.entries()].sort((a, b) => b[1] - a[1]).slice(0, 8).map(([n]) => n);
  const topDownstream = [...downRank.entries()].sort((a, b) => b[1] - a[1]).slice(0, 10).map(([n]) => n);
  for (const u of topUpstream) addNode(u, "upstream");
  for (const d of topDownstream) addNode(d, "caller");

  // Add public surface sink nodes
  const topSurfaces = [...publicSurfaces].slice(0, 8);
  for (const surf of topSurfaces) {
    const sid = `surface:${surf}`;
    if (!nodeIds.has(sid)) {
      nodeIds.add(sid);
      graphNodes.push({
        id: sid,
        label: surf,
        role: "surface",
        subsystem: "surface",
        subsystemTitle: "Public Surface",
        layer: "interfaces",
        color: "#38bdf8",
      });
    }
  }

  const edgeKeySet = new Set();
  const pushEdge = (from, to, kind) => {
    if (!nodeIds.has(from) || !nodeIds.has(to) || from === to) return;
    const key = `${from}->${to}`;
    if (edgeKeySet.has(key)) return;
    edgeKeySet.add(key);
    graphEdges.push({ from, to, kind });
  };

  for (const cf of sortedChanged) {
    for (const imp of perFile[cf.path]?.directImports || []) {
      pushEdge(imp, cf.path, "imports");
    }
    for (const caller of perFile[cf.path]?.directCallers || []) {
      pushEdge(cf.path, caller, "impacts");
    }
    const sub = classifySubsystem(cf.path, config);
    for (const ps of sub.publicSurfaces ?? []) {
      pushEdge(cf.path, `surface:${ps}`, "exposes");
    }
  }
  for (const caller of topDownstream) {
    const sub = classifySubsystem(caller, config);
    for (const ps of sub.publicSurfaces ?? []) {
      pushEdge(caller, `surface:${ps}`, "exposes");
    }
  }

  return {
    perFile,
    summary: {
      modifiedCount: changedSet.size,
      upstreamDepsCount: upstreamSet.size,
      directCallersCount: hop1Set.size,
      transitiveDependentsCount: hop1Set.size + hop2Set.size,
      publicSurfaces: [...publicSurfaces].sort(),
      touchedLayers: [...touchedLayers],
      impactedLayers: [...impactedLayers].filter((l) => !touchedLayers.has(l)),
      subsystems: [...touchedSubsystems.values()].sort((a, b) => (b.additions + b.deletions) - (a.additions + a.deletions)),
    },
    graph: { nodes: graphNodes, edges: graphEdges },
  };
}

/**
 * Strip single-line comments so static heuristics don't misfire on comments/docs.
 */
function stripLineComment(line, lang) {
  if (lang === "python") {
    const idx = line.indexOf("#");
    return idx === -1 ? line : line.slice(0, idx);
  }
  if (lang === "lean") {
    const idx = line.indexOf("--");
    return idx === -1 ? line : line.slice(0, idx);
  }
  const idx = line.indexOf("//");
  return idx === -1 ? line : line.slice(0, idx);
}

/**
 * Extract functions with line counts, cognitive complexity, and max nesting depth.
 */
export function analyzeSourceMetrics(text, filePath, config) {
  if (text == null) {
    return {
      exists: false,
      loc: 0,
      nonEmptyLoc: 0,
      longLines: 0,
      maxLineLen: 0,
      functionCount: 0,
      maxFnLines: 0,
      avgFnLines: 0,
      oversizedFunctions: [],
      cognitiveComplexity: 0,
      maxFnComplexity: 0,
      maxNestingDepth: 0,
      assertionCount: 0,
      assertionDensityPerKloc: 0,
      privateImportAliases: 0,
      inlineTestCount: 0,
      forbiddenHits: [],
      functions: [],
    };
  }

  const lang = detectLanguage(filePath);
  const maxLineLimit = config.metrics?.codeHealth?.maxLineLength ?? 120;
  const maxFnLimit = config.metrics?.codeHealth?.maxFunctionLines ?? 70;
  const lines = text.split("\n");
  const loc = lines.length;
  let nonEmptyLoc = 0;
  let longLines = 0;
  let maxLineLen = 0;
  let assertionCount = 0;
  let privateImportAliases = 0;
  let inlineTestCount = 0;
  let braceDepth = 0;
  let maxNestingDepth = 0;
  let totalCognitive = 0;

  const functions = [];
  let activeFn = null;

  const fnRegexByLang = {
    zig: /^\s*(?:pub\s+)?(?:inline\s+|export\s+|extern\s+(?:"[^"]+"\s+)?)?fn\s+([A-Za-z_]\w*)\s*\(/,
    rust: /^\s*(?:pub(?:\([^)]*\))?\s+)?(?:async\s+)?(?:unsafe\s+)?fn\s+([A-Za-z_]\w*)/,
    javascript: /^\s*(?:export\s+)?(?:default\s+)?(?:async\s+)?function\s+([A-Za-z_]\w*)\s*\(/,
    typescript: /^\s*(?:export\s+)?(?:default\s+)?(?:async\s+)?function\s+([A-Za-z_]\w*)\s*[(<]/,
    go: /^\s*func\s+(?:\([^)]*\)\s*)?([A-Za-z_]\w*)\s*\(/,
    c: /^(?:static\s+|inline\s+)?[A-Za-z_][\w\s\*]*\s+([A-Za-z_]\w*)\s*\([^;]*$/,
  };
  const fnRe = fnRegexByLang[lang] || null;
  const controlFlowRe = /\b(if|else\s+if|for|while|switch|catch|match)\b|(\&\&|\|\||\borelse\b)/g;

  for (let i = 0; i < lines.length; i += 1) {
    const rawLine = lines[i];
    const lineNo = i + 1;
    if (rawLine.length > maxLineLen) maxLineLen = rawLine.length;
    if (rawLine.length > maxLineLimit) longLines += 1;

    const code = stripLineComment(rawLine, lang);
    const trimmed = code.trim();
    if (!trimmed) continue;
    nonEmptyLoc += 1;

    if (lang === "zig") {
      if (/\b(?:std\.debug\.)?assert\s*\(/.test(trimmed)) assertionCount += 1;
      if (/^test\s+["{]/.test(trimmed)) inlineTestCount += 1;
      // CLAUDE.md rule: private top-level `const Foo = bar.Foo;` (not `const std = @import(...)`, not `pub const`)
      if (
        braceDepth === 0 &&
        /^const\s+[A-Z]\w*\s*=\s*[a-z_]\w*(?:\.[A-Za-z_]\w*)+\s*;/.test(trimmed) &&
        !trimmed.includes("@import(")
      ) {
        privateImportAliases += 1;
      }
    } else if (/\bassert\w*\s*\(/.test(trimmed)) {
      assertionCount += 1;
    }

    // Detect function start (stop tracking test blocks as runtime functions in Zig)
    const isTestStart = lang === "zig" && /^test\s+["{]/.test(trimmed);
    if (isTestStart && activeFn) {
      activeFn = null;
    }

    if (fnRe && !activeFn) {
      const m = code.match(fnRe);
      if (m) {
        activeFn = {
          name: m[1],
          startLine: lineNo,
          endLine: lineNo,
          startBraceDepth: braceDepth,
          seenOpenBrace: false,
          complexity: 0,
          maxNesting: 0,
        };
      }
    }

    // Count braces (ignoring string literals simply)
    const noStrings = code.replace(/"(?:\\.|[^"\\])*"/g, '""').replace(/'(?:\\.|[^'\\])*'/g, "''");
    const opens = (noStrings.match(/\{/g) || []).length;
    const closes = (noStrings.match(/\}/g) || []).length;

    if (activeFn) {
      if (opens > 0) activeFn.seenOpenBrace = true;
      const fnRelativeDepth = Math.max(0, braceDepth - activeFn.startBraceDepth - 1);
      if (fnRelativeDepth > activeFn.maxNesting) activeFn.maxNesting = fnRelativeDepth;
      if (fnRelativeDepth > maxNestingDepth) maxNestingDepth = fnRelativeDepth;

      for (const m of noStrings.matchAll(controlFlowRe)) {
        const inc = m[1] ? 1 + fnRelativeDepth : 1;
        activeFn.complexity += inc;
        totalCognitive += inc;
      }
    }

    braceDepth = Math.max(0, braceDepth + opens - closes);

    if (activeFn && activeFn.seenOpenBrace && braceDepth <= activeFn.startBraceDepth) {
      activeFn.endLine = lineNo;
      activeFn.lines = activeFn.endLine - activeFn.startLine + 1;
      functions.push({
        name: activeFn.name,
        startLine: activeFn.startLine,
        endLine: activeFn.endLine,
        lines: activeFn.lines,
        complexity: activeFn.complexity,
        maxNesting: activeFn.maxNesting,
      });
      activeFn = null;
    }
  }

  // Scan configured forbidden patterns
  const forbiddenHits = [];
  for (const rule of config.metrics?.codeHealth?.forbiddenPatterns ?? []) {
    if (rule.fileGlobs?.length && !matchAnyGlob(filePath, rule.fileGlobs)) continue;
    if (rule.excludeGlobs?.length && matchAnyGlob(filePath, rule.excludeGlobs)) continue;
    let re;
    try {
      re = new RegExp(rule.regex);
    } catch {
      continue;
    }
    let inTestBlock = false;
    let testBrace = 0;
    for (let i = 0; i < lines.length; i += 1) {
      const code = stripLineComment(lines[i], lang);
      if (lang === "zig" && /^\s*test\s+["{]/.test(code)) {
        inTestBlock = true;
        testBrace = 0;
      }
      if (inTestBlock) {
        testBrace += (code.match(/\{/g) || []).length - (code.match(/\}/g) || []).length;
        if (testBrace <= 0 && code.includes("}")) inTestBlock = false;
        continue;
      }
      if (re.test(code)) {
        forbiddenHits.push({
          ruleId: rule.id,
          label: rule.label,
          severity: rule.severity || "medium",
          line: i + 1,
          snippet: lines[i].trim().slice(0, 120),
        });
      }
    }
  }

  const maxFnLines = functions.reduce((m, f) => Math.max(m, f.lines), 0);
  const avgFnLines = functions.length
    ? Math.round(functions.reduce((s, f) => s + f.lines, 0) / functions.length)
    : 0;
  const maxFnComplexity = functions.reduce((m, f) => Math.max(m, f.complexity), 0);
  const oversizedFunctions = functions
    .filter((f) => f.lines > maxFnLimit)
    .sort((a, b) => b.lines - a.lines);

  return {
    exists: true,
    loc,
    nonEmptyLoc,
    longLines,
    maxLineLen,
    functionCount: functions.length,
    maxFnLines,
    avgFnLines,
    oversizedFunctions,
    cognitiveComplexity: totalCognitive,
    maxFnComplexity,
    maxNestingDepth,
    assertionCount,
    assertionDensityPerKloc: nonEmptyLoc > 0 ? Number(((assertionCount * 1000) / nonEmptyLoc).toFixed(2)) : 0,
    privateImportAliases,
    inlineTestCount,
    forbiddenHits,
    functions,
  };
}

/**
 * Compute symbol-level Added / Modified / Removed functions between base and head.
 */
export function computeFunctionDiff(beforeMetrics, afterMetrics, diffFile) {
  const beforeFns = beforeMetrics?.functions ?? [];
  const afterFns = afterMetrics?.functions ?? [];
  if (beforeFns.length === 0 && afterFns.length === 0) return null;

  const beforeMap = new Map();
  for (const fn of beforeFns) {
    if (!beforeMap.has(fn.name)) beforeMap.set(fn.name, fn);
  }
  const afterMap = new Map();
  for (const fn of afterFns) {
    if (!afterMap.has(fn.name)) afterMap.set(fn.name, fn);
  }

  const changedNewLines = [];
  for (const h of diffFile?.hunks ?? []) {
    for (const ln of h.lines ?? []) {
      if (ln.type === "add" && ln.newLine != null) changedNewLines.push(ln.newLine);
      else if (ln.type === "del" && h.newStart != null) changedNewLines.push(h.newStart);
    }
  }
  const overlapsDiff = (fn) => changedNewLines.some((n) => n >= fn.startLine && n <= fn.endLine);

  const items = [];
  for (const fn of afterFns) {
    const prev = beforeMap.get(fn.name);
    if (!prev) {
      items.push({
        name: fn.name,
        status: "added",
        linesBefore: 0,
        linesAfter: fn.lines,
        linesDelta: fn.lines,
        complexityDelta: fn.complexity,
        startLine: fn.startLine,
      });
    } else if (fn.lines !== prev.lines || fn.complexity !== prev.complexity || overlapsDiff(fn)) {
      items.push({
        name: fn.name,
        status: "modified",
        linesBefore: prev.lines,
        linesAfter: fn.lines,
        linesDelta: fn.lines - prev.lines,
        complexityDelta: fn.complexity - prev.complexity,
        startLine: fn.startLine,
      });
    }
  }
  for (const fn of beforeFns) {
    if (!afterMap.has(fn.name)) {
      items.push({
        name: fn.name,
        status: "removed",
        linesBefore: fn.lines,
        linesAfter: 0,
        linesDelta: -fn.lines,
        complexityDelta: -fn.complexity,
        startLine: fn.startLine,
      });
    }
  }

  if (items.length === 0) return null;
  const order = { added: 0, modified: 1, removed: 2 };
  items.sort((a, b) => order[a.status] - order[b.status] || Math.abs(b.linesDelta) - Math.abs(a.linesDelta));

  return {
    addedCount: items.filter((x) => x.status === "added").length,
    modifiedCount: items.filter((x) => x.status === "modified").length,
    removedCount: items.filter((x) => x.status === "removed").length,
    items: items.slice(0, 16),
  };
}

/**
 * Detect performance hazards and Zig allocator ownership signals in newly added hunk lines.
 */
export function scanDiffHazards(diffFile, config) {
  const rel = normalizeRelPath(diffFile.path);
  const lang = detectLanguage(rel);
  const category = classifyFileCategory(rel);
  const perfHazards = [];
  const allocatorSignals = { allocCalls: 0, deferOrErrdefer: 0, deinitCalls: 0, flagged: false };

  if (category !== "prod" && category !== "abi") {
    return { perfHazards, allocatorSignals };
  }

  const customRules = (config.metrics?.codeHealth?.perfHazardPatterns ?? []).filter((r) => {
    if (r.fileGlobs?.length && !matchAnyGlob(rel, r.fileGlobs)) return false;
    if (r.excludeGlobs?.length && matchAnyGlob(rel, r.excludeGlobs)) return false;
    return true;
  });

  const allocRe = /\b(?:allocator\.(?:alloc|create|dupe|realloc|allocSentinel)|std\.fmt\.allocPrint|ArrayList(?:Unmanaged)?\.init)\b/;
  const loopRe = /\b(?:for|while)\s*\(/;

  for (const hunk of diffFile.hunks ?? []) {
    let recentLoopDepth = 0;
    for (const ln of hunk.lines ?? []) {
      const code = stripLineComment(ln.text, lang);
      if (loopRe.test(code)) recentLoopDepth = 4;
      else if (recentLoopDepth > 0) recentLoopDepth -= 1;

      if (ln.type !== "add") continue;

      if (lang === "zig") {
        if (allocRe.test(code)) {
          allocatorSignals.allocCalls += 1;
          if (recentLoopDepth > 0) {
            perfHazards.push({
              id: "alloc-in-loop",
              label: "Heap allocation inside loop on production path",
              severity: "medium",
              file: rel,
              line: ln.newLine,
              snippet: ln.text.trim().slice(0, 120),
              explanation: "Allocating inside a loop increases allocator pressure and tail latency; consider hoisting a reusable buffer or arena.",
            });
          }
        }
        if (/\b(?:errdefer|defer)\b/.test(code)) allocatorSignals.deferOrErrdefer += 1;
        if (/\.deinit\s*\(/.test(code)) allocatorSignals.deinitCalls += 1;
      }

      for (const rule of customRules) {
        try {
          if (new RegExp(rule.regex).test(code)) {
            perfHazards.push({
              id: rule.id,
              label: rule.label,
              severity: rule.severity || "medium",
              file: rel,
              line: ln.newLine,
              snippet: ln.text.trim().slice(0, 120),
              explanation: rule.explanation || "Potential hot-path overhead detected in added code.",
            });
          }
        } catch {
          // Skip invalid regex (already caught by config validator)
        }
      }
    }
  }

  if (lang === "zig" && allocatorSignals.allocCalls >= 2 && allocatorSignals.deferOrErrdefer === 0 && allocatorSignals.deinitCalls === 0) {
    allocatorSignals.flagged = true;
  }

  return { perfHazards: perfHazards.slice(0, 12), allocatorSignals };
}

export function findTestAndFuzzPairing(repoRoot, filePath, touchedSet, graph) {
  const rel = normalizeRelPath(filePath);
  const category = classifyFileCategory(rel);
  if (category !== "prod" && category !== "abi") {
    return { applicable: false, hasSiblingTest: false, siblingTestPath: null, siblingTestModified: false, fuzzTargets: [] };
  }
  const ext = path.posix.extname(rel);
  const stem = rel.slice(0, -ext.length);
  const candidates = [
    `${stem}_test${ext}`,
    `${stem}.test${ext}`,
    `${stem}.spec${ext}`,
    `${stem}_fuzz_test${ext}`,
  ];
  let siblingTestPath = null;
  for (const cand of candidates) {
    if (fs.existsSync(path.join(repoRoot, cand))) {
      siblingTestPath = cand;
      break;
    }
  }
  const callers = graph.reverse.get(rel) || [];
  const fuzzTargets = callers.filter((c) => c.startsWith("src/fuzz/") || c.includes("_fuzz_test."));
  const extraTestCallers = callers.filter((c) => c.includes("_test.") || c.includes(".test."));
  const modifiedTestCallers = extraTestCallers.filter((t) => touchedSet.has(t));

  return {
    applicable: true,
    hasSiblingTest: Boolean(siblingTestPath),
    siblingTestPath,
    siblingTestModified: siblingTestPath ? touchedSet.has(siblingTestPath) : false,
    testCallersCount: extraTestCallers.length,
    modifiedTestCallers,
    fuzzTargets,
  };
}
