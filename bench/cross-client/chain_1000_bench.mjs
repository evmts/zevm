#!/usr/bin/env node
// Reproducible 1,000-Block Consecutive Real-Workload Execution Benchmark
// Compares ZEVM (flat_lsm), Nethermind, Reth, and Geth on 1,000 consecutive
// mixed-workload Ethereum ExecutionPayloadV3 blocks (~15-25M gas/block,
// 10,000-account genesis prestate, on-disk persistence, 0-diff stateRoot checks).
//
// Usage:
//   node bench/cross-client/chain_1000_bench.mjs \
//     --blocks=1000 --accounts=10000 --holders=2000 \
//     --clients=zevm-flat,nethermind,reth,geth \
//     [--reseal] [--out=bench/.results/chain-1000-results.json]
//
// Fixed arrival interval (opt-in): block i is due i * N ms after the replay
// starts, whether or not the client has caught up. See README.md:
//   node bench/cross-client/chain_1000_bench.mjs --arrival-ms=20
//
// Crash-recovery check (ZEVM only, scratch datadir, no containers needed once
// the sealed chain is cached). Imports blocks with finality lagging head as on
// Mainnet, SIGKILLs the node, restarts it on the same datadir, and requires
// forkchoiceUpdated to the pre-crash head to answer VALID with no peer:
//   node bench/cross-client/chain_1000_bench.mjs --crash-recovery=true \
//     [--crash-at=300] [--zevm-bin=<path>] [--out=<path>]

import { spawn, execFileSync } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import zlib from 'node:zlib';
import { parseArrivalMs, percentile, replayInOrder, summarizeArrivals } from './arrival_schedule.mjs';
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

/** Fixed arrival interval in ms, or null for the default unpaced replay. */
const ARRIVAL_MS = parseArrivalMs(args['arrival-ms']);
if (ARRIVAL_MS !== null && (args['crash-recovery'] === 'true' || args['seal-only'] === 'true')) {
  throw new Error('--arrival-ms only applies to the client replay, not to --crash-recovery or --seal-only');
}
const NUM_BLOCKS = Math.max(10, Number(args.blocks || 1000));
const EXTRA_ACCOUNTS = Math.max(0, Number(args.accounts || 10000));
const EXTRA_HOLDERS = Math.min(Math.max(0, Number(args.holders || 2000)), EXTRA_ACCOUNTS);
const CLIENTS = args['seal-only'] === 'true'
  ? []
  : (args.clients || 'zevm-flat,nethermind,reth,geth').split(',').filter(Boolean);
const RESEAL = args.reseal === 'true';
const CACHE_MB = Number(args['cache-mb'] || 2048);
const OUT_PATH = args.out
  ? path.resolve(args.out)
  : path.join(RESULTS_DIR, `chain-${NUM_BLOCKS}${ARRIVAL_MS === null ? '' : `-arrival-${ARRIVAL_MS}ms`}-results.json`);

const CHAIN_ID = 31337;
const GAS_LIMIT = 60_000_000;
const JWT_SECRET = '7365637265747365637265747365637265747365637265747365637265747365';

const CONTRACT_COMPUTE = '0x0000000000000000000000000000000000001001';
const CONTRACT_ERC20 = '0x0000000000000000000000000000000000001002';
const CONTRACT_STORAGE = '0x0000000000000000000000000000000000001003';
const CONTRACT_PRECOMPILE = '0x0000000000000000000000000000000000001004';
const FEE_RECIPIENT = '0x000000000000000000000000000000000000fee1';

const IMAGES = {
  geth: args['geth-image'] || 'docker.io/ethereum/client-go:latest',
  reth: args['reth-image'] || 'ghcr.io/paradigmxyz/reth:latest',
  nethermind: args['nethermind-image'] || 'docker.io/nethermind/nethermind:latest',
};

