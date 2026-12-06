import { Flow } from "@smthrs/flow"
import { Node } from "@smthrs/plan"
import { CiJob } from "@smthrs/sandbox"
import { Schema } from "effect"

const promptCheck = CiJob.make("gardening-prompt", {
  steps: [
    {
      name: "verify-prompt",
      run: "test -s .smithers/prompts/gardening.md && head -n 5 .smithers/prompts/gardening.md",
    },
    {
      name: "verify-lean-zero-sorry",
      run: "! grep -rnw sorry spec/lean",
    },
  ],
})

const fastChecks = CiJob.make("docs-wiki-home-fast-check", {
  steps: [
    {
      name: "run-fast-check",
      run: "sh .smithers/checks/fast-check.sh",
    },
    {
      name: "uphill-factory-and-docs",
      run: "if command -v bun >/dev/null 2>&1; then UPHILL_METRICS=/tmp/zevm-factory.out bun .agents/uphill/metrics/factory.ts && UPHILL_METRICS=/tmp/zevm-docs.out bun .agents/uphill/metrics/documentation.ts; else echo 'bun unavailable in container'; fi",
    },
  ],
})

const zigHygiene = CiJob.make("zig-fmt-and-graph", {
  steps: [
    {
      name: "zig-fmt-and-checks",
      run: "if command -v zig >/dev/null 2>&1; then zig fmt --check build.zig build.zig.zon src tools bench && zig run tools/test_graph_check.zig && zig run tools/arch_purity_check.zig; else echo 'zig unavailable in container'; fi",
    },
  ],
})

export default Flow.make("gardening", {
  description:
    "Daily repository gardening for evmts/zevm: prompt integrity, Lean 0-sorry, docs/wiki/home fast-check, Uphill factory/docs gates, and Zig hygiene.",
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
    promptCheck: CiJob.Result,
    fastChecks: CiJob.Result,
    zigHygiene: CiJob.Result,
  }),
  body: () =>
    Node.all({
      promptCheck: promptCheck.call(),
      fastChecks: fastChecks.call(),
      zigHygiene: zigHygiene.call(),
    }),
})
