/**
 * Offline checks for ZEVM's Ethereum Mainnet live proof bundle
 * (`mainnet-live-proof.json` + `mainnet-live-blocks.jsonl.gz`).
 *
 * `verifyProofBundle` throws on any structural or cryptographic violation and
 * otherwise returns one entry per evidence claim, so a caller can tell a claim
 * the bundle proves from one it only states:
 *
 *   canonicalChain        headers recomputed with Keccak-256 vs rows chained by declared hashes
 *   finalBinaryExecution  per-block execution records of the running binary (schema >= 4)
 *   releaseBinding        the proof's source tree and binary equal the ones under release
 *   memoryBound           a sampled memory plateau (schema >= 5), never a single early sample
 *   externalAttestation   public-RPC cross-check; self-reported unless re-run online
 *
 * `releaseGate: true` additionally throws unless every claim a release
 * statement relies on is `verified`.
 */
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import zlib from 'node:zlib';
import { verifyFinalBinaryExecution } from './mainnet_proof_execution.mjs';
import { evaluatePlateau } from './soak_stats.mjs';

const HEX32_RE = /^0x[0-9a-f]{64}$/i;
const SHA256_RE = /^[0-9a-f]{64}$/;
const MIN_CHECKPOINTS = 10;

/** Plateau rule for memory samples of a public-network node (peer count drifts there). */
export const MAINNET_MEMORY_CRITERIA = Object.freeze({
  measure: 'rssAnonMiB',
  windowFraction: 0.5,
  minWindowSeconds: 4 * 3600,
  minWindowSamples: 48,
  steadyPeers: true,
  /** Window peer counts may sit this far below the configured maximum. */
  peerTolerancePct: 15,
  maxSlopePctPerHour: 1,
  slopeFloorMiBPerHour: 32,
  maxLateDriftPct: 1,
});

// --- Pure zero-dependency Ethereum Keccak-256 (original padding 0x01) ---
const KECCAK_RC = [
  0x0000000000000001n, 0x0000000000008082n, 0x800000000000808an, 0x8000000080008000n,
  0x000000000000808bn, 0x0000000080000001n, 0x8000000080008081n, 0x8000000000008009n,
  0x000000000000008an, 0x0000000000000088n, 0x0000000080008009n, 0x000000008000000an,
  0x000000008000808bn, 0x800000000000008bn, 0x8000000000008089n, 0x8000000000008003n,
  0x8000000000008002n, 0x8000000000000080n, 0x000000000000800an, 0x800000008000000an,
  0x8000000080008081n, 0x8000000000008080n, 0x0000000080000001n, 0x8000000080008008n,
];
const KECCAK_ROTC = [
  1, 3, 6, 10, 15, 21, 28, 36, 45, 55, 2, 14,
  27, 41, 56, 8, 25, 43, 62, 18, 39, 61, 20, 44,
];
const KECCAK_PILN = [
  10, 7, 11, 17, 18, 3, 5, 16, 8, 21, 24, 4,
  15, 23, 19, 13, 12, 2, 20, 14, 22, 9, 6, 1,
];
const MASK64 = 0xffffffffffffffffn;
const rotl64 = (x, s) => ((x << BigInt(s)) | (x >> BigInt(64 - s))) & MASK64;

function keccakF1600(st) {
  const bc = new Array(5);
  for (let r = 0; r < 24; r++) {
    for (let i = 0; i < 5; i++) bc[i] = st[i] ^ st[i + 5] ^ st[i + 10] ^ st[i + 15] ^ st[i + 20];
    for (let i = 0; i < 5; i++) {
      const t = bc[(i + 4) % 5] ^ rotl64(bc[(i + 1) % 5], 1);
      for (let j = 0; j < 25; j += 5) st[j + i] ^= t;
    }
    let t = st[1];
    for (let i = 0; i < 24; i++) {
      const j = KECCAK_PILN[i];
      bc[0] = st[j];
      st[j] = rotl64(t, KECCAK_ROTC[i]);
      t = bc[0];
    }
    for (let j = 0; j < 25; j += 5) {
      for (let i = 0; i < 5; i++) bc[i] = st[j + i];
      for (let i = 0; i < 5; i++) st[j + i] ^= (~bc[(i + 1) % 5] & MASK64) & bc[(i + 2) % 5];
    }
    st[0] ^= KECCAK_RC[r];
  }
}