function detectContainerRuntime() {
  const explicit = args['container-bin'] || process.env.CONTAINER_RUNTIME;
  if (explicit) return explicit;
  for (const bin of ['podman', 'docker']) {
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
  if (args['podman-root'] || process.env.PODMAN_ROOT) {
    CONTAINER_PREFIX_ARGS.push('--root', args['podman-root'] || process.env.PODMAN_ROOT);
  }
  if (args['podman-runroot'] || process.env.PODMAN_RUNROOT) {
    CONTAINER_PREFIX_ARGS.push('--runroot', args['podman-runroot'] || process.env.PODMAN_RUNROOT);
  }
}
function containerExec(subArgs, opts) {
  return execFileSync(CONTAINER_BIN, [...CONTAINER_PREFIX_ARGS, ...subArgs], opts);
}
function containerSpawn(subArgs, opts) {
  return spawn(CONTAINER_BIN, [...CONTAINER_PREFIX_ARGS, ...subArgs], opts);
}

// 64 deterministic active senders with large balances
const SENDERS = Array.from({ length: 64 }, (_, i) => {
  const privKey = BigInt(i + 1) * 0x10001n + 0xabcdef123456n;
  return { privKey, address: privKeyToAddress(privKey) };
});

function bloatAddress(i) {
  return '0x' + (BigInt(0x10000000) + BigInt(i)).toString(16).padStart(40, '0');
}

function buildGenesis() {
  const alloc = {};
  const erc20Storage = {};
  const initBal = '0x' + (100_000n * 10n ** 18n).toString(16);
  const initTokenBal = '0x' + (10_000_000n * 10n ** 18n).toString(16).padStart(64, '0');

  for (const s of SENDERS) {
    alloc[s.address.slice(2)] = { balance: initBal };
    erc20Storage['0x' + addrWordHex(s.address)] = initTokenBal;
  }
  for (let i = 0; i < EXTRA_ACCOUNTS; i++) {
    const addr = (BigInt(0x10000000) + BigInt(i)).toString(16).padStart(40, '0');
    alloc[addr] = { balance: '0xde0b6b3a7640000' };
    if (i < EXTRA_HOLDERS) {
      erc20Storage['0x' + addrWordHex('0x' + addr)] = initTokenBal;
    }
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

// Deterministic 20-block rotating schedule approximating real Ethereum Mainnet traffic mix:
//   8/20 (40%) defi_erc20       - ERC-20 transfers across hot senders & cold prestate holders (~15M gas, 384 txs)
//   5/20 (25%) eth_transfers    - ETH transfers across senders & prestate accounts (~16.1M gas, 768 txs)
//   3/20 (15%) mixed_mainnet    - Combined ERC-20 + ETH + cold SSTORE + compute + precompile (~19M gas, 256 txs)
//   2/20 (10%) state_expansion  - Brand-new non-zero SSTORE slots growing the trie continuously (~18M gas, 8 txs)
//   1/20 ( 5%) evm_compute      - KECCAK256 + 256-bit ALU compute loops (~20M gas, 8 txs)
//   1/20 ( 5%) precompile_mix   - Rotating distinct ECRECOVER / MODEXP-256 / BN254 ecMul (~13M gas, 8 txs)
const SCHEDULE_20 = [
  'defi_erc20', 'eth_transfers', 'mixed_mainnet', 'defi_erc20', 'state_expansion',
  'defi_erc20', 'eth_transfers', 'defi_erc20', 'mixed_mainnet', 'evm_compute',
  'defi_erc20', 'eth_transfers', 'defi_erc20', 'state_expansion', 'eth_transfers',
  'mixed_mainnet', 'defi_erc20', 'eth_transfers', 'defi_erc20', 'precompile_mix',
];

function buildBlockTransactions(blockIndex, nonces) {
  const category = SCHEDULE_20[blockIndex % SCHEDULE_20.length];
  const sign = (senderIdx, { to, value = 0n, data = '0x', gasLimit }) => {
    const nonce = nonces[senderIdx]++;
    return signEip1559Tx({
      chainId: CHAIN_ID,
      nonce,
      maxPriorityFeePerGas: 1_000_000_000n,
      maxFeePerGas: 50_000_000_000n,
      gasLimit,
      to,
      value,
      data,
      privKey: SENDERS[senderIdx].privKey,
    });
  };

  const txs = [];
  if (category === 'defi_erc20') {
    // 384 ERC-20 transfers (~14-18M gas); mix of hot senders and prestate holders
    for (let i = 0; i < 384; i++) {
      const fromIdx = (i + blockIndex) % 64;
      const useHolder = EXTRA_HOLDERS > 0 && (i % 3 === 0);
      const toAddr = useHolder
        ? bloatAddress((blockIndex * 131 + i * 7) % EXTRA_HOLDERS)
        : SENDERS[(fromIdx + 1 + (i % 13)) % 64].address;
      const data = '0xa9059cbb' + addrWordHex(toAddr) + u256Hex(1000 + blockIndex * 10 + i);
      txs.push(sign(fromIdx, { to: CONTRACT_ERC20, data, gasLimit: 80_000 }));
    }
  } else if (category === 'eth_transfers') {
    // 768 ETH transfers (~16.1M gas); 50% hot EOAs, 50% prestate accounts (tests trie depth)
    for (let i = 0; i < 768; i++) {
      const fromIdx = (i + blockIndex) % 64;
      const toAddr = (EXTRA_ACCOUNTS > 0 && (i % 2 === 0))
        ? bloatAddress((blockIndex * 389 + i * 11) % EXTRA_ACCOUNTS)
        : SENDERS[(fromIdx + 7 + (i % 19)) % 64].address;
      txs.push(sign(fromIdx, { to: toAddr, value: 1000n + BigInt(i), gasLimit: 21_000 }));
    }
  } else if (category === 'mixed_mainnet') {
    // Realistic mixed block: 160 ERC-20 + 80 ETH + 4 cold storage + 2 compute + 2 precompiles
    for (let i = 0; i < 160; i++) {
      const fromIdx = (i + blockIndex) % 64;
      const toAddr = EXTRA_HOLDERS > 0 && (i % 4 === 0)
        ? bloatAddress((blockIndex * 97 + i * 5) % EXTRA_HOLDERS)
        : SENDERS[(fromIdx + 3) % 64].address;
      const data = '0xa9059cbb' + addrWordHex(toAddr) + u256Hex(500 + i);
      txs.push(sign(fromIdx, { to: CONTRACT_ERC20, data, gasLimit: 80_000 }));
    }
    for (let i = 0; i < 80; i++) {
      const fromIdx = (i + blockIndex) % 64;
      const toAddr = EXTRA_ACCOUNTS > 0
        ? bloatAddress((blockIndex * 211 + i * 13) % EXTRA_ACCOUNTS)
        : SENDERS[(fromIdx + 9) % 64].address;
      txs.push(sign(fromIdx, { to: toAddr, value: 777n, gasLimit: 21_000 }));
    }
    for (let i = 0; i < 4; i++) {
      const startSlot = 1_000_000 + blockIndex * 1000 + i * 60;
      const data = '0x' + u256Hex(startSlot) + u256Hex(60);
      txs.push(sign((blockIndex + i) % 64, { to: CONTRACT_STORAGE, data, gasLimit: 2_000_000 }));
    }
    for (let i = 0; i < 2; i++) {
      const data = '0x' + u256Hex(12_000);
      txs.push(sign((blockIndex + 8 + i) % 64, { to: CONTRACT_COMPUTE, data, gasLimit: 3_000_000 }));
    }
    {
      const hash = keccak256(Buffer.from(`chain1k-mix-ec-${blockIndex}`));
      const { r, s, yParity } = signDigest(SENDERS[blockIndex % 64].privKey, hash);
      const inp = hash.toString('hex') + u256Hex(27 + yParity) + u256Hex(r) + u256Hex(s);
      const data = '0x' + u256Hex(1) + u256Hex(200) + u256Hex(0) + inp;
      txs.push(sign((blockIndex + 16) % 64, { to: CONTRACT_PRECOMPILE, data, gasLimit: 2_000_000 }));
    }
    {
      const scalar = BigInt('0x123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef1') + BigInt(blockIndex) * 7777n;
      const inp = u256Hex(1) + u256Hex(2) + u256Hex(scalar);
      const data = '0x' + u256Hex(7) + u256Hex(100) + u256Hex(64) + inp;
      txs.push(sign((blockIndex + 17) % 64, { to: CONTRACT_PRECOMPILE, data, gasLimit: 2_000_000 }));
    }
  } else if (category === 'state_expansion') {
    // 800 brand-new non-zero SSTORE slots (~18M gas) growing state persistently
    for (let i = 0; i < 8; i++) {
      const startSlot = 10_000_000 + blockIndex * 1000 + i * 100;
      const data = '0x' + u256Hex(startSlot) + u256Hex(100);
      txs.push(sign((blockIndex + i) % 64, { to: CONTRACT_STORAGE, data, gasLimit: 3_000_000 }));
    }
  } else if (category === 'evm_compute') {
    // 8 KECCAK256 + 256-bit ALU tight loops (~20M gas)
    const data = '0x' + u256Hex(18_000);
    for (let i = 0; i < 8; i++) {
      txs.push(sign((blockIndex + i) % 64, { to: CONTRACT_COMPUTE, data, gasLimit: 4_000_000 }));
    }
  } else if (category === 'precompile_mix') {
    // Rotate ECRECOVER (3 txs), MODEXP-256 (3 txs), BN254 ecMul (2 txs) — all unique mutated inputs!
    for (let i = 0; i < 3; i++) {
      const hash = keccak256(Buffer.from(`chain1k-ec-${blockIndex}-${i}`));
      const { r, s, yParity } = signDigest(SENDERS[(blockIndex + i) % 64].privKey, hash);
      const inp = hash.toString('hex') + u256Hex(27 + yParity) + u256Hex(r) + u256Hex(s);
      const data = '0x' + u256Hex(1) + u256Hex(300) + u256Hex(0) + inp;
      txs.push(sign((blockIndex + i) % 64, { to: CONTRACT_PRECOMPILE, data, gasLimit: 3_000_000 }));
    }
    for (let i = 0; i < 3; i++) {
      const base = BigInt('0x' + '123456789abcdef0'.repeat(4)) + BigInt(blockIndex * 1000 + i * 100);
      const exp = '0x' + 'fedcba9876543210'.repeat(4);
      const modHex = '0x' + 'fffffffffffffffffffffffffffffffffffffffffffffffffffffffefffffc2f';
      const inp = u256Hex(32) + u256Hex(32) + u256Hex(32) + u256Hex(base) + u256Hex(exp) + u256Hex(modHex);
      const data = '0x' + u256Hex(5) + u256Hex(400) + u256Hex(96) + inp;
      txs.push(sign((blockIndex + 3 + i) % 64, { to: CONTRACT_PRECOMPILE, data, gasLimit: 3_000_000 }));
    }
    for (let i = 0; i < 2; i++) {
      const scalar = BigInt('0x123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef1') + BigInt(blockIndex * 500 + i * 77);
      const inp = u256Hex(1) + u256Hex(2) + u256Hex(scalar);
      const data = '0x' + u256Hex(7) + u256Hex(150) + u256Hex(64) + inp;
      txs.push(sign((blockIndex + 6 + i) % 64, { to: CONTRACT_PRECOMPILE, data, gasLimit: 3_000_000 }));
    }
  }
  return { category, txs };
}

// --- HTTP JSON-RPC ---
const keepAliveAgent = new http.Agent({ keepAlive: true, maxSockets: 64 });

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
          } catch {
            reject(new Error(`Bad JSON on ${method}: ${text.slice(0, 300)}`));
          }
        });
      },
    );
    req.on('error', reject);
    req.end(body);
  });
}

