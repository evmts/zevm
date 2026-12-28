import { Smithers as S } from "@smthrs/targets"
import { Package as benchPkg } from "./bench/PACKAGE.ts"
import { Package as evalsPkg } from "./evals/PACKAGE.ts"
import { Package as smithersPkg } from "./.smithers/PACKAGE.ts"

const zig = S.Host.bin("zig")
const cargo = S.Host.bin("cargo")
const rustc = S.Host.bin("rustc")
const cc = S.Host.bin("cc")
const node = S.Host.bin("node")
const bun = S.Host.bin("bun")
const sh = S.Host.bin("sh")

// Everything `zig build` reads. Docs, README, CI, and the factory never
// invalidate Zig results. build.zig.zon resolves .deps/voltaire and
// .deps/guillotine-mini by path; .deps/ is untracked, so their source digest
// (.native-deps.digest, written by tools/native_deps_digest.mjs from
// scripts/smthrs and CI before planning) stands in for them in every key.
const zigSources = S.Filegroup({
  cwd: "//",
  srcs: [
    S.file("//.native-deps.digest"),
    S.file("//build.zig"),
    S.file("//build.zig.zon"),
    S.file("//native-dependencies.json"),
    S.glob("//src/**"),
    S.glob("//tools/**"),
    S.glob("//include/**"),
    benchPkg["zig-sources"],
    S.glob("//npm/zevm/native/**"),
    S.glob("//npm/platforms/**"),
  ],
})

// Execution-apis fixtures (git submodule) read by verify-fast unit tests.
const executionApis = S.Filegroup({
  cwd: "//",
  srcs: [
    S.glob("//lib/execution-apis/src/**"),
    S.glob("//lib/execution-apis/tests/**"),
  ],
})

const zigCommon = {
  bin: zig,
  tools: [cargo, rustc, cc, bun],
  env: { ZEVM_LAUNCH_POLICY_TIMEOUT: "15" },
  sandbox: "none" as const,
}

const dependencyPreflight = S.Shell.Test({
  summary: "Validate build.zig.zon dependency pins and the Zig toolchain version",
  ...zigCommon,
  args: ["build", "dependency-preflight", "--", "--zig-version", "0.15.2"],
  data: [zigSources],
  timeout: "10m",
})

const build = S.Shell.Build({
  summary: "Build the ZEVM CLI binary",
  ...zigCommon,
  // -j1: each Debug compile of the node needs 11 to 13 GB.
  args: ["build", "-j1", "-p", "zig-out/smithers/build"],
  data: [zigSources],
  outDirs: ["zig-out/smithers/build"],
  timeout: "30m",
})

const test = S.Shell.Test({
  summary: "Run fast Zig unit, startup-smoke, and test-graph checks (zig build verify-fast)",
  ...zigCommon,
  // -j1: each Debug compile of the node needs 11 to 13 GB.
  args: ["build", "verify-fast", "-j1"],
  data: [zigSources, executionApis],
  timeout: "60m",
})

const cSmoke = S.Shell.Test({
  summary: "Compile and run the C ABI static-library smoke test",
  ...zigCommon,
  args: ["build", "c-smoke"],
  data: [zigSources],
  timeout: "20m",
})

const npmSmoke = S.Shell.Test({
  summary: "Build and run the Node-API addon smoke tests",
  ...zigCommon,
  tools: [cargo, rustc, cc, node],
  args: ["build", "npm-smoke"],
  data: [zigSources, S.glob("npm/zevm/**", { exclude: ["npm/zevm/node_modules/**"] })],
  timeout: "20m",
})

const releaseBinaries = S.Shell.Build({
  summary: "Build the host target's ReleaseSafe ZEVM CLI release artifact",
  ...zigCommon,
  args: ["build", "release-binaries", "-Doptimize=ReleaseSafe", "-j2", "-p", "zig-out/smithers/release"],
  data: [zigSources],
  outDirs: ["zig-out/smithers/release"],
  timeout: "45m",
})

const npmPlatformArtifacts = S.Shell.Build({
  summary: "Build the host target's ReleaseSafe Node-API prebuild",
  ...zigCommon,
  args: ["build", "npm-platform-artifacts", "-Doptimize=ReleaseSafe", "-p", "zig-out/smithers/npm"],
  data: [zigSources],
  outDirs: ["zig-out/smithers/npm"],
  timeout: "45m",
})

const qualificationCheck = S.Shell.Test({
  summary: "Validate the release qualification assertion map",
  ...zigCommon,
  args: ["build", "qualification-check"],
  data: [zigSources, S.glob("docs/specs/qualification/**")],
  timeout: "10m",
})

