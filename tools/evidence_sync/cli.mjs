#!/usr/bin/env node
// Read-only dry run. Exit 0 for clean, 1 for proposed changes, 2 for blocked.
import { parseArgs } from "node:util";
import { describe, planSync } from "./plan.mjs";

try {
  const { values } = parseArgs({
    options: { root: { type: "string" }, json: { type: "boolean" } },
    allowPositionals: false,
  });
  if (values.root === "") throw new Error("--root must be a nonempty directory");
  const plan = planSync(values.root ?? process.cwd());
  if (values.json) console.log(JSON.stringify(plan, null, 2));
  else console.log(plan.diff ? `${describe(plan)}\n\n${plan.diff}` : describe(plan));
  process.exitCode = { clean: 0, drift: 1, blocked: 2 }[plan.status];
} catch (error) {
  console.error("evidence-sync blocked", error.message);
  process.exitCode = 2;
}
