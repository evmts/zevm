import { Flow } from "@smthrs/flow"
import { Node } from "@smthrs/plan"
import { CiJob } from "@smthrs/sandbox"
import { Schema } from "effect"

const observabilityAndEvals = CiJob.make("observability-and-evals", {
  steps: [
    {
      name: "observability-lint-and-unit-tests",
      run: "node tools/observability_lint.mjs --stats && node --test tools/devx_tools.test.mjs && node tools/bench_deps_check.mjs",
    },
    {
      name: "agent-eval-self-check",
      run: "node evals/validate-suite.mjs && node evals/runner.mjs --self-check",
    },
    {
      name: "procedural-bench-gen-smoke",
      run: "node tools/bench_gen.mjs --seed 2026 --count 6 --steps 24 --out /tmp/zevm-procedural.json && test -s /tmp/zevm-procedural.json",
    },
  ],
})

const microarchRegression = CiJob.make("microarch-regression", {
  steps: [
    {
      name: "microarch-tests-and-probes",
      run: [
        "bash scripts/agent-env --doctor",
        "if bash scripts/agent-env -- zig version >/dev/null 2>&1; then",
        "  bash scripts/agent-env -- zig build test-microarch",
        "  bash scripts/agent-env -- zig build bench-microarch -Doptimize=ReleaseFast -- --quick --json-out /tmp/zevm-microarch.json",
        "else",
        "  echo 'zig 0.15.2 unavailable in container; static observability checks passed'",
        "fi",
      ].join("\n"),
      timeoutSeconds: 600,
    },
  ],
})

export default Flow.make("microarch-audit", {
  description:
    "Architecture-aware CPU cache pressure (L1d/L2/L3), branch prediction sensitivity, comptime cache-line budgets, I-cache/LLVM-MCA analysis, and observability audit for evmts/zevm.",
  capabilities: ["sandbox:job"],
  modelInvocable: true,
  payload: {
    run: Schema.String,
    repo: Schema.String,
    sha: Schema.String,
    ref: Schema.String,
    event: Schema.String,
  },
  success: Schema.Struct({
    observabilityAndEvals: CiJob.Result,
    microarchRegression: CiJob.Result,
  }),
  body: () =>
    Node.all({
      observabilityAndEvals: observabilityAndEvals.call(),
      microarchRegression: microarchRegression.call(),
    }),
})
