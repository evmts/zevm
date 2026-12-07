#!/usr/bin/env node
// Reproducible Cross-Client Ethereum Engine API Gas-Benchmark & RPC Flood Suite
// Methodology modeled on ethpandaops/benchmarkoor, NethermindEth/gas-benchmarks,
// reth bench new-payload, and Paradigm flood.
//
// 1. Generates a deterministic Cancun genesis.json with 64 funded EOAs + 4 benchmark contracts.
// 2. Seals canonical ExecutionPayloadV3 blocks using Geth (reference consensus engine) via
//    engine_forkchoiceUpdatedV3 + engine_getPayloadV3 (cached on disk for reproducibility).
// 3. Replays the EXACT same sealed payloads via JWT-authenticated engine_newPayloadV3 +
//    engine_forkchoiceUpdatedV3 against every client (Reth, Geth, ZEVM, ZEVM-profiled),
//    asserting identical VALID status + blockHash + stateRoot across all clients.
// 4. Collects ZEVM's per-stage nanosecond breakdown (zevm_telemetry) & Chrome/Perfetto trace.
// 5. Runs a flood-style concurrent keep-alive JSON-RPC benchmark against every client.
//
// Usage:
//   node bench/cross-client/engine_gas_bench.mjs [--clients=reth,geth,zevm,zevm-profile] [--reseal] [--rpc-secs=2]

import { spawn, execFileSync } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import {
  keccak256,
  privKeyToAddress,
  signDigest,
  signEip1559Tx,
  makeEngineJwt,
  buildComputeLoopCode,
  buildErc20Code,
  buildColdStorageCode,
  buildPrecompileLoopCode,
  u256Hex,
  addrWordHex,
} from './eth_tx.mjs';
import {
  analyzeCrossClientResult,
  analyzeGenesisContracts,
  writeCrossClientDebugArtifacts,
  writeCrossClientFailureArtifact,
} from '../lib/client_debug.mjs';

const ROOT = path.resolve(path.dirname(new URL(import.meta.url).pathname), '../..');
const CACHE_DIR = path.join(ROOT, 'bench/cross-client/.cache');
const RESULTS_DIR = path.join(ROOT, 'bench/.results');
fs.mkdirSync(CACHE_DIR, { recursive: true });
fs.mkdirSync(RESULTS_DIR, { recursive: true });

const args = Object.fromEntries(
  process.argv.slice(2).map((a) => {
    const [k, v] = a.replace(/^--/, '').split('=');
    return [k, v ?? 'true'];
  }),
);

const CLIENTS = (args.clients || 'reth,nethermind,geth,zevm-docker,zevm,zevm-profile').split(',').filter(Boolean);
const RESEAL = args.reseal === 'true';
const RPC_SECS = Number(args['rpc-secs'] || 2);
const ROUNDS = Math.max(1, Number(args.rounds || 1));
const EXTRA_ACCOUNTS = Number(args.accounts || 0);
// --holders=N gives the first N prestate-bloat accounts an ERC-20 balance (N extra storage slots).
const EXTRA_HOLDERS = Math.min(Number(args.holders || 0), EXTRA_ACCOUNTS);
// --storage=ram  (default) the original suite: ZEVM keeps state in RAM, the other clients use their
//                normal on-disk database in a bind-mounted host temp directory.
// --storage=disk every client persists: ZEVM runs with --datadir (WAL + snapshot, fsync per commit) and
//                the Docker clients keep their database on a Docker named volume (VM-native file system).
const STORAGE = args.storage || 'ram';
if (STORAGE !== 'ram' && STORAGE !== 'disk') throw new Error(`--storage must be ram or disk, got ${STORAGE}`);
// --restart-after=<workload name>: stop every client after that block, drop the Linux page cache, restart
// on the same data directory, check the head survived, then replay the remaining blocks cold.
const RESTART_AFTER = args['restart-after'] || null;
if (RESTART_AFTER && STORAGE !== 'disk') throw new Error('--restart-after needs --storage=disk');
// --cold-workloads appends prestate-touching blocks (needs --accounts, and --holders for the ERC-20 one).
const COLD_WORKLOADS = args['cold-workloads'] === 'true';
if (COLD_WORKLOADS && EXTRA_ACCOUNTS < 4000) throw new Error('--cold-workloads needs --accounts >= 4000');
// --max-load=N waits (up to --load-wait-secs, default 600) for the 1-minute load average to fall below N
// before each client round, and records whether the round started under the limit.
const MAX_LOAD = args['max-load'] ? Number(args['max-load']) : null;
const LOAD_WAIT_SECS = Number(args['load-wait-secs'] || 600);
const IMAGES = {
  geth: args['geth-image'] || 'docker.io/ethereum/client-go:latest',
  reth: args['reth-image'] || 'ghcr.io/paradigmxyz/reth:latest',
  nethermind: args['nethermind-image'] || 'docker.io/nethermind/nethermind:latest',
  zevm: args['zevm-image'] || 'zevm-bench:local',
  alpine: args['alpine-image'] || 'docker.io/library/alpine:3.20',
};
function detectContainerRuntime() {
  const explicit = args['container-bin'] || process.env.CONTAINER_RUNTIME;
  if (explicit) return explicit;
  for (const bin of ['docker', 'podman']) {
    try {
      execFileSync(bin, ['--version'], { stdio: 'ignore' });
      return bin;
    } catch {}
  }
  return 'docker';
}
const CONTAINER_BIN = detectContainerRuntime();
const CONTAINER_PREFIX_ARGS = [];
if (CONTAINER_BIN.endsWith('podman')) {
  const pRoot = args['podman-root'] || process.env.PODMAN_ROOT;
  const pRunroot = args['podman-runroot'] || process.env.PODMAN_RUNROOT;
  if (pRoot) CONTAINER_PREFIX_ARGS.push('--root', pRoot);
  if (pRunroot) CONTAINER_PREFIX_ARGS.push('--runroot', pRunroot);
}
function containerExec(subArgs, opts) {
  return execFileSync(CONTAINER_BIN, [...CONTAINER_PREFIX_ARGS, ...subArgs], opts);
}
function containerSpawn(subArgs, opts) {
  return spawn(CONTAINER_BIN, [...CONTAINER_PREFIX_ARGS, ...subArgs], opts);
}
const CHAIN_ID = 31337;
const GAS_LIMIT = 60_000_000;
const JWT_SECRET = '7365637265747365637265747365637265747365637265747365637265747365';

const CONTRACT_COMPUTE = '0x0000000000000000000000000000000000001001';
const CONTRACT_ERC20 = '0x0000000000000000000000000000000000001002';
const CONTRACT_STORAGE = '0x0000000000000000000000000000000000001003';
const CONTRACT_PRECOMPILE = '0x0000000000000000000000000000000000001004';
const FEE_RECIPIENT = '0x000000000000000000000000000000000000fee1';

// 64 deterministic senders
const SENDERS = Array.from({ length: 64 }, (_, i) => {
  const privKey = BigInt(i + 1) * 0x10001n + 0xabcdef123456n;
  return { privKey, address: privKeyToAddress(privKey) };
});

function buildGenesis() {
  const alloc = {};
  const erc20Storage = {};
  const initBal = '0x' + (100_000n * 10n ** 18n).toString(16);
  const initTokenBal = '0x' + (10_000_000n * 10n ** 18n).toString(16).padStart(64, '0');

  for (const s of SENDERS) {
    alloc[s.address.slice(2)] = { balance: initBal };
    erc20Storage['0x' + addrWordHex(s.address)] = initTokenBal;
  }
  // Optional prestate bloat (--accounts=N) for trie-depth / state-size scaling tests
  for (let i = 0; i < EXTRA_ACCOUNTS; i++) {
    const addr = (BigInt(0x10000000) + BigInt(i)).toString(16).padStart(40, '0');
    alloc[addr] = { balance: '0xde0b6b3a7640000' };
    if (i < EXTRA_HOLDERS) erc20Storage['0x' + addrWordHex('0x' + addr)] = initTokenBal;
  }
  alloc[FEE_RECIPIENT.slice(2)] = { balance: '0x1' };
  alloc[CONTRACT_COMPUTE.slice(2)] = { balance: '0x0', code: buildComputeLoopCode() };
  alloc[CONTRACT_ERC20.slice(2)] = { balance: '0x0', code: buildErc20Code(), storage: erc20Storage };
  alloc[CONTRACT_STORAGE.slice(2)] = { balance: '0x0', code: buildColdStorageCode() };
  alloc[CONTRACT_PRECOMPILE.slice(2)] = { balance: '0x0', code: buildPrecompileLoopCode() };

  return {
    config: {
      chainId: CHAIN_ID,
      homesteadBlock: 0,
      eip150Block: 0,
      eip155Block: 0,
      eip158Block: 0,
      byzantiumBlock: 0,
      constantinopleBlock: 0,
      petersburgBlock: 0,
      istanbulBlock: 0,
      berlinBlock: 0,
      londonBlock: 0,
      mergeNetsplitBlock: 0,
      terminalTotalDifficulty: 0,
      terminalTotalDifficultyPassed: true,
      shanghaiTime: 0,
      cancunTime: 0,
      blobSchedule: {
        cancun: {
          target: 3,
          max: 6,
          baseFeeUpdateFraction: 3338477,
        },
      },
    },
    nonce: '0x0',
    timestamp: '0x0',
    extraData: '0x',
    gasLimit: '0x' + GAS_LIMIT.toString(16),
    difficulty: '0x0',
    mixHash: '0x' + '00'.repeat(32),
    coinbase: '0x' + '00'.repeat(20),
    baseFeePerGas: '0x3b9aca00', // 1 gwei
    excessBlobGas: '0x0',
    blobGasUsed: '0x0',
    alloc,
  };
}

