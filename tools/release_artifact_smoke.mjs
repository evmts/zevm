// Cross-check the real metadata generator against the checkout that built it.
// This is an offline smoke test. No network access or publication is needed.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";

const [dir, revision, zigVersion] = process.argv.slice(2);
assert.match(revision, /^[0-9a-f]{40}$/);
assert.ok(zigVersion);
const json = (path) => JSON.parse(readFileSync(path, "utf8"));
const pins = json("native-dependencies.json");
const source = readFileSync("src/light_default_checkpoints.zig", "utf8");
const defaults = {};
for (const network of ["mainnet", "sepolia", "holesky", "hoodi"]) {
  const pattern = new RegExp('^pub const ' + network + '_hex = "([0-9a-f]{64})";$', "gm");
  const matches = [...source.matchAll(pattern)];
  assert.equal(matches.length, 1, network);
  defaults[network] = "0x" + matches[0][1];
}
const releaseIdentifier = "commit-" + revision;
assert.deepEqual(json(join(dir, "release-tuple.json")), {
  schemaVersion: "zevm-release-tuple.v1",
  releaseIdentifier,
  zevmGitRevision: revision,
  voltaireGitRevision: pins.voltaire.revision,
  guillotineGitRevision: pins.guillotine.revision,
  guillotineMiniGitRevision: pins["guillotine-mini"].revision,
  zigVersion,
});
assert.deepEqual(json(join(dir, "light-default-checkpoints.json")), {
  schemaVersion: "zevm-light-default-checkpoints.v1",
  releaseIdentifier,
  defaults,
});
console.log("Release metadata agrees with the commit, compiler, three native pins and four baked networks.");
