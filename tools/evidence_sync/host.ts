// Runs the evidence-sync flow on the durable SQLite host.
//
//   node host.ts dry-run [--root DIR]
//   node host.ts propose [--root DIR]                 # plan, then park on the question
//   node host.ts answer  [--root DIR] --run ID --as LOGIN --choice "approve"
//
// The run is recorded in <root>/.flows/evidence-sync (already gitignored), so
// the answer can come from another process, hours later.
import { DurableEngineState } from "@smthrs/engine-store"
import { NodeRuntime } from "@smthrs/platform-node"
import { Action, DurableDeferred, HumanTask, Interpreter } from "@smthrs/flow"
import * as Effect from "effect/Effect"
import * as Layer from "effect/Layer"
import * as Option from "effect/Option"
import * as References from "effect/References"
import { existsSync, readFileSync, realpathSync } from "node:fs"
import { join, resolve } from "node:path"
import { fileURLToPath } from "node:url"
import { EvidenceSync, implementations, QUESTION, STATE } from "./flow.ts"

const flows = Interpreter.layer(EvidenceSync).pipe(
  Layer.provideMerge(implementations),
  Layer.provideMerge(Action.layerImplementations)
)

export const maintainers = (root: string): ReadonlyArray<string> =>
  JSON.parse(readFileSync(join(root, ".smithers/factory.json"), "utf8")).github.maintainers

const withHost = <A, E, R>(root: string, use: Effect.Effect<A, E, R>) =>
  use.pipe(
    Effect.provide(
      NodeRuntime.layerHost(
        {
          filename: join(root, STATE, "engine.db"),
          workspaceRoot: root,
          owner: { hostId: "evidence-sync" },
          rules: []
        },
        flows
      )
    ),
    Effect.provideService(References.MinimumLogLevel, "Error"),
    Effect.scoped
  ) as Effect.Effect<A, E>

/** Waits until the run settles, or parks and has a question for a person. */
const settle = (executionId: string) =>
  Effect.gen(function*() {
    const engine = yield* DurableEngineState.DurableEngineState
    const deadline = Date.now() + 600_000
    while (true) {
      if (Date.now() >= deadline) return yield* Effect.fail(new Error("Evidence run did not settle in ten minutes"))
      const state = yield* EvidenceSync.poll(executionId)
      if (Option.isSome(state)) {
        if (state.value._tag === "Complete") return { result: state.value, question: undefined }
        const waiting = yield* engine.waiting(executionId)
        if (Option.isSome(waiting) && waiting.value.request) {
          return { result: state.value, question: waiting.value.request as any }
        }
      }
      yield* Effect.sleep("100 millis")
    }
  })

export const start = (directory: string, mode: "dry-run" | "propose", executionId: string) => {
  const root = resolve(directory)
  return withHost(
    root,
    Effect.gen(function*() {
      yield* EvidenceSync.execute({ root, mode, approvers: maintainers(root) }, { executionId, discard: true })
      return yield* settle(executionId)
    })
  )
}

/**
 * Records one answer and waits for the run to finish. `principal` is whatever
 * the caller claims to be: a host that serves other people must authenticate
 * them before it calls this.
 */
export const answer = (directory: string, executionId: string, principal: string, choice: string) => {
  const root = resolve(directory)
  return withHost(
    root,
    Effect.gen(function*() {
      const engine = yield* DurableEngineState.DurableEngineState
      const waiting = yield* engine.waiting(executionId)
      const question = Option.isSome(waiting) ? (waiting.value.request as any) : undefined
      if (!question) return yield* Effect.fail(new Error(`${executionId} is not waiting for an answer`))
      if (!HumanTask.isPrincipalAllowed(principal, question.allowedPrincipals)) {
        return yield* Effect.fail(new Error(`${principal} may not answer; ask ${question.allowedPrincipals.join(" or ")}`))
      }
      const problem = HumanTask.validate(choice, { kind: "select", options: question.options })
      if (problem) return yield* Effect.fail(new Error(problem))
      const token = DurableDeferred.tokenFromExecutionId(HumanTask.deferred(QUESTION, 1), { flow: EvidenceSync, executionId })
      yield* HumanTask.answer({ token, value: choice })
      yield* EvidenceSync.resume(executionId)
      const deadline = Date.now() + 600_000
      while (true) {
        if (Date.now() >= deadline) return yield* Effect.fail(new Error("Evidence run did not settle in ten minutes"))
        const state = yield* EvidenceSync.poll(executionId)
        if (Option.isSome(state) && state.value._tag === "Complete") return state.value
        yield* Effect.sleep("100 millis")
      }
    })
  )
}

// Node resolves symlinks in import.meta.url but not in argv, so compare real paths.
const script = process.argv[1]
const isMain = script && existsSync(script) && realpathSync(script) === realpathSync(fileURLToPath(import.meta.url))
if (isMain) {
  const [command, ...args] = process.argv.slice(2)
  const report = (result: any) => {
    if (result.exit._tag === "Success") {
      console.log(`${result.exit.value.outcome}\n${result.exit.value.summary}`)
      if (result.exit.value.outcome === "blocked") process.exitCode = 2
      else if (result.exit.value.outcome === "dry-run") process.exitCode = 1
    }
    else {
      console.error(String(result.exit.cause))
      process.exitCode = 1
    }
  }
  const option = (name: string) => {
    const at = args.indexOf(`--${name}`)
    return at === -1 ? undefined : args[at + 1]
  }
  const root = resolve(option("root") ?? process.cwd())
  const run = option("run") ?? `evidence-sync-${Date.now()}`
  if (command === "dry-run" || command === "propose") {
    console.log(`run: ${run}`)
    const { result, question } = await Effect.runPromise(start(root, command, run))
    if (question) console.log(`${question.prompt}\n\nwaiting for ${question.allowedPrincipals.join(" or ")}: ${JSON.stringify(question.options)}`)
    else report(result)
  } else if (command === "answer" && option("run") && option("as") && option("choice")) {
    report(await Effect.runPromise(answer(root, run, option("as")!, option("choice")!)))
  } else {
    console.error("usage: node host.ts dry-run|propose|answer [--root DIR] [--run ID --as LOGIN --choice TEXT]")
    process.exitCode = 2
  }
}
