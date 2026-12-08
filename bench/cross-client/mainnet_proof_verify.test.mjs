import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import test from 'node:test';
import zlib from 'node:zlib';
import { rlpEncode } from './eth_tx.mjs';
import { keccak256Hex, verifyProofBundle } from './mainnet_proof_verify.mjs';

const START_UNIX = 1_800_000_000;
const sha256 = (buf) => crypto.createHash('sha256').update(buf).digest('hex');
const word = (n) => '0x' + n.toString(16).padStart(64, '0');

/** A 16-field post-Merge style header whose hash the verifier can recompute. */
function header(number, parentHash, timestamp) {
  return rlpEncode([
    parentHash, word(1), '0x' + '00'.repeat(20), word(number * 3 + 1), word(number * 3 + 2), word(number * 3 + 3),
    '0x' + '00'.repeat(256), 0, number, 30_000_000, number * 10, timestamp, '0x', word(0), '0x0000000000000000', 7,
  ]);
}

/**
 * Builds a self-consistent proof and bundle of `count` blocks. `edit` may
 * change the rows, checkpoints or proof before digests are sealed.
 */
function fixture({ count = 28, schemaVersion = 4, executedBlocks = 5, withRowHeaders = false, memory, edit } = {}) {
  const from = 1000;
  const rows = [];
  const raw = new Map();
  let parent = word(999);
  for (let i = 0; i < count; i++) {
    const number = from + i;
    const rlp = header(number, parent, START_UNIX + i * 12);
    const hash = keccak256Hex(rlp);
    raw.set(number, '0x' + rlp.toString('hex'));
    rows.push({
      number, hash, parentHash: parent, stateRoot: word(number * 3 + 1), transactionsRoot: word(number * 3 + 2),
      receiptsRoot: word(number * 3 + 3), gasUsed: number * 10, txCount: 2, timestamp: START_UNIX + i * 12,
      ...(withRowHeaders ? { rawHeaderRlp: raw.get(number) } : {}),
    });
    parent = hash;
  }
  const head = rows[count - 1];
  const checkpointRows = new Set();
  for (let i = 0; i < 10; i++) checkpointRows.add(rows[Math.floor((i * (count - 1)) / 9)]);
  const checkpoints = [...checkpointRows].map((r) => ({
    blockNumber: r.number, hash: r.hash, stateRoot: r.stateRoot, receiptsRoot: r.receiptsRoot, rawHeaderRlp: raw.get(r.number),
  }));
  const procStart = START_UNIX + 1000;
  const recordedAt = procStart + 11 * 3600;
  const records = rows.slice(count - executedBlocks).map((r) => ({
    blockNumber: r.number, blockHash: r.hash, gasUsed: r.gasUsed, txCount: 2, loggedAtUnix: procStart + 10,
  }));
  const range = executedBlocks > 0 ? `${records[0].blockNumber}..${head.number}` : null;
  const proof = {
    schemaVersion,
    recordedAt: new Date(recordedAt * 1000).toISOString(),
    provenance: {
      zevmRevision: 'abcdef012345', srcTreeSha256: 'a'.repeat(64), binarySha256: 'b'.repeat(64), procExeSha256: 'b'.repeat(64),
      procStartTimeUtc: new Date(procStart * 1000).toISOString(),
      executionScope: { finalBinaryRange: range, finalBinaryBlockCount: executedBlocks, finalBinaryExecution: records },
    },
    lighthouseRaw: { syncing: { data: { is_syncing: false, is_optimistic: false, el_offline: false, sync_distance: '0' } } },
    bundle: { file: 'blocks.jsonl.gz', fromBlock: from, toBlock: head.number, blockCount: count },
    externalAttestation: { verified: true, checkpoints },
    liveTip: {
      consecutiveBlocksVerified: count, blockRange: `${from}..${head.number}`, headBlockNumber: head.number, headHash: head.hash,
      stateRoot: head.stateRoot, receiptsRoot: head.receiptsRoot, residentMemoryGiB: 7.18,
      finalBinaryBlockRange: range, finalBinaryBlocksExecuted: executedBlocks,
      sampleLiveBlocks: [{ blockNumber: head.number, gasUsed: head.gasUsed, txCount: 2 }],
    },
  };
  if (memory) proof.memory = memory({ procStart, recordedAt });
  if (edit) edit({ proof, rows, checkpoints, raw });
  const jsonl = Buffer.from(rows.map((r) => JSON.stringify(r)).join('\n') + '\n');
  const gzip = zlib.gzipSync(jsonl);
  Object.assign(proof.bundle, { gzipSha256: sha256(gzip), gzipBytes: gzip.length, jsonlSha256: sha256(jsonl), jsonlBytes: jsonl.length });
  return { proof, gzip };
}

