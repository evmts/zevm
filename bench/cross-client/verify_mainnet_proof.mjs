#!/usr/bin/env node
/**
 * Deterministic offline (and optional --online) cryptographic verifier for
 * ZEVM's committed Ethereum Mainnet live proof bundle (`mainnet-live-proof.json`
 * + `mainnet-live-blocks.jsonl.gz`).
 *
 * Offline cryptographic & structural checks:
 *   1. Exact SHA-256 digest & byte size of `mainnet-live-blocks.jsonl.gz` and
 *      its decompressed JSONL payload.
 *   2. Exact block count, contiguous block numbering (`fromBlock..toBlock`),
 *      parent-hash chain continuity across every block, monotonic timestamps,
 *      and 32-byte hex formatting of `hash`, `stateRoot`, `receiptsRoot`, and
 *      `transactionsRoot`.
 *   3. Exact match of head block number, hash, stateRoot, and receiptsRoot
 *      between the bundle and `mainnet-live-proof.json`.
 *   4. Independent cryptographic Keccak-256 header hash recomputation AND RLP
 *      header-field decoding (`parentHash`, `stateRoot`, `transactionsRoot`,
 *      `receiptsRoot`, `number`, `timestamp`) for EVERY stored checkpoint raw
 *      header (`>= 10` checkpoints spanning the entire range), matched directly
 *      against `mainnet-live-blocks.jsonl.gz`.
 *   5. Raw Lighthouse `/eth/v1/node/syncing` proof fields (`is_syncing=false`,
 *      `is_optimistic=false`, `el_offline=false`, `sync_distance="0"`).
 *   6. Running-process provenance (`zevmRevision`, `srcTreeSha256`,
 *      `procExeSha256 === binarySha256`, `procStartTimeUtc <= recordedAt`),
 *      plus strict clamping of `sampleLiveBlocks` to `<= bundle.toBlock`.
 *   7. Schema >= 4: one `engine_payload_executed` record per height in
 *      `finalBinaryRange`, matching the bundle's hash and gasUsed and logged
 *      inside the process lifetime. Schema 3 carries no such records, so its
 *      `finalBinaryRange` is reported as an unverified capture-time claim.
 *   8. Optional `--online` flag to re-verify EVERY checkpoint against an
 *      independent public Ethereum Mainnet RPC.
 */
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import zlib from 'node:zlib';
import { verifyFinalBinaryExecution } from './mainnet_proof_execution.mjs';

const args = process.argv.slice(2);
const online = args.includes('--online');
const proofArg = args.find((a) => !a.startsWith('--')) || 'bench/cross-client/results/mainnet-live-proof.json';
const proofPath = path.resolve(proofArg);
const proofDir = path.dirname(proofPath);

const HEX32_RE = /^0x[0-9a-f]{64}$/i;
const SHA256_RE = /^[0-9a-f]{64}$/;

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