// Build valid precompile inputs
function makeEcrecoverInput() {
  const hash = keccak256(Buffer.from('zevm-cross-client-benchmark-ecrecover'));
  const { r, s, yParity } = signDigest(SENDERS[0].privKey, hash);
  return hash.toString('hex') + u256Hex(27 + yParity) + u256Hex(r) + u256Hex(s);
}

function makeModexp256Input() {
  // baseLen=32, expLen=32, modLen=32, base, exp, mod (odd 256-bit modulus)
  const base = '0x' + '123456789abcdef0'.repeat(4);
  const exp = '0x' + 'fedcba9876543210'.repeat(4);
  const modHex = '0x' + 'fffffffffffffffffffffffffffffffffffffffffffffffffffffffefffffc2f';
  return u256Hex(32) + u256Hex(32) + u256Hex(32) + u256Hex(base) + u256Hex(exp) + u256Hex(modHex);
}

function makeBn254MulInput() {
  // Generator G1 (1, 2) * scalar
  const scalar = '0x123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef1';
  return u256Hex(1) + u256Hex(2) + u256Hex(scalar);
}

// Build workload transaction batches (each workload is 1 full block!)
function buildWorkloadBatches() {
  const nonces = new Array(SENDERS.length).fill(0);
  const sign = (senderIdx, { to, value = 0n, data = '0x', gasLimit }) => {
    const nonce = nonces[senderIdx]++;
    return signEip1559Tx({
      chainId: CHAIN_ID,
      nonce,
      maxPriorityFeePerGas: 1_000_000_000n,
      maxFeePerGas: 20_000_000_000n,
      gasLimit,
      to,
      value,
      data,
      privKey: SENDERS[senderIdx].privKey,
    });
  };

  const batches = [];

  // 1. Warmup empty/1-tx block
  batches.push({
    name: 'warmup',
    category: 'warmup',
    txs: [sign(0, { to: SENDERS[1].address, value: 1n, gasLimit: 21_000 })],
  });

  // 2. Pure Compute (KECCAK256 + 256-bit ALU tight loop, ~25M gas across 10 txs)
  {
    const txs = [];
    const data = '0x' + u256Hex(18_000); // ~2.5M gas per tx
    for (let i = 0; i < 10; i++) {
      txs.push(sign(i, { to: CONTRACT_COMPUTE, data, gasLimit: 5_000_000 }));
    }
    batches.push({ name: 'compute_keccak_alu', category: 'evm_compute', txs });
  }

  // 3. Realistic ERC-20 Transfers (500 txs across 64 senders, SLOAD/SSTORE + LOG3, ~20M gas)
  {
    const txs = [];
    for (let i = 0; i < 500; i++) {
      const fromIdx = i % 64;
      const toAddr = SENDERS[(i + 1) % 64].address;
      const data = '0xa9059cbb' + addrWordHex(toAddr) + u256Hex(1000 + i);
      txs.push(sign(fromIdx, { to: CONTRACT_ERC20, data, gasLimit: 80_000 }));
    }
    batches.push({ name: 'erc20_500tx', category: 'defi_erc20', txs });
  }

  // 4. Cold Storage Expansion (1,200 brand-new non-zero SSTORE slots across 12 txs, ~27M gas)
  {
    const txs = [];
    for (let i = 0; i < 12; i++) {
      const startSlot = 100_000 + i * 100;
      const data = '0x' + u256Hex(startSlot) + u256Hex(100);
      txs.push(sign(i, { to: CONTRACT_STORAGE, data, gasLimit: 3_000_000 }));
    }
    batches.push({ name: 'storage_cold_1200slots', category: 'state_mpt', txs });
  }

  // 5. Simple ETH Transfers (1,000 signed EIP-1559 txs from 64 senders, 21M gas)
  {
    const txs = [];
    for (let i = 0; i < 1000; i++) {
      const fromIdx = i % 64;
      const toAddr = SENDERS[(i + 7) % 64].address;
      txs.push(sign(fromIdx, { to: toAddr, value: 12345n, gasLimit: 21_000 }));
    }
    batches.push({ name: 'eth_transfers_1000tx', category: 'sig_and_trie', txs });
  }

  // 6. Precompile ECRECOVER flood (4,000 DISTINCT hashes across 10 txs, ~13M gas — zero cache cheating!)
  {
    const txs = [];
    for (let i = 0; i < 10; i++) {
      // Mutate message hash (offset 0) by +1 each iter, and start each tx from a distinct base hash!
      const hash = keccak256(Buffer.from(`zevm-ecrecover-tx-${i}`));
      const { r, s, yParity } = signDigest(SENDERS[i % SENDERS.length].privKey, hash);
      const inp = hash.toString('hex') + u256Hex(27 + yParity) + u256Hex(r) + u256Hex(s);
      const data = '0x' + u256Hex(1) + u256Hex(400) + u256Hex(0) + inp;
      txs.push(sign(i, { to: CONTRACT_PRECOMPILE, data, gasLimit: 3_000_000 }));
    }
    batches.push({ name: 'precompile_ecrecover_4k', category: 'precompile', txs });
  }

  // 7. Precompile MODEXP-256 flood (5,000 DISTINCT bases across 10 txs)
  {
    const txs = [];
    for (let i = 0; i < 10; i++) {
      // Mutate base word at offset 96 (0x60) by +1 each iter!
      const base = BigInt('0x' + '123456789abcdef0'.repeat(4)) + BigInt(i) * 100000n;
      const exp = '0x' + 'fedcba9876543210'.repeat(4);
      const modHex = '0x' + 'fffffffffffffffffffffffffffffffffffffffffffffffffffffffefffffc2f';
      const inp = u256Hex(32) + u256Hex(32) + u256Hex(32) + u256Hex(base) + u256Hex(exp) + u256Hex(modHex);
      const data = '0x' + u256Hex(5) + u256Hex(500) + u256Hex(96) + inp;
      txs.push(sign(i, { to: CONTRACT_PRECOMPILE, data, gasLimit: 3_000_000 }));
    }
    batches.push({ name: 'precompile_modexp256_5k', category: 'precompile', txs });
  }

  // 8. Precompile BN254 ecMul flood (2,000 DISTINCT scalars across 10 txs, ~13M gas)
  {
    const txs = [];
    for (let i = 0; i < 10; i++) {
      // Mutate scalar word at offset 64 (0x40) by +1 each iter!
      const scalar = BigInt('0x123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef1') + BigInt(i) * 10000n;
      const inp = u256Hex(1) + u256Hex(2) + u256Hex(scalar);
      const data = '0x' + u256Hex(7) + u256Hex(200) + u256Hex(64) + inp;
      txs.push(sign(i, { to: CONTRACT_PRECOMPILE, data, gasLimit: 3_000_000 }));
    }
    batches.push({ name: 'precompile_bn254mul_2k', category: 'precompile', txs });
  }

  // 9. Second ERC-20 block (warm storage trie + steady-state execution!)
  {
    const txs = [];
    for (let i = 0; i < 500; i++) {
      const fromIdx = (i + 3) % 64;
      const toAddr = SENDERS[(i + 5) % 64].address;
      const data = '0xa9059cbb' + addrWordHex(toAddr) + u256Hex(2000 + i);
      txs.push(sign(fromIdx, { to: CONTRACT_ERC20, data, gasLimit: 80_000 }));
    }
    batches.push({ name: 'erc20_500tx_warm', category: 'defi_erc20', txs });
  }

  if (COLD_WORKLOADS) appendPrestateWorkloads(batches, sign);
  return batches;
}

// Prestate-bloat account i (see buildGenesis).
function bloatAddress(i) {
  return '0x' + (BigInt(0x10000000) + BigInt(i)).toString(16).padStart(40, '0');
}

