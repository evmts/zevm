import { Flow } from "@smthrs/flow"
import { Node } from "@smthrs/plan"
import { CiJob } from "@smthrs/sandbox"
import { Schema } from "effect"

const validateAndCollect = CiJob.make("validate-and-collect", {
  steps: [
    {
      name: "check-review-configs",
      run: "node tools/changeset_review.mjs check-config --all-presets",
    },
    {
      name: "changeset-review-unit-tests",
      run: "node --test tools/changeset_review/test/*.test.mjs",
    },
    {
      name: "collect-changeset-telemetry",
      run: "node tools/changeset_review.mjs collect --out .smithers/reports/changeset-review/telemetry.json --trust auto",
      timeoutSeconds: 300,
    },
  ],
})

const renderArtifact = CiJob.make("render-review-artifact", {
  needs: ["validate-and-collect"],
  steps: [
    {
      name: "generate-interactive-review",
      run: [
        "node tools/changeset_review.mjs run",
        "--out-dir .smithers/reports/changeset-review",
        "--trust auto",
        "--llm off",
        "--artifact-url https://zevm.sh/docs/review/",
      ].join(" "),
      timeoutSeconds: 300,
    },
    {
      name: "verify-generated-outputs",
      run: "test -s .smithers/reports/changeset-review/index.html && test -s .smithers/reports/changeset-review/review-comment.md && node -e 'JSON.parse(require(\"fs\").readFileSync(\".smithers/reports/changeset-review/review-feed.json\",\"utf8\"))'",
    },
  ],
})

export default Flow.make("changeset-review", {
  description:
    "Generate an editorial interactive Changeset Review artifact (HTML, PR Markdown, Factory Feed JSON, and Evidence Bundle) with blast-radius graphs, benchmark invalidation, Uphill Lighthouse, CodeScene hotspots, formal pin checks, and first-time-reader explanations.",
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
    validateAndCollect: CiJob.Result,
    renderArtifact: CiJob.Result,
  }),
  body: (run) =>
    Node.all({
      validateAndCollect: validateAndCollect.call(run),
      renderArtifact: renderArtifact.call(run),
    }),
})
