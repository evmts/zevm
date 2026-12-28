// Runs the Smithers flow on its durable SQLite host. Needs `npm install` here.
import assert from "node:assert/strict"
import { spawnSync } from "node:child_process"
import { mkdtempSync, rmSync, symlinkSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { test } from "node:test"
import { fileURLToPath } from "node:url"
import * as Effect from "effect/Effect"
import { APPROVE, APPROVE_AFTER_REREADING, REJECT } from "../flow.ts"
import { answer, start } from "../host.ts"
import { addFuzzTarget, makeCheckout, read, TWO_ALLOCS, write } from "./checkout.mjs"

const go = Effect.runPromise
const value = (result: any) => {
  assert.equal(result.exit._tag, "Success", String(result.exit.cause))
  return result.exit.value
}
const stale = () => {
  const root = makeCheckout()
  addFuzzTarget(root)
  return root
}

test("the host command runs through a symlinked directory", () => {
  const parent = mkdtempSync(join(tmpdir(), "evidence-link-"))
  try {
    symlinkSync(fileURLToPath(new URL("..", import.meta.url)), join(parent, "tool"), "dir")
    const result = spawnSync(process.execPath, [join(parent, "tool", "host.ts")], { encoding: "utf8" })
    assert.equal(result.status, 2, result.stderr)
    assert.match(result.stderr, /usage: node host\.ts/)
  } finally {
    rmSync(parent, { recursive: true, force: true })
  }
})

test("dry run reports drift and never asks or writes", async () => {
  const root = stale()
  const { result, question } = await go(start(root, "dry-run", "dry"))
  assert.equal(question, undefined)
  assert.equal(value(result).outcome, "dry-run")
  assert.match(read(root, "README.md"), /1 fuzz targets/)
})

test("approval from a later host applies the plan; the next run is clean", async () => {
  const root = stale()
  const { question } = await go(start(root, "propose", "run-1"))
  assert.deepEqual(question.options, [APPROVE, REJECT])
  assert.match(question.prompt, /README\.md:3 fuzzTargets 1 -> 2/)
  await assert.rejects(go(answer(root, "run-1", "stranger", APPROVE)), /stranger may not answer/)
  await assert.rejects(go(answer(root, "run-1", "maintainer", "sure")))
  assert.match(read(root, "README.md"), /1 fuzz targets/)

  const applied = value(await go(answer(root, "run-1", "maintainer", APPROVE)))
  assert.equal(applied.outcome, "applied")
  assert.ok(applied.applied.includes("README.md"))
  assert.match(read(root, "README.md"), /2 fuzz targets/)
  await assert.rejects(go(answer(root, "run-1", "maintainer", APPROVE)), /not waiting/)

  const rerun = await go(start(root, "propose", "run-2"))
  assert.equal(rerun.question, undefined)
  assert.equal(value(rerun.result).outcome, "clean")
})

test("rejection writes nothing", async () => {
  const root = stale()
  await go(start(root, "propose", "run"))
  assert.equal(value(await go(answer(root, "run", "maintainer", REJECT))).outcome, "rejected")
  assert.match(read(root, "README.md"), /1 fuzz targets/)
})

test("approval does not cover source that changed after the question", async () => {
  const root = stale()
  await go(start(root, "propose", "run"))
  write(root, "src/fuzz/three_fuzz_test.zig", 'test "fuzz: three" { try std.testing.fuzz({}, f, .{}); }\n')
  const result: any = await go(answer(root, "run", "maintainer", APPROVE))
  assert.equal(result.exit._tag, "Failure")
  assert.match(JSON.stringify(result.exit.cause), /out of date/)
  assert.match(read(root, "README.md"), /1 fuzz targets/)
})

test("a held argument cannot be approved with the plain option", async () => {
  const root = makeCheckout()
  write(root, "src/box.zig", TWO_ALLOCS)
  const { question } = await go(start(root, "propose", "run"))
  assert.deepEqual(question.options, [APPROVE_AFTER_REREADING, REJECT])
  await assert.rejects(go(answer(root, "run", "maintainer", APPROVE)))
})

test("reject unknown approval choices and never downgrade a reread", async () => {
  const root = stale()
  write(root, "src/box.zig", TWO_ALLOCS)
  const { question } = await go(start(root, "propose", "explicit-only"))
  assert.deepEqual(question.options, [APPROVE_AFTER_REREADING, REJECT])
  await assert.rejects(go(answer(root, "explicit-only", "maintainer", APPROVE)))
  await assert.rejects(go(answer(root, "explicit-only", "maintainer", "")))
  assert.equal(value(await go(answer(root, "explicit-only", "maintainer", REJECT))).outcome, "rejected")
  assert.match(read(root, "README.md"), /1 fuzz targets/)
})
