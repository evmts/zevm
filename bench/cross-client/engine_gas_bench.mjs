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

  return batches;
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
      await new Promise((r) => setTimeout(r, 100));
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
async function startGeth({ genesisPath, jwtPath, rpcPort, enginePort, extraArgs = [] }) {
  const dataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'zevm-bench-geth-'));
  const name = `bench-geth-${process.pid}-${rpcPort}`;
  execFileSync('docker', [
    'run', '--rm',
    '-v', `${dataDir}:/data`,
    '-v', `${genesisPath}:/genesis.json:ro`,
    'ethereum/client-go:latest',
    '--datadir', '/data', '--state.scheme=path', 'init', '/genesis.json',
  ], { stdio: 'pipe' });

  const proc = spawn('docker', [
    'run', '--rm', '--name', name,
    '-p', `127.0.0.1:${rpcPort}:8545`,
    '-p', `127.0.0.1:${enginePort}:8551`,
    '-v', `${dataDir}:/data`,
    '-v', `${jwtPath}:/jwt.hex:ro`,
    'ethereum/client-go:latest',
    '--datadir', '/data',
    '--state.scheme=path',
    '--syncmode', 'full',
    '--networkid', String(CHAIN_ID),
    '--nodiscover', '--maxpeers', '0',
    '--http', '--http.addr', '0.0.0.0', '--http.port', '8545', '--http.api', 'eth,net,web3,txpool,debug', '--http.vhosts', '*',
    '--authrpc.addr', '0.0.0.0', '--authrpc.port', '8551', '--authrpc.jwtsecret', '/jwt.hex', '--authrpc.vhosts', '*',
    '--txpool.globalslots', '8192', '--txpool.accountslots', '2048', '--txpool.globalqueue', '8192', '--txpool.accountqueue', '2048',
    '--miner.gaslimit', String(GAS_LIMIT),
    '--verbosity', '2',
    ...extraArgs,
  ], { stdio: ['ignore', 'pipe', 'pipe'] });

  let stderr = '';
  proc.stderr.on('data', (d) => { stderr += d.toString(); });
  try {
    await waitForRpc(rpcPort, 30_000);
  } catch (e) {
    try { execFileSync('docker', ['rm', '-f', name], { stdio: 'ignore' }); } catch {}
    throw new Error(`Geth failed to start: ${e.message}\n${stderr.slice(-1000)}`);
  }
  return {
    name: 'geth-1.17 (docker)',
    rpcPort,
    enginePort,
    stop: async () => {
      try { execFileSync('docker', ['rm', '-f', name], { stdio: 'ignore' }); } catch {}
      fs.rmSync(dataDir, { recursive: true, force: true });
    },
  };
}

async function startReth({ genesisPath, jwtPath, rpcPort, enginePort }) {
  const dataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'zevm-bench-reth-'));
  const name = `bench-reth-${process.pid}-${rpcPort}`;
  const proc = spawn('docker', [
    'run', '--rm', '--name', name,
    '-p', `127.0.0.1:${rpcPort}:8545`,
    '-p', `127.0.0.1:${enginePort}:8551`,
    '-v', `${dataDir}:/data`,
    '-v', `${genesisPath}:/genesis.json:ro`,
    '-v', `${jwtPath}:/jwt.hex:ro`,
    'ghcr.io/paradigmxyz/reth:latest',
    'node',
    '--chain', '/genesis.json',
    '--datadir', '/data',
    '--disable-discovery', '--no-persist-peers',
    '--http', '--http.addr', '0.0.0.0', '--http.port', '8545', '--http.api', 'eth,net,web3,txpool,debug',
    '--authrpc.addr', '0.0.0.0', '--authrpc.port', '8551', '--authrpc.jwtsecret', '/jwt.hex',
    '-q',
  ], { stdio: ['ignore', 'pipe', 'pipe'] });

  let stderr = '';
  proc.stderr.on('data', (d) => { stderr += d.toString(); });
  try {
    await waitForRpc(rpcPort, 45_000);
  } catch (e) {
    try { execFileSync('docker', ['rm', '-f', name], { stdio: 'ignore' }); } catch {}
    throw new Error(`Reth failed to start: ${e.message}\n${stderr.slice(-1000)}`);
  }
  return {
    name: 'reth-2.11 (docker)',
    rpcPort,
    enginePort,
    stop: async () => {
      try { execFileSync('docker', ['rm', '-f', name], { stdio: 'ignore' }); } catch {}
      fs.rmSync(dataDir, { recursive: true, force: true });
    },
  };
}

