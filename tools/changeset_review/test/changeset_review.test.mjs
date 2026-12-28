import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { runInNewContext } from "node:vm";
import { runCli } from "../cli.mjs";
import { analyzeSourceMetrics, buildRepoImportGraph, computeBlastRadius, computeFunctionDiff, scanDiffHazards } from "../lib/code_analysis.mjs";
import { collectChangesetTelemetry } from "../lib/collect.mjs";
import { generateConfigForRepo, loadReviewConfig, validateConfig } from "../lib/config.mjs";
import { buildClientScript } from "../lib/render_client_js.mjs";
import { renderChangesetReviewHtml } from "../lib/render_html.mjs";
import { buildFactoryFeedPayload, renderMarkdownSummary } from "../lib/render_outputs.mjs";
import { createReviewHttpServer } from "../lib/server.mjs";
import {
  buildLensPrompt,
  extractJsonObject,
  groundFindingToTelemetry,
  mergeNarrativeWithBaseline,
  synthesizeDeterministicNarrative,
  validateNarrative,
} from "../lib/synthesize.mjs";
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
  assert.ok(guillotineCfg.onboarding.architectureLayers.length >= 7);
  assert.ok(guillotineCfg.subsystems.length >= 12);
  assert.ok(guillotineCfg.lenses.length >= 9);
  assert.ok(guillotineCfg.onboarding.glossary.length >= 15);
  assert.ok((guillotineCfg.metrics.ciTargets || []).length >= 20);
  assert.ok((guillotineCfg.metrics.benchmarks.suiteDefinitions || []).length >= 6);
  assert.ok((guillotineCfg.metrics.benchmarks.fairnessNotes || []).length >= 2);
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

function resolveTestRepoAndRev() {
  const targetRev = "2dec1baacea5";
  const hasJj = fs.existsSync(path.join(REPO_ROOT, ".jj"));
  if (hasJj) {
    // The collector prefers jj even in colocated checkouts. Resolve a committed,
    // nonempty change with a real parent without snapshotting the working copy.
    const fallback = "heads(::@- ~ empty() ~ (root() | root()+))";
    const rev = execFileSync(
      "jj",
      ["--no-pager", "--ignore-working-copy", "log", "-r", `coalesce(present(${targetRev}), ${fallback})`,
        "--no-graph", "--limit", "1", "-T", "commit_id"],
      { cwd: REPO_ROOT, encoding: "utf8" },
    ).trim();
    if (rev) return { repoRoot: REPO_ROOT, rev, cleanup: () => {} };
  } else {
    for (const rev of [targetRev, "HEAD"]) {
      try {
        execFileSync("git", ["rev-parse", "--verify", "--quiet", `${rev}~1^{commit}`], {
          cwd: REPO_ROOT,
          stdio: "ignore",
        });
        return { repoRoot: REPO_ROOT, rev, cleanup: () => {} };
      } catch {}
    }
  }

  // Shallow single-commit CI checkout (fetch-depth: 1): materialize a lightweight 2-commit
  // git fixture sharing ZEVM's real config, Lean specs, and Zean specs so the test exercises
  // real telemetry collection without diffing the entire repository against the empty tree.
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "zevm-changeset-shallow-"));
  const git = (args) =>
    execFileSync("git", args, {
      cwd: tmp,
      stdio: "ignore",
      env: {
        ...process.env,
        GIT_AUTHOR_NAME: "ZEVM CI",
        GIT_AUTHOR_EMAIL: "ci@zevm.sh",
        GIT_COMMITTER_NAME: "ZEVM CI",
        GIT_COMMITTER_EMAIL: "ci@zevm.sh",
      },
    });
  git(["init", "-q"]);
  fs.mkdirSync(path.join(tmp, ".smithers"), { recursive: true });
  fs.copyFileSync(
    path.join(REPO_ROOT, ".smithers/review.config.json"),
    path.join(tmp, ".smithers/review.config.json"),
  );
  for (const dir of ["spec", "formal"]) {
    const src = path.join(REPO_ROOT, dir);
    if (fs.existsSync(src)) fs.symlinkSync(src, path.join(tmp, dir));
  }
  fs.mkdirSync(path.join(tmp, "src"), { recursive: true });
  const blobFee = fs.readFileSync(path.join(REPO_ROOT, "src/blob_fee.zig"), "utf8");
  fs.writeFileSync(path.join(tmp, "src/blob_fee.zig"), blobFee);
  git(["add", ".smithers/review.config.json", "src/blob_fee.zig"]);
  git(["commit", "-q", "-m", "chore: base snapshot"]);
  fs.writeFileSync(path.join(tmp, "src/blob_fee.zig"), `${blobFee}\n// shallow-ci-delta\n`);
  git(["add", "src/blob_fee.zig"]);
  git(["commit", "-q", "-m", "chore(blob): verify changeset telemetry on shallow CI"]);
  return {
    repoRoot: tmp,
    rev: "HEAD",
    cleanup: () => fs.rmSync(tmp, { recursive: true, force: true }),
  };
}