const fmt = S.Shell.Test({
  summary: "Check Zig formatting (zig fmt --check)",
  bin: zig,
  args: ["fmt", "--check", "build.zig", "build.zig.zon", "src", "tools", "bench"],
  data: [
    S.file("build.zig"),
    S.file("build.zig.zon"),
    S.glob("src/**/*.zig"),
    S.glob("tools/**/*.zig"),
    benchPkg["zig-sources"],
  ],
  sandbox: "none",
  timeout: "5m",
})

const jsCheck = S.Shell.Test({
  summary: "Syntax-check the npm package and repository JS tools",
  bin: sh,
  tools: [node],
  args: [
    "-eu",
    "-c",
    "for f in npm/zevm/src/*.js npm/zevm/scripts/*.cjs npm/zevm/scripts/*.mjs tools/*.mjs tools/*.js tools/changeset_review/*.mjs tools/changeset_review/lib/*.mjs tools/changeset_review/test/*.mjs; do [ -e \"$f\" ] || continue; node --check \"$f\"; done",
  ],
  data: [
    S.glob("npm/zevm/src/**"),
    S.glob("npm/zevm/scripts/**"),
    S.glob("tools/*.mjs"),
    S.glob("tools/*.js"),
    S.glob("tools/changeset_review/**/*.mjs"),
  ],
  sandbox: "none",
  timeout: "2m",
})

const docsMirror = S.Shell.Test({
  summary: "Check that docs/src/content/docs mirrors the authored docs (node tools/docs_mirror.mjs)",
  bin: node,
  args: ["tools/docs_mirror.mjs"],
  data: [
    S.file("tools/docs_mirror.mjs"),
    S.glob("docs/**/*.md", { exclude: ["docs/node_modules/**"] }),
    S.glob("docs/**/*.mdx", { exclude: ["docs/node_modules/**"] }),
  ],
  sandbox: "none",
  timeout: "2m",
})

const llmsCheck = S.Shell.Test({
  summary: "Check that docs/public/llms.txt and raw markdown mirrors match docs/ (node tools/generate_llms_txt.mjs --check)",
  bin: node,
  args: ["tools/generate_llms_txt.mjs", "--check"],
  data: [
    S.file("tools/generate_llms_txt.mjs"),
    S.file("docs/astro.config.mjs"),
    S.glob("docs/**/*.md", { exclude: ["docs/node_modules/**", "docs/src/content/docs/**", "docs/public/**"] }),
    S.glob("docs/**/*.mdx", { exclude: ["docs/node_modules/**", "docs/src/content/docs/**", "docs/public/**"] }),
    S.glob("docs/public/llms*.txt"),
  ],
  sandbox: "none",
  timeout: "2m",
})

const factoryToolsTest = S.Shell.Test({
  summary: "Run Node unit tests for audit report, home projection, wiki sync, sandbox auth, llms.txt, and DevX tools",
  bin: node,
  args: [
    "--test",
    "tools/audit_report.test.mjs",
    "tools/home_projection.test.mjs",
    "tools/wiki_sync.test.mjs",
    "tools/sandbox_auth.test.mjs",
    "tools/generate_llms_txt.test.mjs",
    "tools/devx_tools.test.mjs",
    ".smithers/playground/run.test.mjs",
  ],
  data: [
    evalsPkg["eval-sources"],
    S.glob("tools/*.mjs"),
    smithersPkg["home-sources"],
    smithersPkg["wiki-sources"],
    smithersPkg["playground-sources"],
    S.file("docs/astro.config.mjs"),
    S.glob("docs/**/*.md", { exclude: ["docs/node_modules/**", "docs/src/content/docs/**", "docs/public/**"] }),
    S.glob("docs/**/*.mdx", { exclude: ["docs/node_modules/**", "docs/src/content/docs/**", "docs/public/**"] }),
    S.glob("docs/public/llms*.txt"),
    S.file("src/telemetry.zig"),
    S.file("bench/microarch/main.zig"),
    S.file("bench/pmu.zig"),
    S.file("AGENTS.md"),
    S.file("CLAUDE.md"),
  ],
  sandbox: "none",
  timeout: "2m",
})

