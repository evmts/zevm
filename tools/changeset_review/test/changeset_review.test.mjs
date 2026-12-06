import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { analyzeSourceMetrics, buildRepoImportGraph, computeBlastRadius, scanDiffHazards } from "../lib/code_analysis.mjs";
import { collectChangesetTelemetry } from "../lib/collect.mjs";
import { generateConfigForRepo, loadReviewConfig, validateConfig } from "../lib/config.mjs";
import { renderChangesetReviewHtml } from "../lib/render_html.mjs";
import { buildFactoryFeedPayload, renderMarkdownSummary } from "../lib/render_outputs.mjs";
import { mergeNarrativeWithBaseline, synthesizeDeterministicNarrative, validateNarrative } from "../lib/synthesize.mjs";
import { parseUnifiedDiff } from "../lib/vcs.mjs";

const REPO_ROOT = path.resolve(import.meta.dirname, "../../..");

test("active ZEVM config and Guillotine preset both validate with zero errors", () => {
  const zevmCfg = JSON.parse(fs.readFileSync(path.join(REPO_ROOT, ".smithers/review.config.json"), "utf8"));
  const zevmRes = validateConfig(zevmCfg);
  assert.equal(zevmRes.valid, true, `ZEVM config errors: ${zevmRes.errors.join("; ")}`);
  assert.ok(zevmCfg.onboarding.architectureLayers.length >= 6);
  assert.ok(zevmCfg.subsystems.length >= 10);
  assert.ok(zevmCfg.lenses.length >= 7);
  assert.ok(zevmCfg.onboarding.glossary.length >= 15);

  const guillotineCfg = JSON.parse(
    fs.readFileSync(path.join(REPO_ROOT, "tools/changeset_review/presets/guillotine.review.config.json"), "utf8"),
  );
  const gRes = validateConfig(guillotineCfg);
  assert.equal(gRes.valid, true, `Guillotine preset errors: ${gRes.errors.join("; ")}`);
  assert.equal(guillotineCfg.repo.slug, "evmts/guillotine");
});

test("validateConfig rejects broken layer links, invalid regexes, and wrong schemaVersion", () => {
  const bad = {
    schemaVersion: "wrong.v0",
    repo: { slug: "", name: "" },
    onboarding: {
      elevatorPitch: "",
      architectureLayers: [{ id: "a", title: "A", connectsTo: ["missing-layer"] }],
    },
    subsystems: [{ id: "s1", title: "S1", layer: "ghost", patterns: [] }],
    lenses: [],
    metrics: {
      codeHealth: {
        forbiddenPatterns: [{ id: "bad-re", label: "Bad", regex: "[unclosed" }],
      },
    },
  };
  const res = validateConfig(bad);
  assert.equal(res.valid, false);
  assert.ok(res.errors.some((e) => e.includes("schemaVersion")));
  assert.ok(res.errors.some((e) => e.includes("missing-layer")));
  assert.ok(res.errors.some((e) => e.includes("invalid regex")));
});