function keccak256Hex(buf) {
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
function decodeRlpListFields(buf) {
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

async function verifyOnline(checkpoints, rpcUrl = 'https://ethereum-rpc.publicnode.com') {
  for (const cp of checkpoints) {
    const res = await fetch(rpcUrl, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({
        jsonrpc: '2.0',
        id: 1,
        method: 'eth_getBlockByNumber',
        params: ['0x' + cp.blockNumber.toString(16), false],
      }),
    });
    assert.equal(res.status, 200, `online RPC HTTP ${res.status}`);
    const body = await res.json();
    assert.ok(body.result, `online RPC missing block ${cp.blockNumber}`);
    assert.equal(body.result.hash.toLowerCase(), cp.hash.toLowerCase(), `online hash mismatch at ${cp.blockNumber}`);
    assert.equal(body.result.stateRoot.toLowerCase(), cp.stateRoot.toLowerCase(), `online stateRoot mismatch at ${cp.blockNumber}`);
    assert.equal(body.result.receiptsRoot.toLowerCase(), cp.receiptsRoot.toLowerCase(), `online receiptsRoot mismatch at ${cp.blockNumber}`);
  }
}

async function main() {
  const proof = JSON.parse(fs.readFileSync(proofPath, 'utf8'));
  assert.ok(proof.bundle && proof.bundle.file, 'missing bundle metadata');
  const bundlePath = path.join(proofDir, proof.bundle.file);
  assert.ok(fs.existsSync(bundlePath), `missing bundle file: ${bundlePath}`);

  const gzipBuf = fs.readFileSync(bundlePath);
  const actualGzipSha = crypto.createHash('sha256').update(gzipBuf).digest('hex');
  assert.equal(actualGzipSha, proof.bundle.gzipSha256, 'gzip SHA-256 mismatch');
  assert.equal(gzipBuf.length, proof.bundle.gzipBytes, 'gzip byte length mismatch');

  const jsonlBuf = zlib.gunzipSync(gzipBuf);
  const actualJsonlSha = crypto.createHash('sha256').update(jsonlBuf).digest('hex');
  assert.equal(actualJsonlSha, proof.bundle.jsonlSha256, 'decompressed JSONL SHA-256 mismatch');
  assert.equal(jsonlBuf.length, proof.bundle.jsonlBytes, 'decompressed JSONL byte length mismatch');

  const lines = jsonlBuf.toString('utf8').trim().split('\n');
  assert.equal(lines.length, proof.bundle.blockCount, 'blockCount mismatch');
  assert.equal(lines.length, proof.liveTip.consecutiveBlocksVerified, 'consecutiveBlocksVerified mismatch');
  assert.ok(lines.length >= 812, `expected >= 812 consecutive blocks, got ${lines.length}`);

  const rowsByNumber = new Map();
  let prev = null;
  let first = null;
  let last = null;

  for (let i = 0; i < lines.length; i++) {
    const blk = JSON.parse(lines[i]);
    const expectedNum = proof.bundle.fromBlock + i;
    assert.equal(blk.number, expectedNum, `non-consecutive block number at index ${i}`);
    assert.match(blk.hash, HEX32_RE, `invalid hash at block ${blk.number}`);
    assert.match(blk.parentHash, HEX32_RE, `invalid parentHash at block ${blk.number}`);
    assert.match(blk.stateRoot, HEX32_RE, `invalid stateRoot at block ${blk.number}`);
    assert.match(blk.receiptsRoot, HEX32_RE, `invalid receiptsRoot at block ${blk.number}`);
    assert.match(blk.transactionsRoot, HEX32_RE, `invalid transactionsRoot at block ${blk.number}`);
    if (prev) {
      assert.equal(
        blk.parentHash.toLowerCase(),
        prev.hash.toLowerCase(),
        `broken parentHash chain at block ${blk.number}`,
      );
      assert.ok(blk.timestamp >= prev.timestamp, `non-monotonic timestamp at block ${blk.number}`);
    }
    rowsByNumber.set(blk.number, blk);
    if (i === 0) first = blk;
    if (i === lines.length - 1) last = blk;
    prev = blk;
  }

  assert.equal(last.number, proof.bundle.toBlock, 'toBlock mismatch');
  assert.equal(last.number, proof.liveTip.headBlockNumber, 'headBlockNumber mismatch');
  assert.equal(`${first.number}..${last.number}`, proof.liveTip.blockRange, 'blockRange mismatch');
  assert.equal(last.hash.toLowerCase(), proof.liveTip.headHash.toLowerCase(), 'headHash mismatch');
  assert.equal(last.stateRoot.toLowerCase(), proof.liveTip.stateRoot.toLowerCase(), 'head stateRoot mismatch');
  assert.equal(last.receiptsRoot.toLowerCase(), proof.liveTip.receiptsRoot.toLowerCase(), 'head receiptsRoot mismatch');

  // Ensure every sampleLiveBlocks entry is bounded inside [fromBlock, toBlock].
  for (const sample of proof.liveTip.sampleLiveBlocks || []) {
    assert.ok(
      sample.blockNumber >= proof.bundle.fromBlock && sample.blockNumber <= proof.bundle.toBlock,
      `sampleLiveBlocks block ${sample.blockNumber} outside bundle range ${proof.bundle.fromBlock}..${proof.bundle.toBlock}`,
    );
  }

  // Verify raw Lighthouse syncing proof.
  const syncData = proof.lighthouseRaw?.syncing?.data;
  assert.ok(syncData, 'missing raw Lighthouse /eth/v1/node/syncing payload');
  assert.equal(syncData.is_syncing, false, 'Lighthouse is_syncing must be false');
  assert.equal(syncData.is_optimistic, false, 'Lighthouse is_optimistic must be false');
  assert.equal(syncData.el_offline, false, 'Lighthouse el_offline must be false');
  assert.equal(String(syncData.sync_distance), '0', 'Lighthouse sync_distance must be "0"');

  // Verify binary, source tree, and live process provenance metadata.
  assert.ok(proof.provenance?.zevmRevision && proof.provenance.zevmRevision.length >= 8, 'missing provenance.zevmRevision');
  assert.match(proof.provenance?.srcTreeSha256 || '', SHA256_RE, 'missing/invalid provenance.srcTreeSha256');
  assert.match(proof.provenance?.binarySha256 || '', SHA256_RE, 'missing/invalid provenance.binarySha256');
  assert.match(proof.provenance?.procExeSha256 || '', SHA256_RE, 'missing/invalid provenance.procExeSha256');
  assert.equal(
    proof.provenance.procExeSha256,
    proof.provenance.binarySha256,
    'running /proc/<pid>/exe SHA-256 must match binarySha256',
  );
  assert.ok(proof.provenance?.procStartTimeUtc, 'missing provenance.procStartTimeUtc');
  assert.ok(
    Date.parse(proof.provenance.procStartTimeUtc) <= Date.parse(proof.recordedAt),
    'procStartTimeUtc must precede recordedAt',
  );

  // Verify external attestation AND cryptographically recompute Keccak-256 + RLP fields on every checkpoint!
  assert.ok(proof.externalAttestation?.verified === true, 'missing external RPC attestation');
  const cps = proof.externalAttestation.checkpoints || [];
  assert.ok(cps.length >= 10, `expected >= 10 raw-RLP + external checkpoints, got ${cps.length}`);
  assert.equal(cps[0].blockNumber, first.number, 'first checkpoint must equal bundle.fromBlock');
  assert.equal(cps[cps.length - 1].blockNumber, last.number, 'last checkpoint must equal bundle.toBlock');

  for (const cp of cps) {
    const row = rowsByNumber.get(cp.blockNumber);
    assert.ok(row, `checkpoint block ${cp.blockNumber} missing from JSONL bundle`);
    assert.equal(cp.hash.toLowerCase(), row.hash.toLowerCase(), `checkpoint hash vs JSONL mismatch at ${cp.blockNumber}`);
    assert.equal(cp.stateRoot.toLowerCase(), row.stateRoot.toLowerCase(), `checkpoint stateRoot vs JSONL mismatch at ${cp.blockNumber}`);
    assert.equal(cp.receiptsRoot.toLowerCase(), row.receiptsRoot.toLowerCase(), `checkpoint receiptsRoot vs JSONL mismatch at ${cp.blockNumber}`);

    assert.ok(typeof cp.rawHeaderRlp === 'string' && cp.rawHeaderRlp.startsWith('0x'), `missing rawHeaderRlp at ${cp.blockNumber}`);
    const rawBuf = Buffer.from(cp.rawHeaderRlp.slice(2), 'hex');
    const recomputedHash = keccak256Hex(rawBuf);
    assert.equal(recomputedHash.toLowerCase(), row.hash.toLowerCase(), `keccak256(rawHeaderRlp) mismatch at ${cp.blockNumber}`);

    const fields = decodeRlpListFields(rawBuf);
    assert.ok(fields.length >= 15, `expected >= 15 RLP header fields at ${cp.blockNumber}, got ${fields.length}`);
    assert.equal('0x' + fields[0].toString('hex'), row.parentHash.toLowerCase(), `RLP parentHash mismatch at ${cp.blockNumber}`);
    assert.equal('0x' + fields[3].toString('hex'), row.stateRoot.toLowerCase(), `RLP stateRoot mismatch at ${cp.blockNumber}`);
    assert.equal('0x' + fields[4].toString('hex'), row.transactionsRoot.toLowerCase(), `RLP transactionsRoot mismatch at ${cp.blockNumber}`);
    assert.equal('0x' + fields[5].toString('hex'), row.receiptsRoot.toLowerCase(), `RLP receiptsRoot mismatch at ${cp.blockNumber}`);
    assert.equal(Number(rlpBytesToBigInt(fields[8])), row.number, `RLP number mismatch at ${cp.blockNumber}`);
    assert.equal(Number(rlpBytesToBigInt(fields[11])), row.timestamp, `RLP timestamp mismatch at ${cp.blockNumber}`);
  }

  let finalBinaryStatus;
  if ((proof.schemaVersion ?? 0) >= 4) {
    const executed = verifyFinalBinaryExecution(proof, rowsByNumber);
    finalBinaryStatus = `${executed} blocks with per-block execution records from the final binary`;
  } else {
    const scope = proof.provenance?.executionScope;
    finalBinaryStatus =
      `finalBinaryRange ${scope?.finalBinaryRange} (${scope?.finalBinaryBlockCount} blocks) NOT VERIFIED: ` +
      `schema v${proof.schemaVersion} has no per-block execution records`;
    console.warn(`[warn] ${finalBinaryStatus}`);
  }

  if (online) {
    await verifyOnline(cps);
    console.log(`[ok] Online re-verification passed for all ${cps.length} checkpoints against public Ethereum Mainnet RPC`);
  }

  console.log(
    `[PASS] Verified ${lines.length} consecutive Ethereum Mainnet blocks (#${first.number}..#${last.number}), ` +
    `${cps.length}/${cps.length} keccak256(rawHeaderRlp)+RLP-field checkpoints matched JSONL, ` +
    `procExeSha256==binarySha256=${proof.provenance.binarySha256.slice(0, 12)}..., ` +
    `Lighthouse sync_distance=0, head=${last.hash.slice(0, 14)}...; ${finalBinaryStatus}`,
  );
}

main().catch((err) => {
  console.error(`[FAIL] Mainnet proof verification failed: ${err.message}`);
  process.exit(1);
});