async function startNethermind({ genesisPath, jwtPath, rpcPort, enginePort }) {
  const dataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'zevm-bench-nm-'));
  const nmGenesisPath = path.join(dataDir, 'genesis-nm.json');
  const rawGen = JSON.parse(fs.readFileSync(genesisPath, 'utf8'));
  const prefixedAlloc = {};
  for (const [k, v] of Object.entries(rawGen.alloc || {})) {
    prefixedAlloc[k.startsWith('0x') ? k : '0x' + k] = v;
  }
  fs.writeFileSync(nmGenesisPath, JSON.stringify({ ...rawGen, alloc: prefixedAlloc }, null, 2));
  const name = `bench-nm-${process.pid}-${rpcPort}`;
  const proc = spawn('docker', [
    'run', '--rm', '--name', name,
    '-p', `127.0.0.1:${rpcPort}:8545`,
    '-p', `127.0.0.1:${enginePort}:8551`,
    '-v', `${dataDir}:/data`,
    '-v', `${nmGenesisPath}:/genesis.json:ro`,
    '-v', `${jwtPath}:/jwt.hex:ro`,
    'nethermind/nethermind:latest',
    '--config', 'none',
    '--Init.ChainSpecPath', '/genesis.json',
    '--Init.BaseDbPath', '/data',
    '--Init.DiscoveryEnabled', 'false',
    '--Init.PeerManagerEnabled', 'false',
    '--Network.MaxActivePeers', '0',
    '--JsonRpc.Enabled', 'true',
    '--JsonRpc.Host', '0.0.0.0',
    '--JsonRpc.Port', '8545',
    '--JsonRpc.EngineHost', '0.0.0.0',
    '--JsonRpc.EnginePort', '8551',
    '--JsonRpc.JwtSecretFile', '/jwt.hex',
    '--JsonRpc.EnabledModules', '[Eth,Net,Web3,TxPool,Debug]',
    '--Merge.Enabled', 'true',
    '--log', 'ERROR',
  ], { stdio: ['ignore', 'pipe', 'pipe'] });

  let stderr = '';
  let stdout = '';
  proc.stderr.on('data', (d) => { stderr += d.toString(); });
  proc.stdout.on('data', (d) => { stdout += d.toString(); });
  try {
    await waitForRpc(rpcPort, 60_000);
  } catch (e) {
    try { execFileSync('docker', ['rm', '-f', name], { stdio: 'ignore' }); } catch {}
    throw new Error(`Nethermind failed to start: ${e.message}\nSTDERR:\n${stderr.slice(-1000)}\nSTDOUT:\n${stdout.slice(-1000)}`);
  }
  return {
    name: 'nethermind-2.2 (docker)',
    rpcPort,
    enginePort,
    stop: async () => {
      try { execFileSync('docker', ['rm', '-f', name], { stdio: 'ignore' }); } catch {}
      fs.rmSync(dataDir, { recursive: true, force: true });
    },
  };
}

