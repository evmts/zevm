// Verify the API used by alchemy.run.js without executing its resource declarations.
import assert from "node:assert/strict";
import alchemy from "alchemy";
import { Assets, DnsRecords, Worker } from "alchemy/cloudflare";

for (const [name, factory] of Object.entries({ alchemy, Assets, DnsRecords, Worker })) {
  assert.equal(typeof factory, "function", `Expected a callable ${name} export`);
}
