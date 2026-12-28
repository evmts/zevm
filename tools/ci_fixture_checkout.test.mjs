// CI must fetch the official fixtures at pinned revisions. The tree tracks no
// gitlinks for lib/, so `git submodule update -- lib/<name>` stops the job
// before compilation with "pathspec did not match".
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { spawnSync } from "node:child_process";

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

// A checkout of ZEVM resets the working tree. A fixture retrieved before
// that point may disappear, and one retrieved after Zig starts is too late.
function readyAtFirstBuild(steps, required) {
  let checkout = false;
  const present = new Set();
  for (const step of steps) {
    if (/\bzig build\b/.test(step)) return checkout && required.every(path => present.has(path));
    if (!/uses: actions\/checkout@v\d+/.test(step)) continue;
    const destination = step.match(/^ +path: (\S+)$/m)?.[1];
    if (destination === "zevm") {
      checkout = true;
      present.clear();
    }
    for (const path of required) {
      if (destination !== "zevm/" + path) continue;
      const { repository, env } = fixtures[path];
      if (!step.includes("repository: " + repository + "\n") ||
          !step.includes("ref: ${{ env." + env + " }}\n") ||
          !step.includes("persist-credentials: false")) return false;
      present.add(path);
    }
  }
  return false;
}

test("empty CI workspaces have all required fixtures before the first Zig command", () => {
  for (const { file, job, paths } of jobFixtures) {
    const steps = jobSteps(file, job);
    assert.ok(readyAtFirstBuild(steps, paths), job);
    for (const path of paths) {
      const checked = steps.find(step => step.includes("path: zevm/" + path + "\n"));
      const others = steps.filter(step => step !== checked);
      for (const candidate of [
        others,
        [checked, ...others],
        [...others, checked],
        steps.map(step => step === checked ? "run: git submodule update --init -- " + path : step),
        steps.map(step => step === checked ? step.replace("persist-credentials: false", "persist-credentials: true") : step),
        steps.map(step => step === checked ? step.replace(fixtures[path].env, "UNPINNED") : step),
      ]) assert.equal(readyAtFirstBuild(candidate, paths), false, job + "/" + path);
    }
  }
});

test("exhaust all root, fixture, and build orderings including absent and repeated steps", () => {
  const steps = jobSteps(workflow, "fast");
  const paths = Object.keys(fixtures);
  const choices = ["path: zevm\n", ...paths.map(path => "path: zevm/" + path + "\n"), "zig build --fetch"]
    .map(needle => steps.find(step => step.includes(needle)));
  assert.ok(choices.every(Boolean));
  // Each two-bit symbol is one real step. Include all traces up to length six.
  for (let length = 0; length <= 6; length++) {
    for (let word = 0; word < 4 ** length; word++) {
      const trace = Array.from({ length }, (_, i) => (word >> (i * 2)) & 3);
      const build = trace.indexOf(3);
      const before = trace.slice(0, Math.max(build, 0));
      const checkout = before.lastIndexOf(0);
      const expected = checkout >= 0 && before.lastIndexOf(1) > checkout && before.lastIndexOf(2) > checkout;
      assert.equal(readyAtFirstBuild(trace.map(i => choices[i]), paths), expected, trace.join(","));
    }
  }
});

test("Z3 verifies fixture readiness at the first consumer across all six-step traces", t => {
  // State bit 2 marks the root, bits 1 and 0 the fixtures. Stop at the first
  // build. Independently enumerate all ways a root can be followed by both
  // fixtures before that build, with no intervening root.
  const terms = [
    "(set-logic QF_BV)",
    "(define-fun state0 () (_ BitVec 3) #b000)",
    "(define-fun ran0 () Bool false)",
    "(define-fun ok0 () Bool false)",
  ];
  const event = (i, kind) => "(= e" + i + " " + ["#b00", "#b01", "#b10", "#b11"][kind] + ")";
  const witnesses = [];
  for (let i = 0; i < 6; i++) {
    const next = i + 1;
    terms.push("(declare-const e" + i + " (_ BitVec 2))",
      "(define-fun ran" + next + " () Bool (or ran" + i + " " + event(i, 3) + "))",
      "(define-fun state" + next + " () (_ BitVec 3) (ite " + event(i, 0) + " #b100 (bvor state" + i + " ((_ zero_extend 1) e" + i + "))))",
      "(define-fun ok" + next + " () Bool (or ok" + i + " (and (not ran" + i + ") " + event(i, 3) + " (= state" + i + " #b111))))");
    for (let root = 0; root + 2 < i; root++) {
      const earlier = Array.from({ length: i }, (_, j) => j);
      const range = earlier.slice(root + 1);
      witnesses.push("(and " + [
        event(root, 0), event(i, 3),
        ...earlier.map(j => "(not " + event(j, 3) + ")"),
        ...range.map(j => "(not " + event(j, 0) + ")"),
        ...[1, 2].map(kind => "(or " + range.map(j => event(j, kind)).join(" ") + ")"),
      ].join(" ") + ")");
    }
  }
  terms.push("(push)", "(assert ok6)", "(check-sat)", "(pop)",
    "(assert (distinct ok6 (or " + witnesses.join(" ") + ")))", "(check-sat)");
  const result = spawnSync("z3", ["-in", "-T:10"], { input: terms.join("\n"), encoding: "utf8" });
  if (result.error?.code === "ENOENT") return t.skip("Z3 unavailable");
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(result.stdout.trim().split(/\s+/), ["sat", "unsat"]);
});

// release.yml publishes only a main commit whose push run of ci.yml succeeded.
test("a push to main never cancels the CI run that a release needs", () => {
  const value = workflow.match(/^ {2}cancel-in-progress: (.+)$/m)[1];
  const cancels = (event_name) =>
    value.startsWith("${{") ? new Function("github", `return ${value.slice(3, -2)}`)({ event_name }) : value === "true";
  assert.equal(cancels("push"), false, "each push would cancel the run before it");
  assert.equal(cancels("schedule"), false);
  assert.equal(cancels("workflow_dispatch"), false);
  assert.equal(cancels("pull_request"), true, "a new pull request commit replaces the older run");
});
