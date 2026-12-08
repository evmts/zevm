#!/usr/bin/env node
// Read-only memory sampler for a running node process. Appends one JSON line per
// interval: /proc/<pid>/status memory split, thread count, and net_peerCount.
// `capture_mainnet_proof.mjs --memory-samples=<file>` embeds the lines and
// `verify_mainnet_proof.mjs` judges the plateau. It never signals the process.
//
// Usage:
//   node bench/cross-client/sample_process_memory.mjs --pid=<pid> --out=<file.jsonl> \
//     [--rpc=http://127.0.0.1:8545] [--interval-secs=300] [--count=<n>]
import crypto from 'node:crypto';
import fs from 'node:fs';
import { parseProcStatus } from './soak_stats.mjs';

const args = Object.fromEntries(process.argv.slice(2).map((a) => {
  const i = a.indexOf('=');
  return i < 0 ? [a.replace(/^--/, ''), 'true'] : [a.slice(2, i), a.slice(i + 1)];
}));
const pid = Number(args.pid);
if (!Number.isInteger(pid) || pid <= 0 || !args.out) {
  console.error('usage: sample_process_memory.mjs --pid=<pid> --out=<file.jsonl> [--rpc=<url>] [--interval-secs=300] [--count=<n>]');
  process.exit(2);
}
const rpcUrl = args.rpc || 'http://127.0.0.1:8545';
const intervalMs = Number(args['interval-secs'] || 300) * 1000;
const count = args.count ? Number(args.count) : Infinity;

const exeSha256 = () => crypto.createHash('sha256').update(fs.readFileSync(`/proc/${pid}/exe`)).digest('hex');

async function peerCount() {
  const res = await fetch(rpcUrl, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'net_peerCount', params: [] }),
  });
  return Number((await res.json()).result);
}

// A restart or binary swap changes this hash; the sampler stops instead of mixing two processes.
const procExeSha256 = exeSha256();
for (let i = 0; i < count; i++) {
  if (exeSha256() !== procExeSha256) throw new Error('process executable changed; stopping');
  const row = {
    unixSeconds: Math.floor(Date.now() / 1000),
    peers: await peerCount(),
    ...parseProcStatus(fs.readFileSync(`/proc/${pid}/status`, 'utf8')),
    procExeSha256,
  };
  fs.appendFileSync(args.out, JSON.stringify(row) + '\n');
  if (i + 1 < count) await new Promise((r) => setTimeout(r, intervalMs));
}