// Blocks that read and write accounts and storage slots that exist only in the large genesis prestate.
// The `prestate_*` pair runs before a --restart-after=erc20_500tx_warm restart and the `cold_*` pair
// after it. Both pairs have the same shape and touch disjoint, never-before-read targets, spread
// across the whole prestate with a fixed stride, so `cold_*` pays cold database reads.
function appendPrestateWorkloads(batches, sign) {
  const stride = Math.floor(EXTRA_ACCOUNTS / 2000);
  const holderStride = Math.floor(EXTRA_HOLDERS / 1000);
  for (const [prefix, phase] of [['prestate', 0], ['cold', 1]]) {
    const txs = [];
    for (let i = 0; i < 1000; i++) {
      const target = bloatAddress((phase * 1000 + i) * stride);
      txs.push(sign(i % 64, { to: target, value: 777n, gasLimit: 21_000 }));
    }
    batches.push({ name: `${prefix}_accounts_1000tx`, category: 'prestate_account_trie', txs });
    if (holderStride < 1) continue;
    const tokenTxs = [];
    for (let i = 0; i < 500; i++) {
      const holder = bloatAddress((phase * 500 + i) * holderStride);
      const data = '0xa9059cbb' + addrWordHex(holder) + u256Hex(3000 + i);
      tokenTxs.push(sign(i % 64, { to: CONTRACT_ERC20, data, gasLimit: 80_000 }));
    }
    batches.push({ name: `${prefix}_erc20_500tx`, category: 'prestate_storage_trie', txs: tokenTxs });
  }
}

// --- HTTP JSON-RPC Helper ---
const keepAliveAgent = new http.Agent({ keepAlive: true, maxSockets: 32 });

function rpcCall(port, method, params = [], jwtSecret = null) {
  return new Promise((resolve, reject) => {
    const body = JSON.stringify({ jsonrpc: '2.0', id: 1, method, params });
    const headers = {
      'content-type': 'application/json',
      'content-length': Buffer.byteLength(body),
    };
    if (jwtSecret) headers.authorization = `Bearer ${makeEngineJwt(jwtSecret)}`;
    const t0 = process.hrtime.bigint();
    const req = http.request(
      { host: '127.0.0.1', port, path: '/', method: 'POST', headers, agent: keepAliveAgent },
      (res) => {
        const chunks = [];
        res.on('data', (c) => chunks.push(c));
        res.on('end', () => {
          const dtMs = Number(process.hrtime.bigint() - t0) / 1e6;
          const text = Buffer.concat(chunks).toString('utf8');
          if (res.statusCode !== 200) {
            return reject(new Error(`HTTP ${res.statusCode} on ${method}: ${text.slice(0, 300)}`));
          }
          try {
            const json = JSON.parse(text);
            if (json.error) {
              return reject(new Error(`RPC error on ${method}: ${JSON.stringify(json.error)}`));
            }
            resolve({ result: json.result, dtMs });
          } catch (e) {
            reject(new Error(`Bad JSON on ${method}: ${text.slice(0, 300)}`));
          }
        });
      },
    );
    req.on('error', reject);
    req.end(body);
  });
}

async function waitForRpc(port, timeoutMs = 30_000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    try {
      await rpcCall(port, 'eth_chainId', []);
      return;
    } catch {
      await new Promise((r) => setTimeout(r, 20));
    }
  }
  throw new Error(`Timed out waiting for RPC on port ${port}`);
}

function getFreePort() {
  return new Promise((resolve, reject) => {
    const srv = net.createServer();
    srv.listen(0, '127.0.0.1', () => {
      const { port } = srv.address();
      srv.close(() => resolve(port));
    });
    srv.on('error', reject);
  });
}

// --- Client Lifecycle Managers ---
// A data location outlives one client process so --restart-after can reopen it.
//   bind:   host temp directory (the original suite; Docker reaches it through the VM file share)
//   volume: Docker named volume on the VM's own file system (--storage=disk)
//   host:   host temp directory used by the native ZEVM binary with --datadir
//   none:   no data directory (ZEVM in --storage=ram keeps everything in memory)
let dataSeq = 0;
function isNativeZevmKey(clientKey) {
  return clientKey === 'zevm' || clientKey === 'zevm-profile' ||
    clientKey === 'zevm-flat' || clientKey === 'zevm-flat-profile';
}
function isFlatZevmKey(clientKey) {
  return clientKey === 'zevm-flat' || clientKey === 'zevm-flat-profile';
}
function createDataLocation(clientKey) {
  const docker = !isNativeZevmKey(clientKey);
  const isZevm = clientKey.startsWith('zevm');
  if (isFlatZevmKey(clientKey)) {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), `zevm-bench-${clientKey}-data-`));
    return { kind: 'host', dir, destroy: () => fs.rmSync(dir, { recursive: true, force: true }) };
  }
  if (STORAGE === 'ram') {
    if (isZevm) return { kind: 'none', destroy: () => {} };
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), `zevm-bench-${clientKey}-`));
    return { kind: 'bind', mount: dir, destroy: () => fs.rmSync(dir, { recursive: true, force: true }) };
  }
  if (!docker) {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), `zevm-bench-${clientKey}-data-`));
    return { kind: 'host', dir, destroy: () => fs.rmSync(dir, { recursive: true, force: true }) };
  }
  const volume = `bench-${clientKey}-${process.pid}-${dataSeq++}`;
  containerExec(['volume', 'create', volume], { stdio: 'ignore' });
  return {
    kind: 'volume',
    mount: volume,
    destroy: () => { try { containerExec(['volume', 'rm', '-f', volume], { stdio: 'ignore' }); } catch {} },
  };
}

// Bytes a data location holds on disk (du), or null when it cannot be measured.
function dataLocationBytes(data) {
  try {
    if (data.kind === 'volume') {
      try {
        const mp = containerExec(['volume', 'inspect', '--format', '{{.Mountpoint}}', data.mount], { encoding: 'utf8' }).trim();
        if (mp && fs.existsSync(mp)) {
          return Number(execFileSync('du', ['-sk', mp], { encoding: 'utf8' }).split(/\s+/)[0]) * 1024;
        }
      } catch {}
      const out = containerExec([
        'run', '--rm', '-v', `${data.mount}:/data:ro`, IMAGES.alpine, 'du', '-sk', '/data',
      ], { encoding: 'utf8' });
      return Number(out.split(/\s+/)[0]) * 1024;
    }
    const dir = data.kind === 'host' ? data.dir : data.mount;
    if (!dir) return null;
    return Number(execFileSync('du', ['-sk', dir], { encoding: 'utf8' }).split(/\s+/)[0]) * 1024;
  } catch {
    return null;
  }
}

// Drops the Linux page cache of the Docker VM so a restarted client reads its database from disk.
// The native macOS binary has no unprivileged equivalent, so its restart rows stay page-cache warm.
function dropLinuxPageCache() {
  try {
    containerExec([
      'run', '--rm', '--privileged', IMAGES.alpine, 'sh', '-c', 'sync; echo 3 > /proc/sys/vm/drop_caches',
    ], { stdio: 'ignore' });
    return true;
  } catch {
    return false;
  }
}

function imageDigest(image) {
  try {
    return containerExec(['image', 'inspect', '--format', '{{.Id}}', image], { encoding: 'utf8' }).trim();
  } catch {
    return null;
  }
}

const USE_HOST_NETWORK = process.platform === 'linux';

// Runs one Docker/Podman client container and waits for its JSON-RPC port.
async function runDockerClient({ label, name, image, runArgs, clientArgs, rpcPort, enginePort, readyMs, data }) {
  const netArgs = USE_HOST_NETWORK
    ? ['--network', 'host']
    : ['-p', `127.0.0.1:${rpcPort}:8545`, '-p', `127.0.0.1:${enginePort}:8551`];
  const proc = containerSpawn([
    'run', '--rm', '--name', name,
    ...netArgs,
    ...runArgs,
    image,
    ...clientArgs,
  ], { stdio: ['ignore', 'pipe', 'pipe'] });
  let stderr = '';
  let stdout = '';
  proc.stderr.on('data', (d) => { stderr += d.toString(); });
  proc.stdout.on('data', (d) => { stdout += d.toString(); });
  const exited = new Promise((resolve) => proc.on('exit', resolve));
  try {
    await waitForRpc(rpcPort, readyMs);
  } catch (e) {
    try { containerExec(['rm', '-f', name], { stdio: 'ignore' }); } catch {}
    throw new Error(`${label} failed to start: ${e.message}\nSTDERR:\n${stderr.slice(-1000)}\nSTDOUT:\n${stdout.slice(-1000)}`);
  }
  return {
    name: label,
    image,
    imageId: imageDigest(image),
    rpcPort,
    enginePort,
    data,
    networkMode: USE_HOST_NETWORK ? 'host-loopback' : 'published-port-proxy',
    // graceful: SIGTERM and wait (up to 60 s) so the client can flush; otherwise remove at once.
    stop: async ({ graceful = false } = {}) => {
      if (graceful) {
        try { containerExec(['stop', '-t', '60', name], { stdio: 'ignore' }); } catch {}
        await Promise.race([exited, new Promise((r) => setTimeout(r, 5_000))]);
      }
      try { containerExec(['rm', '-f', name], { stdio: 'ignore' }); } catch {}
    },
  };
}

