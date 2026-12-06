#!/usr/bin/env node
/** Validates ZEVM evals/suite.jsonl structure, fixtures, and checkers. */
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";

const EVALS_DIR = path.dirname(new URL(import.meta.url).pathname);
const lines = fs
  .readFileSync(path.join(EVALS_DIR, "suite.jsonl"), "utf8")
  .split("\n")
  .filter((l) => l.trim().length > 0);
if (lines.length === 0) {
  console.error("error: evals/suite.jsonl is empty");
  process.exit(1);
}

const ids = new Set();
for (let i = 0; i < lines.length; i += 1) {
  const c = JSON.parse(lines[i]);
  for (const f of ["id", "title", "difficulty", "fixtures", "checker", "prompt"]) {
    if (c[f] === undefined) {
      console.error(`error: suite.jsonl:${i + 1} missing '${f}'`);
      process.exit(1);
    }
  }
  if (ids.has(c.id)) {
    console.error(`error: duplicate case id '${c.id}'`);
    process.exit(1);
  }
  ids.add(c.id);
  const cp = path.join(EVALS_DIR, c.checker);
  if (!fs.existsSync(cp)) {
    console.error(`error: missing checker ${c.checker}`);
    process.exit(1);
  }
  const syn = spawnSync(process.execPath, ["--check", cp], { encoding: "utf8" });
  if (syn.status !== 0) {
    console.error(`error: syntax error in ${c.checker}: ${syn.stderr}`);
    process.exit(1);
  }
  for (const fx of c.fixtures) {
    if (!fs.existsSync(path.join(EVALS_DIR, fx))) {
      console.error(`error: missing fixture ${fx}`);
      process.exit(1);
    }
  }
}

console.log(`zevm evals/validate-suite: ${ids.size} case(s) valid`);