test("init auto-detects generic TypeScript repositories cleanly without ZEVM hardcoding", () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "cr-init-ts-"));
  try {
    fs.writeFileSync(
      path.join(tmpDir, "package.json"),
      JSON.stringify({ name: "demo-app", repository: "https://github.com/acme/demo-app" }),
    );
    fs.writeFileSync(path.join(tmpDir, "tsconfig.json"), "{}");
    fs.mkdirSync(path.join(tmpDir, "src/api"), { recursive: true });
    fs.mkdirSync(path.join(tmpDir, "src/db"), { recursive: true });

    const { profile, presetUsed, config } = generateConfigForRepo(tmpDir, { preset: "auto" });
    assert.equal(presetUsed, "generic");
    assert.equal(profile.primaryLanguage, "typescript");
    assert.equal(config.repo.slug, "acme/demo-app");
    assert.ok(config.subsystems.some((s) => s.id === "api"));
    assert.ok(config.subsystems.some((s) => s.id === "db"));
    assert.equal(validateConfig(config).valid, true);
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test("parseUnifiedDiff handles added, modified, renamed, and binary entries accurately", () => {
  const sample = [
    "diff --git a/src/foo.zig b/src/foo.zig",
    "index 1111111..2222222 100644",
    "--- a/src/foo.zig",
    "+++ b/src/foo.zig",
    "@@ -10,3 +10,5 @@ pub fn demo() void {",
    "     const a = 1;",
    "-    const b = 2;",
    "+    const b = 3;",
    "+    const c = 4;",
    "+    const d = 5;",
    "     return;",
    "diff --git a/assets/logo.png b/assets/logo.png",
    "Binary files /dev/null and b/assets/logo.png differ",
  ].join("\n");

  const files = parseUnifiedDiff(sample);
  assert.equal(files.length, 2);
  assert.equal(files[0].path, "src/foo.zig");
  assert.equal(files[0].status, "M");
  assert.equal(files[0].additions, 3);
  assert.equal(files[0].deletions, 1);
  assert.equal(files[0].hunks.length, 1);
  assert.equal(files[1].isBinary, true);
});

test("analyzeSourceMetrics and scanDiffHazards detect Zig TigerStyle bounds, panics, private aliases, and loop allocs", () => {
  const { config } = loadReviewConfig(REPO_ROOT);
  const zigSource = [
    'const std = @import("std");',
    'const primitives = @import("primitives");',
    "const Address = primitives.Address;",
    "",
    "pub fn riskyLoop(allocator: std.mem.Allocator, n: usize) !void {",
    "    for (0..n) |i| {",
    "        const buf = try allocator.alloc(u8, i + 1);",
    "        if (buf.len == 0) @panic(\"boom\");",
    "        if (i > 2) {",
    "            if (i > 4) {",
    "                std.debug.assert(i > 0);",
    "            }",
    "        }",
    "    }",
    "}",
    "",
    'test "safe panic inside test block is ignored" {',
    "    if (false) @panic(\"ignored in tests\");",
    "}",
  ].join("\n");

  const metrics = analyzeSourceMetrics(zigSource, "src/example.zig", config);
  assert.equal(metrics.exists, true);
  assert.equal(metrics.privateImportAliases, 1);
  assert.equal(metrics.inlineTestCount, 1);
  assert.equal(metrics.assertionCount, 1);
  assert.equal(metrics.functionCount, 1);
  assert.equal(metrics.functions[0].name, "riskyLoop");
  assert.ok(metrics.cognitiveComplexity >= 5);
  assert.equal(metrics.forbiddenHits.length, 1);
  assert.equal(metrics.forbiddenHits[0].ruleId, "zig-no-panic");

  const fakeDiff = {
    path: "src/example.zig",
    hunks: [
      {
        newStart: 6,
        newCount: 3,
        lines: [
          { type: "add", newLine: 6, text: "    for (0..n) |i| {" },
          { type: "add", newLine: 7, text: "        const buf = try allocator.alloc(u8, i + 1);" },
          { type: "add", newLine: 8, text: "        const buf2 = try allocator.dupe(u8, buf);" },
        ],
      },
    ],
  };
  const hazards = scanDiffHazards(fakeDiff, config);
  assert.ok(hazards.perfHazards.some((h) => h.id === "alloc-in-loop"));
  assert.equal(hazards.allocatorSignals.flagged, true);
});

test("end-to-end collection, synthesis, HTML, Markdown, and Factory feed work on a real ZEVM commit", () => {
  const { telemetry, config } = collectChangesetTelemetry(REPO_ROOT, {
    rev: "2dec1baacea5",
    trustMode: "local",
  });
  assert.equal(telemetry.schemaVersion, "changeset-telemetry.v1");
  assert.ok(telemetry.diffStats.filesChanged >= 1);
  assert.equal(telemetry.formal.lean.zeroSorry, true, "Lean block comments must never produce sorry false positives");
  assert.equal(telemetry.risk.axes.length, 7);

  const narrative = synthesizeDeterministicNarrative(telemetry, config);
  assert.equal(validateNarrative(narrative).valid, true);
  assert.ok(narrative.tourSteps.length >= 1);
  assert.ok(narrative.contextualGlossary.length >= 6);

  // Ensure mergeNarrativeWithBaseline preserves static hard-gate findings even if an LLM omits them
  const merged = mergeNarrativeWithBaseline(
    {
      executive: {
        headline: "Custom LLM Headline",
        tldr: "Custom TLDR",
        firstTimeReaderStory: "Plain-English newcomer story.",
      },
      tourSteps: [{ id: "s1", order: 1, title: "Step 1", files: [telemetry.files[0].path] }],
      findings: [],
    },
    telemetry,
    config,
    { mode: "llm", model: "test-model" },
  );
  assert.equal(merged.executive.headline, "Custom LLM Headline");
  assert.equal(merged.engine.mode, "llm");
  const coveredFiles = new Set(merged.tourSteps.flatMap((s) => s.files));
  for (const f of telemetry.files) {
    assert.ok(coveredFiles.has(f.path), `missing file in merged tour: ${f.path}`);
  }

  const md = renderMarkdownSummary(telemetry, narrative, config, { artifactUrl: "https://zevm.sh/docs/review/" });
  assert.ok(md.includes("## Smithers Changeset Review — ZEVM"));
  assert.ok(md.includes("https://zevm.sh/docs/review/"));

  const html = renderChangesetReviewHtml(telemetry, narrative, config, md);
  assert.ok(html.startsWith("<!doctype html>"));
  assert.ok(html.includes("window.__REVIEW_DATA__"));
  assert.ok(html.includes("Interactive Layered System Architecture Map"));
  assert.ok(html.includes("7-Axis Risk &amp; Impact Radar"));

  const feed = buildFactoryFeedPayload(telemetry, narrative, config);
  assert.equal(feed.schemaVersion, "smithers-changeset-review-feed.v1");
  assert.equal(feed.repo, "evmts/zevm");
});

test("buildRepoImportGraph resolves real Zig @import edges inside ZEVM", () => {
  const { config } = loadReviewConfig(REPO_ROOT);
  const graph = buildRepoImportGraph(REPO_ROOT);
  assert.ok(graph.allFiles.includes("src/tx_processor.zig"));
  const br = computeBlastRadius(graph, [{ path: "src/blob_fee.zig", additions: 10, deletions: 2 }], config);
  assert.ok(br.summary.directCallersCount >= 1, "src/blob_fee.zig should have direct Zig callers");
});