async function startGeth({ genesisPath, jwtPath, rpcPort, enginePort, data, fresh = true, extraArgs = [] }) {
  const name = `bench-geth-${process.pid}-${rpcPort}`;
  if (fresh) {
    containerExec([
      'run', '--rm',
      '-v', `${data.mount}:/data`,
      '-v', `${genesisPath}:/genesis.json:ro`,
      IMAGES.geth,
      '--datadir', '/data', '--state.scheme=path', 'init', '/genesis.json',
    ], { stdio: 'pipe' });
  }
  const bindAddr = USE_HOST_NETWORK ? '127.0.0.1' : '0.0.0.0';
  const httpPort = USE_HOST_NETWORK ? String(rpcPort) : '8545';
  const authPort = USE_HOST_NETWORK ? String(enginePort) : '8551';
  return runDockerClient({
    label: 'geth (docker)',
    name,
    image: IMAGES.geth,
    runArgs: ['-v', `${data.mount}:/data`, '-v', `${jwtPath}:/jwt.hex:ro`],
    clientArgs: [
      '--datadir', '/data',
      '--state.scheme=path',
      '--syncmode', 'full',
      '--networkid', String(CHAIN_ID),
      '--nodiscover', '--maxpeers', '0',
      '--http', '--http.addr', bindAddr, '--http.port', httpPort, '--http.api', 'eth,net,web3,txpool,debug', '--http.vhosts', '*',
      '--authrpc.addr', bindAddr, '--authrpc.port', authPort, '--authrpc.jwtsecret', '/jwt.hex', '--authrpc.vhosts', '*',
      '--txpool.globalslots', '8192', '--txpool.accountslots', '2048', '--txpool.globalqueue', '8192', '--txpool.accountqueue', '2048',
      '--miner.gaslimit', String(GAS_LIMIT),
      '--verbosity', '2',
      ...extraArgs,
    ],
    rpcPort,
    enginePort,
    readyMs: 60_000,
    data,
  });
}

// `durable` makes Reth write every block to MDBX before it answers (persistence threshold 0, no
// in-memory block buffer). Default Reth keeps recent blocks in memory and persists them in the background.
//
// `serial` turns off Reth's parallel transaction prewarming and its precompile result cache. Prewarming
// runs a block's transactions on worker threads ahead of the canonical pass, and the precompile cache
// lets that pass reuse their results, so per-iteration input mutation does not defeat it. The serial
// row shows how much of Reth's lead on a workload comes from those extra cores.
async function startReth({ genesisPath, jwtPath, rpcPort, enginePort, data, durable = false, serial = false }) {
  const bindAddr = USE_HOST_NETWORK ? '127.0.0.1' : '0.0.0.0';
  const httpPort = USE_HOST_NETWORK ? String(rpcPort) : '8545';
  const authPort = USE_HOST_NETWORK ? String(enginePort) : '8551';
  return runDockerClient({
    label: durable ? 'reth-durable (docker)' : serial ? 'reth-serial (docker)' : 'reth (docker)',
    name: `bench-reth-${process.pid}-${rpcPort}`,
    image: IMAGES.reth,
    runArgs: ['-v', `${data.mount}:/data`, '-v', `${genesisPath}:/genesis.json:ro`, '-v', `${jwtPath}:/jwt.hex:ro`],
    clientArgs: [
      'node',
      '--chain', '/genesis.json',
      '--datadir', '/data',
      '--disable-discovery', '--no-persist-peers',
      '--http', '--http.addr', bindAddr, '--http.port', httpPort, '--http.api', 'eth,net,web3,txpool,debug',
      '--authrpc.addr', bindAddr, '--authrpc.port', authPort, '--authrpc.jwtsecret', '/jwt.hex',
      ...(durable ? ['--engine.persistence-threshold', '0', '--engine.memory-block-buffer-target', '0'] : []),
      ...(serial ? ['--engine.disable-prewarming', '--engine.disable-precompile-cache'] : []),
      '-q',
    ],
    rpcPort,
    enginePort,
    readyMs: 120_000,
    data,
  });
}

async function startNethermind({ genesisPath, jwtPath, rpcPort, enginePort, data }) {
  const cfgDir = fs.mkdtempSync(path.join(os.tmpdir(), 'zevm-bench-nm-cfg-'));
  const nmGenesisPath = path.join(cfgDir, 'genesis-nm.json');
  const rawGen = JSON.parse(fs.readFileSync(genesisPath, 'utf8'));
  const prefixedAlloc = {};
  for (const [k, v] of Object.entries(rawGen.alloc || {})) {
    prefixedAlloc[k.startsWith('0x') ? k : '0x' + k] = v;
  }
  fs.writeFileSync(nmGenesisPath, JSON.stringify({ ...rawGen, alloc: prefixedAlloc }, null, 2));
  const bindAddr = USE_HOST_NETWORK ? '127.0.0.1' : '0.0.0.0';
  const httpPort = USE_HOST_NETWORK ? String(rpcPort) : '8545';
  const authPort = USE_HOST_NETWORK ? String(enginePort) : '8551';
  try {
    const client = await runDockerClient({
      label: 'nethermind (docker)',
      name: `bench-nm-${process.pid}-${rpcPort}`,
      image: IMAGES.nethermind,
      runArgs: ['-v', `${data.mount}:/data`, '-v', `${nmGenesisPath}:/genesis.json:ro`, '-v', `${jwtPath}:/jwt.hex:ro`],
      clientArgs: [
        '--config', 'none',
        '--Init.ChainSpecPath', '/genesis.json',
        '--Init.BaseDbPath', '/data',
        '--Init.DiscoveryEnabled', 'false',
        '--Init.PeerManagerEnabled', 'false',
        '--Network.MaxActivePeers', '0',
        '--JsonRpc.Enabled', 'true',
        '--JsonRpc.Host', bindAddr,
        '--JsonRpc.Port', httpPort,
        '--JsonRpc.EngineHost', bindAddr,
        '--JsonRpc.EnginePort', authPort,
        '--JsonRpc.JwtSecretFile', '/jwt.hex',
        '--JsonRpc.EnabledModules', '[Eth,Net,Web3,TxPool,Debug]',
        '--Merge.Enabled', 'true',
        '--log', 'ERROR',
      ],
      rpcPort,
      enginePort,
      readyMs: 180_000,
      data,
    });
    const stop = client.stop;
    client.stop = async (opts) => {
      await stop(opts);
      fs.rmSync(cfgDir, { recursive: true, force: true });
    };
    return client;
  } catch (e) {
    fs.rmSync(cfgDir, { recursive: true, force: true });
    throw e;
  }
}

function zevmConfig({ rpc, engineRpc, genesis }) {
  return {
    rpc,
    engineRpc,
    mode: {
      trusted: {
        chainId: CHAIN_ID,
        blobBaseFee: '1',
        mining: { type: 'manual' },
        genesis,
        hardfork: {
          homesteadBlock: 0,
          tangerineWhistleBlock: 0,
          spuriousDragonBlock: 0,
          byzantiumBlock: 0,
          constantinopleBlock: 0,
          petersburgBlock: 0,
          istanbulBlock: 0,
          muirGlacierBlock: 0,
          berlinBlock: 0,
          londonBlock: 0,
          arrowGlacierBlock: 0,
          grayGlacierBlock: 0,
          mergeBlock: 0,
          shanghaiTimestamp: 0,
          cancunTimestamp: 0,
          pragueTimestamp: 9223372036854775807,
        },
      },
    },
  };
}

async function startZevmDocker({ genesisPath, jwtPath, rpcPort, enginePort, data }) {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'zevm-bench-zevm-dkr-'));
  const cfgPath = path.join(tmpDir, 'zevm.json');
  const cfg = zevmConfig({
    rpc: { host: '0.0.0.0', port: 8545 },
    engineRpc: { host: '0.0.0.0', port: 8551 },
    genesis: '/genesis.json',
  });
  fs.writeFileSync(cfgPath, JSON.stringify(cfg, null, 2));
  const persist = data.kind === 'volume';
  try {
    const client = await runDockerClient({
      label: 'zevm (docker)',
      name: `bench-zevm-${process.pid}-${rpcPort}`,
      image: IMAGES.zevm,
      runArgs: [
        '-v', `${cfgPath}:/zevm.json:ro`,
        '-v', `${genesisPath}:/genesis.json:ro`,
        '-v', `${jwtPath}:/jwt.hex:ro`,
        ...(persist ? ['-v', `${data.mount}:/data`] : []),
        '-e', 'ZEVM_LOG_LEVEL=err',
      ],
      clientArgs: [
        '--config', '/zevm.json',
        '--authrpc.jwtsecret', '/jwt.hex',
        ...(persist ? ['--datadir', '/data'] : []),
      ],
      rpcPort,
      enginePort,
      readyMs: 120_000,
      data,
    });
    client.isZevm = true;
    const stop = client.stop;
    client.stop = async (opts) => {
      await stop(opts);
      fs.rmSync(tmpDir, { recursive: true, force: true });
    };
    return client;
  } catch (e) {
    fs.rmSync(tmpDir, { recursive: true, force: true });
    throw e;
  }
}

