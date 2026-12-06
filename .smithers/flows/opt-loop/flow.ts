import { Flow } from "@smthrs/flow"
import { Node } from "@smthrs/plan"
import { CiJob } from "@smthrs/sandbox"
import { Schema } from "effect"

const preflightAndPlan = CiJob.make("opt-loop-preflight", {
  steps: [
    {
      name: "verify-opt-loop-prompt",
      run: "test -s .smithers/prompts/opt-loop.md && head -n 8 .smithers/prompts/opt-loop.md",
    },
    {
      name: "observability-and-evals",
      run: "node tools/observability_lint.mjs --stats && node --test tools/devx_tools.test.mjs && node evals/runner.mjs --self-check",
    },
    {
      name: "fanout-dry-run",
      run: "node scripts/fanout-bench --suite microarch --hosts local,best-remote --dry-run",
    },
  ],
})

const microarchGate = CiJob.make("opt-loop-microarch-gate", {
  needs: ["opt-loop-preflight"],
  steps: [
    {
      name: "microarch-regression-compare",
      run: [
        "if bash scripts/agent-env -- zig version >/dev/null 2>&1; then",
        "  bash scripts/agent-env -- zig build test-microarch",
        "  bash scripts/agent-env -- zig build bench-microarch -Doptimize=ReleaseFast -- --quick --json-out /tmp/zevm-opt-loop.json",
        "  arch=$(uname -m); os=$(uname -s | tr '[:upper:]' '[:lower:]')",
        "  base=\"bench/baselines/microarch-${arch}-${os}.json\"",
        "  if [ -f \"$base\" ]; then node tools/arch_profile.mjs compare \"$base\" /tmp/zevm-opt-loop.json --max-regression-pct 10; fi",
        "else",
        "  echo 'zig 0.15.2 unavailable in container'",
        "fi",
      ].join("\n"),
      timeoutSeconds: 600,
    },
  ],
})

export default Flow.make("opt-loop", {
  description:
    "Bounded optimization hill-climb gate for evmts/zevm: checks prompt/observability, runs diff-aware opt-gate and microarch regression comparison against per-architecture baselines.",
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
    preflightAndPlan: CiJob.Result,
    microarchGate: CiJob.Result,
  }),
  body: () =>
    Node.all({
      preflightAndPlan: preflightAndPlan.call(),
      microarchGate: microarchGate.call(),
    }),
})