export function keccak256Hex(buf) {
  const rate = 136;
  const st = new Array(25).fill(0n);
  const paddedLen = Math.ceil((buf.length + 1) / rate) * rate;
  const padded = Buffer.alloc(paddedLen);
  buf.copy(padded);
  padded[buf.length] ^= 0x01;
  padded[paddedLen - 1] ^= 0x80;
  for (let off = 0; off < paddedLen; off += rate) {
    for (let i = 0; i < rate / 8; i++) {
      st[i] ^= padded.readBigUInt64LE(off + i * 8);
    }
    keccakF1600(st);
  }
  const out = Buffer.alloc(32);
  for (let i = 0; i < 4; i++) out.writeBigUInt64LE(st[i], i * 8);
  return '0x' + out.toString('hex');
}

// Self-check Keccak-256 against the canonical empty-input digest.
assert.equal(
  keccak256Hex(Buffer.alloc(0)),
  '0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470',
  'internal keccak256 self-check failed',
);

// --- Minimal RLP list decoder for Ethereum block header verification ---
export function decodeRlpListFields(buf) {
  let pos = 0;
  function readItem() {
    assert.ok(pos < buf.length, 'truncated RLP');
    const b = buf[pos];
    if (b <= 0x7f) {
      pos += 1;
      return { isList: false, bytes: buf.subarray(pos - 1, pos) };
    }
    if (b <= 0xb7) {
      const len = b - 0x80;
      const start = pos + 1;
      pos = start + len;
      assert.ok(pos <= buf.length, 'truncated RLP short string');
      return { isList: false, bytes: buf.subarray(start, pos) };
    }
    if (b <= 0xbf) {
      const ll = b - 0xb7;
      let len = 0;
      for (let i = 0; i < ll; i++) len = len * 256 + buf[pos + 1 + i];
      const start = pos + 1 + ll;
      pos = start + len;
      assert.ok(pos <= buf.length, 'truncated RLP long string');
      return { isList: false, bytes: buf.subarray(start, pos) };
    }
    if (b <= 0xf7) {
      const len = b - 0xc0;
      const start = pos + 1;
      pos = start + len;
      assert.ok(pos <= buf.length, 'truncated RLP short list');
      return { isList: true, bytes: buf.subarray(start, pos) };
    }
    const ll = b - 0xf7;
    let len = 0;
    for (let i = 0; i < ll; i++) len = len * 256 + buf[pos + 1 + i];
    const start = pos + 1 + ll;
    pos = start + len;
    assert.ok(pos <= buf.length, 'truncated RLP long list');
    return { isList: true, bytes: buf.subarray(start, pos) };
  }
  const outer = readItem();
  assert.equal(outer.isList, true, 'header RLP must be an RLP list');
  assert.equal(pos, buf.length, 'trailing bytes after header RLP');
  const fields = [];
  let p = 0;
  const sub = outer.bytes;
  while (p < sub.length) {
    const b = sub[p];
    if (b <= 0x7f) {
      fields.push(sub.subarray(p, p + 1));
      p += 1;
    } else if (b <= 0xb7) {
      const len = b - 0x80;
      fields.push(sub.subarray(p + 1, p + 1 + len));
      p += 1 + len;
    } else if (b <= 0xbf) {
      const ll = b - 0xb7;
      let len = 0;
      for (let i = 0; i < ll; i++) len = len * 256 + sub[p + 1 + i];
      fields.push(sub.subarray(p + 1 + ll, p + 1 + ll + len));
      p += 1 + ll + len;
    } else {
      throw new Error('unexpected nested list in Ethereum block header');
    }
  }
  return fields;
}

