import assert from 'node:assert/strict';
import test from 'node:test';
import {
  contiguousExecutedSuffix,
  parseExecutionRecords,
  verifyFinalBinaryExecution,
} from './mainnet_proof_execution.mjs';

const hash = (n) => '0x' + n.toString(16).padStart(64, '0');
const executed = (n, ts, gas = n * 10, h = hash(n)) =>
  JSON.stringify({
    timestamp: ts,
    level: 'info',
    scope: 'rpc',
    message: `engine_payload_executed block_number=${n} block_hash=${h} gas_used=${gas} txs=3`,
    event: 'engine_payload_executed',
  });
const fcu = (n, ts) =>
  JSON.stringify({
    timestamp: ts,
    level: 'info',
    scope: 'rpc',
    message: `engine_forkchoice_updated method=engine_forkchoiceUpdatedV4 head_block_number=${n} head_hash=${hash(n)}`,
  });
const rows = (from, to) => {
  const map = new Map();
  for (let n = from; n <= to; n++) map.set(n, { number: n, hash: hash(n), gasUsed: n * 10 });
  return map;
};
const proofFor = (records, range, head = 105) => ({
  recordedAt: new Date(2000 * 1000).toISOString(),
  bundle: { toBlock: head },
  provenance: {
    procStartTimeUtc: new Date(1000 * 1000).toISOString(),
    executionScope: { finalBinaryRange: range, finalBinaryBlockCount: records.length, finalBinaryExecution: records },
  },
});

test('forkchoice head selection is not execution evidence', () => {
  const log = [fcu(100, 1100), fcu(101, 1101), executed(102, 1102)].join('\n');
  const records = parseExecutionRecords(log, 1000);
  assert.deepEqual(records.map((r) => r.blockNumber), [102]);
});

test('records logged before the process started are dropped', () => {
  const log = [executed(100, 900), executed(101, 1000), 'not json engine_payload_executed'].join('\n');
  assert.deepEqual(parseExecutionRecords(log, 1000).map((r) => r.blockNumber), [101]);
});

test('suffix stops at the first height without a canonical execution record', () => {
  const log = [executed(101, 1100), executed(103, 1101), executed(104, 1102), executed(105, 1103)].join('\n');
  const suffix = contiguousExecutedSuffix(parseExecutionRecords(log, 1000), rows(100, 105), 105);
  assert.deepEqual(suffix.map((r) => r.blockNumber), [103, 104, 105]);
});

test('a record for a non-canonical sibling does not count', () => {
  const log = [executed(104, 1100, 1040, hash(9999)), executed(105, 1101)].join('\n');
  const suffix = contiguousExecutedSuffix(parseExecutionRecords(log, 1000), rows(100, 105), 105);
  assert.deepEqual(suffix.map((r) => r.blockNumber), [105]);
});

test('no record at head yields an empty claim', () => {
  const suffix = contiguousExecutedSuffix(parseExecutionRecords(executed(104, 1100), 1000), rows(100, 105), 105);
  assert.equal(suffix.length, 0);
  assert.equal(verifyFinalBinaryExecution(proofFor([], null), rows(100, 105)), 0);
});

test('verifier accepts a consistent claim and rejects each inconsistency', () => {
  const log = [executed(103, 1101), executed(104, 1102), executed(105, 1103)].join('\n');
  const good = contiguousExecutedSuffix(parseExecutionRecords(log, 1000), rows(100, 105), 105);
  assert.equal(verifyFinalBinaryExecution(proofFor(good, '103..105'), rows(100, 105)), 3);

  assert.throws(() => verifyFinalBinaryExecution(proofFor(good, '100..105'), rows(100, 105)), /finalBinaryRange/);
  const inflated = proofFor(good, '103..105');
  inflated.provenance.executionScope.finalBinaryBlockCount = 18;
  assert.throws(() => verifyFinalBinaryExecution(inflated, rows(100, 105)), /finalBinaryBlockCount/);
  const gap = [good[0], good[2]];
  assert.throws(() => verifyFinalBinaryExecution(proofFor(gap, '103..105'), rows(100, 105)), /gap/);
  const wrongHash = good.map((r, i) => (i === 1 ? { ...r, blockHash: hash(7) } : r));
  assert.throws(() => verifyFinalBinaryExecution(proofFor(wrongHash, '103..105'), rows(100, 105)), /hash mismatch/);
  const wrongGas = good.map((r, i) => (i === 1 ? { ...r, gasUsed: 1 } : r));
  assert.throws(() => verifyFinalBinaryExecution(proofFor(wrongGas, '103..105'), rows(100, 105)), /gasUsed mismatch/);
  const early = good.map((r, i) => (i === 0 ? { ...r, loggedAtUnix: 999 } : r));
  assert.throws(() => verifyFinalBinaryExecution(proofFor(early, '103..105'), rows(100, 105)), /process lifetime/);
  const scopeless = proofFor(good, '103..105');
  delete scopeless.provenance.executionScope.finalBinaryExecution;
  assert.throws(() => verifyFinalBinaryExecution(scopeless, rows(100, 105)), /missing/);
});