/** Ten hours of samples, one every 5 minutes, `rssAnonMiB = f(seconds since start)`. */
const memorySamples = (f, peers = () => 80) => ({ procStart }) => ({
  maxPeers: 80,
  procExeSha256: 'b'.repeat(64),
  samples: Array.from({ length: 5 * 12 * 2 + 1 }, (_, i) => ({
    unixSeconds: procStart + 600 + i * 300, peers: peers(i), rssAnonMiB: f(600 + i * 300),
  })),
});

const claim = (result, id) => result.claims.find((c) => c.id === id);
const verify = (f, options) => verifyProofBundle(f.proof, f.gzip, options);

test('a consistent bundle passes and reports what it does not prove', () => {
  const result = verify(fixture());
  assert.equal(result.blockCount, 28);
  assert.equal(claim(result, 'canonicalChain').status, 'partial');
  assert.match(claim(result, 'canonicalChain').detail, /^10 of 28 headers/);
  assert.equal(claim(result, 'finalBinaryExecution').status, 'verified');
  assert.equal(claim(result, 'releaseBinding').status, 'not_checked');
  assert.equal(claim(result, 'memoryBound').status, 'not_verified');
  assert.match(claim(result, 'memoryBound').detail, /one sample 39600 s after process start/);
});

test('a raw header on every row verifies the whole chain', () => {
  assert.equal(claim(verify(fixture({ withRowHeaders: true })), 'canonicalChain').status, 'verified');
});

test('a changed state root on a row with its header is rejected', () => {
  const f = fixture({ withRowHeaders: true, edit: ({ rows }) => { rows[5].stateRoot = word(424242); } });
  assert.throws(() => verify(f), /RLP stateRoot mismatch at 1005/);
});

test('checkpoints must be distinct, ascending and spread over the range', () => {
  const repeated = fixture({
    edit: ({ checkpoints }) => { for (let i = 1; i < checkpoints.length - 1; i++) checkpoints[i] = { ...checkpoints[0] }; },
  });
  assert.throws(() => verify(repeated), /checkpoints must be distinct and ascending/);
  const clustered = fixture({
    count: 100,
    edit: ({ proof, rows, raw }) => {
      const picks = [...rows.slice(0, 9), rows[99]];
      proof.externalAttestation.checkpoints = picks.map((r) => ({
        blockNumber: r.number, hash: r.hash, stateRoot: r.stateRoot, receiptsRoot: r.receiptsRoot, rawHeaderRlp: raw.get(r.number),
      }));
    },
  });
  assert.throws(() => verify(clustered), /checkpoint gap 91 before 1099 exceeds 11/);
});

test('a checkpoint header that does not hash to the row is rejected', () => {
  const f = fixture({ edit: ({ checkpoints, raw }) => { checkpoints[3].rawHeaderRlp = raw.get(checkpoints[4].blockNumber); } });
  assert.throws(() => verify(f), /keccak256\(rawHeaderRlp\) mismatch/);
});

test('sampled live blocks must agree with the bundle rows', () => {
  const f = fixture({ edit: ({ proof }) => { proof.liveTip.sampleLiveBlocks[0].gasUsed += 1; } });
  assert.throws(() => verify(f), /sampleLiveBlocks gasUsed mismatch/);
});

