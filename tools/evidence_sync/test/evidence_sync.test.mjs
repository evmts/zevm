import assert from "node:assert/strict";
import { existsSync, readFileSync, rmSync, symlinkSync } from "node:fs";
import { join } from "node:path";
import { test } from "node:test";
import { rewrite, staleClaims } from "../claims.mjs";
import { applySync, planSync } from "../plan.mjs";
import { addFuzzTarget, LEDGER_SCOPE, makeCheckout, read, TWO_ALLOCS, write } from "./checkout.mjs";

const fixture = JSON.parse(readFileSync(new URL("./fixtures/claims.json", import.meta.url), "utf8"));

for (const { from, text, expect, bound = 0 } of fixture.cases) {
  test(`claims: ${from}: ${text.slice(0, 40)}`, () => {
    const claims = staleClaims(text, fixture.facts);
    assert.equal(rewrite(text, claims), expect);
    assert.equal(claims.filter((claim) => claim.bound).length, bound);
    assert.deepEqual(staleClaims(expect, fixture.facts).filter((claim) => !claim.bound), []);
  });
}

test("a fact with no source leaves its claims alone", () => {
  assert.deepEqual(staleClaims("12 fuzz targets", {}), []);
});

test("a fuzz count for one module or file is not the repository total", () => {
  for (const text of [
    "The RLP module has 3 fuzz targets.",
    "The RLP module has **3** fuzz targets.",
    "`src/rlp.zig` contains 3 fuzz targets.",
  ]) {
    assert.deepEqual(staleClaims(text, { fuzzTargets: 20 }), [], text);
  }
  const total = "The suite has 3 fuzz targets.";
  assert.equal(rewrite(total, staleClaims(total, { fuzzTargets: 20 })), "The suite has 20 fuzz targets.");
});

test("dry run proposes a diff, writes nothing; approved apply converges; rerun is a no-op", () => {
  const root = makeCheckout();
  assert.equal(planSync(root).status, "clean");

  addFuzzTarget(root);
  const before = { readme: read(root, "README.md"), doc: read(root, "docs/index.mdx"), ledger: read(root, "MEMORY.md") };
  const plan = planSync(root);
  assert.equal(plan.status, "drift", plan.blockers.join("\n"));
  assert.match(plan.diff, /-The suite has 1 fuzz targets\.\n\+The suite has 2 fuzz targets\./);
  for (const path of ["README.md", "MEMORY.md", "docs/index.mdx", "docs/src/content/docs/index.mdx", "docs/public/llms-full.txt"]) {
    assert.ok(plan.files.some((file) => file.path === path), path);
  }
  assert.deepEqual({ readme: read(root, "README.md"), doc: read(root, "docs/index.mdx"), ledger: read(root, "MEMORY.md") }, before);
  assert.equal(planSync(root).digest, plan.digest, "planning is deterministic");

  assert.throws(() => applySync(root, "0".repeat(64)), /out of date/);
  assert.equal(read(root, "README.md"), before.readme);

  assert.equal(applySync(root, plan.digest).applied.length, plan.files.length);
  assert.match(read(root, "README.md"), /2 fuzz targets/);
  assert.ok(!existsSync(`${root}/README.md.evidence-sync`));

  const again = planSync(root);
  assert.deepEqual([again.status, again.files, again.diff], ["clean", [], ""]);
  assert.deepEqual(applySync(root, plan.digest), { applied: [], alreadyCurrent: true });
});

test("a reviewed argument carried over changed operations is held for a person", () => {
  const root = makeCheckout();
  write(root, "src/box.zig", TWO_ALLOCS);
  const plan = planSync(root);
  assert.equal(plan.status, "drift", plan.blockers.join("\n"));
  assert.deepEqual(plan.ledger.holds, [{ scope: LEDGER_SCOPE, before: "alloc:1", after: "alloc:2, free:1" }]);

  const reviews = JSON.parse(read(root, "scripts/memory-audit-reviewed.json"));
  reviews.scopes[LEDGER_SCOPE] = "The scratch copy is freed before return; the other allocation is returned to the caller.";
  write(root, "scripts/memory-audit-reviewed.json", JSON.stringify(reviews));
  assert.deepEqual(planSync(root).ledger.holds, []);
});

