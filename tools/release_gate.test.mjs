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

// Runs `args` under bash with `gh` replaced by the shell text in `answer`.
function shell(args, answer) {
  const dir = mkdtempSync(join(tmpdir(), "zevm-gate-"));
  try {
    writeFileSync(join(dir, "gh"), `#!/bin/sh\necho "$*" >> "${dir}/args"\n${answer}\n`);
    chmodSync(join(dir, "gh"), 0o755);
    const run = spawnSync("bash", args, {
      encoding: "utf8",
      env: { PATH: dir + delimiter + process.env.PATH, GITHUB_REPOSITORY: "evmts/zevm", GITHUB_SHA: sha },
    });
    return { code: run.status, args: readFileSync(join(dir, "args"), "utf8") };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

const gate = (answer) => shell(["tools/require_commit_on_main.sh"], answer);

test("only a commit on main passes the release gate", () => {
  for (const status of ["ahead", "identical"]) {
    const { code, args } = gate(`echo ${status}`);
    assert.equal(code, 0, status);
    assert.match(args, new RegExp(`repos/evmts/zevm/compare/${sha}\\.\\.\\.main `));
  }
  for (const answer of ["echo diverged", "echo behind", "true", "exit 1", "echo ahead; exit 1"]) assert.notEqual(gate(answer).code, 0, answer);
});

test("the gate runs before the build and again before publishing", () => {
  const publish = release.indexOf("\n  publish:\n");
  for (const job of ["native", "wasm"]) assert.match(release, new RegExp(`\\n  ${job}:\\n    needs: prepare\\n`));
  const calls = [...release.matchAll(/^ +bash tools\/require_commit_on_main\.sh$/gm)].map((match) => match.index);
  assert.equal(calls.length, 2);
  assert.ok(calls[0] < release.indexOf("\n  native:\n") && calls[1] > publish);
});

test("publishing needs a successful push run of CI on the release commit", () => {
  const step = release.split("- name: Require successful main CI for the release commit\n")[1].split(/\n {6}- /)[0];
  const script = step.split("run: |\n")[1].replace(/^ {10}/gm, "");
  const run = ({ on = "ahead", id = "41", watch = 0 }) =>
    shell(["-e", "-c", script], `case "$1 $2" in "run list") echo ${id} ;; "run watch") exit ${watch} ;; *) echo ${on} ;; esac`);
  const passed = run({});
  assert.equal(passed.code, 0);
  const [, list, watch] = passed.args.trim().split("\n");
  for (const flag of ["--workflow ci.yml", "--branch main", "--event push", `--commit ${sha}`]) assert.ok(list.includes(flag), flag);
  assert.match(watch, /^run watch 41 .*--exit-status/);
  assert.notEqual(run({ watch: 1 }).code, 0, "CI failed");
  assert.notEqual(run({ id: "" }).code, 0, "CI never ran");
  assert.notEqual(run({ on: "diverged" }).code, 0, "the commit left main");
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