function rlpBytesToBigInt(bytes) {
  let n = 0n;
  for (const byte of bytes) n = (n << 8n) | BigInt(byte);
  return n;
}


const lower = (s) => String(s).toLowerCase();

/** Parses and checks the block rows; returns them oldest first with a by-number index. */
function verifyRows(proof, gzipBuf) {
  assert.ok(proof.bundle && proof.bundle.file, 'missing bundle metadata');
  assert.equal(crypto.createHash('sha256').update(gzipBuf).digest('hex'), proof.bundle.gzipSha256, 'gzip SHA-256 mismatch');
  assert.equal(gzipBuf.length, proof.bundle.gzipBytes, 'gzip byte length mismatch');
  const jsonlBuf = zlib.gunzipSync(gzipBuf);
  assert.equal(
    crypto.createHash('sha256').update(jsonlBuf).digest('hex'),
    proof.bundle.jsonlSha256,
    'decompressed JSONL SHA-256 mismatch',
  );
  assert.equal(jsonlBuf.length, proof.bundle.jsonlBytes, 'decompressed JSONL byte length mismatch');

  const lines = jsonlBuf.toString('utf8').trim().split('\n');
  assert.equal(lines.length, proof.bundle.blockCount, 'blockCount mismatch');
  assert.equal(lines.length, proof.liveTip.consecutiveBlocksVerified, 'consecutiveBlocksVerified mismatch');

  const rows = [];
  const rowsByNumber = new Map();
  for (let i = 0; i < lines.length; i++) {
    const blk = JSON.parse(lines[i]);
    assert.equal(blk.number, proof.bundle.fromBlock + i, `non-consecutive block number at index ${i}`);
    for (const field of ['hash', 'parentHash', 'stateRoot', 'receiptsRoot', 'transactionsRoot']) {
      assert.match(String(blk[field]), HEX32_RE, `invalid ${field} at block ${blk.number}`);
    }
    const prev = rows[i - 1];
    if (prev) {
      assert.equal(lower(blk.parentHash), lower(prev.hash), `broken parentHash chain at block ${blk.number}`);
      // Post-Merge slots are 12 s apart, so equal timestamps are as wrong as decreasing ones.
      assert.ok(blk.timestamp > prev.timestamp, `non-increasing timestamp at block ${blk.number}`);
    }
    rows.push(blk);
    rowsByNumber.set(blk.number, blk);
  }
  const first = rows[0];
  const last = rows[rows.length - 1];
  assert.equal(last.number, proof.bundle.toBlock, 'toBlock mismatch');
  assert.equal(last.number, proof.liveTip.headBlockNumber, 'headBlockNumber mismatch');
  assert.equal(`${first.number}..${last.number}`, proof.liveTip.blockRange, 'blockRange mismatch');
  assert.equal(lower(last.hash), lower(proof.liveTip.headHash), 'headHash mismatch');
  assert.equal(lower(last.stateRoot), lower(proof.liveTip.stateRoot), 'head stateRoot mismatch');
  assert.equal(lower(last.receiptsRoot), lower(proof.liveTip.receiptsRoot), 'head receiptsRoot mismatch');
  return { rows, rowsByNumber, first, last };
}