const observabilityLint = S.Shell.Test({
  summary: "Run deterministic Agent DevX and observability linter (telemetry guards, cache-line gates, workflow/docs hygiene)",
  bin: node,
  args: ["tools/observability_lint.mjs", "--stats"],
  data: [
    S.file("tools/observability_lint.mjs"),
    S.file("src/telemetry.zig"),
    S.file("bench/microarch/main.zig"),
    S.file("bench/pmu.zig"),
    S.file("PACKAGE.ts"),
    S.file(".smithers/WORKSPACE.ts"),
    S.file("AGENTS.md"),
    S.file("CLAUDE.md"),
    S.glob(".github/workflows/*.yml"),
    S.glob("src/**/*.zig"),
  ],
  sandbox: "none",
  timeout: "2m",
})

const archPurity = S.Shell.Test({
  summary: "Verify platform-agnostic core modules remain OS-free (tools/arch_purity_check.zig)",
  bin: zig,
  args: ["run", "tools/arch_purity_check.zig"],
  data: [S.file("tools/arch_purity_check.zig"), S.glob("src/**/*.zig")],
  sandbox: "none",
  timeout: "3m",
})

const testGraph = S.Shell.Test({
  summary: "Verify every Zig test file is wired into the test graph (tools/test_graph_check.zig)",
  bin: zig,
  args: ["run", "tools/test_graph_check.zig"],
  data: [S.file("tools/test_graph_check.zig"), S.file("build.zig"), S.glob("src/**/*.zig")],
  sandbox: "none",
  timeout: "3m",
})

const testMicroarch = S.Shell.Test({
  summary: "Run comptime hot-struct cache-line layout, PMU, and microarchitecture determinism tests",
  ...zigCommon,
  args: ["build", "test-microarch"],
  data: [zigSources],
  timeout: "15m",
})

const changesetReviewTest = S.Shell.Test({
  summary: "Run Node unit and end-to-end tests for the Changeset Review engine, configs, and HTML renderer",
  bin: node,
  args: ["--test", "tools/changeset_review/test/changeset_review.test.mjs"],
  data: [
    S.file("tools/changeset_review.mjs"),
    S.glob("tools/changeset_review/**"),
    smithersPkg["review-config-sources"],
  ],
  sandbox: "none",
  timeout: "2m",
})

const changesetReviewRun = S.Shell.Run({
  summary: "Generate interactive Changeset Review HTML, PR Markdown, and Factory feed for current changeset",
  bin: node,
  args: ["tools/changeset_review.mjs", "run", "--out-dir", ".smithers/reports/changeset-review"],
  data: [
    S.file("tools/changeset_review.mjs"),
    S.glob("tools/changeset_review/**"),
    smithersPkg["review-config-sources"],
  ],
  sandbox: "none",
  manual: true,
  timeout: "5m",
})

const testShadowObservability = S.Shell.Run({
  summary: "Run live Geth shadow-diff, observability HTTP, and native zevm mcp integration test suite (requires geth or podman/docker)",
  bin: node,
  args: [
    "tools/test_shadow_and_observability.mjs",
    "--zevm-bin",
    "zig-out/smithers/build/bin/zevm",
  ],
  data: [
    build,
    S.file("tools/test_shadow_and_observability.mjs"),
  ],
  sandbox: "none",
  manual: true,
  timeout: "10m",
})

export const Package = S.Package({
  targets: {
    "zig-sources": zigSources,
    "execution-apis": executionApis,
    "dependency-preflight": dependencyPreflight,
    build,
    test,
    "c-smoke": cSmoke,
    "npm-smoke": npmSmoke,
    "release-binaries": releaseBinaries,
    "npm-platform-artifacts": npmPlatformArtifacts,
    "qualification-check": qualificationCheck,
    fmt,
    "js-check": jsCheck,
    "docs-mirror": docsMirror,
    "llms-check": llmsCheck,
    "home-check": S.Alias(smithersPkg["home-check"]),
    "wiki-check": S.Alias(smithersPkg["wiki-check"]),
    "playground-csp-check": S.Alias(smithersPkg["playground-csp-check"]),
    "review-config-check": S.Alias(smithersPkg["review-config-check"]),
    "factory-tools-test": factoryToolsTest,
    "observability-lint": observabilityLint,
    "arch-purity": archPurity,
    "test-graph": testGraph,
    "test-microarch": testMicroarch,
    "test-shadow-observability": testShadowObservability,
    "evals-check": S.Alias(evalsPkg["check-suite"]),
    "evals-self-check": S.Alias(evalsPkg["self-check"]),
    "changeset-review-test": changesetReviewTest,
    "changeset-review": changesetReviewRun,
    bench: S.Alias(benchPkg.report),
    "bench-update-baseline": S.Alias(benchPkg["update-baseline"]),
  },
})