// Aggregate the telemetry rows recorded for one block number (newPayload plus
// any forkchoice replay) into the `{ totalBlocksRecorded, summary }` shape a
// freshly reset `zevm_telemetry` snapshot has.
function blockTelemetry(snapshot, blockNumber) {
  const rows = (snapshot.recentBlocks || []).filter((b) => b.blockNumber === blockNumber);
  const summary = { stagesNs: {}, counters: {} };
  for (const row of rows) {
    for (const group of ['stagesNs', 'counters']) {
      for (const [k, v] of Object.entries(row[group] || {})) summary[group][k] = (summary[group][k] || 0) + v;
    }
  }
  return {
    enabled: snapshot.enabled,
    totalBlocksRecorded: rows.length,
    kinds: rows.map((r) => r.kind),
    summary,
    recentBlocks: rows,
  };
}

function resolveZevmBin(binPath = null) {
  return binPath || args['zevm-bin'] || path.join(ROOT, 'zig-out/bin/zevm');
}

/**
 * SHA-256 of the ZEVM binary under test. Results are only comparable to a
 * release when this matches the release binary, so a missing binary fails the
 * run instead of recording `null`.
 */
function sha256OfFile(filePath) {
  return crypto.createHash('sha256').update(fs.readFileSync(filePath)).digest('hex');
}

async function startZevm({ genesisPath, jwtPath, rpcPort, enginePort, data, profile = false, flatLsm = false, binPath = null }) {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'zevm-bench-zevm-'));
  const cfgPath = path.join(tmpDir, 'zevm.json');
  const tracePath = path.join(RESULTS_DIR, flatLsm ? 'zevm-flat-engine-trace.json' : 'zevm-engine-trace.json');
  const cfg = zevmConfig({
    rpc: { host: '127.0.0.1', port: rpcPort },
    engineRpc: { host: '127.0.0.1', port: enginePort },
    genesis: genesisPath,
  });
  fs.writeFileSync(cfgPath, JSON.stringify(cfg, null, 2));

  const zevmBin = resolveZevmBin(binPath);
  const env = {
    ...process.env,
    ZEVM_LOG_LEVEL: 'err',
    ...(profile ? { ZEVM_PROFILE: '1', ZEVM_TRACE_FILE: tracePath } : {}),
  };
  const proc = spawn(zevmBin, [
    '--config', cfgPath,
    '--authrpc.jwtsecret', jwtPath,
    ...(data.kind === 'host' ? ['--datadir', data.dir] : []),
    ...(flatLsm ? ['--storage-engine', 'flat_lsm', '--cache-mb', String(args['cache-mb'] || 1024)] : []),
  ], { env, stdio: ['ignore', 'pipe', 'pipe'] });

  let stderr = '';
  proc.stderr.on('data', (d) => {
    stderr += d.toString();
    if (stderr.length > 16384) stderr = stderr.slice(-8192);
  });
  proc.stdout.on('data', () => {});
  const exited = new Promise((resolve) => proc.on('exit', resolve));
  try {
    await waitForRpc(rpcPort, 120_000);
  } catch (e) {
    proc.kill('SIGKILL');
    throw new Error(`ZEVM failed to start: ${e.message}\n${stderr.slice(-1000)}`);
  }
  const label = flatLsm
    ? (profile ? 'zevm-flat (profiled)' : 'zevm-flat (FlatDB+LSM)')
    : (profile ? 'zevm (profiled)' : 'zevm (ReleaseFast)');
  return {
    name: label,
    image: null,
    imageId: null,
    rpcPort,
    enginePort,
    data,
    isZevm: true,
    profile,
    tracePath,
    stderrTail: () => stderr.slice(-2000),
    stop: async ({ graceful = false } = {}) => {
      proc.kill('SIGINT');
      await Promise.race([exited, new Promise((r) => setTimeout(r, graceful ? 60_000 : 150))]);
      try { proc.kill('SIGKILL'); } catch {}
      fs.rmSync(tmpDir, { recursive: true, force: true });
    },
  };
}

// --- Phase 1: Seal Canonical ExecutionPayloadV3 Chain Using Geth ---
async function sealWorkloadsWithGeth(genesisPath, jwtPath, cachePath) {
  console.log('[seal] Sealing canonical ExecutionPayloadV3 blocks using Geth 1.17...');
  const rpcPort = await getFreePort();
  const enginePort = await getFreePort();
  const data = createDataLocation('geth');
  const geth = await startGeth({ genesisPath, jwtPath, rpcPort, enginePort, data });
  try {
    const genesisBlock = (await rpcCall(rpcPort, 'eth_getBlockByNumber', ['0x0', false])).result;
    let headHash = genesisBlock.hash;
    let timestamp = 12;
    const batches = buildWorkloadBatches();
    const sealed = [];

    for (const batch of batches) {
      // Submit all txs in parallel batches of 64 to Geth txpool
      for (let i = 0; i < batch.txs.length; i += 64) {
        const chunk = batch.txs.slice(i, i + 64);
        await Promise.all(chunk.map((raw) => rpcCall(rpcPort, 'eth_sendRawTransaction', [raw])));
      }
      // Wait briefly so Geth txpool promotes all submitted transactions to pending
      for (let w = 0; w < 20; w++) {
        const st = (await rpcCall(rpcPort, 'txpool_status', [])).result;
        if (parseInt(st.pending, 16) >= batch.txs.length) break;
        await new Promise((r) => setTimeout(r, 50));
      }
      const parentBeaconRoot = '0x' + keccak256(Buffer.from(`beacon-${timestamp}`)).toString('hex');
      const prevRandao = '0x' + keccak256(Buffer.from(`randao-${timestamp}`)).toString('hex');

      const fcu = (await rpcCall(enginePort, 'engine_forkchoiceUpdatedV3', [
        { headBlockHash: headHash, safeBlockHash: headHash, finalizedBlockHash: headHash },
        {
          timestamp: '0x' + timestamp.toString(16),
          prevRandao,
          suggestedFeeRecipient: FEE_RECIPIENT,
          withdrawals: [],
          parentBeaconBlockRoot: parentBeaconRoot,
        },
      ], JWT_SECRET)).result;

      if (!fcu.payloadId) throw new Error(`Geth did not return payloadId for ${batch.name}: ${JSON.stringify(fcu)}`);

      // Wait before calling engine_getPayloadV3 because Geth's Resolve() stops background
      // payload construction on the first getPayload call; give Geth plenty of time to finish
      // executing heavy compute / uncached precompile blocks before fetching the sealed payload.
      await new Promise((r) => setTimeout(r, 1500));
      const payloadResp = (await rpcCall(enginePort, 'engine_getPayloadV3', [fcu.payloadId], JWT_SECRET)).result;

      const payload = payloadResp.executionPayload;
      if (payload.transactions.length !== batch.txs.length) {
        throw new Error(
          `Geth sealed ${payload.transactions.length}/${batch.txs.length} txs for ${batch.name} (expected full inclusion)`,
        );
      }
      const np = (await rpcCall(enginePort, 'engine_newPayloadV3', [
        payload,
        [],
        parentBeaconRoot,
      ], JWT_SECRET)).result;
      if (np.status !== 'VALID') {
        throw new Error(`Geth rejected its own payload ${batch.name} (block=${payload.blockNumber}, parent=${payload.parentHash}, head=${headHash}, txs=${payload.transactions.length}, gas=${payload.gasUsed}): ${JSON.stringify(np)}`);
      }
      await rpcCall(enginePort, 'engine_forkchoiceUpdatedV3', [
        { headBlockHash: payload.blockHash, safeBlockHash: payload.blockHash, finalizedBlockHash: payload.blockHash },
        null,
      ], JWT_SECRET);
      // Wait for Geth txpool to process the new canonical head before submitting next batch
      for (let w = 0; w < 40; w++) {
        const st = (await rpcCall(rpcPort, 'txpool_status', [])).result;
        if (parseInt(st.pending, 16) === 0 && parseInt(st.queued, 16) === 0) break;
        await new Promise((r) => setTimeout(r, 50));
      }

      const gasUsed = Number(BigInt(payload.gasUsed));
      console.log(
        `  sealed #${Number(BigInt(payload.blockNumber))} ${batch.name.padEnd(26)} txs=${String(payload.transactions.length).padStart(4)}/${batch.txs.length} gas=${(gasUsed / 1e6).toFixed(2)}M stateRoot=${payload.stateRoot.slice(0, 14)}...`,
      );
      sealed.push({
        name: batch.name,
        category: batch.category,
        parentBeaconBlockRoot: parentBeaconRoot,
        payload,
      });
      headHash = payload.blockHash;
      timestamp += 12;
    }

    const bundle = { genesisHash: genesisBlock.hash, genesisStateRoot: genesisBlock.stateRoot, sealed };
    fs.writeFileSync(cachePath, JSON.stringify(bundle));
    return bundle;
  } finally {
    await geth.stop();
    data.destroy();
  }
}