test("approval is refused when any input changed, even if the proposed files did not", () => {
  const root = makeCheckout();
  write(root, "src/box.zig", TWO_ALLOCS);
  const plan = planSync(root);
  assert.equal(plan.status, "drift", plan.blockers.join("\n"));
  const ledger = read(root, "MEMORY.md");

  write(root, "src/box.zig", TWO_ALLOCS.replace("allocator.free(extra)", "allocator.free(bytes)"));
  assert.throws(() => applySync(root, plan.digest), /out of date/);
  assert.equal(read(root, "MEMORY.md"), ledger);

  write(root, "src/box.zig", TWO_ALLOCS);
  assert.equal(planSync(root).digest, plan.digest);
  write(root, "unrelated.txt", "added after the question\n");
  assert.deepEqual(planSync(root).files, plan.files);
  assert.throws(() => applySync(root, plan.digest), /out of date/);
  assert.equal(read(root, "MEMORY.md"), ledger);
});

test("planning through a relative symlink leaves the checkout unchanged", () => {
  const root = makeCheckout();
  const target = ".smithers/wiki/Overview.md";
  const text = "The suite has 8 fuzz targets.\n";
  write(root, target, text);
  rmSync(join(root, "README.md"));
  symlinkSync(target, join(root, "README.md"));
  const plan = planSync(root);
  assert.equal(read(root, target), text);
  assert.ok(plan.files.some(({ path }) => path === target));
});

test("planning refuses an evidence symlink that leaves the planning copy", () => {
  const root = makeCheckout();
  const target = ".smithers/wiki/Overview.md";
  const text = "The suite has 8 fuzz targets.\n";
  write(root, target, text);
  rmSync(join(root, "README.md"));
  symlinkSync(join(root, target), join(root, "README.md"));
  assert.throws(() => planSync(root), /refusing a link .*README\.md/);
  assert.equal(read(root, target), text);
});

test("an unreviewed FFI symbol blocks the plan", () => {
  const root = makeCheckout();
  write(root, "src/abi.zig", "export fn zevm_new() void {}\n");
  const plan = planSync(root);
  assert.equal(plan.status, "blocked");
  assert.match(plan.blockers[0], /zevm_new/);
  assert.throws(() => applySync(root, plan.digest), /blocked/);
});

test("a renamed fuzz API is reported, not published as a lower count", () => {
  const root = makeCheckout();
  addFuzzTarget(root);
  for (const name of ["box", "two"]) {
    const rel = `src/fuzz/${name}_fuzz_test.zig`;
    write(root, rel, read(root, rel).replace("std.testing.fuzz(", "byte_input.fuzz("));
  }
  const plan = planSync(root);
  assert.match(plan.notes.join(), /found 0 fuzz call sites but 2 fuzz tests/);
  assert.ok(!plan.files.some(({ path }) => path === "README.md"));
});

test("even a checkout without planned changes must pass the checks", () => {
  const root = makeCheckout();
  write(root, "tools/wiki_sync.mjs", "process.exit(1)\n");
  const plan = planSync(root);
  assert.equal(plan.status, "blocked");
  assert.equal(plan.files.length, 0);
  assert.ok(plan.blockers.some((x) => x.includes("wiki_sync")));
});

test("a generator changing a file outside the evidence tree blocks the proposal", () => {
  const root = makeCheckout();
  write(root, "tools/docs_mirror.mjs", read(root, "tools/docs_mirror.mjs") +
    '\nimport {writeFileSync as extraWrite} from "node:fs";extraWrite("src/unexpected", "oops");\n');
  const plan = planSync(root);
  assert.equal(plan.status, "blocked");
  assert.ok(plan.blockers.some((x) => x.includes("src/unexpected")));
  assert.equal(existsSync(`${root}/src/unexpected`), false);
});

test("source counts alone never update a proof result", () => {
  const root = makeCheckout();
  const text = "9 Lean + 9 SMT + 28 IR proofs, 8 fuzz targets.\n";
  write(root, "README.md", text);
  const plan = planSync(root);
  assert.equal(plan.status, "drift");
  assert.ok(plan.claims.some((c) => c.manual && c.file === "README.md"));
  applySync(root, plan.digest);
  assert.equal(read(root, "README.md"), text.replace("8 fuzz", "1 fuzz"));
});

test("a mid-apply failure rolls earlier files back", async (t) => {
  const fs = (await import("node:fs")).default;
  const { syncBuiltinESMExports } = await import("node:module");
  const root = makeCheckout();
  addFuzzTarget(root);
  const plan = planSync(root);
  assert.ok(plan.files.length >= 2);
  const rename = fs.renameSync;
  let injected = false;
  const mock = t.mock.method(fs, "renameSync", (from, to) => {
    if (!injected && to === root + "/" + plan.files[1].path) {
      injected = true;
      throw new Error("injected write failure");
    }
    return rename(from, to);
  });
  syncBuiltinESMExports();
  try { assert.throws(() => applySync(root, plan.digest), /injected write failure/); }
  finally { mock.mock.restore(); syncBuiltinESMExports(); }
  assert.ok(injected);
  assert.equal(planSync(root).digest, plan.digest);
});
