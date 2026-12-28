import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";

test("generate_llms_txt --check passes and conforms to @smthrs/views Docs parser format", () => {
  const res = spawnSync("node", ["tools/generate_llms_txt.mjs", "--check"], { encoding: "utf8" });
  assert.equal(res.status, 0, res.stderr || res.stdout);
  assert.match(res.stdout, /llms-txt: ok/);

  const text = fs.readFileSync("docs/public/llms.txt", "utf8");
  assert.match(text, /^# ZEVM/m);
  assert.match(text, /^> /m);
  const linkRe = /^[-*+]\s+\[([^\]]+)\]\((https:\/\/zevm\.sh\/docs\/raw\/[^)\s]+\.md)\)(?:\s*:\s*(.*))?$/gm;
  const matches = [...text.matchAll(linkRe)];
  assert.ok(matches.length >= 25, `expected >= 25 indexed docs pages, got ${matches.length}`);
});

test("the docs site publishes the agent skill unchanged and llms.txt links it", () => {
  const skill = fs.readFileSync("skills/zevm/SKILL.md", "utf8");
  assert.match(skill, /^---\nname: zevm\n/);
  assert.equal(fs.readFileSync("docs/public/SKILL.md", "utf8"), skill);
  assert.match(fs.readFileSync("docs/public/llms.txt", "utf8"), /^- Agent Skill: https:\/\/zevm\.sh\/docs\/SKILL\.md$/m);
});

test("generate_llms_txt --check fails when the published skill drifts from skills/zevm/SKILL.md", (t) => {
  const cwd = fs.mkdtempSync(path.join(os.tmpdir(), "zevm-docs-"));
  t.after(() => fs.rmSync(cwd, { recursive: true, force: true }));
  fs.mkdirSync(path.join(cwd, "docs"));
  fs.mkdirSync(path.join(cwd, "skills/zevm"), { recursive: true });
  fs.writeFileSync(path.join(cwd, "skills/zevm/SKILL.md"), "original");
  const run = flag => spawnSync(process.execPath, [path.resolve("tools/generate_llms_txt.mjs"), flag], {
    cwd, encoding: "utf8",
  });
  const write = run("--write");
  assert.equal(write.status, 0, write.stderr);
  assert.equal(run("--check").status, 0);
  fs.writeFileSync(path.join(cwd, "docs/public/SKILL.md"), "stale");
  const res = run("--check");
  assert.equal(res.status, 1, res.stdout);
  assert.match(res.stderr, /docs\/public\/SKILL\.md is missing or differs/);
});