async function startZevmDocker({ genesisPath, jwtPath, rpcPort, enginePort, image = 'zevm-bench:local' }) {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'zevm-bench-zevm-dkr-'));
  const cfgPath = path.join(tmpDir, 'zevm.json');
  const name = `bench-zevm-${process.pid}-${rpcPort}`;
  const cfg = {
    rpc: { host: '0.0.0.0', port: 8545 },
    engineRpc: { host: '0.0.0.0', port: 8551 },
    mode: {
      trusted: {
        chainId: CHAIN_ID,
        blobBaseFee: '1',
        mining: { type: 'manual' },
        genesis: '/genesis.json',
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

  const proc = spawn('docker', [
    'run', '--rm', '--name', name,
    '-p', `127.0.0.1:${rpcPort}:8545`,
    '-p', `127.0.0.1:${enginePort}:8551`,
    '-v', `${cfgPath}:/zevm.json:ro`,
    '-v', `${genesisPath}:/genesis.json:ro`,
    '-v', `${jwtPath}:/jwt.hex:ro`,
    '-e', 'ZEVM_LOG_LEVEL=err',
    image,
    '--config', '/zevm.json',
    '--authrpc.jwtsecret', '/jwt.hex',
  ], { stdio: ['ignore', 'pipe', 'pipe'] });

  let stderr = '';
  proc.stderr.on('data', (d) => { stderr += d.toString(); });
  try {
    await waitForRpc(rpcPort, 20_000);
  } catch (e) {
    try { execFileSync('docker', ['rm', '-f', name], { stdio: 'ignore' }); } catch {}
    throw new Error(`ZEVM Docker failed to start: ${e.message}\n${stderr.slice(-1000)}`);
  }
  return {
    name: 'zevm (docker)',
    rpcPort,
    enginePort,
    isZevm: true,
    stop: async () => {
      try { execFileSync('docker', ['rm', '-f', name], { stdio: 'ignore' }); } catch {}
      fs.rmSync(tmpDir, { recursive: true, force: true });
    },
  };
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

async function startZevm({ genesisPath, jwtPath, rpcPort, enginePort, profile = false, binPath = null }) {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'zevm-bench-zevm-'));
  const cfgPath = path.join(tmpDir, 'zevm.json');
  const tracePath = path.join(RESULTS_DIR, 'zevm-engine-trace.json');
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

  const zevmBin = binPath || path.join(ROOT, 'zig-out/bin/zevm');
  const env = {
    ...process.env,
    ZEVM_LOG_LEVEL: 'err',
    ...(profile ? { ZEVM_PROFILE: '1', ZEVM_TRACE_FILE: tracePath } : {}),
  };
  const proc = spawn(zevmBin, [
    '--config', cfgPath,
    '--authrpc.jwtsecret', jwtPath,
  ], { env, stdio: ['ignore', 'pipe', 'pipe'] });

  let stderr = '';
  proc.stderr.on('data', (d) => { stderr += d.toString(); });
  try {
    await waitForRpc(rpcPort, 15_000);
  } catch (e) {
    proc.kill('SIGKILL');
    throw new Error(`ZEVM failed to start: ${e.message}\n${stderr.slice(-1000)}`);
  }
  return {
    name: profile ? 'zevm (profiled)' : 'zevm (ReleaseFast)',
    rpcPort,
    enginePort,
    isZevm: true,
    profile,
    tracePath,
    stop: async () => {
      proc.kill('SIGINT');
      await new Promise((r) => setTimeout(r, 150));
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
  const geth = await startGeth({ genesisPath, jwtPath, rpcPort, enginePort });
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
  }
}

// --- Phase 2: Replay Sealed Chain on a Client ---
async function benchmarkClient(clientKey, genesisPath, jwtPath, bundle) {
  const rpcPort = await getFreePort();
  const enginePort = await getFreePort();
  let client;
  if (clientKey === 'geth') client = await startGeth({ genesisPath, jwtPath, rpcPort, enginePort });
  else if (clientKey === 'reth') client = await startReth({ genesisPath, jwtPath, rpcPort, enginePort });
  else if (clientKey === 'nethermind') client = await startNethermind({ genesisPath, jwtPath, rpcPort, enginePort });
  else if (clientKey === 'zevm-docker') client = await startZevmDocker({ genesisPath, jwtPath, rpcPort, enginePort });
  else if (clientKey === 'zevm') client = await startZevm({ genesisPath, jwtPath, rpcPort, enginePort, profile: false });
  else if (clientKey === 'zevm-profile') client = await startZevm({ genesisPath, jwtPath, rpcPort, enginePort, profile: true });
  else throw new Error(`Unknown client: ${clientKey}`);

  try {
    // Verify genesis hash agrees 100%!
    const gen = (await rpcCall(rpcPort, 'eth_getBlockByNumber', ['0x0', false])).result;
    if (gen.hash !== bundle.genesisHash) {
      throw new Error(
        `Genesis hash mismatch on ${client.name}!\n  expected: ${bundle.genesisHash} (stateRoot ${bundle.genesisStateRoot})\n  got:      ${gen.hash} (stateRoot ${gen.stateRoot})`,
      );
    }

    const results = [];
    // Nodes started from an external genesis refuse dev mutators such as
    // zevm_resetTelemetry. Without a reset, per-block telemetry comes from the
    // `recentBlocks` ring filtered by block number (see blockTelemetry).
    let canResetTelemetry = client.profile;
    for (const item of bundle.sealed) {
      if (canResetTelemetry) {
        try {
          await rpcCall(rpcPort, 'zevm_resetTelemetry', []);
        } catch {
          canResetTelemetry = false;
        }
      }

      const np = await rpcCall(enginePort, 'engine_newPayloadV3', [
        item.payload,
        [],
        item.parentBeaconBlockRoot,
      ], JWT_SECRET);

      if (np.result.status !== 'VALID') {
        throw new Error(`${client.name} returned ${JSON.stringify(np.result)} on ${item.name}`);
      }

      const fcu = await rpcCall(enginePort, 'engine_forkchoiceUpdatedV3', [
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

      const gasUsed = Number(BigInt(item.payload.gasUsed));
      const totalMs = np.dtMs + fcu.dtMs;
      let telemetry = null;
      if (client.profile) {
        const snapshot = (await rpcCall(rpcPort, 'zevm_telemetry', [])).result;
        telemetry = canResetTelemetry ? snapshot : blockTelemetry(snapshot, Number(BigInt(item.payload.blockNumber)));
      }

      results.push({
        name: item.name,
        category: item.category,
        txCount: item.payload.transactions.length,
        gasUsed,
        newPayloadMs: np.dtMs,
        fcuMs: fcu.dtMs,
        totalMs,
        newPayloadMgasS: gasUsed / (np.dtMs * 1000),
        endToEndMgasS: gasUsed / (totalMs * 1000),
        telemetry,
      });
    }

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
        rpcBench[w.name] = await floodRpc(rpcPort, w.method, w.params, 8, RPC_SECS);
      }
    }

    return { client: client.name, key: clientKey, blocks: results, rpc: rpcBench };
  } finally {
    await client.stop();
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

function aggregateRounds(rounds) {
  if (rounds.length === 1) return rounds[0];
  const base = rounds[0];
  const blocks = base.blocks.map((b, idx) => {
    const npMs = median(rounds.map((r) => r.blocks[idx].newPayloadMs));
    const fcuMs = median(rounds.map((r) => r.blocks[idx].fcuMs));
    const totalMs = npMs + fcuMs;
    return {
      ...b,
      newPayloadMs: npMs,
      fcuMs,
      totalMs,
      newPayloadMgasS: b.gasUsed / (npMs * 1000),
      endToEndMgasS: b.gasUsed / (totalMs * 1000),
      rounds: rounds.length,
    };
  });
  return { ...base, blocks, rounds: rounds.length };
}

// --- Main ---
async function main() {
  const suffix = EXTRA_ACCOUNTS > 0 ? `_acct${EXTRA_ACCOUNTS}` : '';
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

  const allRuns = [];
  for (const key of CLIENTS) {
    const clientRounds = key === 'zevm-profile' ? 1 : ROUNDS;
    const roundResults = [];
    for (let r = 0; r < clientRounds; r++) {
      console.log(`[run] Benchmarking ${key}${clientRounds > 1 ? ` (round ${r + 1}/${clientRounds})` : ''}...`);
      roundResults.push(await benchmarkClient(key, genesisPath, jwtPath, bundle));
    }
    allRuns.push(aggregateRounds(roundResults));
  }

  // Print Engine API MGas/s Comparison Table
  const measuredNames = bundle.sealed.slice(1).map((b) => b.name);
  const nonProfile = allRuns.filter((r) => r.key !== 'zevm-profile');
  console.log('\n### Engine API `engine_newPayloadV3` Throughput (MGas/s — higher is better)');
  console.log('| Workload | Gas | Txs | ' + nonProfile.map((r) => `${r.client} (newPayload)`).join(' | ') + ' | ' + nonProfile.map((r) => `${r.client} (NP+FCU)`).join(' | ') + ' |');
  console.log('|---|---:|---:|' + nonProfile.map(() => '---:').join('|') + '|' + nonProfile.map(() => '---:').join('|') + '|');
  for (const name of measuredNames) {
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
    : path.join(RESULTS_DIR, `cross-client${suffix}-latest.json`);
  fs.writeFileSync(outPath, JSON.stringify({ timestamp: new Date().toISOString(), host: os.hostname(), arch: os.arch(), cpus: os.cpus().length, extraAccounts: EXTRA_ACCOUNTS, runs: allRuns }, null, 2));
  console.log(`\nSaved full results to ${outPath}`);
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