test('equal timestamps on consecutive blocks are rejected', () => {
  const f = fixture({ edit: ({ rows }) => { rows[7].timestamp = rows[6].timestamp; } });
  assert.throws(() => verify(f), /non-increasing timestamp at block 1007/);
});

test('headline execution counts must equal the verified records', () => {
  const f = fixture({ edit: ({ proof }) => { proof.liveTip.finalBinaryBlocksExecuted = 18; } });
  assert.throws(() => verify(f), /finalBinaryBlocksExecuted != verified record count/);
});

test('schema 3 leaves final-binary execution unverified', () => {
  const result = verify(fixture({ schemaVersion: 3 }));
  assert.equal(claim(result, 'finalBinaryExecution').status, 'not_verified');
});

test('release binding compares the proof with the tree and binary under release', () => {
  const f = fixture();
  const same = verify(f, { expected: { srcTreeSha256: 'a'.repeat(64), binarySha256: 'B'.repeat(64) } });
  assert.equal(claim(same, 'releaseBinding').status, 'verified');
  const stale = verify(f, { expected: { srcTreeSha256: 'c'.repeat(64) } });
  assert.equal(claim(stale, 'releaseBinding').status, 'stale');
  assert.match(claim(stale, 'releaseBinding').detail, /srcTreeSha256 proof=aaaaaaaaaaaa expected=cccccccccccc/);
});

test('memory bound: a plateau at steady peers verifies, growth and peer drift do not', () => {
  const flat = verify(fixture({ memory: memorySamples((t) => 9000 + 2000 * (1 - Math.exp(-t / 1800))) }));
  assert.equal(claim(flat, 'memoryBound').status, 'verified', claim(flat, 'memoryBound').detail);

  const growing = verify(fixture({ memory: memorySamples((t) => 9000 + (600 * t) / 3600) }));
  assert.equal(claim(growing, 'memoryBound').status, 'not_verified');
  assert.match(claim(growing, 'memoryBound').detail, /slope 600\.0 MiB\/h/);

  const ramping = verify(fixture({ memory: memorySamples(() => 9000, (i) => (i > 90 ? 50 : 80)) }));
  assert.equal(claim(ramping, 'memoryBound').status, 'not_verified');
  assert.match(claim(ramping, 'memoryBound').detail, /peer count not steady at 68\.\.80/);
});

test('memory samples must come from the proven process', () => {
  const otherBinary = fixture({ memory: (ctx) => ({ ...memorySamples(() => 9000)(ctx), procExeSha256: 'd'.repeat(64) }) });
  assert.throws(() => verify(otherBinary), /memory samples come from a different binary/);
  const early = fixture({
    memory: (ctx) => {
      const m = memorySamples(() => 9000)(ctx);
      m.samples[0].unixSeconds = ctx.procStart - 3600;
      return m;
    },
  });
  assert.throws(() => verify(early), /memory sample 0 lies outside the process lifetime/);
});

test('the release gate needs execution records, a matching release and a memory plateau', () => {
  const complete = fixture({ memory: memorySamples(() => 9000) });
  const expected = { srcTreeSha256: 'a'.repeat(64), binarySha256: 'b'.repeat(64) };
  assert.doesNotThrow(() => verify(complete, { expected, releaseGate: true }));
  assert.throws(() => verify(complete, { releaseGate: true }), /release gate: releaseBinding not_checked/);
  assert.throws(() => verify(complete, { expected: { binarySha256: 'e'.repeat(64) }, releaseGate: true }), /releaseBinding stale/);
  assert.throws(() => verify(fixture(), { expected, releaseGate: true }), /release gate: memoryBound not_verified/);
  assert.throws(
    () => verify(fixture({ schemaVersion: 3, memory: memorySamples(() => 9000) }), { expected, releaseGate: true }),
    /release gate: finalBinaryExecution not_verified/,
  );
  assert.throws(
    () => verify(fixture({ executedBlocks: 0, memory: memorySamples(() => 9000) }), { expected, releaseGate: true }),
    /release gate: finalBinaryExecution not_verified \(the running binary logged no execution record\)/,
  );
});