/** Recomputes the header hash and the fields the bundle states from `rawHeaderRlp`. */
function verifyHeaderAgainstRow(rawHeaderRlp, row) {
  const n = row.number;
  assert.ok(typeof rawHeaderRlp === 'string' && /^0x([0-9a-f]{2})+$/i.test(rawHeaderRlp), `missing rawHeaderRlp at ${n}`);
  const rawBuf = Buffer.from(rawHeaderRlp.slice(2), 'hex');
  assert.equal(keccak256Hex(rawBuf), lower(row.hash), `keccak256(rawHeaderRlp) mismatch at ${n}`);
  const fields = decodeRlpListFields(rawBuf);
  assert.ok(fields.length >= 15, `expected >= 15 RLP header fields at ${n}, got ${fields.length}`);
  assert.equal('0x' + fields[0].toString('hex'), lower(row.parentHash), `RLP parentHash mismatch at ${n}`);
  assert.equal('0x' + fields[3].toString('hex'), lower(row.stateRoot), `RLP stateRoot mismatch at ${n}`);
  assert.equal('0x' + fields[4].toString('hex'), lower(row.transactionsRoot), `RLP transactionsRoot mismatch at ${n}`);
  assert.equal('0x' + fields[5].toString('hex'), lower(row.receiptsRoot), `RLP receiptsRoot mismatch at ${n}`);
  assert.equal(Number(rlpBytesToBigInt(fields[8])), n, `RLP number mismatch at ${n}`);
  if (Number.isFinite(row.gasUsed)) assert.equal(Number(rlpBytesToBigInt(fields[10])), row.gasUsed, `RLP gasUsed mismatch at ${n}`);
  assert.equal(Number(rlpBytesToBigInt(fields[11])), row.timestamp, `RLP timestamp mismatch at ${n}`);
}

/**
 * Checks the stored checkpoints. They must be distinct, ascending, start and
 * end the range, and leave no gap wider than an even spread of the minimum
 * count would: ten copies of one block do not "span the range".
 */
function verifyCheckpoints(proof, chain) {
  const { rows, rowsByNumber, first, last } = chain;
  assert.ok(proof.externalAttestation?.verified === true, 'missing external RPC attestation');
  const cps = proof.externalAttestation.checkpoints || [];
  assert.ok(cps.length >= MIN_CHECKPOINTS, `expected >= ${MIN_CHECKPOINTS} raw-RLP + external checkpoints, got ${cps.length}`);
  assert.equal(cps[0].blockNumber, first.number, 'first checkpoint must equal bundle.fromBlock');
  assert.equal(cps[cps.length - 1].blockNumber, last.number, 'last checkpoint must equal bundle.toBlock');
  const maxGap = Math.ceil((rows.length - 1) / (MIN_CHECKPOINTS - 1));
  cps.forEach((cp, i) => {
    const row = rowsByNumber.get(cp.blockNumber);
    assert.ok(row, `checkpoint block ${cp.blockNumber} missing from JSONL bundle`);
    if (i > 0) {
      const gap = cp.blockNumber - cps[i - 1].blockNumber;
      assert.ok(gap > 0, `checkpoints must be distinct and ascending at ${cp.blockNumber}`);
      assert.ok(gap <= maxGap, `checkpoint gap ${gap} before ${cp.blockNumber} exceeds ${maxGap}`);
    }
    for (const field of ['hash', 'stateRoot', 'receiptsRoot']) {
      assert.equal(lower(cp[field]), lower(row[field]), `checkpoint ${field} vs JSONL mismatch at ${cp.blockNumber}`);
    }
    verifyHeaderAgainstRow(cp.rawHeaderRlp, row);
  });
  return cps;
}

