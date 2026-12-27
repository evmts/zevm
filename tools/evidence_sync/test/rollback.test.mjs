import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import { syncBuiltinESMExports } from "node:module";
import { basename, dirname, join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { applySync, ledgerChanges } from "../plan.mjs";
import { addFuzzTarget, makeCheckout, read, write } from "./checkout.mjs";

// #116. A carried-over argument is a hold only on a reviewed, retained
// scope with changed operations. A generated corpus includes all 32 cases.
test("review holds track changed operations independently of row order", () => {
  const before = [], after = [], reviewed = new Set(), expected = [];
  let seed = 0xa6d8e53;
  for (let i = 0; i < 1024; i++) {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    const flags = seed & 31;
    const path = "src/file-" + i + ".zig";
    const scope = path + " :: init";
    const row = (ops, reason) => "| `" + path + "` | `init` | `" + ops + "` | [TEST] [ARG] | " + reason + " |";
    if (flags & 1) before.push(row("alloc", "owned"));
    if (flags & 2) after.push(row(flags & 4 ? "free" : "alloc", flags & 8 ? "owned" : "released"));
    if (flags & 16) reviewed.add(scope);
    if (flags === 31) expected.push({ scope, before: "alloc", after: "free" });
  }
  const delta = ledgerChanges(before.join("\n"), after.reverse().join("\n"), reviewed);
  assert.equal(expected.length, 32);
  assert.deepEqual(delta.holds, expected.reverse());
});

function inspect(root, expectedStatus) {
  const cli = fileURLToPath(new URL("../cli.mjs", import.meta.url));
  const result = spawnSync(process.execPath, [cli, "--root", root, "--json"], { encoding: "utf8" });
  assert.equal(result.status, expectedStatus, result.stderr);
  return JSON.parse(result.stdout);
}

function interrupt(t, plan, root, stop, edit) {
  const rename = fs.renameSync;
  let installs = 0;
  const backups = new Map();
  const mock = t.mock.method(fs, "renameSync", (from, to) => {
    if (to === join(root, plan.files[stop].path)) {
      for (const i of edit) write(root, plan.files[i].path, "new content " + i);
      throw new Error("injected failure");
    }
    if (basename(from) !== "original" && plan.files.some(file => join(root, file.path) === to)) {
      backups.set(to, join(dirname(from), "original"));
      installs++;
    }
    return rename(from, to);
  });
  syncBuiltinESMExports();
  let failure;
  try { applySync(root, plan.digest); }
  catch (error) { failure = error; }
  finally { mock.mock.restore(); syncBuiltinESMExports(); }
  assert.equal(installs, stop);
  if (!edit.length) assert.match(failure.message, /injected failure/);
  else {
    assert.match(failure.message, /Rollback requires manual recovery/);
    assert.match(failure.cause.message, /injected failure/);
  }
  return backups;
}

test("every interrupted CLI plan restores all unchanged files and preserves concurrent edits", (t) => {
  const root = makeCheckout();
  addFuzzTarget(root);
  // The mirror is new in this checkout, so rolling it back must remove it.
  fs.rmSync(join(root, "docs/public/llms-full.txt"));
  const plan = inspect(root, 1);
  const { files } = plan;
  assert.ok(files.length >= 5);
  const missing = files.findIndex(file => file.before === null);
  assert.ok(missing >= 0 && missing < files.length - 1);
  const contents = file => fs.existsSync(join(root, file.path)) ? read(root, file.path) : null;
  const original = files.map(contents);
  for (let stop = 0; stop < files.length; stop++) {
    interrupt(t, plan, root, stop, []);
    assert.deepEqual(files.map(contents), original);
    assert.deepEqual(fs.readdirSync(root, { recursive: true }).filter(name => name.includes(".evidence-write-")), []);
  }
  // Two simultaneous edits on opposite sides of a rollback, with an
  // untouched replacement between them, must each keep their own backup.
  const existing = files.map((_, i) => i).filter(i => i !== missing && i < files.length - 1);
  const edit = [existing[0], existing.at(-1)];
  const backups = interrupt(t, plan, root, files.length - 1, edit);
  for (const [i, file] of files.entries()) {
    if (!edit.includes(i)) assert.equal(contents(file), original[i]);
    else {
      assert.equal(contents(file), "new content " + i);
      assert.equal(fs.readFileSync(backups.get(join(root, file.path)), "utf8"), original[i]);
    }
  }
});

test("rollback partitions a failed installation into restored and manually recoverable files", (t) => {
  // A bit represents one path. Installation is a prefix of the plan.
  // Assumes backups were prepared and restore IO succeeds for unedited paths.
  const input = `
(set-logic QF_BV)
(define-sort Files () (_ BitVec 32))
(declare-const stop Files)
(declare-const edited Files)
(declare-const existed Files)
(define-fun installed () Files (bvsub (bvshl (_ bv1 32) stop) (_ bv1 32)))
(define-fun restore () Files (bvand installed (bvnot edited)))
(define-fun rename () Files (bvand restore existed))
(define-fun remove () Files (bvand restore (bvnot existed)))
(define-fun manual () Files (bvand installed edited))
(define-fun present () Files (bvand (bvor existed installed) (bvnot remove)))
(assert (bvult stop (_ bv32 32)))
(push)
(assert (and (distinct rename #x00000000) (distinct remove #x00000000) (distinct manual #x00000000)))
(check-sat)
(pop)
(assert (not (and
  (= installed (bvor rename remove manual))
  (= #x00000000 (bvand (bvor rename remove) edited))
  (= #x00000000 (bvand rename remove))
  (= present (bvor existed manual))
  (= (bvand manual existed) (bvand installed edited existed)))))
(check-sat)`;
  const result = spawnSync("z3", ["-in", "-T:10"], { input, encoding: "utf8" });
  if (result.error?.code === "ENOENT") return t.skip("Z3 unavailable");
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(result.stdout.trim().split(/\s+/), ["sat", "unsat"]);
});