// --- Phase 2: Replay Sealed Chain on a Client ---
const CLIENT_STARTERS = {
  geth: (o) => startGeth(o),
  reth: (o) => startReth(o),
  'reth-durable': (o) => startReth({ ...o, durable: true }),
  'reth-serial': (o) => startReth({ ...o, serial: true }),
  nethermind: (o) => startNethermind(o),
  'zevm-docker': (o) => startZevmDocker(o),
  zevm: (o) => startZevm({ ...o, profile: false, flatLsm: false }),
  'zevm-profile': (o) => startZevm({ ...o, profile: true, flatLsm: false }),
  'zevm-flat': (o) => startZevm({ ...o, profile: false, flatLsm: true }),
  'zevm-flat-profile': (o) => startZevm({ ...o, profile: true, flatLsm: true }),
};

// Where a run's state lives, for the `storage` label on every result row.
function storageLabel(clientKey) {
  if (isFlatZevmKey(clientKey)) return 'on-disk';
  if (STORAGE === 'ram' && clientKey.startsWith('zevm')) return 'in-ram';
  return 'on-disk';
}

async function launchClient(clientKey, genesisPath, jwtPath, data, fresh) {
  const starter = CLIENT_STARTERS[clientKey];
  if (!starter) throw new Error(`Unknown client: ${clientKey}`);
  const rpcPort = await getFreePort();
  const enginePort = await getFreePort();
  const t0 = process.hrtime.bigint();
  const client = await starter({ genesisPath, jwtPath, rpcPort, enginePort, data, fresh });
  client.readyMs = Number(process.hrtime.bigint() - t0) / 1e6;
  return client;
}

async function importBlock(client, item) {
  const np = await rpcCall(client.enginePort, 'engine_newPayloadV3', [
    item.payload,
    [],
    item.parentBeaconBlockRoot,
  ], JWT_SECRET);
  if (np.result.status !== 'VALID') {
    throw new Error(`${client.name} returned ${JSON.stringify(np.result)} on ${item.name}`);
  }
  const fcu = await rpcCall(client.enginePort, 'engine_forkchoiceUpdatedV3', [
    {
      headBlockHash: item.payload.blockHash,
      safeBlockHash: item.payload.blockHash,
      finalizedBlockHash: item.payload.blockHash,
    },
    null,
  ], JWT_SECRET);
  if (fcu.result.payloadStatus?.status !== 'VALID') {
    throw new Error(`${client.name} FCU failed on ${item.name}: ${JSON.stringify(fcu.result)}`);
  }
  return { npMs: np.dtMs, fcuMs: fcu.dtMs };
}

// Polls until the canonical head is `payload`. Reth applies forkchoice asynchronously.
async function assertHead(client, payload, what) {
  let head = null;
  for (let i = 0; i < 100; i++) {
    head = (await rpcCall(client.rpcPort, 'eth_getBlockByNumber', ['latest', false])).result;
    if (head.hash === payload.blockHash) break;
    await new Promise((r) => setTimeout(r, 50));
  }
  if (head.hash !== payload.blockHash || head.stateRoot !== payload.stateRoot) {
    throw new Error(
      `${client.name} ${what}: head ${head.number} ${head.hash} (stateRoot ${head.stateRoot}) != ` +
        `sealed ${payload.blockNumber} ${payload.blockHash} (stateRoot ${payload.stateRoot})`,
    );
  }
}

// Stops the client gracefully, drops the Linux page cache, restarts it on the same data location, and
// re-imports whatever the client did not keep. Returns the restarted client and the restart record.
async function restartClient(clientKey, client, genesisPath, jwtPath, bundle, importedCount) {
  const data = client.data;
  const tStop = process.hrtime.bigint();
  await client.stop({ graceful: true });
  const stopMs = Number(process.hrtime.bigint() - tStop) / 1e6;
  const dataBytes = dataLocationBytes(data);
  const pageCacheDropped = data.kind === 'volume' ? dropLinuxPageCache() : false;

  const restarted = await launchClient(clientKey, genesisPath, jwtPath, data, false);
  const expected = bundle.sealed[importedCount - 1].payload;
  const head = (await rpcCall(restarted.rpcPort, 'eth_getBlockByNumber', ['latest', false])).result;
  const headNumber = Number(BigInt(head.number));
  if (headNumber > importedCount || head.hash !== bundle.sealed[headNumber - 1]?.payload.blockHash) {
    throw new Error(`${restarted.name} restarted on a head that is not in the sealed chain: ${head.number} ${head.hash}`);
  }
  // Blocks the client accepted as VALID but did not have after a graceful restart.
  const blocksLost = importedCount - headNumber;
  const tRecover = process.hrtime.bigint();
  for (let i = headNumber; i < importedCount; i++) await importBlock(restarted, bundle.sealed[i]);
  const recoveryMs = Number(process.hrtime.bigint() - tRecover) / 1e6;
  await assertHead(restarted, expected, 'after restart');
  return {
    client: restarted,
    restart: {
      afterBlock: RESTART_AFTER,
      stopMs,
      dataBytes,
      pageCacheDropped,
      readyMs: restarted.readyMs,
      headAfterRestart: headNumber,
      expectedHead: importedCount,
      blocksLost,
      recoveryMs,
    },
  };
}

// Waits for a quiet machine. Returns how long it waited and whether the limit was met.
async function waitForLoad() {
  if (MAX_LOAD == null) return { limit: null, waitedSecs: 0, met: null };
  const t0 = Date.now();
  while (os.loadavg()[0] >= MAX_LOAD && (Date.now() - t0) / 1000 < LOAD_WAIT_SECS) {
    await new Promise((r) => setTimeout(r, 5_000));
  }
  return { limit: MAX_LOAD, waitedSecs: Math.round((Date.now() - t0) / 1000), met: os.loadavg()[0] < MAX_LOAD };
}

