// Smithers flow: plan -> ask a person -> apply the approved plan.
// A dry run stops after the plan. No tracked file changes until a person approves.
import { Action, Flow, HumanTask } from "@smthrs/flow"
import { Node } from "@smthrs/plan"
import * as Effect from "effect/Effect"
import * as Layer from "effect/Layer"
import * as Schema from "effect/Schema"
import { mkdirSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { applySync, describe, planSync } from "./plan.mjs"

const VERSION = "evidence-sync/v2"
/** Run records and proposed diffs. `.flows/` is gitignored and never planned over. */
export const STATE = ".flows/evidence-sync"
export const QUESTION = "approve-evidence-sync"
export const APPROVE = "approve"
export const APPROVE_AFTER_REREADING = "approve: I re-read every REREAD argument"
export const REJECT = "reject"

export class SyncRefused extends Schema.TaggedError<SyncRefused>()("evidence-sync/SyncRefused", {
  reason: Schema.String
}) {}

const Proposal = Schema.Struct({
  status: Schema.Literals(["clean", "drift", "blocked"]),
  digest: Schema.String,
  summary: Schema.String,
  options: Schema.Array(Schema.String)
})

export const Outcome = Schema.Struct({
  outcome: Schema.Literals(["clean", "blocked", "dry-run", "rejected", "applied"]),
  digest: Schema.String,
  summary: Schema.String,
  applied: Schema.Array(Schema.String)
})

const refused = (error: unknown) => new SyncRefused({ reason: error instanceof Error ? error.message : String(error) })

export const Plan = Action.make("evidence-sync/Plan", {
  implementationVersion: VERSION,
  payload: { root: Schema.String },
  success: Proposal,
  error: SyncRefused
})

export const Apply = Action.make("evidence-sync/Apply", {
  implementationVersion: VERSION,
  payload: { root: Schema.String, digest: Schema.String },
  success: Outcome,
  error: SyncRefused,
  tier: "irreversible"
})

export const Report = Action.make("evidence-sync/Report", {
  implementationVersion: VERSION,
  payload: { mode: Schema.String, status: Schema.String, digest: Schema.String, summary: Schema.String },
  success: Outcome
})

export const EvidenceSync = Flow.make("evidence-sync/EvidenceSync", {
  payload: {
    root: Schema.String,
    mode: Schema.Literals(["dry-run", "propose"]),
    approvers: Schema.Array(Schema.String)
  },
  success: Outcome,
  error: Schema.Union([SyncRefused, HumanTask.HumanTaskFailed]),
  body: Node.capture({ version: VERSION }, ({ root, mode, approvers }) => {
    const report = (as: string, plan: { status: any; digest: any; summary: any }) =>
      Report.call({ mode: as, status: plan.status, digest: plan.digest, summary: plan.summary })
    const plan = Plan.call({ root })
    if (mode === "dry-run") {
      return plan.pipe(Node.bindPlanned(Node.capture({ version: VERSION }, (settled) => report("dry-run", settled))))
    }
    return plan.pipe(
      Node.branch({
        if: Node.capture({ version: VERSION }, (settled) => settled.status === "drift"),
        then: Node.capture({ version: VERSION, QUESTION, approvers }, (settled) =>
          HumanTask.action.call({
            name: QUESTION,
            kind: "select",
            prompt: settled.summary,
            options: settled.options,
            allowedPrincipals: approvers,
            maxAttempts: 1
          }).pipe(
            Node.branch({
              if: Node.capture({ version: VERSION, APPROVE, APPROVE_AFTER_REREADING }, (answer) =>
                answer === APPROVE || answer === APPROVE_AFTER_REREADING),
              then: Node.capture({ version: VERSION, root }, () => Apply.call({ root, digest: settled.digest })),
              else: Node.capture({ version: VERSION }, () => report("rejected", settled))
            })
          )),
        else: Node.capture({ version: VERSION }, (settled) => report("propose", settled))
      })
    )
  })
})

export const implementations = Layer.mergeAll(
  Plan.toLayer(
    ({ root }) =>
      Effect.try({
        try: () => {
          const plan = planSync(root)
          const approve = (plan.ledger?.holds.length ?? 0) > 0 ? APPROVE_AFTER_REREADING : APPROVE
          let summary = describe(plan)
          if (plan.diff) {
            const file = join(root, STATE, `${plan.digest}.diff`)
            mkdirSync(join(root, STATE), { recursive: true })
            writeFileSync(file, plan.diff)
            summary += `\nfull diff: ${file}`
          }
          return { status: plan.status, digest: plan.digest, summary, options: [approve, REJECT] } as const
        },
        catch: refused
      }),
    { implementationVersion: VERSION }
  ),
  Apply.toLayer(
    ({ root, digest }) =>
      Effect.try({
        try: () => {
          const { applied, alreadyCurrent } = applySync(root, digest)
          if (alreadyCurrent) return { outcome: "clean", digest, summary: "The checkout is already current. No files written.", applied } as const
          return { outcome: "applied", digest, summary: `wrote ${applied.length} files`, applied } as const
        },
        catch: refused
      }),
    { implementationVersion: VERSION }
  ),
  Report.toLayer(
    ({ mode, status, digest, summary }) =>
      Effect.succeed({
        outcome: status === "drift" ? (mode === "rejected" ? "rejected" : "dry-run") : status === "clean" ? "clean" : "blocked",
        digest,
        summary,
        applied: []
      } as const),
    { implementationVersion: VERSION }
  ),
  HumanTask.layer
)
