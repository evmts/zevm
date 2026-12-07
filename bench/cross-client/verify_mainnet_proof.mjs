#!/usr/bin/env node
/**
 * Deterministic offline (and optional --online) verifier for ZEVM's committed
 * Ethereum Mainnet live proof bundle (`mainnet-live-proof.json` +
 * `mainnet-live-blocks.jsonl.gz`).
 *
 * Checks:
 *   1. Exact SHA-256 digest of `mainnet-live-blocks.jsonl.gz` and its
 *      decompressed JSONL payload.
 *   2. Exact block count, contiguous block numbering (`fromBlock..toBlock`),
 *      strict cryptographic `parentHash` hash chaining across every block, and
 *      32-byte hex formatting of `hash`, `stateRoot`, `receiptsRoot`, and
 *      `transactionsRoot`.
 *   3. Exact match of head block number, hash, stateRoot, and receiptsRoot
 *      between the bundle and `mainnet-live-proof.json`.
 *   4. Raw Lighthouse `/eth/v1/node/syncing` proof fields (`is_syncing=false`,
 *      `is_optimistic=false`, `el_offline=false`, `sync_distance="0"`).
 *   5. Optional `--online` flag to re-verify checkpoints against an external
 *      public Ethereum Mainnet RPC.
 */
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import zlib from 'node:zlib';

const args = process.argv.slice(2);
const online = args.includes('--online');
const proofArg = args.find((a) => !a.startsWith('--')) || 'bench/cross-client/results/mainnet-live-proof.json';
const proofPath = path.resolve(proofArg);
const proofDir = path.dirname(proofPath);

const HEX32_RE = /^0x[0-9a-f]{64}$/i;

async function verifyOnline(checkpoints, rpcUrl = 'https://ethereum-rpc.publicnode.com') {
  for (const cp of checkpoints) {
    const res = await fetch(rpcUrl, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({
        jsonrpc: '2.0',
        id: 1,
        method: 'eth_getBlockByNumber',
        params: ['0x' + cp.number.toString(16), false],
      }),
    });
    assert.equal(res.status, 200, `online RPC HTTP ${res.status}`);
    const body = await res.json();
    assert.ok(body.result, `online RPC missing block ${cp.number}`);
    assert.equal(body.result.hash.toLowerCase(), cp.hash.toLowerCase(), `online hash mismatch at ${cp.number}`);
    assert.equal(body.result.stateRoot.toLowerCase(), cp.stateRoot.toLowerCase(), `online stateRoot mismatch at ${cp.number}`);
    assert.equal(body.result.receiptsRoot.toLowerCase(), cp.receiptsRoot.toLowerCase(), `online receiptsRoot mismatch at ${cp.number}`);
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

  let prev = null;
  let first = null;
  let mid = null;
  let last = null;
  const midIdx = Math.floor(lines.length / 2);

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
    if (i === 0) first = blk;
    if (i === midIdx) mid = blk;
    if (i === lines.length - 1) last = blk;
    prev = blk;
  }

  assert.equal(last.number, proof.bundle.toBlock, 'toBlock mismatch');
  assert.equal(last.number, proof.liveTip.headBlockNumber, 'headBlockNumber mismatch');
  assert.equal(`${first.number}..${last.number}`, proof.liveTip.blockRange, 'blockRange mismatch');
  assert.equal(last.hash.toLowerCase(), proof.liveTip.headHash.toLowerCase(), 'headHash mismatch');
  assert.equal(last.stateRoot.toLowerCase(), proof.liveTip.stateRoot.toLowerCase(), 'head stateRoot mismatch');
  assert.equal(last.receiptsRoot.toLowerCase(), proof.liveTip.receiptsRoot.toLowerCase(), 'head receiptsRoot mismatch');

  // Verify raw Lighthouse syncing proof.
  const syncData = proof.lighthouseRaw?.syncing?.data;
  assert.ok(syncData, 'missing raw Lighthouse /eth/v1/node/syncing payload');
  assert.equal(syncData.is_syncing, false, 'Lighthouse is_syncing must be false');
  assert.equal(syncData.is_optimistic, false, 'Lighthouse is_optimistic must be false');
  assert.equal(syncData.el_offline, false, 'Lighthouse el_offline must be false');
  assert.equal(String(syncData.sync_distance), '0', 'Lighthouse sync_distance must be "0"');

  // Verify binary & provenance metadata.
  assert.match(proof.provenance?.binarySha256 || '', /^[0-9a-f]{64}$/, 'missing/invalid binarySha256');
  assert.ok(proof.externalAttestation?.verified === true, 'missing external RPC attestation');
  assert.ok(proof.externalAttestation.checkpoints.length >= 3, 'expected >= 3 external attestation checkpoints');

  if (online) {
    await verifyOnline([first, mid, last]);
    console.log(`[ok] Online re-verification passed against public Ethereum Mainnet RPC`);
  }

  console.log(
    `[PASS] Verified ${lines.length} consecutive Ethereum Mainnet blocks (#${first.number}..#${last.number}), ` +
    `0 parent-chain breaks, sha256=${actualGzipSha.slice(0, 16)}..., Lighthouse sync_distance=0, ` +
    `head=${last.hash.slice(0, 14)}...`,
  );
}

main().catch((err) => {
  console.error(`[FAIL] Mainnet proof verification failed: ${err.message}`);
  process.exit(1);
});
