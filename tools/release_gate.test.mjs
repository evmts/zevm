// release.yml publishes a commit only when it is on main and its push run of
// ci.yml passed. These tests run the shipped script and evaluate the shipped
// concurrency expressions.
import assert from "node:assert/strict";
import { chmodSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { tmpdir } from "node:os";
import { delimiter, join } from "node:path";
import test from "node:test";

const ci = readFileSync(".github/workflows/ci.yml", "utf8");
const release = readFileSync(".github/workflows/release.yml", "utf8");
const sha = "a".repeat(40);

function gate(answer) {
  const dir = mkdtempSync(join(tmpdir(), "zevm-gate-"));
  try {
    writeFileSync(join(dir, "gh"), `#!/bin/sh\necho "$*" > "${dir}/args"\n${answer}\n`);
    chmodSync(join(dir, "gh"), 0o755);
    const run = spawnSync("bash", ["tools/require_commit_on_main.sh"], {
      encoding: "utf8",
      env: { PATH: dir + delimiter + process.env.PATH, GITHUB_REPOSITORY: "evmts/zevm", GITHUB_SHA: sha },
    });
    return { code: run.status, args: readFileSync(join(dir, "args"), "utf8") };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

test("only a commit on main passes the release gate", () => {
  for (const status of ["ahead", "identical"]) {
    const { code, args } = gate(`echo ${status}`);
    assert.equal(code, 0, status);
    assert.match(args, new RegExp(`repos/evmts/zevm/compare/${sha}\\.\\.\\.main `));
  }
  for (const answer of ["echo diverged", "echo behind", "echo null", "true", "exit 1"]) assert.notEqual(gate(answer).code, 0, answer);
});

test("the gate runs before the build and again before publishing", () => {
  const publish = release.indexOf("\n  publish:\n");
  const calls = [...release.matchAll(/^ +bash tools\/require_commit_on_main\.sh$/gm)].map((match) => match.index);
  assert.equal(calls.length, 2);
  assert.ok(calls[0] < release.indexOf("\n  native:\n") && calls[1] > publish);
  assert.ok(release.indexOf("gh run watch", calls[1]) > calls[1], "CI on the commit is still required");
});

test("neither a push nor a manual run cancels CI on main, and a pull request replaces its own run", () => {
  const block = ci.match(/^concurrency:\n([\s\S]*?)\n\n/m)[1];
  const evaluate = (key, github) =>
    block.match(new RegExp(`^ {2}${key}: (.+)$`, "m"))[1].replace(/\$\{\{(.+?)\}\}/g, (_, source) => new Function("github", `return ${source}`)(github));
  const main = { workflow: "CI", ref: "refs/heads/main", event_name: "push" };
  const manual = { ...main, event_name: "workflow_dispatch" };
  const pull = { workflow: "CI", ref: "refs/pull/7/merge", event_name: "pull_request" };
  for (const github of [main, manual, { ...main, event_name: "schedule" }]) assert.equal(evaluate("cancel-in-progress", github), "false", github.event_name);
  assert.equal(evaluate("cancel-in-progress", pull), "true");
  assert.notEqual(evaluate("group", main), evaluate("group", manual), "a manual run must not replace a waiting push run");
});
