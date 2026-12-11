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
