#!/usr/bin/env node
/**
 * Top-level executable wrapper for Smithers Changeset Review.
 * Mirrors tools/audit_report.mjs, tools/bench_report.mjs, and tools/wiki_sync.mjs.
 */
import { runCli } from "./changeset_review/cli.mjs";

try {
  const code = runCli(process.argv.slice(2), process.cwd());
  if (code !== 0) process.exit(code);
  process.exitCode = 0;
} catch (err) {
  console.error(`changeset_review error: ${err?.stack || err}`);
  process.exit(1);
}