async function benchmarkClient(clientKey, genesisPath, jwtPath, bundle) {
  const loadGate = await waitForLoad();
  const data = createDataLocation(clientKey);
  const loadStart = os.loadavg();
  let client = null;
  try {
    client = await launchClient(clientKey, genesisPath, jwtPath, data, true);
    const firstReadyMs = client.readyMs;
    // Verify genesis hash agrees 100%!
    const gen = (await rpcCall(client.rpcPort, 'eth_getBlockByNumber', ['0x0', false])).result;
    if (gen.hash !== bundle.genesisHash) {
      const failArt = writeCrossClientFailureArtifact(path.join(RESULTS_DIR, 'artifacts'), {
        client: client.name,
        clientKey,
        workload: 'genesis',
        category: 'genesis_hash_mismatch',
        reason: `Genesis hash mismatch on ${client.name}`,
        expected: { genesisHash: bundle.genesisHash, stateRoot: bundle.genesisStateRoot },
        actual: { genesisHash: gen.hash, stateRoot: gen.stateRoot },
        reproCmd: `node bench/cross-client/engine_gas_bench.mjs --clients=${clientKey} --storage=${STORAGE}`,
      });
      throw new Error(
        `Genesis hash mismatch on ${client.name}!\n  expected: ${bundle.genesisHash} (stateRoot ${bundle.genesisStateRoot})\n  got:      ${gen.hash} (stateRoot ${gen.stateRoot})\n  debug artifact: ${failArt.jsonPath}`,
      );
    }
    let clientVersion = null;
    try {
      clientVersion = (await rpcCall(client.rpcPort, 'web3_clientVersion', [])).result;
    } catch {}

    const results = [];
    let restart = null;
    // Nodes started from an external genesis refuse dev mutators such as
    // zevm_resetTelemetry. Without a reset, per-block telemetry comes from the
    // `recentBlocks` ring filtered by block number (see blockTelemetry).
    let canResetTelemetry = client.profile;
    for (const [index, item] of bundle.sealed.entries()) {
      if (canResetTelemetry) {
        try {
          await rpcCall(client.rpcPort, 'zevm_resetTelemetry', []);
        } catch {
          canResetTelemetry = false;
        }
      }

      let imported;
      try {
        imported = await importBlock(client, item);
      } catch (e) {
        const tail = client.stderrTail ? client.stderrTail() : '';
        const failArt = writeCrossClientFailureArtifact(path.join(RESULTS_DIR, 'artifacts'), {
          client: client.name,
          clientKey,
          workload: item.name,
          category: 'payload_import_failure',
          reason: e.message,
          expected: {
            blockNumber: item.payload.blockNumber,
            blockHash: item.payload.blockHash,
            stateRoot: item.payload.stateRoot,
            receiptsRoot: item.payload.receiptsRoot,
            gasUsed: item.payload.gasUsed,
            txCount: item.payload.transactions.length,
          },
          actual: { error: e.message, stderrTail: tail.slice(-4000) },
          reproCmd: `node bench/cross-client/engine_gas_bench.mjs --clients=${clientKey} --storage=${STORAGE}`,
        });
        throw new Error(`${client.name} failed on ${item.name}: ${e.message}\nDebug artifact: ${failArt.jsonPath}${tail ? `\nSTDERR:\n${tail}` : ''}`);
      }
      const { npMs, fcuMs } = imported;
      const gasUsed = Number(BigInt(item.payload.gasUsed));
      const totalMs = npMs + fcuMs;
      let telemetry = null;
      if (client.profile) {
        const snapshot = (await rpcCall(client.rpcPort, 'zevm_telemetry', [])).result;
        telemetry = canResetTelemetry ? snapshot : blockTelemetry(snapshot, Number(BigInt(item.payload.blockNumber)));
      }

      results.push({
        name: item.name,
        category: item.category,
        storage: storageLabel(clientKey),
        phase: restart ? 'post-restart' : 'pre-restart',
        txCount: item.payload.transactions.length,
        gasUsed,
        newPayloadMs: npMs,
        fcuMs,
        totalMs,
        newPayloadMgasS: gasUsed / (npMs * 1000),
        endToEndMgasS: gasUsed / (totalMs * 1000),
        telemetry,
      });

      if (RESTART_AFTER === item.name) {
        const profile = client.profile;
        const out = await restartClient(clientKey, client, genesisPath, jwtPath, bundle, index + 1);
        client = out.client;
        restart = out.restart;
        canResetTelemetry = profile;
      }
    }
    if (RESTART_AFTER && !restart) throw new Error(`--restart-after=${RESTART_AFTER} matches no workload`);

    // 100% consensus agreement: the client's canonical head is the last sealed block, with its state root.
    await assertHead(client, bundle.sealed[bundle.sealed.length - 1].payload, 'final head');

    // Phase 3: Flood-style JSON-RPC benchmark against the populated chain
    const rpcBench = {};
    if (!client.profile && RPC_SECS > 0) {
      const erc20CallData = '0x70a08231' + addrWordHex(SENDERS[0].address);
      const rpcWorkloads = [
        { name: 'eth_chainId', method: 'eth_chainId', params: [] },
        { name: 'eth_getBalance', method: 'eth_getBalance', params: [SENDERS[0].address, 'latest'] },
        { name: 'eth_call_erc20_balanceOf', method: 'eth_call', params: [{ to: CONTRACT_ERC20, data: erc20CallData }, 'latest'] },
        { name: 'eth_getBlockByNumber', method: 'eth_getBlockByNumber', params: ['latest', false] },
        { name: 'eth_getLogs_erc20', method: 'eth_getLogs', params: [{ fromBlock: '0x1', toBlock: 'latest', address: CONTRACT_ERC20 }] },
      ];
      for (const w of rpcWorkloads) {
        rpcBench[w.name] = await floodRpc(client.rpcPort, w.method, w.params, 8, RPC_SECS);
      }
    }

    return {
      client: client.name,
      key: clientKey,
      storage: storageLabel(clientKey),
      dataLocation: data.kind,
      clientVersion,
      image: client.image,
      imageId: client.imageId,
      firstReadyMs,
      restart,
      finalDataBytes: STORAGE === 'disk' ? dataLocationBytes(data) : null,
      consensus: {
        genesisHash: bundle.genesisHash,
        validPayloads: bundle.sealed.length,
        headHash: bundle.sealed[bundle.sealed.length - 1].payload.blockHash,
        headStateRoot: bundle.sealed[bundle.sealed.length - 1].payload.stateRoot,
      },
      loadavg: { start: loadStart, end: os.loadavg(), gate: loadGate },
      blocks: results,
      rpc: rpcBench,
    };
  } finally {
    if (client) await client.stop();
    data.destroy();
  }
}

async function floodRpc(port, method, params, concurrency, seconds) {
  const payload = JSON.stringify({ jsonrpc: '2.0', id: 1, method, params });
  const reqBuf = Buffer.from(
    `POST / HTTP/1.1\r\nHost: 127.0.0.1:${port}\r\nContent-Type: application/json\r\nContent-Length: ${Buffer.byteLength(payload)}\r\nConnection: keep-alive\r\n\r\n${payload}`,
  );
  // Warmup 10 requests and validate response payload once before raw TCP flood
  for (let i = 0; i < 10; i++) await rpcCall(port, method, params);

  const endAt = Date.now() + seconds * 1000;
  let total = 0;
  const latenciesUs = [];

  function worker() {
    return new Promise((resolve, reject) => {
      const sock = net.createConnection({ host: '127.0.0.1', port }, () => {
        sock.setNoDelay(true);
        let buf = '';
        let reqStart = process.hrtime.bigint();
        sock.on('data', (chunk) => {
          buf += chunk.toString('latin1');
          while (true) {
            const hdrEnd = buf.indexOf('\r\n\r\n');
            if (hdrEnd === -1) break;
            const header = buf.slice(0, hdrEnd);
            if (!header.startsWith('HTTP/1.1 200') && !header.startsWith('HTTP/1.0 200')) {
              sock.destroy();
              return reject(new Error(`floodRpc non-200 on ${method}: ${header.slice(0, 120)}`));
            }
            const m = /content-length:\s*(\d+)/i.exec(header);
            if (!m) {
              sock.destroy();
              return reject(new Error(`floodRpc missing content-length on ${method}`));
            }
            const cl = Number(m[1]);
            const frameLen = hdrEnd + 4 + cl;
            if (buf.length < frameLen) break;
            buf = buf.slice(frameLen);
            const us = Number(process.hrtime.bigint() - reqStart) / 1000;
            latenciesUs.push(us);
            total++;
            if (Date.now() < endAt) {
              reqStart = process.hrtime.bigint();
              sock.write(reqBuf);
            } else {
              sock.end();
              resolve();
              return;
            }
          }
        });
        sock.write(reqBuf);
      });
      sock.on('error', reject);
    });
  }

  const tStart = process.hrtime.bigint();
  await Promise.all(Array.from({ length: concurrency }, worker));
  const elapsedS = Number(process.hrtime.bigint() - tStart) / 1e9;
  latenciesUs.sort((a, b) => a - b);
  return {
    rps: Math.round(total / elapsedS),
    p50Us: Math.round(latenciesUs[Math.floor(latenciesUs.length * 0.5)] || 0),
    p95Us: Math.round(latenciesUs[Math.floor(latenciesUs.length * 0.95)] || 0),
    count: total,
  };
}

function median(values) {
  const sorted = [...values].sort((a, b) => a - b);
  const mid = Math.floor(sorted.length / 2);
  return sorted.length % 2 === 1 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2;
}

function spread(values) {
  return { median: median(values), min: Math.min(...values), max: Math.max(...values), samples: values };
}

// Medians across rounds, with min/max/samples kept beside them so the spread is visible.
function aggregateRounds(rounds) {
  const base = rounds[0];
  const blocks = base.blocks.map((b, idx) => {
    const np = spread(rounds.map((r) => r.blocks[idx].newPayloadMs));
    const fcu = spread(rounds.map((r) => r.blocks[idx].fcuMs));
    const total = spread(rounds.map((r) => r.blocks[idx].totalMs));
    return {
      ...b,
      newPayloadMs: np.median,
      fcuMs: fcu.median,
      totalMs: total.median,
      newPayloadMgasS: b.gasUsed / (np.median * 1000),
      endToEndMgasS: b.gasUsed / (total.median * 1000),
      rounds: rounds.length,
      newPayloadMsSpread: np,
      fcuMsSpread: fcu,
      totalMsSpread: total,
    };
  });
  const rpc = {};
  for (const name of Object.keys(base.rpc)) {
    const rps = spread(rounds.map((r) => r.rpc[name].rps));
    const p50 = spread(rounds.map((r) => r.rpc[name].p50Us));
    const p95 = spread(rounds.map((r) => r.rpc[name].p95Us));
    rpc[name] = { ...base.rpc[name], rps: Math.round(rps.median), p50Us: p50.median, p95Us: p95.median, rpsSpread: rps };
  }
  const restart = base.restart && {
    ...base.restart,
    stopMs: median(rounds.map((r) => r.restart.stopMs)),
    readyMs: median(rounds.map((r) => r.restart.readyMs)),
    recoveryMs: median(rounds.map((r) => r.restart.recoveryMs)),
    readyMsSpread: spread(rounds.map((r) => r.restart.readyMs)),
    blocksLostSamples: rounds.map((r) => r.restart.blocksLost),
  };
  return {
    ...base,
    blocks,
    rpc,
    restart,
    rounds: rounds.length,
    firstReadyMs: median(rounds.map((r) => r.firstReadyMs)),
    loadavg: rounds.map((r) => r.loadavg),
  };
}

