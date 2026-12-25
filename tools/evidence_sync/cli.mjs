#!/usr/bin/env node
// Read-only dry run, with no dependencies to install:
//   node tools/evidence_sync/cli.mjs [--root DIR] [--json]
// Exits 0 when the evidence is current, 1 when it drifted, 2 when a person must
// act first. Writes go through the approval flow in host.ts.
import { describe, planSync } from "./plan.mjs";

const args = process.argv.slice(2);
const rootAt = args.indexOf("--root");
const plan = planSync(rootAt === -1 ? process.cwd() : args[rootAt + 1]);
if (args.includes("--json")) console.log(JSON.stringify(plan, null, 2));
else console.log(plan.diff ? `${describe(plan)}\n\n${plan.diff}` : describe(plan));
process.exitCode = { clean: 0, drift: 1, blocked: 2 }[plan.status];
