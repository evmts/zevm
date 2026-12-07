/**
 * Per-block execution evidence for the Mainnet live proof.
 *
 * ZEVM logs one `engine_payload_executed` record each time it executes and
 * validates a block (never for a block it already holds, and never for a
 * `forkchoiceUpdated` head selection). The capture script keeps the records
 * written by the running process; the verifier checks them against the block
 * bundle. A height counts as "executed by the final binary" only when such a
 * record exists for the canonical hash at that height.
 *
 * Limit: the records come from the node's own log. They bind each height to a
 * block hash, a gas total, and a time inside the process lifetime. They do not
 * replace re-executing the blocks with an independent client.
 */

const EXECUTED_EVENT = 'engine_payload_executed';
const FIELD_RE = /\b([a-z_]+)=(0x[0-9a-fA-F]+|\d+)/g;

/**
 * Parses node JSON log text into execution records, keeping records with
 * `timestamp >= sinceUnixSeconds`. Later records for the same hash win.
 * @returns {{blockNumber:number, blockHash:string, gasUsed:number, txCount:number, loggedAtUnix:number}[]}
 */
export function parseExecutionRecords(logText, sinceUnixSeconds) {
  const byHash = new Map();
  for (const line of logText.split(/\r?\n/)) {
    if (!line.includes(EXECUTED_EVENT)) continue;
    let entry;
    try {
      entry = JSON.parse(line);
    } catch {
      continue;
    }
    const message = typeof entry?.message === 'string' ? entry.message : '';
    if (!message.startsWith(EXECUTED_EVENT)) continue;
    const loggedAtUnix = Number(entry.timestamp);
    if (!Number.isFinite(loggedAtUnix) || loggedAtUnix < sinceUnixSeconds) continue;
    const fields = Object.fromEntries([...message.matchAll(FIELD_RE)].map((m) => [m[1], m[2]]));
    if (!/^0x[0-9a-fA-F]{64}$/.test(fields.block_hash || '')) continue;
    if (!/^\d+$/.test(fields.block_number || '') || !/^\d+$/.test(fields.gas_used || '')) continue;
    byHash.set(fields.block_hash.toLowerCase(), {
      blockNumber: Number(fields.block_number),
      blockHash: fields.block_hash.toLowerCase(),
      gasUsed: Number(fields.gas_used),
      txCount: Number(fields.txs ?? 0),
      loggedAtUnix,
    });
  }
  return [...byHash.values()].sort((a, b) => a.blockNumber - b.blockNumber);
}

/**
 * Returns the records for the longest run of consecutive canonical heights
 * ending at `headNumber`, oldest first. Empty when the head has no record.
 * @param {Map<number, {hash:string, gasUsed:number}>} rowsByNumber canonical bundle rows
 */
export function contiguousExecutedSuffix(records, rowsByNumber, headNumber, maxEntries = 8192) {
  const canonical = new Map();
  for (const record of records) {
    const row = rowsByNumber.get(record.blockNumber);
    if (row && row.hash.toLowerCase() === record.blockHash) canonical.set(record.blockNumber, record);
  }
  const suffix = [];
  for (let n = headNumber; canonical.has(n) && suffix.length < maxEntries; n--) suffix.push(canonical.get(n));
  return suffix.reverse();
}

/**
 * Checks `executionScope` of a schema >= 4 proof against the bundle rows.
 * Throws an `Error` naming the first violated rule; returns the verified count.
 */
export function verifyFinalBinaryExecution(proof, rowsByNumber) {
  const scope = proof?.provenance?.executionScope;
  const records = scope?.finalBinaryExecution;
  if (!Array.isArray(records)) throw new Error('missing executionScope.finalBinaryExecution');
  if (records.length !== scope.finalBinaryBlockCount) {
    throw new Error(`finalBinaryBlockCount ${scope.finalBinaryBlockCount} != ${records.length} execution records`);
  }
  if (records.length === 0) {
    if (scope.finalBinaryRange !== null) throw new Error('finalBinaryRange must be null without execution records');
    return 0;
  }
  const head = proof.bundle.toBlock;
  const first = records[0].blockNumber;
  if (scope.finalBinaryRange !== `${first}..${head}`) {
    throw new Error(`finalBinaryRange ${scope.finalBinaryRange} != ${first}..${head}`);
  }
  const startedAtUnix = Math.floor(Date.parse(proof.provenance.procStartTimeUtc) / 1000);
  const recordedAtUnix = Math.ceil(Date.parse(proof.recordedAt) / 1000);
  if (!Number.isFinite(startedAtUnix) || !Number.isFinite(recordedAtUnix)) {
    throw new Error('procStartTimeUtc and recordedAt must be valid timestamps');
  }
  records.forEach((record, i) => {
    const expected = first + i;
    if (record.blockNumber !== expected) throw new Error(`execution record gap: expected ${expected}, got ${record.blockNumber}`);
    const row = rowsByNumber.get(expected);
    if (!row) throw new Error(`execution record ${expected} outside the block bundle`);
    if (String(record.blockHash).toLowerCase() !== row.hash.toLowerCase()) {
      throw new Error(`execution record hash mismatch at ${expected}`);
    }
    if (record.gasUsed !== row.gasUsed) throw new Error(`execution record gasUsed mismatch at ${expected}`);
    if (record.loggedAtUnix < startedAtUnix || record.loggedAtUnix > recordedAtUnix) {
      throw new Error(`execution record ${expected} logged outside the process lifetime`);
    }
  });
  if (first + records.length - 1 !== head) throw new Error('execution records must end at the bundle head');
  return records.length;
}
