import { Smithers as S } from "@smthrs/targets"

const node = S.Host.bin("node")

const evalSources = S.Filegroup({
  srcs: [
    S.file("suite.jsonl"),
    S.file("validate-suite.mjs"),
    S.file("runner.mjs"),
    S.glob("checkers/*.mjs"),
    S.glob("fixtures/*"),
  ],
})

const checkSuite = S.Shell.Test({
  summary: "Validate ZEVM agent eval suite structure and checker syntax",
  bin: node,
  args: ["evals/validate-suite.mjs"],
  data: [evalSources],
  sandbox: "none",
  timeout: "1m",
})

const selfCheck = S.Shell.Test({
  summary: "Run deterministic reference self-check against ZEVM agent eval checkers and DevX tools",
  bin: node,
  tools: [S.Host.bin("sh")],
  args: ["evals/runner.mjs", "--self-check"],
  data: [
    evalSources,
    S.file("//tools/arch_profile.mjs"),
    S.file("//tools/bench_gen.mjs"),
    S.file("//tools/observability_lint.mjs"),
    S.file("//tools/opt_gate.mjs"),
    S.file("//scripts/agent-env"),
    S.file("//PACKAGE.ts"),
    S.file("//bench/microarch/main.zig"),
    S.file("//bench/pmu.zig"),
    S.file("//src/telemetry.zig"),
    S.file("//AGENTS.md"),
  ],
  sandbox: "none",
  timeout: "2m",
})

export const Package = S.Package({
  defaultVisibility: "public",
  targets: {
    "eval-sources": evalSources,
    "check-suite": checkSuite,
    "self-check": selfCheck,
  },
})
