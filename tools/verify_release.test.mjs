// Runs npm/zevm/scripts/verify-release.cjs against a temporary copy of the
// release metadata and breaks one version site per case.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const STALE = "9.9.9";

function copyReleaseTree(t) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "zevm-verify-release-"));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const copy = (rel) => {
    fs.mkdirSync(path.dirname(path.join(root, rel)), { recursive: true });
    fs.copyFileSync(path.join(repoRoot, rel), path.join(root, rel));
  };
  for (const rel of ["npm/zevm/package.json", "npm/zevm/scripts/verify-release.cjs", "build.zig.zon", "src/c_bindings.zig", "src/cli.zig"]) copy(rel);
  for (const name of fs.readdirSync(path.join(repoRoot, "npm/platforms"))) {
    const rel = `npm/platforms/${name}/package.json`;
    if (fs.existsSync(path.join(repoRoot, rel))) copy(rel);
  }
  return root;
}

function run(root) {
  const env = { ...process.env };
  delete env.GITHUB_REF_NAME;
  delete env.GITHUB_REF_TYPE;
  return spawnSync(process.execPath, [path.join(root, "npm/zevm/scripts/verify-release.cjs")], { encoding: "utf8", env });
}

function rewrite(root, rel, pattern, replacement) {
  const file = path.join(root, rel);
  const before = fs.readFileSync(file, "utf8");
  const after = before.replace(pattern, replacement);
  assert.notEqual(after, before, `${rel}: pattern ${pattern} matched nothing`);
  fs.writeFileSync(file, after);
}

test("release metadata passes for the committed tree", (t) => {
  const res = run(copyReleaseTree(t));
  assert.equal(res.status, 0, res.stderr);
});

const cases = [
  ["src/cli.zig", /pub const VERSION = "[^"]+";/, `pub const VERSION = "${STALE}";`, /src\/cli\.zig VERSION 9\.9\.9 != /],
  ["src/c_bindings.zig", /(const ZEVM_VERSION[^=]*=\s*)"[^"]+"/, `$1"${STALE}"`, /ZEVM_VERSION 9\.9\.9 != /],
  ["build.zig.zon", /(\.version\s*=\s*)"[^"]+"/, `$1"${STALE}"`, /build\.zig\.zon version 9\.9\.9 != /],
  ["npm/platforms/linux-x64-gnu/package.json", /("version":\s*)"[^"]+"/, `$1"${STALE}"`, /@evmts\/zevm-linux-x64-gnu@9\.9\.9 != /],
  ["npm/zevm/package.json", /("@evmts\/zevm-darwin-arm64":\s*)"[^"]+"/, `$1"${STALE}"`, /optionalDependencies must pin @evmts\/zevm-darwin-arm64/],
];

for (const [rel, pattern, replacement, message] of cases) {
  test(`a stale version in ${rel} fails the release check`, (t) => {
    const root = copyReleaseTree(t);
    rewrite(root, rel, pattern, replacement);
    const res = run(root);
    assert.equal(res.status, 1, res.stdout);
    assert.match(res.stderr, message);
  });
}

test("every missing platform pin stops the publish dry run before artifact staging", (t) => {
  const root = copyReleaseTree(t);
  const scripts = path.join(root, "npm/zevm/scripts");
  fs.copyFileSync(path.join(repoRoot, "npm/zevm/scripts/publish-all.cjs"), path.join(scripts, "publish-all.cjs"));
  // Isolate the external operations. A successful control proves the driver
  // actually reaches staging and pack, and never calls publish in this test.
  for (const script of ["stage-artifacts.cjs", "release-tarballs.cjs"]) {
    fs.writeFileSync(path.join(scripts, script), 'console.log(process.argv[2] ?? "stage")');
  }
  const manifest = path.join(root, "npm/zevm/package.json");
  const pristine = JSON.parse(fs.readFileSync(manifest, "utf8"));
  const runDry = (tag) => spawnSync(process.execPath, [path.join(scripts, "publish-all.cjs"), "--dry-run"], {
    encoding: "utf8", env: { ...process.env, GITHUB_REF_TYPE: "tag", GITHUB_REF_NAME: tag },
  });
  const tag = "v" + pristine.version;
  const control = runDry(tag);
  assert.equal(control.status, 0, control.stderr);
  assert.deepEqual(control.stdout.trim().split(/\r?\n/).slice(1), ["stage", "pack"]);
  const wrongTag = runDry(tag + "-stale");
  assert.equal(wrongTag.status, 1);
  assert.match(wrongTag.stderr, /release tag .* must equal/);
  assert.equal(wrongTag.stdout, "");
  const names = Object.keys(pristine.optionalDependencies);
  assert.equal(names.length, 11);
  let seed = 0xcf3c25f;
  for (let i = 0; i < names.length + 12; i++) {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    const missing = i < names.length ? 1 << i : (seed & 2047) || 1;
    const changed = structuredClone(pristine);
    for (const [bit, name] of names.entries()) {
      if (missing & (1 << bit)) delete changed.optionalDependencies[name];
    }
    fs.writeFileSync(manifest, JSON.stringify(changed));
    const result = runDry(tag);
    assert.equal(result.status, 1, result.stdout);
    assert.equal(result.stdout, "");
    for (const [bit, name] of names.entries()) {
      assert.equal(result.stderr.includes("optionalDependencies must pin " + name + "@"), !!(missing & (1 << bit)));
    }
  }
});

test("the two manifest passes require a bijection with the eleven platform names", (t) => {
  // Twelve distinct possible names allow an extra, absent or renamed package.
  // A bit is set for a version mismatch or missing public access in the
  // corresponding manifest. Assumes the main version and release tag agree.
  const input = `
(set-logic QF_BV)
(define-sort Names () (_ BitVec 12))
(declare-const platforms Names)
(declare-const optional Names)
(declare-const stale Names)
(declare-const private_names Names)
(define-fun single ((m Names)) Bool
 (and (distinct m #x000) (= (bvand m (bvsub m #x001)) #x000)))
(define-fun pin_errors () Names (bvand platforms (bvor (bvnot optional) stale private_names)))
(define-fun orphans () Names (bvand optional (bvnot platforms)))
(define-fun passes () Bool
 (and (single (bvnot platforms)) (= pin_errors #x000) (= orphans #x000)))
(push)
(assert passes)
(check-sat)
(pop)
(assert (not (= passes
  (and (single (bvnot optional)) (= platforms optional)
       (= (bvand optional stale) #x000) (= (bvand optional private_names) #x000)))))
(check-sat)`;
  const result = spawnSync("z3", ["-in", "-T:10"], { input, encoding: "utf8" });
  if (result.error?.code === "ENOENT") return t.skip("Z3 unavailable");
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(result.stdout.trim().split(/\s+/), ["sat", "unsat"]);
});
