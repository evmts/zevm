#!/usr/bin/env node
/**
 * Command-line verifier for ZEVM's committed Ethereum Mainnet live proof bundle
 * (`mainnet-live-proof.json` + `mainnet-live-blocks.jsonl.gz`). The checks live
 * in `mainnet_proof_verify.mjs`.
 *
 * Usage:
 *   node bench/cross-client/verify_mainnet_proof.mjs [proof.json] [flags]
 *
 *   --online                         re-check every checkpoint against a public Mainnet RPC
 *   --expect-src-tree-sha256=<hex>   the proof must describe this source tree
 *   --expect-binary-sha256=<hex>     the proof must describe this node binary
 *   --expect-current-tree            same as --expect-src-tree-sha256 with the hash of this checkout
 *                                    (`python3 scripts/source-tree-hash.py`)
 *   --release-gate                   exit 1 unless final-binary execution, release binding and
 *                                    the memory bound are all verified
 *
 * Without --release-gate the exit status covers integrity only: digests, the
 * block chain, checkpoint headers, Lighthouse sync state and provenance fields.
 * Claims the bundle states but does not prove are printed as NOT VERIFIED and
 * the last line reads PASS-WITH-GAPS.
 */
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { verifyProofBundle } from './mainnet_proof_verify.mjs';

const ROOT = path.resolve(path.dirname(new URL(import.meta.url).pathname), '../..');
const args = process.argv.slice(2);
const flag = (name) => args.includes(`--${name}`);
const value = (name) => args.find((a) => a.startsWith(`--${name}=`))?.slice(name.length + 3);
const proofArg = args.find((a) => !a.startsWith('--')) || 'bench/cross-client/results/mainnet-live-proof.json';
const proofPath = path.resolve(proofArg);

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
  const bundlePath = path.join(path.dirname(proofPath), path.basename(proof.bundle.file));
  assert.ok(fs.existsSync(bundlePath), `missing bundle file: ${bundlePath}`);

  const expected = { srcTreeSha256: value('expect-src-tree-sha256'), binarySha256: value('expect-binary-sha256') };
  if (flag('expect-current-tree')) {
    expected.srcTreeSha256 = execFileSync('python3', [path.join(ROOT, 'scripts/source-tree-hash.py')], { encoding: 'utf8' }).trim();
  }
  const result = verifyProofBundle(proof, fs.readFileSync(bundlePath), { expected, releaseGate: flag('release-gate') });

  if (flag('online')) {
    await verifyOnline(result.checkpoints);
    console.log(`[ok] Online re-verification passed for all ${result.checkpoints.length} checkpoints against public Ethereum Mainnet RPC`);
  }

  const proven = new Set(['verified']);
  // Without an expected hash nothing was asked about the release; that is not a gap in the bundle.
  const gaps = result.claims.filter((c) => !proven.has(c.status) && c.status !== 'not_checked' && c.id !== 'externalAttestation');
  for (const claim of result.claims) {
    const label = { verified: 'ok', not_checked: 'skip', self_reported: 'info' }[claim.status] || 'NOT VERIFIED';
    console.log(`[${label}] ${claim.id}: ${claim.status}: ${claim.detail}`);
  }
  console.log(
    `[${gaps.length === 0 ? 'PASS' : 'PASS-WITH-GAPS'}] Integrity checks passed for Ethereum Mainnet blocks ` +
    `#${result.fromBlock}..#${result.toBlock} (${result.blockCount} rows, ${result.checkpoints.length} checkpoint headers), ` +
    `binary ${proof.provenance.binarySha256.slice(0, 12)}, head=${result.headHash.slice(0, 14)}` +
    (gaps.length === 0 ? '' : `; not proven: ${gaps.map((c) => c.id).join(', ')}`),
  );
}

main().catch((err) => {
  console.error(`[FAIL] Mainnet proof verification failed: ${err.message}`);
  process.exit(1);
});