function verifyStaticEvidence(proof, chain) {
  // Each sampled block must be in range and agree with its bundle row.
  for (const sample of proof.liveTip.sampleLiveBlocks || []) {
    const row = chain.rowsByNumber.get(sample.blockNumber);
    assert.ok(
      row,
      `sampleLiveBlocks block ${sample.blockNumber} outside bundle range ${proof.bundle.fromBlock}..${proof.bundle.toBlock}`,
    );
    if (Number.isFinite(row.gasUsed)) {
      assert.equal(sample.gasUsed, row.gasUsed, `sampleLiveBlocks gasUsed mismatch at ${sample.blockNumber}`);
    }
    if (Number.isFinite(row.txCount)) {
      assert.equal(sample.txCount, row.txCount, `sampleLiveBlocks txCount mismatch at ${sample.blockNumber}`);
    }
  }

  const syncData = proof.lighthouseRaw?.syncing?.data;
  assert.ok(syncData, 'missing raw Lighthouse /eth/v1/node/syncing payload');
  assert.equal(syncData.is_syncing, false, 'Lighthouse is_syncing must be false');
  assert.equal(syncData.is_optimistic, false, 'Lighthouse is_optimistic must be false');
  assert.equal(syncData.el_offline, false, 'Lighthouse el_offline must be false');
  assert.equal(String(syncData.sync_distance), '0', 'Lighthouse sync_distance must be "0"');

  const prov = proof.provenance;
  assert.ok(prov?.zevmRevision && prov.zevmRevision.length >= 8, 'missing provenance.zevmRevision');
  assert.match(prov?.srcTreeSha256 || '', SHA256_RE, 'missing/invalid provenance.srcTreeSha256');
  assert.match(prov?.binarySha256 || '', SHA256_RE, 'missing/invalid provenance.binarySha256');
  assert.match(prov?.procExeSha256 || '', SHA256_RE, 'missing/invalid provenance.procExeSha256');
  assert.equal(prov.procExeSha256, prov.binarySha256, 'running /proc/<pid>/exe SHA-256 must match binarySha256');
  assert.ok(prov?.procStartTimeUtc, 'missing provenance.procStartTimeUtc');
  assert.ok(Date.parse(prov.procStartTimeUtc) <= Date.parse(proof.recordedAt), 'procStartTimeUtc must precede recordedAt');
}

function claimFinalBinary(proof, chain) {
  const scope = proof.provenance?.executionScope;
  if ((proof.schemaVersion ?? 0) < 4) {
    return {
      id: 'finalBinaryExecution',
      status: 'not_verified',
      detail:
        `finalBinaryRange ${scope?.finalBinaryRange} (${scope?.finalBinaryBlockCount} blocks): ` +
        `schema v${proof.schemaVersion} has no per-block execution records`,
    };
  }
  const executed = verifyFinalBinaryExecution(proof, chain.rowsByNumber);
  // The headline copies must not disagree with the records that were checked.
  assert.equal(proof.liveTip.finalBinaryBlocksExecuted, executed, 'liveTip.finalBinaryBlocksExecuted != verified record count');
  assert.equal(proof.liveTip.finalBinaryBlockRange, scope.finalBinaryRange, 'liveTip.finalBinaryBlockRange != executionScope');
  if (executed === 0) return { id: 'finalBinaryExecution', status: 'not_verified', detail: 'the running binary logged no execution record' };
  return { id: 'finalBinaryExecution', status: 'verified', detail: `${executed} blocks with per-block execution records` };
}

function claimReleaseBinding(proof, expected) {
  const checks = [
    ['srcTreeSha256', expected.srcTreeSha256, proof.provenance.srcTreeSha256],
    ['binarySha256', expected.binarySha256, proof.provenance.binarySha256],
  ].filter(([, want]) => want);
  if (checks.length === 0) {
    return { id: 'releaseBinding', status: 'not_checked', detail: 'no expected source tree or binary hash given' };
  }
  const stale = checks.filter(([, want, got]) => lower(want) !== lower(got));
  if (stale.length > 0) {
    return {
      id: 'releaseBinding',
      status: 'stale',
      detail: stale.map(([name, want, got]) => `${name} proof=${got.slice(0, 12)} expected=${String(want).slice(0, 12)}`).join('; '),
    };
  }
  return { id: 'releaseBinding', status: 'verified', detail: checks.map(([name]) => name).join(' and ') + ' match' };
}

/**
 * Schema >= 5 carries `memory.samples` (`{unixSeconds, peers, rssAnonMiB}`) of
 * the running process. Older proofs carry one figure taken at capture time.
 */
