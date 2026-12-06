// CI must fetch the official fixtures at pinned revisions. The tree tracks no
// gitlinks for lib/, so `git submodule update -- lib/<name>` stops the job
// before compilation with "pathspec did not match".
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";

const workflow = readFileSync(".github/workflows/ci.yml", "utf8");
const fuzzWorkflow = readFileSync(".github/workflows/fuzz.yml", "utf8");
const gitmodules = readFileSync(".gitmodules", "utf8");

const fixtures = {
  "lib/execution-apis": { repository: "ethereum/execution-apis", env: "EXECUTION_APIS_REVISION" },
  "lib/ethereum-tests": { repository: "ethereum/tests", env: "ETHEREUM_TESTS_REVISION" },
};
const jobFixtures = [
  { file: workflow, name: "ci.yml", job: "fast", paths: ["lib/execution-apis", "lib/ethereum-tests"] },
  { file: workflow, name: "ci.yml", job: "smithers-trunk", paths: ["lib/execution-apis"] },
  { file: workflow, name: "ci.yml", job: "smithers-untrusted", paths: ["lib/execution-apis"] },
  { file: fuzzWorkflow, name: "fuzz.yml", job: "fuzz", paths: ["lib/execution-apis"] },
];

function jobSteps(src, job) {
  const jobs = src.slice(src.indexOf("\njobs:\n"));
  const start = jobs.indexOf(`\n  ${job}:\n`);
  assert.notEqual(start, -1, `job ${job} is missing`);
  const rest = jobs.slice(start + 1);
  const next = rest.slice(1).search(/\n {2}[A-Za-z0-9_-]+:\n/);
  const body = next === -1 ? rest : rest.slice(0, next + 1);
  return body.split(/\n {6}- /).slice(1);
}

test("ci.yml and fuzz.yml never initialize fixtures through untracked submodule paths", () => {
  assert.doesNotMatch(workflow, /git submodule update[^\n]*lib\//);
  assert.doesNotMatch(fuzzWorkflow, /git submodule update[^\n]*lib\//);
});

test("fixture revisions are full commit ids", () => {
  for (const { env } of Object.values(fixtures)) {
    const pin = workflow.match(new RegExp(`^  ${env}: ([^\\s#]+)$`, "m"));
    assert.ok(pin, `${env} is not declared in ci.yml env`);
    assert.match(pin[1], /^[0-9a-f]{40}$/, `${env} must be a 40-hex commit id`);
  }
  const ciExecPin = workflow.match(/^  EXECUTION_APIS_REVISION: ([^\s#]+)$/m);
  const fuzzExecPin = fuzzWorkflow.match(/^  EXECUTION_APIS_REVISION: ([^\s#]+)$/m);
  assert.ok(fuzzExecPin, "EXECUTION_APIS_REVISION is not declared in fuzz.yml env");
  assert.equal(fuzzExecPin[1], ciExecPin[1], "fuzz.yml EXECUTION_APIS_REVISION must match ci.yml");
});

test("each fixture job checks out its fixtures at the pinned revision without stored credentials", () => {
  for (const { file, name, job, paths } of jobFixtures) {
    const steps = jobSteps(file, job);
    for (const path of paths) {
      const { repository, env } = fixtures[path];
      const matching = steps.filter((step) => step.includes(`path: zevm/${path}\n`));
      assert.equal(matching.length, 1, `${name}:${job} must check out ${path} exactly once`);
      const [step] = matching;
      assert.match(step, /\n {8}uses: actions\/checkout@v\d+\n/, `${name}:${job} ${path}: first-party checkout action`);
      assert.ok(step.includes(`repository: ${repository}\n`), `${name}:${job} ${path}: repository`);
      assert.ok(step.includes(`ref: \${{ env.${env} }}\n`), `${name}:${job} ${path}: pinned ref`);
      assert.ok(step.includes("persist-credentials: false\n"), `${name}:${job} ${path}: credentials must not persist`);
      assert.ok(gitmodules.includes(`path = ${path}\n\turl = https://github.com/${repository}`), `${path}: .gitmodules source`);
    }
  }
});