async function waitForRpc(port, timeoutMs = 120_000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    try {
      await rpcCall(port, 'eth_chainId', []);
      return;
    } catch {
      await new Promise((r) => setTimeout(r, 50));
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

function dirBytes(dir) {
  try {
    return Number(execFileSync('du', ['-sk', dir], { encoding: 'utf8' }).split(/\s+/)[0]) * 1024;
  } catch {
    return null;
  }
}

const USE_HOST_NETWORK = process.platform === 'linux';

function sampleNativeMemMiB(pid) {
  try {
    const status = fs.readFileSync(`/proc/${pid}/status`, 'utf8');
    const rss = /VmRSS:\s+(\d+)\s+kB/.exec(status);
    const hwm = /VmHWM:\s+(\d+)\s+kB/.exec(status);
    return {
      rssMiB: rss ? Number(rss[1]) / 1024 : null,
      hwmMiB: hwm ? Number(hwm[1]) / 1024 : null,
    };
  } catch {}
  try {
    const out = execFileSync('ps', ['-o', 'rss=', '-p', String(pid)], { encoding: 'utf8' }).trim();
    if (out) return { rssMiB: Number(out) / 1024, hwmMiB: null };
  } catch {}
  return { rssMiB: null, hwmMiB: null };
}

function sampleNativeRssMiB(pid) {
  return sampleNativeMemMiB(pid).rssMiB;
}

function sampleContainerMemMiB(containerName) {
  try {
    // Fast direct PID lookup -> /proc/<pid>/status on Linux (works in rootless podman & docker!)
    const pid = containerExec(['inspect', '--format', '{{.State.Pid}}', containerName], { encoding: 'utf8' }).trim();
    if (pid && Number(pid) > 0) {
      const mem = sampleNativeMemMiB(Number(pid));
      if (mem.rssMiB !== null || mem.hwmMiB !== null) return mem;
    }
  } catch {}
  try {
    const raw = containerExec(['stats', '--no-stream', '--format', '{{.MemUsage}}', containerName], { encoding: 'utf8' }).trim();
    const m = /([\d.]+)\s*([KMG]i?B)/i.exec(raw);
    if (m) {
      const v = Number(m[1]);
      const u = m[2].toUpperCase();
      let rssMiB = null;
      if (u.startsWith('G')) rssMiB = v * 1024;
      else if (u.startsWith('M')) rssMiB = v;
      else if (u.startsWith('K')) rssMiB = v / 1024;
      return { rssMiB, hwmMiB: null };
    }
  } catch {}
  return { rssMiB: null, hwmMiB: null };
}

function sampleContainerRssMiB(containerName) {
  return sampleContainerMemMiB(containerName).rssMiB;
}

// --- Client Starters (all persisted to on-disk temp dir on NVMe!) ---
async function runContainerClient({ label, name, image, runArgs, clientArgs, rpcPort, enginePort, readyMs, dataDir, cacheConfig }) {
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
  proc.stderr.on('data', (d) => { stderr = (stderr + d.toString()).slice(-8192); });
  proc.stdout.on('data', (d) => { stdout = (stdout + d.toString()).slice(-8192); });
  const exited = new Promise((resolve) => proc.on('exit', resolve));
  try {
    await waitForRpc(rpcPort, readyMs);
  } catch (e) {
    try { containerExec(['rm', '-f', name], { stdio: 'ignore' }); } catch {}
    throw new Error(`${label} failed to start: ${e.message}\nSTDERR:\n${stderr}\nSTDOUT:\n${stdout}`);
  }
  return {
    name: label,
    rpcPort,
    enginePort,
    dataDir,
    executionMode: USE_HOST_NETWORK ? 'container-host-network' : 'container-port-publish',
    networkMode: USE_HOST_NETWORK ? 'host-loopback' : 'published-port-proxy',
    cacheConfig,
    sampleRssMiB: () => sampleContainerRssMiB(name),
    sampleMemMiB: () => sampleContainerMemMiB(name),
    stop: async () => {
      try { containerExec(['stop', '-t', '30', name], { stdio: 'ignore' }); } catch {}
      await Promise.race([exited, new Promise((r) => setTimeout(r, 3_000))]);
      try { containerExec(['rm', '-f', name], { stdio: 'ignore' }); } catch {}
    },
  };
}

async function startGeth({ genesisPath, jwtPath, rpcPort, enginePort, dataDir }) {
  const name = `chain1k-geth-${process.pid}-${rpcPort}`;
  containerExec([
    'run', '--rm',
    '-v', `${dataDir}:/data`,
    '-v', `${genesisPath}:/genesis.json:ro`,
    IMAGES.geth,
    '--datadir', '/data', '--state.scheme=path', 'init', '/genesis.json',
  ], { stdio: 'pipe' });
  const bindAddr = USE_HOST_NETWORK ? '127.0.0.1' : '0.0.0.0';
  const httpPort = USE_HOST_NETWORK ? String(rpcPort) : '8545';
  const authPort = USE_HOST_NETWORK ? String(enginePort) : '8551';
  return runContainerClient({
    label: 'Geth (path)',
    name,
    image: IMAGES.geth,
    runArgs: ['-v', `${dataDir}:/data`, '-v', `${jwtPath}:/jwt.hex:ro`],
    clientArgs: [
      '--datadir', '/data',
      '--state.scheme=path',
      '--syncmode', 'full',
      '--networkid', String(CHAIN_ID),
      '--nodiscover', '--maxpeers', '0',
      '--http', '--http.addr', bindAddr, '--http.port', httpPort, '--http.api', 'eth,net,web3,txpool,debug', '--http.vhosts', '*',
      '--authrpc.addr', bindAddr, '--authrpc.port', authPort, '--authrpc.jwtsecret', '/jwt.hex', '--authrpc.vhosts', '*',
      '--txpool.globalslots', '16384', '--txpool.accountslots', '4096', '--txpool.globalqueue', '16384', '--txpool.accountqueue', '4096',
      '--miner.gaslimit', String(GAS_LIMIT),
      '--verbosity', '2',
    ],
    rpcPort,
    enginePort,
    readyMs: 120_000,
    dataDir,
    cacheConfig: 'Geth default (--cache 4096 MiB, --state.scheme=path)',
  });
}

async function startReth({ genesisPath, jwtPath, rpcPort, enginePort, dataDir }) {
  const name = `chain1k-reth-${process.pid}-${rpcPort}`;
  const bindAddr = USE_HOST_NETWORK ? '127.0.0.1' : '0.0.0.0';
  const httpPort = USE_HOST_NETWORK ? String(rpcPort) : '8545';
  const authPort = USE_HOST_NETWORK ? String(enginePort) : '8551';
  return runContainerClient({
    label: 'Reth (MDBX)',
    name,
    image: IMAGES.reth,
    runArgs: ['-v', `${dataDir}:/data`, '-v', `${genesisPath}:/genesis.json:ro`, '-v', `${jwtPath}:/jwt.hex:ro`],
    clientArgs: [
      'node',
      '--chain', '/genesis.json',
      '--datadir', '/data',
      '--disable-discovery', '--no-persist-peers',
      '--http', '--http.addr', bindAddr, '--http.port', httpPort, '--http.api', 'eth,net,web3,txpool,debug',
      '--authrpc.addr', bindAddr, '--authrpc.port', authPort, '--authrpc.jwtsecret', '/jwt.hex',
      '-q',
    ],
    rpcPort,
    enginePort,
    readyMs: 180_000,
    dataDir,
    cacheConfig: 'Reth default (MDBX memory-mapped DB + in-memory engine block buffer)',
  });
}

async function startNethermind({ genesisPath, jwtPath, rpcPort, enginePort, dataDir }) {
  const cfgDir = fs.mkdtempSync(path.join(os.tmpdir(), 'chain1k-nm-cfg-'));
  const nmGenesisPath = path.join(cfgDir, 'genesis-nm.json');
  const rawGen = JSON.parse(fs.readFileSync(genesisPath, 'utf8'));
  const prefixedAlloc = {};
  for (const [k, v] of Object.entries(rawGen.alloc || {})) {
    prefixedAlloc[k.startsWith('0x') ? k : '0x' + k] = v;
  }
  fs.writeFileSync(nmGenesisPath, JSON.stringify({ ...rawGen, alloc: prefixedAlloc }));
  const name = `chain1k-nm-${process.pid}-${rpcPort}`;
  const bindAddr = USE_HOST_NETWORK ? '127.0.0.1' : '0.0.0.0';
  const httpPort = USE_HOST_NETWORK ? String(rpcPort) : '8545';
  const authPort = USE_HOST_NETWORK ? String(enginePort) : '8551';
  try {
    const c = await runContainerClient({
      label: 'Nethermind (HalfPath)',
      name,
      image: IMAGES.nethermind,
      runArgs: ['-v', `${dataDir}:/data`, '-v', `${nmGenesisPath}:/genesis.json:ro`, '-v', `${jwtPath}:/jwt.hex:ro`],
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
      dataDir,
      cacheConfig: 'Nethermind default (HalfPath RocksDB + .NET GC heap)',
    });
    const origStop = c.stop;
    c.stop = async () => {
      await origStop();
      fs.rmSync(cfgDir, { recursive: true, force: true });
    };
    return c;
  } catch (e) {
    fs.rmSync(cfgDir, { recursive: true, force: true });
    throw e;
  }
}

async function startZevmFlat({ genesisPath, jwtPath, rpcPort, enginePort, dataDir, profile = false }) {
  const cfgDir = fs.mkdtempSync(path.join(os.tmpdir(), 'chain1k-zevm-cfg-'));
  const cfgPath = path.join(cfgDir, 'zevm.json');
  const cfg = {
    rpc: { host: '127.0.0.1', port: rpcPort },
    engineRpc: { host: '127.0.0.1', port: enginePort },
    mode: {
      trusted: {
        chainId: CHAIN_ID,
        blobBaseFee: '1',
        mining: { type: 'manual' },
        genesis: genesisPath,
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
  fs.writeFileSync(cfgPath, JSON.stringify(cfg, null, 2));
  const zevmBin = args['zevm-bin'] || path.join(ROOT, 'zig-out/bin/zevm');
  const env = {
    ...process.env,
    ZEVM_LOG_LEVEL: 'err',
    ...(profile ? { ZEVM_PROFILE: '1' } : {}),
  };
  const proc = spawn(zevmBin, [
    '--config', cfgPath,
    '--authrpc.jwtsecret', jwtPath,
    '--datadir', dataDir,
    '--storage-engine', 'flat_lsm',
    '--cache-mb', String(CACHE_MB),
  ], { env, stdio: ['ignore', 'pipe', 'pipe'] });
  let stderr = '';
  proc.stderr.on('data', (d) => { stderr = (stderr + d.toString()).slice(-8192); });
  proc.stdout.on('data', () => {});
  const exited = new Promise((resolve) => proc.on('exit', resolve));
  try {
    await waitForRpc(rpcPort, 120_000);
  } catch (e) {
    proc.kill('SIGKILL');
    fs.rmSync(cfgDir, { recursive: true, force: true });
    throw new Error(`ZEVM failed to start: ${e.message}\n${stderr}`);
  }
  return {
    name: profile ? 'ZEVM (flat_lsm profiled)' : 'ZEVM (flat_lsm)',
    rpcPort,
    enginePort,
    dataDir,
    isZevm: true,
    profile,
    executionMode: 'native-host',
    networkMode: 'host-loopback',
    cacheConfig: `ZEVM flat_lsm (--cache-mb ${CACHE_MB} MiB, flushTo finalized durable=true)`,
    sampleRssMiB: () => sampleNativeRssMiB(proc.pid),
    sampleMemMiB: () => sampleNativeMemMiB(proc.pid),
    stderrTail: () => stderr,
    stop: async () => {
      proc.kill('SIGTERM');
      await Promise.race([exited, new Promise((r) => setTimeout(r, 15_000))]);
      try { proc.kill('SIGKILL'); } catch {}
      fs.rmSync(cfgDir, { recursive: true, force: true });
    },
    /** Unclean shutdown: no flush, no handler runs. */
    kill9: async () => {
      proc.kill('SIGKILL');
      await exited;
      fs.rmSync(cfgDir, { recursive: true, force: true });
    },
  };
}

// --- Phase 1: Seal 1,000 Canonical ExecutionPayloadV3 Blocks with Geth ---
async function sealChainWithGeth(genesisPath, jwtPath, cachePath) {
  console.log(`[seal] Sealing ${NUM_BLOCKS} consecutive ExecutionPayloadV3 blocks (${EXTRA_ACCOUNTS} prestate accounts, ${EXTRA_HOLDERS} holders) with Geth...`);
  const rpcPort = await getFreePort();
  const enginePort = await getFreePort();
  const dataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'chain1k-seal-geth-'));
  const geth = await startGeth({ genesisPath, jwtPath, rpcPort, enginePort, dataDir });
  const tSealStart = Date.now();
  try {
    const genesisBlock = (await rpcCall(rpcPort, 'eth_getBlockByNumber', ['0x0', false])).result;
    let headHash = genesisBlock.hash;
    let timestamp = 12;
    const nonces = new Array(SENDERS.length).fill(0);
    const lines = [];
    lines.push(JSON.stringify({
      meta: true,
      blocks: NUM_BLOCKS,
      accounts: EXTRA_ACCOUNTS,
      holders: EXTRA_HOLDERS,
      genesisHash: genesisBlock.hash,
      genesisStateRoot: genesisBlock.stateRoot,
    }));

    let totalGas = 0;
    let totalTxs = 0;

    for (let b = 0; b < NUM_BLOCKS; b++) {
      const { category, txs } = buildBlockTransactions(b, nonces);
      // Submit txs in parallel chunks of 64
      for (let i = 0; i < txs.length; i += 64) {
        const chunk = txs.slice(i, i + 64);
        await Promise.all(chunk.map((raw) => rpcCall(rpcPort, 'eth_sendRawTransaction', [raw])));
      }
      // Wait until Geth txpool promotes all pending txs
      for (let w = 0; w < 200; w++) {
        const st = (await rpcCall(rpcPort, 'txpool_status', [])).result;
        if (parseInt(st.pending, 16) >= txs.length) break;
        await new Promise((r) => setTimeout(r, 15));
      }

      const parentBeaconRoot = '0x' + keccak256(Buffer.from(`chain1k-beacon-${timestamp}`)).toString('hex');

      // Adaptive build wait; vary prevRandao per attempt so Geth creates a fresh
      // payloadId instead of returning the already-resolved cached payload.
      const waitSchedule = category === 'precompile_mix'
        ? [450, 1000, 2000, 4000]
        : category === 'evm_compute'
          ? [400, 900, 1800, 3500]
          : [120, 350, 900, 2000];

      let payload = null;
      for (let attempt = 0; attempt < waitSchedule.length; attempt++) {
        const prevRandao = '0x' + keccak256(Buffer.from(`chain1k-randao-${timestamp}-${attempt}`)).toString('hex');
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
        if (!fcu.payloadId) throw new Error(`Geth returned no payloadId at block ${b + 1}: ${JSON.stringify(fcu)}`);
        await new Promise((r) => setTimeout(r, waitSchedule[attempt]));
        const resp = (await rpcCall(enginePort, 'engine_getPayloadV3', [fcu.payloadId], JWT_SECRET)).result;
        if (resp.executionPayload.transactions.length === txs.length) {
          payload = resp.executionPayload;
          break;
        }
        if (attempt === waitSchedule.length - 1) {
          const st = (await rpcCall(rpcPort, 'txpool_status', [])).result;
          throw new Error(`Geth sealed only ${resp.executionPayload.transactions.length}/${txs.length} txs for block #${b + 1} (${category}, txpool=${JSON.stringify(st)})`);
        }
      }

      const np = (await rpcCall(enginePort, 'engine_newPayloadV3', [payload, [], parentBeaconRoot], JWT_SECRET)).result;
      if (np.status !== 'VALID') {
        throw new Error(`Geth rejected its own block #${b + 1}: ${JSON.stringify(np)}`);
      }
      await rpcCall(enginePort, 'engine_forkchoiceUpdatedV3', [
        { headBlockHash: payload.blockHash, safeBlockHash: payload.blockHash, finalizedBlockHash: payload.blockHash },
        null,
      ], JWT_SECRET);

      for (let w = 0; w < 40; w++) {
        const st = (await rpcCall(rpcPort, 'txpool_status', [])).result;
        if (parseInt(st.pending, 16) === 0 && parseInt(st.queued, 16) === 0) break;
        await new Promise((r) => setTimeout(r, 15));
      }

      const gasUsed = Number(BigInt(payload.gasUsed));
      totalGas += gasUsed;
      totalTxs += payload.transactions.length;
      lines.push(JSON.stringify({
        number: b + 1,
        category,
        parentBeaconBlockRoot: parentBeaconRoot,
        payload,
      }));
      headHash = payload.blockHash;
      timestamp += 12;

      if ((b + 1) % 50 === 0 || b + 1 === NUM_BLOCKS) {
        const elapsed = ((Date.now() - tSealStart) / 1000).toFixed(1);
        console.log(
          `  [seal] ${String(b + 1).padStart(4)}/${NUM_BLOCKS} blocks | ${(totalGas / 1e9).toFixed(2)} GGas | ${totalTxs} txs | ${elapsed}s elapsed | stateRoot=${payload.stateRoot.slice(0, 14)}...`,
        );
      }
    }

    const gz = zlib.gzipSync(Buffer.from(lines.join('\n') + '\n', 'utf8'), { level: 1 });
    fs.writeFileSync(cachePath, gz);
    console.log(`[seal] Cached ${NUM_BLOCKS} blocks -> ${cachePath} (${(gz.length / (1024 * 1024)).toFixed(1)} MiB gzipped)`);
  } finally {
    await geth.stop();
    fs.rmSync(dataDir, { recursive: true, force: true });
  }
}

function loadSealedChain(cachePath) {
  const raw = zlib.gunzipSync(fs.readFileSync(cachePath)).toString('utf8').trim().split('\n');
  const meta = JSON.parse(raw[0]);
  const blocks = raw.slice(1).map((line) => JSON.parse(line));
  return { meta, blocks };
}

// --- Phase 2: Replay 1,000 Blocks on Each Client ---
async function assertHead(client, payload, label) {
  let head = null;
  for (let i = 0; i < 100; i++) {
    head = (await rpcCall(client.rpcPort, 'eth_getBlockByNumber', ['latest', false])).result;
    if (head && head.hash === payload.blockHash) break;
    await new Promise((r) => setTimeout(r, 50));
  }
  if (!head || head.hash !== payload.blockHash || head.stateRoot !== payload.stateRoot) {
    throw new Error(
      `${client.name} ${label}: got #${head?.number} ${head?.hash} stateRoot=${head?.stateRoot} ` +
      `!= expected #${Number(BigInt(payload.blockNumber))} ${payload.blockHash} stateRoot=${payload.stateRoot}`,
    );
  }
}

const STARTERS = {
  'zevm-flat': (o) => startZevmFlat({ ...o, profile: false }),
  'zevm-flat-profile': (o) => startZevmFlat({ ...o, profile: true }),
  nethermind: (o) => startNethermind(o),
  reth: (o) => startReth(o),
  geth: (o) => startGeth(o),
};

const ZERO_HASH = '0x' + '00'.repeat(32);

/**
 * Forkchoice state for block index `i` with finality lagging head the way it
 * does on Mainnet (safe 32 blocks back, finalized 96 back), so the node's
 * persisted state trails its head and a crash loses unflushed state.
 */
function laggingForkchoice(chain, i) {
  const hashAt = (idx) => (idx >= 0 ? chain.blocks[idx].payload.blockHash : ZERO_HASH);
  return {
    headBlockHash: chain.blocks[i].payload.blockHash,
    safeBlockHash: hashAt(i - 32),
    finalizedBlockHash: hashAt(i - 96),
  };
}

async function importRange(client, chain, from, to) {
  for (let i = from; i < to; i++) {
    const blk = chain.blocks[i];
    const np = await rpcCall(client.enginePort, 'engine_newPayloadV3', [blk.payload, [], blk.parentBeaconBlockRoot], JWT_SECRET);
    if (np.result.status !== 'VALID') throw new Error(`newPayload #${blk.number}: ${JSON.stringify(np.result)}`);
    const fcu = await rpcCall(client.enginePort, 'engine_forkchoiceUpdatedV3', [laggingForkchoice(chain, i), null], JWT_SECRET);
    if (fcu.result.payloadStatus?.status !== 'VALID') throw new Error(`FCU #${blk.number}: ${JSON.stringify(fcu.result)}`);
  }
}

/**
 * Falsifiable crash-recovery check. Before the fix in commit 77116d32 the
 * restarted node answered SYNCING to every forkchoiceUpdated, forever.
 */
async function crashRecoveryCheck(genesisPath, jwtPath, chain) {
  const crashAt = Math.min(Math.max(130, Number(args['crash-at'] || 300)), chain.blocks.length - 50);
  const dataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'chain1k-crash-zevm-'));
  const zevmBin = args['zevm-bin'] || path.join(ROOT, 'zig-out/bin/zevm');
  const result = {
    schemaVersion: 1,
    check: 'crash-recovery',
    timestamp: new Date().toISOString(),
    zevmBinarySha256: crypto.createHash('sha256').update(fs.readFileSync(zevmBin)).digest('hex'),
    crashAtBlock: crashAt,
    genesisHash: chain.meta.genesisHash,
  };
  let client = null;
  try {
    const ports = async () => ({ rpcPort: await getFreePort(), enginePort: await getFreePort() });
    client = await startZevmFlat({ genesisPath, jwtPath, dataDir, ...(await ports()) });
    await importRange(client, chain, 0, crashAt);
    const preCrashHead = chain.blocks[crashAt - 1].payload;
    await assertHead(client, preCrashHead, 'before crash');
    await client.kill9();
    client = null;
    console.log(`[crash] SIGKILL after block #${crashAt}; restarting on ${dataDir}`);

    const tReady = process.hrtime.bigint();
    client = await startZevmFlat({ genesisPath, jwtPath, dataDir, ...(await ports()) });
    result.restartReadyMs = Number(process.hrtime.bigint() - tReady) / 1e6;
    result.headAfterRestart = Number(BigInt((await rpcCall(client.rpcPort, 'eth_blockNumber', [])).result));
    result.blocksWithoutStateAfterRestart = crashAt - result.headAfterRestart;
    console.log(`[crash] restarted at head #${result.headAfterRestart} (${result.blocksWithoutStateAfterRestart} blocks lost their state)`);

    const tFcu = process.hrtime.bigint();
    const fcu = await rpcCall(client.enginePort, 'engine_forkchoiceUpdatedV3', [laggingForkchoice(chain, crashAt - 1), null], JWT_SECRET);
    result.recoveryFcuMs = Number(process.hrtime.bigint() - tFcu) / 1e6;
    result.recoveryFcuStatus = fcu.result.payloadStatus?.status ?? null;
    console.log(`[crash] forkchoiceUpdated to pre-crash head: ${result.recoveryFcuStatus} in ${result.recoveryFcuMs.toFixed(0)} ms`);
    if (result.recoveryFcuStatus !== 'VALID') throw new Error(`node did not recover: ${JSON.stringify(fcu.result)}`);
    await assertHead(client, preCrashHead, 'after recovery');
    result.headStateRootMatches = true;

    await importRange(client, chain, crashAt, crashAt + 50);
    await assertHead(client, chain.blocks[crashAt + 49].payload, 'after 50 more blocks');
    result.blocksImportedAfterRecovery = 50;
    result.recovered = true;
  } catch (err) {
    result.recovered = false;
    result.error = String(err.message || err).slice(0, 500);
  } finally {
    if (client) await client.stop().catch(() => {});
    fs.rmSync(dataDir, { recursive: true, force: true });
  }
  const outPath = args.out ? path.resolve(args.out) : path.join(RESULTS_DIR, 'crash-recovery-check.json');
  fs.mkdirSync(path.dirname(outPath), { recursive: true });
  fs.writeFileSync(outPath, JSON.stringify(result, null, 2) + '\n');
  console.log(`[crash] ${result.recovered ? 'PASS' : 'FAIL'}: wrote ${outPath}`);
  if (!result.recovered) process.exitCode = 1;
}

async function benchmarkClient(clientKey, genesisPath, jwtPath, chain) {
  const starter = STARTERS[clientKey];
  if (!starter) throw new Error(`Unknown client: ${clientKey}`);
  const rpcPort = await getFreePort();
  const enginePort = await getFreePort();
  const dataDir = fs.mkdtempSync(path.join(os.tmpdir(), `chain1k-data-${clientKey}-`));
  let client = null;

  try {
    console.log(`\n[run] Starting ${clientKey} (on-disk: ${dataDir})...`);
    const tReady0 = process.hrtime.bigint();
    client = await starter({ genesisPath, jwtPath, rpcPort, enginePort, dataDir });
    const readyMs = Number(process.hrtime.bigint() - tReady0) / 1e6;

    const gen = (await rpcCall(rpcPort, 'eth_getBlockByNumber', ['0x0', false])).result;
    if (gen.hash !== chain.meta.genesisHash) {
      throw new Error(`${client.name} genesis mismatch: ${gen.hash} != ${chain.meta.genesisHash}`);
    }
    let clientVersion = null;
    try {
      clientVersion = (await rpcCall(rpcPort, 'web3_clientVersion', [])).result;
    } catch {}
    console.log(`[run] ${client.name} ready in ${readyMs.toFixed(0)}ms (${clientVersion || 'unknown'})`);

    const checkpoints = new Set();
    for (const frac of [0.1, 0.25, 0.5, 0.75, 1.0]) {
      checkpoints.add(Math.max(1, Math.round(chain.blocks.length * frac)));
    }

    const perBlockTotalMs = [];
    const perBlockNpMs = [];
    const perBlockFcuMs = [];
    const byCategory = {};
    const windows = [];
    const windowSize = Math.max(10, Math.round(chain.blocks.length / 10));

    let winStartIdx = 0;
    let winTotalMs = 0;
    let winNpMs = 0;
    let winGas = 0;
    let winTxs = 0;

    let totalWallMs = 0;
    let totalNpMs = 0;
    let totalFcuMs = 0;
    let totalGas = 0;
    let totalTxs = 0;
    const initMem = client.sampleMemMiB();
    let maxSampledRssMiB = initMem.rssMiB || 0;
    let kernelPeakVmHwmMiB = initMem.hwmMiB || 0;
    let checkpointsPassed = 0;
    if (ARRIVAL_MS !== null) {
      console.log(
        `[arrival] ${clientKey}: one block due every ${ARRIVAL_MS} ms, sent in order one at a time. ` +
        'Window and [done] times and MGas/s below are service time only (no idle or queueing).',
      );
    }
    const continuousStartNs = process.hrtime.bigint();

    const execute = async (blk) => {
      const t0 = process.hrtime.bigint();
      const np = await rpcCall(enginePort, 'engine_newPayloadV3', [
        blk.payload,
        [],
        blk.parentBeaconBlockRoot,
      ], JWT_SECRET);
      if (np.result.status !== 'VALID') {
        throw new Error(`${client.name} rejected block #${blk.number}: ${JSON.stringify(np.result)}`);
      }
      const fcu = await rpcCall(enginePort, 'engine_forkchoiceUpdatedV3', [
        {
          headBlockHash: blk.payload.blockHash,
          safeBlockHash: blk.payload.blockHash,
          finalizedBlockHash: blk.payload.blockHash,
        },
        null,
      ], JWT_SECRET);
      if (fcu.result.payloadStatus?.status !== 'VALID') {
        throw new Error(`${client.name} FCU failed on block #${blk.number}: ${JSON.stringify(fcu.result)}`);
      }
      const wallMs = Number(process.hrtime.bigint() - t0) / 1e6;
      return { np, fcu, wallMs };
    };

    const afterBlock = async (blk, i, { np, fcu, wallMs }) => {
      const gasUsed = Number(BigInt(blk.payload.gasUsed));
      const txCount = blk.payload.transactions.length;

      totalWallMs += wallMs;
      totalNpMs += np.dtMs;
      totalFcuMs += fcu.dtMs;
      totalGas += gasUsed;
      totalTxs += txCount;

      perBlockTotalMs.push(wallMs);
      perBlockNpMs.push(np.dtMs);
      perBlockFcuMs.push(fcu.dtMs);

      if (!byCategory[blk.category]) {
        byCategory[blk.category] = { blocks: 0, gasUsed: 0, txCount: 0, totalMs: 0, npMs: 0, fcuMs: 0 };
      }
      const cat = byCategory[blk.category];
      cat.blocks++;
      cat.gasUsed += gasUsed;
      cat.txCount += txCount;
      cat.totalMs += wallMs;
      cat.npMs += np.dtMs;
      cat.fcuMs += fcu.dtMs;

      winTotalMs += wallMs;
      winNpMs += np.dtMs;
      winGas += gasUsed;
      winTxs += txCount;

      const blockNum = i + 1;
      if (checkpoints.has(blockNum)) {
        await assertHead(client, blk.payload, `checkpoint #${blockNum}`);
        checkpointsPassed++;
      }

      if (blockNum % windowSize === 0 || blockNum === chain.blocks.length) {
        const mem = client.sampleMemMiB();
        const rss = mem.rssMiB;
        if (rss !== null && rss > maxSampledRssMiB) maxSampledRssMiB = rss;
        if (mem.hwmMiB !== null && mem.hwmMiB > kernelPeakVmHwmMiB) kernelPeakVmHwmMiB = mem.hwmMiB;
        const count = blockNum - winStartIdx;
        const winSec = winTotalMs / 1000;
        const winMgasS = winGas / (winTotalMs * 1000);
        windows.push({
          fromBlock: winStartIdx + 1,
          toBlock: blockNum,
          blocks: count,
          wallSec: Number(winSec.toFixed(3)),
          avgMsPerBlock: Number((winTotalMs / count).toFixed(2)),
          avgNpMsPerBlock: Number((winNpMs / count).toFixed(2)),
          sustainedMgasPerSec: Number(winMgasS.toFixed(2)),
          gasUsed: winGas,
          txCount: winTxs,
          rssMiB: rss !== null ? Number(rss.toFixed(1)) : null,
          vmHwmMiB: mem.hwmMiB !== null ? Number(mem.hwmMiB.toFixed(1)) : null,
        });
        console.log(
          `  [${clientKey}] blocks ${String(winStartIdx + 1).padStart(4)}-${String(blockNum).padStart(4)} | ` +
          `${winSec.toFixed(2)}s (${(winTotalMs / count).toFixed(1)} ms/blk) | ` +
          `${winMgasS.toFixed(1)} MGas/s | RSS=${rss !== null ? rss.toFixed(0) + ' MiB' : 'n/a'} | HWM=${mem.hwmMiB !== null ? mem.hwmMiB.toFixed(0) + ' MiB' : 'n/a'}`,
        );
        winStartIdx = blockNum;
        winTotalMs = 0;
        winNpMs = 0;
        winGas = 0;
        winTxs = 0;
      }
    };

    const arrivalRecords = await replayInOrder(chain.blocks, { arrivalMs: ARRIVAL_MS, execute, afterBlock });
    const continuousWallClockSec = Number((Number(process.hrtime.bigint() - continuousStartNs) / 1e9).toFixed(3));
    const endMem = client.sampleMemMiB();
    if (endMem.rssMiB !== null && endMem.rssMiB > maxSampledRssMiB) maxSampledRssMiB = endMem.rssMiB;
    if (endMem.hwmMiB !== null && endMem.hwmMiB > kernelPeakVmHwmMiB) kernelPeakVmHwmMiB = endMem.hwmMiB;

    let zevmTelemetrySummary = null;
    if (client.isZevm && client.profile) {
      try {
        zevmTelemetrySummary = (await rpcCall(rpcPort, 'zevm_telemetry', [])).result?.summary || null;
      } catch {}
    }

    const executionMode = client.executionMode;
    const networkMode = client.networkMode;
    const cacheConfig = client.cacheConfig;
    await client.stop();
    client = null;

    const finalDiskBytes = dirBytes(dataDir);
    const sortedTotal = [...perBlockTotalMs].sort((a, b) => a - b);
    const sortedNp = [...perBlockNpMs].sort((a, b) => a - b);

    const categorySummary = {};
    for (const [k, v] of Object.entries(byCategory)) {
      categorySummary[k] = {
        blocks: v.blocks,
        gasUsed: v.gasUsed,
        txCount: v.txCount,
        totalSec: Number((v.totalMs / 1000).toFixed(3)),
        avgMsPerBlock: Number((v.totalMs / v.blocks).toFixed(2)),
        avgNpMsPerBlock: Number((v.npMs / v.blocks).toFixed(2)),
        sustainedMgasPerSec: Number((v.gasUsed / (v.totalMs * 1000)).toFixed(2)),
        newPayloadMgasPerSec: Number((v.gasUsed / (v.npMs * 1000)).toFixed(2)),
      };
    }

    const totalWallSec = totalWallMs / 1000;
    const reportedPeakRssMiB = kernelPeakVmHwmMiB > 0 ? kernelPeakVmHwmMiB : maxSampledRssMiB;
    const summary = {
      key: clientKey,
      client: clientVersion ? `${clientKey} (${clientVersion})` : clientKey,
      clientVersion,
      storage: 'on-disk',
      executionMode,
      networkMode,
      cacheConfig,
      readyMs: Number(readyMs.toFixed(1)),
      blocksExecuted: chain.blocks.length,
      totalTxs,
      totalGasUsed: totalGas,
      totalWallClockSec: Number(totalWallSec.toFixed(3)),
      engineApiAccumulatedSec: Number(totalWallSec.toFixed(3)),
      continuousWallClockSec,
      totalNewPayloadSec: Number((totalNpMs / 1000).toFixed(3)),
      totalFcuSec: Number((totalFcuMs / 1000).toFixed(3)),
      avgMsPerBlock: Number((totalWallMs / chain.blocks.length).toFixed(2)),
      p50MsPerBlock: Number(percentile(sortedTotal, 0.50).toFixed(2)),
      p95MsPerBlock: Number(percentile(sortedTotal, 0.95).toFixed(2)),
      p99MsPerBlock: Number(percentile(sortedTotal, 0.99).toFixed(2)),
      maxMsPerBlock: Number(sortedTotal[sortedTotal.length - 1].toFixed(2)),
      p50NewPayloadMs: Number(percentile(sortedNp, 0.50).toFixed(2)),
      p95NewPayloadMs: Number(percentile(sortedNp, 0.95).toFixed(2)),
      sustainedMgasPerSec: Number((totalGas / (totalWallMs * 1000)).toFixed(2)),
      newPayloadMgasPerSec: Number((totalGas / (totalNpMs * 1000)).toFixed(2)),
      blocksPerSec: Number((chain.blocks.length / totalWallSec).toFixed(2)),
      txsPerSec: Number((totalTxs / totalWallSec).toFixed(1)),
      peakRssMiB: reportedPeakRssMiB > 0 ? Number(reportedPeakRssMiB.toFixed(1)) : null,
      kernelPeakVmHwmMiB: kernelPeakVmHwmMiB > 0 ? Number(kernelPeakVmHwmMiB.toFixed(1)) : null,
      maxSampledRssMiB: maxSampledRssMiB > 0 ? Number(maxSampledRssMiB.toFixed(1)) : null,
      finalDiskBytes,
      finalDiskMiB: finalDiskBytes !== null ? Number((finalDiskBytes / (1024 * 1024)).toFixed(1)) : null,
      consensus: {
        genesisHash: chain.meta.genesisHash,
        headBlockNumber: chain.blocks.length,
        headHash: chain.blocks[chain.blocks.length - 1].payload.blockHash,
        headStateRoot: chain.blocks[chain.blocks.length - 1].payload.stateRoot,
        zeroDiffCheckpoints: `${checkpointsPassed}/${checkpoints.size}`,
      },
      windows,
      byCategory: categorySummary,
      zevmTelemetrySummary,
    };
    if (arrivalRecords) {
      summary.arrival = summarizeArrivals(ARRIVAL_MS, arrivalRecords, { totalGas, fcuMs: perBlockFcuMs });
    }

    console.log(
      `[done] ${clientKey}: ${chain.blocks.length} blocks in ${summary.totalWallClockSec}s ` +
      `(${summary.avgMsPerBlock} ms/blk avg, p50=${summary.p50MsPerBlock}ms, p99=${summary.p99MsPerBlock}ms) | ` +
      `${summary.sustainedMgasPerSec} MGas/s | RSS=${summary.peakRssMiB} MiB | Disk=${summary.finalDiskMiB} MiB | ` +
      `0-diff=${summary.consensus.zeroDiffCheckpoints}`,
    );
    if (summary.arrival) {
      const { arrivalToCompletionMs: done, startLagMs: lag, missedDeadlines: missed, ...a } = summary.arrival;
      console.log(
        `[arrival] ${clientKey}: arrival to completion p50=${done.p50}ms p95=${done.p95}ms p99=${done.p99}ms max=${done.max}ms | ` +
        `start lag p99=${lag.p99}ms max=${lag.max}ms final=${lag.final}ms | ` +
        `missed ${missed.count}/${chain.blocks.length} deadlines | ` +
        `delivered ${a.deliveredBlocksPerSec} of ${a.offeredBlocksPerSec} blocks/s offered (${a.deliveredMgasPerSec} MGas/s incl. idle) | ` +
        `FCU p99=${a.fcuMs.p99}ms max=${a.fcuMs.max}ms | checkpoints and sampling ${a.harnessWorkMs}ms`,
      );
    }
    return summary;
  } finally {
    if (client) await client.stop();
    fs.rmSync(dataDir, { recursive: true, force: true });
  }
}

async function main() {
  const workDir = fs.mkdtempSync(path.join(os.tmpdir(), 'chain1k-work-'));
  const genesisPath = path.join(workDir, 'genesis.json');
  const jwtPath = path.join(workDir, 'jwt.hex');
  try {
    fs.writeFileSync(genesisPath, JSON.stringify(buildGenesis()));
    fs.writeFileSync(jwtPath, JWT_SECRET);

    const cachePath = path.join(
      CACHE_DIR,
      `chain-${NUM_BLOCKS}-acc${EXTRA_ACCOUNTS}-h${EXTRA_HOLDERS}.jsonl.gz`,
    );
    if (RESEAL || !fs.existsSync(cachePath)) {
      await sealChainWithGeth(genesisPath, jwtPath, cachePath);
    } else {
      console.log(`[seal] Reusing cached ${NUM_BLOCKS}-block chain: ${cachePath}`);
    }

    const chain = loadSealedChain(cachePath);
    console.log(
      `[chain] Loaded ${chain.blocks.length} canonical blocks | genesis=${chain.meta.genesisHash.slice(0, 14)}... | ` +
      `finalStateRoot=${chain.blocks[chain.blocks.length - 1].payload.stateRoot.slice(0, 14)}...`,
    );

    if (args['crash-recovery'] === 'true') {
      await crashRecoveryCheck(genesisPath, jwtPath, chain);
      return;
    }

    const results = [];
    for (const clientKey of CLIENTS) {
      results.push(await benchmarkClient(clientKey, genesisPath, jwtPath, chain));
    }

    // Print crisp summary table
    console.log('\n=== 1,000-BLOCK REAL-WORKLOAD EXECUTION SUMMARY ===');
    console.log(
      'Client'.padEnd(20) +
      'Wall (s)'.padStart(10) +
      'Avg ms'.padStart(10) +
      'p99 ms'.padStart(10) +
      'MGas/s'.padStart(10) +
      'RSS MiB'.padStart(10) +
      'Disk MiB'.padStart(10) +
      '0-diff'.padStart(10),
    );
    for (const r of results) {
      console.log(
        r.key.padEnd(20) +
        r.totalWallClockSec.toFixed(2).padStart(10) +
        r.avgMsPerBlock.toFixed(2).padStart(10) +
        r.p99MsPerBlock.toFixed(2).padStart(10) +
        r.sustainedMgasPerSec.toFixed(1).padStart(10) +
        String(r.peakRssMiB ?? 'n/a').padStart(10) +
        String(r.finalDiskMiB ?? 'n/a').padStart(10) +
        r.consensus.zeroDiffCheckpoints.padStart(10),
      );
    }
    if (ARRIVAL_MS !== null) {
      console.log(`Blocks arrived every ${ARRIVAL_MS} ms. This table is service time only; see the [arrival] lines for latency and delivered rate.`);
    }

    const output = {
      schemaVersion: 1,
      benchmark: ARRIVAL_MS === null ? 'chain-1000-real-workload' : 'chain-1000-fixed-arrival',
      timestamp: new Date().toISOString(),
      host: {
        platform: process.platform,
        arch: process.arch,
        cpus: os.cpus().length,
        cpuModel: os.cpus()[0]?.model || 'unknown',
        totalMemGiB: Number((os.totalmem() / (1024 ** 3)).toFixed(1)),
      },
      config: {
        blocks: NUM_BLOCKS,
        prestateAccounts: EXTRA_ACCOUNTS,
        prestateHolders: EXTRA_HOLDERS,
        gasLimit: GAS_LIMIT,
        cacheMb: CACHE_MB,
        ...(ARRIVAL_MS === null ? {} : { arrivalMs: ARRIVAL_MS }),
        scheduleMix: {
          defi_erc20: '40%',
          eth_transfers: '25%',
          mixed_mainnet: '15%',
          state_expansion: '10%',
          evm_compute: '5%',
          precompile_mix: '5%',
        },
      },
      chain: {
        genesisHash: chain.meta.genesisHash,
        genesisStateRoot: chain.meta.genesisStateRoot,
        headBlockNumber: chain.blocks.length,
        headHash: chain.blocks[chain.blocks.length - 1].payload.blockHash,
        headStateRoot: chain.blocks[chain.blocks.length - 1].payload.stateRoot,
        totalTxs: results[0]?.totalTxs || 0,
        totalGasUsed: results[0]?.totalGasUsed || 0,
      },
      clients: results,
    };
    fs.writeFileSync(OUT_PATH, JSON.stringify(output, null, 2));
    console.log(`\n[out] Wrote ${OUT_PATH}`);
  } finally {
    fs.rmSync(workDir, { recursive: true, force: true });
  }
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