function claimMemoryBound(proof) {
  const startMs = Date.parse(proof.provenance.procStartTimeUtc);
  const endMs = Date.parse(proof.recordedAt);
  const memory = proof.memory;
  if (!memory || !Array.isArray(memory.samples)) {
    const uptime = Math.round((endMs - startMs) / 1000);
    return {
      id: 'memoryBound',
      status: 'not_verified',
      detail:
        `residentMemoryGiB ${proof.liveTip?.residentMemoryGiB} is one sample ${uptime} s after process start; ` +
        'a bound needs memory.samples (schema >= 5)',
    };
  }
  assert.ok(Number.isInteger(memory.maxPeers) && memory.maxPeers > 0, 'memory.maxPeers must be a positive integer');
  assert.equal(memory.procExeSha256, proof.provenance.procExeSha256, 'memory samples come from a different binary');
  const samples = memory.samples.map((s, i) => {
    const ms = s.unixSeconds * 1000;
    assert.ok(Number.isFinite(ms) && ms >= startMs - 1000 && ms <= endMs + 1000, `memory sample ${i} lies outside the process lifetime`);
    if (i > 0) assert.ok(s.unixSeconds > memory.samples[i - 1].unixSeconds, `memory sample ${i} is not later than the one before`);
    assert.ok(Number.isFinite(s.rssAnonMiB) && s.rssAnonMiB > 0, `memory sample ${i} has no rssAnonMiB`);
    assert.ok(Number.isInteger(s.peers) && s.peers >= 0, `memory sample ${i} has no peer count`);
    return { t: s.unixSeconds - startMs / 1000, peers: s.peers, rssAnonMiB: s.rssAnonMiB };
  });
  const verdict = evaluatePlateau(samples, memory.maxPeers, MAINNET_MEMORY_CRITERIA);
  return {
    id: 'memoryBound',
    status: verdict.plateau ? 'verified' : 'not_verified',
    detail: verdict.plateau ? verdict.summary : `${verdict.failures.join('; ')} (${verdict.summary})`,
  };
}

/**
 * @param {object} proof parsed `mainnet-live-proof.json`
 * @param {Buffer} gzipBuf bytes of the block bundle the proof names
 * @param {{expected?: {srcTreeSha256?: string, binarySha256?: string}, releaseGate?: boolean}} [options]
 * @returns {{claims: {id:string,status:string,detail:string}[], blockCount:number, fromBlock:number, toBlock:number,
 *   headHash:string, checkpoints:object[]}}
 */
export function verifyProofBundle(proof, gzipBuf, options = {}) {
  const chain = verifyRows(proof, gzipBuf);
  verifyStaticEvidence(proof, chain);
  const checkpoints = verifyCheckpoints(proof, chain);

  // Rows that carry their own raw header are bound to their hash; the rest are
  // only chained by the hashes the bundle declares.
  let hashed = new Set(checkpoints.map((cp) => cp.blockNumber));
  for (const row of chain.rows) {
    if (row.rawHeaderRlp === undefined) continue;
    verifyHeaderAgainstRow(row.rawHeaderRlp, row);
    hashed.add(row.number);
  }
  const claims = [
    hashed.size === chain.rows.length
      ? { id: 'canonicalChain', status: 'verified', detail: `all ${chain.rows.length} headers recomputed with Keccak-256` }
      : {
          id: 'canonicalChain',
          status: 'partial',
          detail:
            `${hashed.size} of ${chain.rows.length} headers recomputed with Keccak-256; ` +
            'the other rows are chained by declared hashes only',
        },
    claimFinalBinary(proof, chain),
    claimReleaseBinding(proof, options.expected || {}),
    claimMemoryBound(proof),
    { id: 'externalAttestation', status: 'self_reported', detail: `${checkpoints.length} checkpoints, recorded by the capture script` },
  ];

  if (options.releaseGate) {
    const required = ['finalBinaryExecution', 'releaseBinding', 'memoryBound'];
    const open = claims.filter((c) => required.includes(c.id) && c.status !== 'verified');
    if (open.length > 0) {
      throw new Error(`release gate: ${open.map((c) => `${c.id} ${c.status} (${c.detail})`).join(' | ')}`);
    }
  }
  return {
    claims,
    blockCount: chain.rows.length,
    fromBlock: chain.first.number,
    toBlock: chain.last.number,
    headHash: chain.last.hash,
    checkpoints,
  };
}