test("end-to-end collection, synthesis, HTML, Markdown, and Factory feed work on a real ZEVM commit", () => {
  const fixture = resolveTestRepoAndRev();
  try {
    const { telemetry, config } = collectChangesetTelemetry(fixture.repoRoot, {
      rev: fixture.rev,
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
  } finally {
    fixture.cleanup();
  }
});

test("large review HTML loads its exact inline payload before the client runs", async () => {
  const { config } = loadReviewConfig(REPO_ROOT);
  const telemetry = {
    configMeta: { path: ".smithers/review.config.json" },
    vcs: { base: { shortSha: "abc" }, head: { shortSha: "def" } },
    risk: { verdict: { label: "Low" }, composite: 1 },
    history: { analyzedCommits: 1 },
    files: [{ path: "src/example.zig", hunks: [{ lines: [{ type: "ctx", oldLine: 4, newLine: 4, text: "context" }] }] }],
  };
  const narrative = { executive: { headline: "Review", tldr: "Test review" } };
  const markdown = "Markdown summary";
  const smallHtml = renderChangesetReviewHtml(telemetry, narrative, config, markdown);
  const smallPayload = JSON.parse(smallHtml.match(/<script>window\.__REVIEW_DATA__ = (.*);<\/script>/)[1]);

  const text = "</script><script>é → &\u2028\u2029".repeat(60_000);
  telemetry.files[0].hunks[0].lines.push({ type: "add", oldLine: null, newLine: 5, text });
  const html = renderChangesetReviewHtml(telemetry, narrative, config, markdown);
  assert.ok(Buffer.byteLength(html) < 2 * 1024 * 1024);
  const script = html.match(/<script>\n(\(async \(\) => \{[\s\S]*?)<\/script>/)[1];
  assert.ok(!script.includes(text.slice(0, 100)));

  smallPayload.telemetry.files[0].hunks[0].lines.push(["a", null, 5, text]);
  const window = {};
  const testClient = "window.renderedData = window.__REVIEW_DATA__;";
  assert.ok(script.includes(buildClientScript()));
  await runInNewContext(script.replace(buildClientScript(), testClient), {
    window, atob, Uint8Array, Blob, DecompressionStream, Response, console,
  });
  assert.equal(window.renderedData, window.__REVIEW_DATA__);
  assert.deepEqual(window.renderedData, smallPayload);
});

test("buildRepoImportGraph resolves real Zig @import edges inside ZEVM", () => {
  const { config } = loadReviewConfig(REPO_ROOT);
  const graph = buildRepoImportGraph(REPO_ROOT);
  assert.ok(graph.allFiles.includes("src/tx_processor.zig"));
  const br = computeBlastRadius(graph, [{ path: "src/blob_fee.zig", additions: 10, deletions: 2 }], config);
  assert.ok(br.summary.directCallersCount >= 1, "src/blob_fee.zig should have direct Zig callers");
});

test("extractJsonObject repairs fenced JSON, trailing commas, and surrounding prose", () => {
  const fenced = 'Here is the review:\n```json\n{"executive":{"headline":"Hi",},"tourSteps":[],"findings":[],}\n```\nDone!';
  const parsed = extractJsonObject(fenced);
  assert.equal(parsed?.executive?.headline, "Hi");
  assert.deepEqual(parsed?.findings, []);

  const bare = 'prefix {"ok": 42, "arr": [1, 2,]} suffix';
  assert.deepEqual(extractJsonObject(bare), { ok: 42, arr: [1, 2] });
  assert.equal(extractJsonObject("not json at all"), null);
});

test("groundFindingToTelemetry verifies exact lines, snaps out-of-hunk lines, resolves basenames, and prunes hallucinations", () => {
  const telemetry = {
    files: [
      {
        path: "src/lsm/bloom.zig",
        basename: "bloom.zig",
        hunks: [
          {
            newStart: 40,
            newCount: 8,
            lines: [
              { type: "ctx", newLine: 40, text: "pub fn check() bool {" },
              { type: "add", newLine: 42, text: "    return true;" },
              { type: "add", newLine: 45, text: "}" },
            ],
          },
        ],
      },
    ],
  };
  const lensMap = new Map([["storage-flat-lsm", "FlatDB & LSM"]]);

  const exact = groundFindingToTelemetry(
    { lens: "storage-flat-lsm", file: "src/lsm/bloom.zig", line: 42, title: "Exact hit", severity: "high" },
    telemetry,
    lensMap,
    "test-llm",
  );
  assert.equal(exact.kept, true);
  assert.equal(exact.grounding, "exact-hunk-line");
  assert.equal(exact.finding.line, 42);

  const snapped = groundFindingToTelemetry(
    { lens: "storage-flat-lsm", file: "bloom.zig", line: 999, title: "Off-hunk line", severity: "medium" },
    telemetry,
    lensMap,
    "test-llm",
  );
  assert.equal(snapped.kept, true);
  assert.equal(snapped.grounding, "nearest-hunk-adjusted");
  assert.equal(snapped.finding.file, "src/lsm/bloom.zig");
  assert.equal(snapped.finding.line, 45);

  const hallucinated = groundFindingToTelemetry(
    { lens: "storage-flat-lsm", file: "src/nonexistent/ghost.zig", line: 10, title: "Ghost file", severity: "high" },
    telemetry,
    lensMap,
    "test-llm",
  );
  assert.equal(hallucinated.kept, false);
  assert.equal(hallucinated.reason, "file-not-in-diff");
});

test("buildLensPrompt scopes diff excerpts to files matching the requested lens", () => {
  const { config } = loadReviewConfig(REPO_ROOT);
  const lens = config.lenses.find((l) => l.id === "consensus");
  const telemetry = {
    files: [
      {
        path: "src/blob_fee.zig",
        status: "M",
        additions: 4,
        deletions: 1,
        changedLines: 5,
        triggeredLenses: ["consensus"],
        hunks: [{ oldStart: 1, oldCount: 2, newStart: 1, newCount: 3, header: "calcBlobBaseFee", lines: [{ type: "add", newLine: 2, text: "const x = 1;" }] }],
      },
      {
        path: "docs/README.md",
        status: "M",
        additions: 100,
        deletions: 0,
        changedLines: 100,
        triggeredLenses: ["build-trust"],
        hunks: [],
      },
    ],
  };
  const prompt = buildLensPrompt(telemetry, config, lens);
  assert.ok(prompt.includes("src/blob_fee.zig"));
  assert.ok(!prompt.includes("docs/README.md"));
  assert.ok(prompt.includes("Consensus & Hardfork Safety"));
});

test("CLI subcommands check-config and HTML v2 interactive anchors render cleanly", () => {
  const rc = runCli(["check-config", "--all-presets"], REPO_ROOT);
  assert.equal(rc, 0);

  const fixture = resolveTestRepoAndRev();
  try {
    const { telemetry, config } = collectChangesetTelemetry(fixture.repoRoot, {
      rev: fixture.rev,
      trustMode: "local",
    });
    const narrative = synthesizeDeterministicNarrative(telemetry, config);
    const md = renderMarkdownSummary(telemetry, narrative, config);
    const html = renderChangesetReviewHtml(telemetry, narrative, config, md);
    assert.ok(md.includes("█") || md.includes("░"), "PR Markdown should include visual risk bar");
    assert.ok(html.includes('id="shortcuts-modal"'), "HTML should include keyboard shortcuts modal");
    assert.ok(html.includes('id="tour-progress-wrap"'), "HTML should include walkthrough progress bar");
    assert.ok(html.includes('id="bench-fairness-host"'), "HTML should include benchmark fairness disclosures host");
    assert.ok(html.includes('id="risk-contrib-host"'), "HTML should include weighted risk contribution waterfall host");
    assert.ok(html.includes('id="inspect-active-file-btn"'), "HTML should include Blast-Radius Inspector trigger");
    assert.ok(html.includes("data-new-line="), "Client diff renderer should tag rows with data-new-line for exact jumps");
    assert.ok(html.includes("Layer 4 — Zean Zig-AIR"), "HTML should include Layer 4 Zean verification row");
    assert.ok(html.includes('property="og:title"'), "HTML should include OpenGraph metadata");
  } finally {
    fixture.cleanup();
  }
});

test("computeFunctionDiff accurately tracks added, modified, and removed Zig functions", () => {
  const { config } = loadReviewConfig(REPO_ROOT);
  const beforeSrc = [
    "pub fn keptAndGrown(x: u64) u64 {",
    "    return x + 1;",
    "}",
    "fn removedHelper() void {",
    "    return;",
    "}",
  ].join("\n");
  const afterSrc = [
    "pub fn keptAndGrown(x: u64) u64 {",
    "    if (x == 0) return 0;",
    "    return x + 2;",
    "}",
    "pub fn addedKernel(a: u64, b: u64) u64 {",
    "    return a + b;",
    "}",
  ].join("\n");
  const bm = analyzeSourceMetrics(beforeSrc, "src/sample.zig", config);
  const am = analyzeSourceMetrics(afterSrc, "src/sample.zig", config);
  const diff = computeFunctionDiff(bm, am, { hunks: [] });
  assert.equal(diff.addedCount, 1);
  assert.equal(diff.modifiedCount, 1);
  assert.equal(diff.removedCount, 1);
  assert.equal(diff.items.find((x) => x.name === "addedKernel")?.status, "added");
  assert.equal(diff.items.find((x) => x.name === "keptAndGrown")?.linesDelta, 1);
  assert.equal(diff.items.find((x) => x.name === "removedHelper")?.status, "removed");
});

test("createReviewHttpServer serves interactive HTML, JSON APIs, Markdown, and health endpoint", async () => {
  const server = createReviewHttpServer({
    html: "<!doctype html><title>Demo</title>",
    telemetry: { repo: { slug: "evmts/zevm" }, vcs: { base: { shortSha: "aaaa1111" }, head: { shortSha: "bbbb2222" } }, risk: { composite: 42, verdict: { code: "needs-verification" } } },
    narrative: { engine: { mode: "llm" } },
    markdown: "# Review",
    feed: { schemaVersion: "smithers-changeset-review-feed.v1" },
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const { port } = server.address();
  try {
    const base = `http://127.0.0.1:${port}`;
    const [rHtml, rHealth, rFeed, rMd, r404] = await Promise.all([
      fetch(`${base}/`),
      fetch(`${base}/health`),
      fetch(`${base}/api/review-feed.json`),
      fetch(`${base}/api/review-comment.md`),
      fetch(`${base}/nonexistent`),
    ]);
    assert.equal(rHtml.status, 200);
    assert.ok((await rHtml.text()).includes("<!doctype html>"));
    assert.equal(rHealth.status, 200);
    const health = await rHealth.json();
    assert.equal(health.ok, true);
    assert.equal(health.riskComposite, 42);
    assert.equal(rFeed.status, 200);
    assert.equal((await rFeed.json()).schemaVersion, "smithers-changeset-review-feed.v1");
    assert.equal(rMd.status, 200);
    assert.ok((await rMd.text()).includes("# Review"));
    assert.equal(r404.status, 404);
  } finally {
    await new Promise((resolve) => server.close(resolve));
  }
});

test("embedded client script parses as valid JavaScript with zero syntax errors", () => {
  const script = buildClientScript();
  assert.ok(script.length > 10_000);
  // new Function parses the full script without executing it — catches any template interpolation typos.
  const fn = new Function(script);
  assert.equal(typeof fn, "function");
  assert.ok(script.includes("mdInlineWithGlossary"));
  assert.ok(script.includes("renderReadingPath"));
  assert.ok(script.includes("blast-detail-bar"));
  assert.ok(script.includes("handleDeepLinkHash"));
  assert.ok(script.includes("jumpToNextUnreviewedFile"));
  assert.ok(script.includes("data-perm-line"));
});

test("v4 multi-language standalone jj repository portability (TS + Rust + Zig) works end-to-end", (t) => {
  try {
    execFileSync("jj", ["--version"], { stdio: "ignore" });
  } catch {
    t.skip("jj binary unavailable in this CI environment");
    return;
  }
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "changeset-review-portable-"));
  try {
    execFileSync("jj", ["--no-pager", "git", "init", "."], { cwd: tmp, stdio: "ignore" });
    fs.mkdirSync(path.join(tmp, "src/core"), { recursive: true });
    fs.mkdirSync(path.join(tmp, "crates/engine/src"), { recursive: true });
    fs.writeFileSync(
      path.join(tmp, "package.json"),
      JSON.stringify({ name: "@acme/polyglot-engine", version: "1.0.0" }, null, 2),
    );
    fs.writeFileSync(
      path.join(tmp, "src/core/math.ts"),
      "export function add(a: number, b: number): number {\n  return a + b;\n}\n",
    );
    fs.writeFileSync(
      path.join(tmp, "src/core/index.ts"),
      'import { add } from "./math";\nexport function run(x: number): number {\n  return add(x, 1);\n}\n',
    );
    fs.writeFileSync(
      path.join(tmp, "crates/engine/src/lib.rs"),
      "pub fn compute(v: u64) -> u64 {\n    v + 1\n}\n",
    );
    execFileSync("jj", ["--no-pager", "commit", "-m", "chore: initial polyglot repo"], { cwd: tmp, stdio: "ignore" });

    // Commit 2: modify TS + Rust + add Zig helper
    fs.writeFileSync(
      path.join(tmp, "src/core/math.ts"),
      "export function add(a: number, b: number): number {\n  if (!Number.isFinite(a) || !Number.isFinite(b)) return 0;\n  return a + b;\n}\nexport function mul(a: number, b: number): number {\n  return a * b;\n}\n",
    );
    fs.writeFileSync(
      path.join(tmp, "crates/engine/src/lib.rs"),
      "pub fn compute(v: u64) -> u64 {\n    if v == 0 { return 0; }\n    v.saturating_mul(2)\n}\n",
    );
    fs.writeFileSync(
      path.join(tmp, "src/core/hash.zig"),
      "pub fn mix(x: u64) u64 {\n    return x ^ 0x9e3779b97f4a7c15;\n}\n",
    );
    execFileSync("jj", ["--no-pager", "commit", "-m", "feat: harden math, rust compute, and add zig hash"], { cwd: tmp, stdio: "ignore" });

    assert.equal(runCli(["init", "--preset", "auto", "--write"], tmp), 0);
    assert.equal(runCli(["check-config"], tmp), 0);
    const outDir = path.join(tmp, ".smithers/reports/changeset-review");
    assert.equal(
      runCli(
        [
          "run",
          "--rev",
          "@-",
          "--out-dir",
          outDir,
          "--related-link",
          "Docs Hub|https://example.com/docs",
        ],
        tmp,
      ),
      0,
    );
    const html = fs.readFileSync(path.join(outDir, "index.html"), "utf8");
    const md = fs.readFileSync(path.join(outDir, "review-comment.md"), "utf8");
    const feed = JSON.parse(fs.readFileSync(path.join(outDir, "review-feed.json"), "utf8"));
    const bundle = JSON.parse(fs.readFileSync(path.join(outDir, "review-bundle.json"), "utf8"));

    assert.equal(feed.schemaVersion, "smithers-changeset-review-feed.v1");
    assert.equal(feed.counts.filesChanged, 3);
    assert.ok(feed.counts.functionsAdded >= 1, "should count newly added functions");
    assert.ok(html.includes('id="reading-path-host"'));
    assert.ok(html.includes('id="blast-detail-bar"'));
    assert.ok(html.includes("Docs Hub"));
    assert.ok(md.includes("### Key Production Function Deltas"));
    assert.ok(bundle.telemetry.vcs.commits[0].additions > 0, "per-commit additions should be populated");
    assert.equal(bundle.telemetry.benchmarks.totalSuites, 0, "disabled benchmarks should still populate totalSuites=0");
    assert.ok(bundle.telemetry.blastRadius.summary.directCallersCount >= 1, "TS relative import caller should be traced");
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});