// --- Main ---
async function main() {
  const suffix = (EXTRA_ACCOUNTS > 0 ? `_acct${EXTRA_ACCOUNTS}` : '') +
    (EXTRA_HOLDERS > 0 ? `_hold${EXTRA_HOLDERS}` : '') +
    (COLD_WORKLOADS ? '_cold' : '');
  const outSuffix = suffix + (STORAGE === 'disk' ? '_disk' : '');
  const genesisPath = path.join(CACHE_DIR, `genesis${suffix}.json`);
  const jwtPath = path.join(CACHE_DIR, 'jwt.hex');
  const cachePath = path.join(CACHE_DIR, `sealed_payloads${suffix}.json`);

  const genesis = buildGenesis();
  fs.writeFileSync(genesisPath, JSON.stringify(genesis, null, 2));
  fs.writeFileSync(jwtPath, JWT_SECRET);

  const bundle = (!RESEAL && fs.existsSync(cachePath))
    ? JSON.parse(fs.readFileSync(cachePath, 'utf8'))
    : await sealWorkloadsWithGeth(genesisPath, jwtPath, cachePath);

  console.log(`\n=== Cross-Client Ethereum Engine API Gas-Benchmark ===`);
  console.log(`Genesis: ${bundle.genesisHash} | Workloads: ${bundle.sealed.length - 1} measured blocks | Clients: ${CLIENTS.join(', ')}\n`);

  const loadavgStart = os.loadavg();
  console.log(`Storage mode: ${STORAGE}${RESTART_AFTER ? ` | restart after ${RESTART_AFTER}` : ''} | rounds: ${ROUNDS} | load average: ${loadavgStart.map((v) => v.toFixed(2)).join(' ')}`);
  const allRuns = [];
  for (const key of CLIENTS) {
    const clientRounds = ROUNDS;
    const roundResults = [];
    for (let r = 0; r < clientRounds; r++) {
      console.log(`[run] Benchmarking ${key}${clientRounds > 1 ? ` (round ${r + 1}/${clientRounds})` : ''}...`);
      roundResults.push(await benchmarkClient(key, genesisPath, jwtPath, bundle));
    }
    allRuns.push(aggregateRounds(roundResults));
  }

  // Print Engine API MGas/s Comparison Table
  const measuredNames = bundle.sealed.slice(1).map((b) => b.name);
  const nonProfile = allRuns.filter((r) => !r.key.endsWith('-profile'));
  console.log('\n### Engine API `engine_newPayloadV3` Throughput (MGas/s — higher is better)');
  console.log('| Workload | Gas | Txs | ' + nonProfile.map((r) => `${r.client} (newPayload)`).join(' | ') + ' | ' + nonProfile.map((r) => `${r.client} (NP+FCU)`).join(' | ') + ' |');
  console.log('|---|---:|---:|' + nonProfile.map(() => '---:').join('|') + '|' + nonProfile.map(() => '---:').join('|') + '|');
  for (const name of nonProfile.length > 0 ? measuredNames : []) {
    const sample = nonProfile[0].blocks.find((b) => b.name === name);
    const npCols = nonProfile.map((r) => {
      const b = r.blocks.find((x) => x.name === name);
      return `${b.newPayloadMgasS.toFixed(1)} MGas/s (${b.newPayloadMs.toFixed(1)}ms)`;
    });
    const totCols = nonProfile.map((r) => {
      const b = r.blocks.find((x) => x.name === name);
      return `${b.endToEndMgasS.toFixed(1)} MGas/s (${b.totalMs.toFixed(1)}ms)`;
    });
    console.log(`| \`${name}\` | ${(sample.gasUsed / 1e6).toFixed(1)}M | ${sample.txCount} | ${npCols.join(' | ')} | ${totCols.join(' | ')} |`);
  }

  // Print ZEVM Per-Stage Telemetry Breakdown!
  const profRun = allRuns.find((r) => r.key === 'zevm-profile');
  if (profRun) {
    console.log('\n### ZEVM Per-Stage Execution Breakdown (`zevm_telemetry` — % of total block time)');
    console.log('| Workload | Total (ms) | Replay% | Decode% | SigRec% | EVM% | Host% | RcptRoot% | StorTrie% | StateTrie% | Validate% | Persist% | BlocksExec | EVM Reuse |');
    console.log('|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|');
    for (const b of profRun.blocks.slice(1)) {
      const s = b.telemetry?.summary?.stagesNs;
      const c = b.telemetry?.summary?.counters;
      if (!s || s.total === 0) continue;
      const pct = (v) => ((v * 100) / s.total).toFixed(1) + '%';
      const blocksExec = b.telemetry.totalBlocksRecorded;
      console.log(
        `| \`${b.name}\` | ${(s.total / 1e6).toFixed(2)} | ${pct(s.stateReplay)} | ${pct(s.txDecode)} | ${pct(s.sigRecovery)} | ${pct(s.evmExec)} | ${pct(s.hostState)} | ${pct(s.receiptsRoot)} | ${pct(s.storageRoots)} | ${pct(s.stateRoot)} | ${pct(s.txsRoot)} | ${pct(s.persist)} | ${blocksExec} | ${c.evmReused}/${c.evmCreated + c.evmReused} |`,
      );
    }
  }

  // Print Flood RPC Table
  if (RPC_SECS > 0 && nonProfile.some((r) => Object.keys(r.rpc).length > 0)) {
    const rpcNames = Object.keys(nonProfile[0].rpc);
    console.log(`\n### JSON-RPC Concurrent Load (8 keep-alive workers, ${RPC_SECS}s each — RPS / p50)`);
    console.log('| Method | ' + nonProfile.map((r) => r.client).join(' | ') + ' |');
    console.log('|---|' + nonProfile.map(() => '---:').join('|') + '|');
    for (const m of rpcNames) {
      const cols = nonProfile.map((r) => {
        const s = r.rpc[m];
        return s ? `${s.rps.toLocaleString()} RPS (${s.p50Us}µs)` : '-';
      });
      console.log(`| \`${m}\` | ${cols.join(' | ')} |`);
    }
  }

  const outPath = args.out
    ? path.resolve(args.out)
    : path.join(RESULTS_DIR, `cross-client${outSuffix}-latest.json`);
  const workloadBytecodeDebug = analyzeGenesisContracts(genesis);
  // `zevm-docker` runs the image's binary, not the host binary hashed here.
  const ranHostZevm = CLIENTS.some((name) => name.startsWith('zevm') && name !== 'zevm-docker');
  const zevmBinarySha256 = ranHostZevm ? sha256OfFile(resolveZevmBin()) : null;
  const fullOutput = {
    timestamp: new Date().toISOString(),
    arch: os.arch(),
    platform: os.platform(),
    cpus: os.cpus().length,
    cpuModel: os.cpus()[0]?.model ?? null,
    networkMode: USE_HOST_NETWORK ? 'host-loopback' : 'published-port-proxy',
    zevmBinarySha256,
    storageMode: STORAGE,
    restartAfter: RESTART_AFTER,
    rounds: ROUNDS,
    extraAccounts: EXTRA_ACCOUNTS,
    extraHolders: EXTRA_HOLDERS,
    coldWorkloads: COLD_WORKLOADS,
    genesisHash: bundle.genesisHash,
    loadavgStart,
    loadavgEnd: os.loadavg(),
    workloadBytecodeDebug,
    runs: allRuns,
  };
  fs.writeFileSync(outPath, JSON.stringify(fullOutput, null, 2));
  const debugReport = analyzeCrossClientResult(fullOutput, { genesis });
  const debugArtifacts = writeCrossClientDebugArtifacts(path.join(RESULTS_DIR, 'artifacts'), debugReport);
  console.log(`\nSaved full results to ${outPath}`);
  console.log(`Saved agent debug artifacts to ${debugArtifacts.jsonPath} (${debugReport.issues.length} flagged issues, llms.txt at ${debugArtifacts.llmsPath})`);
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
