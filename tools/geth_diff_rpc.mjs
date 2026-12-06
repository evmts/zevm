#!/usr/bin/env node
/**
 * Exhaustive live differential JSON-RPC + Engine API + State + Proofs + Tracing
 * parity test comparing ZEVM (`--storage-engine flat_lsm` including cold restart,
 * and `--storage-engine legacy_disk`) directly against live Geth (go-ethereum).
 *
 * Usage:
 *   node tools/geth_diff_rpc.mjs [--zevm-bin ./zig-out/bin/zevm] [--geth-image ethereum/client-go:latest] [--modes flat_lsm,legacy_disk]
 *
 * Requires Docker or rootless Podman for Geth, plus a native ZEVM binary.
 * Exits 0 only when EVERY differential assertion passes with 0 divergences.
 */

import http from 'node:http';
import net from 'node:net';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import crypto from 'node:crypto';
import { spawn, execFileSync } from 'node:child_process';
import {
  keccak256,
  rlpEncode,
  privKeyToAddress,
  signDigest,
  signEip1559Tx,
  makeEngineJwt,
  buildErc20Code,
  buildColdStorageCode,
  u256Hex,
  addrWordHex,
} from '../bench/cross-client/eth_tx.mjs';

const ROOT = path.resolve(path.dirname(new URL(import.meta.url).pathname), '..');

function parseArgs(argv) {
  const out = {};
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (!a.startsWith('--')) continue;
    const eq = a.indexOf('=');
    if (eq !== -1) out[a.slice(2, eq)] = a.slice(eq + 1);
    else if (i + 1 < argv.length && !argv[i + 1].startsWith('--')) out[a.slice(2)] = argv[++i];
    else out[a.slice(2)] = 'true';
  }
  return out;
}

const args = parseArgs(process.argv.slice(2));
const ZEVM_BIN = path.resolve(args['zevm-bin'] || path.join(ROOT, 'zig-out/bin/zevm'));
const GETH_IMAGE = args['geth-image'] || 'docker.io/ethereum/client-go:latest';
const MODES = (args.modes || 'flat_lsm,legacy_disk').split(',').filter(Boolean);
const CHAIN_ID = 133701;
const ZERO32 = '0x' + '00'.repeat(32);

function detectContainerRuntime() {
  for (const bin of ['docker', 'podman']) {
    try {
      execFileSync(bin, ['--version'], { stdio: 'ignore' });
      return bin;
    } catch {}
  }
  throw new Error('Neither docker nor podman found in PATH');
}

const CTR = detectContainerRuntime();

// --- Extra Transaction Signers (Legacy Type 0 + EIP-2930 Type 1) ---
function signLegacyTx({ chainId, nonce, gasPrice, gasLimit, to, value = 0n, data = '0x', privKey }) {
  const unsignedFields = [
    BigInt(nonce),
    BigInt(gasPrice),
    BigInt(gasLimit),
    to ? Buffer.from(to.slice(2), 'hex') : Buffer.alloc(0),
    BigInt(value),
    Buffer.from(data.startsWith('0x') ? data.slice(2) : data, 'hex'),
    BigInt(chainId),
    0n,
    0n,
  ];
  const sigHash = keccak256(rlpEncode(unsignedFields));
  const { r, s, yParity } = signDigest(privKey, sigHash);
  const v = BigInt(chainId) * 2n + 35n + BigInt(yParity);
  const signedFields = [...unsignedFields.slice(0, 6), v, r, s];
  return '0x' + rlpEncode(signedFields).toString('hex');
}

function signEip2930Tx({ chainId, nonce, gasPrice, gasLimit, to, value = 0n, data = '0x', accessList = [], privKey }) {
  const encodedAl = accessList.map(([addr, keys]) => [
    Buffer.from(addr.slice(2), 'hex'),
    keys.map((k) => Buffer.from(k.slice(2), 'hex')),
  ]);
  const unsignedFields = [
    BigInt(chainId),
    BigInt(nonce),
    BigInt(gasPrice),
    BigInt(gasLimit),
    to ? Buffer.from(to.slice(2), 'hex') : Buffer.alloc(0),
    BigInt(value),
    Buffer.from(data.startsWith('0x') ? data.slice(2) : data, 'hex'),
    encodedAl,
  ];
  const unsignedPayload = Buffer.concat([Buffer.from([0x01]), rlpEncode(unsignedFields)]);
  const sigHash = keccak256(unsignedPayload);
  const { r, s, yParity } = signDigest(privKey, sigHash);
  const signedFields = [...unsignedFields, BigInt(yParity), r, s];
  return '0x' + Buffer.concat([Buffer.from([0x01]), rlpEncode(signedFields)]).toString('hex');
}

// --- Custom Multi-Behavior Diagnostic Contract ---
// Selector dispatch on first byte of calldata (calldataload(0) >> 248):
//   0x01: SSTORE(calldataload(1), calldataload(33)) + LOG2(slot, val, topic0=0x1111..., topic1=caller) + RETURN(val)
//   0x02: SLOAD(calldataload(1)) -> RETURN(val)
//   0x03: REVERT with ABI Error("ZEVM_DIFF_REVERT") -> 0x08c379a0...
//   0x04: BLOCKHASH(calldataload(1)) -> RETURN(32B hash)
//   0x05: STATICCALL(ERC20, balanceOf(calldataload(1))) -> RETURN(32B) (exercises subcalls for callTracer/accessList)
//   0x06: INVALID opcode (0xfe) -> consumes all gas and reverts with empty data
function buildDiagContractCode(erc20Addr) {
  const b = [];
  const op = (...xs) => b.push(...xs);
  const push1 = (v) => b.push(0x60, v & 0xff);
  const push2 = (v) => b.push(0x61, (v >> 8) & 0xff, v & 0xff);
  const push4 = (v) => b.push(0x63, (v >>> 24) & 0xff, (v >>> 16) & 0xff, (v >>> 8) & 0xff, v & 0xff);
  const push20 = (addr) => b.push(0x73, ...Buffer.from(addr.replace(/^0x/, ''), 'hex'));
  const push32 = (hex) => b.push(0x7f, ...Buffer.from(hex.replace(/^0x/, '').padStart(64, '0'), 'hex'));
  const pc = () => b.length;
  const patch = (pos, target) => { b[pos] = (target >> 8) & 0xff; b[pos + 1] = target & 0xff; };

  // sel = calldataload(0) >> 248
  push1(0x00); op(0x35); push1(0xf8); op(0x1c);
  const jumps = [];
  for (const tag of [1, 2, 3, 4, 5, 6]) {
    op(0x80); push1(tag); op(0x14);
    const pos = pc() + 1;
    push2(0); op(0x57);
    jumps.push(pos);
  }
  op(0x00); // default STOP

  // 0x01: SSTORE + LOG2 + RETURN
  patch(jumps[0], pc());
  op(0x5b, 0x50); // JUMPDEST, POP sel
  push1(0x21); op(0x35); // val
  push1(0x01); op(0x35); // slot -> [val, slot]
  op(0x81, 0x81, 0x55); // DUP2(val), DUP2(slot), SSTORE
  // mem[0..32] = slot, mem[32..64] = val
  push1(0x00); op(0x52); // MSTORE(0, slot) -> [val]
  op(0x80); push1(0x20); op(0x52); // MSTORE(32, val) -> [val]
  // LOG2(0, 64, topic0, caller)
  op(0x33); // caller
  push32('1111111111111111111111111111111111111111111111111111111111111111');
  push1(0x40); push1(0x00); op(0xa2);
  push1(0x20); push1(0x20); op(0xf3); // RETURN(32, 32) = val

  // 0x02: SLOAD + RETURN
  patch(jumps[1], pc());
  op(0x5b, 0x50);
  push1(0x01); op(0x35); op(0x54);
  push1(0x00); op(0x52); push1(0x20); push1(0x00); op(0xf3);

  // 0x03: REVERT("ZEVM_DIFF_REVERT")
  patch(jumps[2], pc());
  op(0x5b, 0x50);
  // 0x08c379a0 + offset 0x20 + len 16 + "ZEVM_DIFF_REVERT"
  push32('08c379a000000000000000000000000000000000000000000000000000000000');
  push1(0x00); op(0x52);
  push1(0x20); push1(0x04); op(0x52);
  push1(0x10); push1(0x24); op(0x52);
  push32(Buffer.from('ZEVM_DIFF_REVERT').toString('hex').padEnd(64, '0'));
  push1(0x44); op(0x52);
  push1(0x64); push1(0x00); op(0xfd); // REVERT(0, 100)

  // 0x04: BLOCKHASH(num)
  patch(jumps[3], pc());
  op(0x5b, 0x50);
  push1(0x01); op(0x35); op(0x40); // BLOCKHASH
  push1(0x00); op(0x52); push1(0x20); push1(0x00); op(0xf3);

  // 0x05: STATICCALL(erc20, balanceOf(arg))
  patch(jumps[4], pc());
  op(0x5b, 0x50);
  push4(0x70a08231); push1(0xe0); op(0x1b); push1(0x00); op(0x52); // mem[0..4] = balanceOf selector
  push1(0x01); op(0x35); push1(0x04); op(0x52); // mem[4..36] = addr
  push1(0x20); push1(0x40); push1(0x24); push1(0x00); push20(erc20Addr); op(0x5a, 0xfa); // STATICCALL
  op(0x50); // pop status
  push1(0x20); push1(0x40); op(0xf3); // RETURN(64, 32)

  // 0x06: INVALID
  patch(jumps[5], pc());
  op(0x5b, 0x50, 0xfe);

  return '0x' + Buffer.from(b).toString('hex');
}

// --- Network & RPC Helpers ---
function getFreePort() {
  return new Promise((resolve, reject) => {
    const srv = net.createServer();
    srv.unref();
    srv.on('error', reject);
    srv.listen(0, '127.0.0.1', () => {
      const { port } = srv.address();
      srv.close(() => resolve(port));
    });
  });
}

function rawHttpPost(port, bodyStr, headers = {}) {
  return new Promise((resolve, reject) => {
    const req = http.request(
      {
        hostname: '127.0.0.1',
        port,
        path: '/',
        method: 'POST',
        headers: {
          'content-type': 'application/json',
          'content-length': Buffer.byteLength(bodyStr),
          ...headers,
        },
      },
      (res) => {
        const chunks = [];
        res.on('data', (c) => chunks.push(c));
        res.on('end', () => resolve({ status: res.statusCode, body: Buffer.concat(chunks).toString('utf8') }));
      },
    );
    req.on('error', reject);
    req.end(bodyStr);
  });
}

let rpcSeq = 1;
async function rpcRaw(port, method, params = [], jwtHex = null) {
  const id = rpcSeq++;
  const payload = JSON.stringify({ jsonrpc: '2.0', id, method, params });
  const headers = jwtHex ? { authorization: `Bearer ${makeEngineJwt(jwtHex)}` } : {};
  const res = await rawHttpPost(port, payload, headers);
  return { status: res.status, json: JSON.parse(res.body) };
}

async function rpcOk(port, method, params = [], jwtHex = null) {
  const { json } = await rpcRaw(port, method, params, jwtHex);
  if (json.error) throw new Error(`RPC error on ${method}: ${JSON.stringify(json.error)}`);
  return json.result;
}

async function waitForRpc(port, timeoutMs = 60_000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    try {
      await rpcOk(port, 'eth_chainId', []);
      return;
    } catch {}
    await new Promise((r) => setTimeout(r, 150));
  }
  throw new Error(`Timed out waiting for RPC on port ${port}`);
}

// --- Client Launchers ---
async function startGeth({ genesisPath, jwtPath, rpcPort, enginePort }) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'zevm-geth-diff-'));
  const cname = `zevm-diff-geth-${process.pid}-${Date.now()}`;
  const runCtr = (cmdArgs) => execFileSync(CTR, cmdArgs, { stdio: 'pipe' }).toString('utf8');
  runCtr([
    'run', '--rm',
    '-v', `${dir}:/data`,
    '-v', `${genesisPath}:/genesis.json:ro`,
    GETH_IMAGE,
    'init', '--datadir', '/data', '--state.scheme=path', '/genesis.json',
  ]);
  const proc = spawn(CTR, [
    'run', '--rm', '--name', cname,
    '-p', `127.0.0.1:${rpcPort}:8545`,
    '-p', `127.0.0.1:${enginePort}:8551`,
    '-v', `${dir}:/data`,
    '-v', `${jwtPath}:/jwt.hex:ro`,
    GETH_IMAGE,
    '--datadir', '/data',
    '--networkid', String(CHAIN_ID),
    '--syncmode', 'full',
    '--state.scheme=path',
    '--history.state', '0',
    '--http', '--http.addr', '0.0.0.0', '--http.port', '8545',
    '--http.api', 'eth,net,web3,debug,txpool',
    '--http.vhosts', '*',
    '--authrpc.addr', '0.0.0.0', '--authrpc.port', '8551',
    '--authrpc.jwtsecret', '/jwt.hex',
    '--authrpc.vhosts', '*',
    '--nodiscover', '--maxpeers', '0',
    '--verbosity', '2',
  ], { stdio: ['ignore', 'pipe', 'pipe'] });
  let stderr = '';
  proc.stderr.on('data', (d) => { stderr += d.toString(); if (stderr.length > 8192) stderr = stderr.slice(-4096); });
  try {
    await waitForRpc(rpcPort, 60_000);
  } catch (e) {
    try { execFileSync(CTR, ['rm', '-f', cname], { stdio: 'ignore' }); } catch {}
    throw new Error(`Geth failed to start: ${e.message}\n${stderr}`);
  }
  return {
    rpcPort,
    enginePort,
    stop: async () => {
      try { execFileSync(CTR, ['rm', '-f', cname], { stdio: 'ignore' }); } catch {}
      fs.rmSync(dir, { recursive: true, force: true });
    },
  };
}

async function startZevm({ genesisPath, jwtPath, rpcPort, enginePort, datadir, storageEngine }) {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'zevm-diff-cfg-'));
  const cfgPath = path.join(tmpDir, 'zevm.json');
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
        },
      },
    },
  };
  fs.writeFileSync(cfgPath, JSON.stringify(cfg, null, 2));
  const proc = spawn(ZEVM_BIN, [
    '--config', cfgPath,
    '--authrpc.jwtsecret', jwtPath,
    '--datadir', datadir,
    '--storage-engine', storageEngine,
    '--cache-mb', '128',
    '--execution-apis',
  ], {
    env: { ...process.env, ZEVM_LOG_LEVEL: 'err' },
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  let stderr = '';
  proc.stderr.on('data', (d) => { stderr += d.toString(); if (stderr.length > 8192) stderr = stderr.slice(-4096); });
  const exited = new Promise((resolve) => proc.on('exit', resolve));
  try {
    await waitForRpc(rpcPort, 60_000);
  } catch (e) {
    proc.kill('SIGKILL');
    throw new Error(`ZEVM (${storageEngine}) failed to start: ${e.message}\n${stderr}`);
  }
  return {
    rpcPort,
    enginePort,
    stderrTail: () => stderr,
    stop: async () => {
      proc.kill('SIGINT');
      await Promise.race([exited, new Promise((r) => setTimeout(r, 15_000))]);
      try { proc.kill('SIGKILL'); } catch {}
      fs.rmSync(tmpDir, { recursive: true, force: true });
    },
  };
}

// --- Deep Structural Comparison Helpers ---
function deepDiff(a, b, p = '$', diffs = []) {
  if (a === b) return diffs;
  if (a === null || b === null || typeof a !== typeof b) {
    diffs.push(`${p}: geth=${JSON.stringify(a)} vs zevm=${JSON.stringify(b)}`);
    return diffs;
  }
  if (Array.isArray(a) !== Array.isArray(b)) {
    diffs.push(`${p}: array mismatch geth=${Array.isArray(a)} vs zevm=${Array.isArray(b)}`);
    return diffs;
  }
  if (Array.isArray(a)) {
    if (a.length !== b.length) diffs.push(`${p}.length: geth=${a.length} vs zevm=${b.length}`);
    const n = Math.min(a.length, b.length);
    for (let i = 0; i < n; i++) deepDiff(a[i], b[i], `${p}[${i}]`, diffs);
    return diffs;
  }
  if (typeof a === 'object') {
    const keys = new Set([...Object.keys(a), ...Object.keys(b)]);
    for (const k of [...keys].sort()) {
      if (!(k in a)) diffs.push(`${p}.${k}: missing in geth, zevm=${JSON.stringify(b[k])}`);
      else if (!(k in b)) diffs.push(`${p}.${k}: geth=${JSON.stringify(a[k])}, missing in zevm`);
      else deepDiff(a[k], b[k], `${p}.${k}`, diffs);
    }
    return diffs;
  }
  diffs.push(`${p}: geth=${JSON.stringify(a)} vs zevm=${JSON.stringify(b)}`);
  return diffs;
}

function stripBlockVolatile(blk) {
  if (!blk) return blk;
  const copy = { ...blk };
  // Both Geth and ZEVM should match on every consensus + standard execution-apis field;
  // normalize optional blockTimestamp on txs if only one side emits it when not in --execution-apis mode.
  if (Array.isArray(copy.transactions)) {
    copy.transactions = copy.transactions.map((tx) => {
      if (typeof tx !== 'object' || !tx) return tx;
      const t = { ...tx };
      delete t.yParity; // Geth emits yParity on EIP-2930/1559; check separately if needed
      return t;
    });
  }
  return copy;
}

function normalizeReceipt(r) {
  if (!r) return r;
  const copy = { ...r };
  if (Array.isArray(copy.logs)) {
    copy.logs = copy.logs.map((l) => {
      const lc = { ...l };
      delete lc.blockTimestamp;
      return lc;
    });
  }
  return copy;
}

function normalizeLog(l) {
  const copy = { ...l };
  delete copy.blockTimestamp;
  return copy;
}

// --- Seal 5 Diverse Blocks Using Live Geth Engine API ---
async function buildTestChain(geth, jwtHex) {
  const keys = [1n, 2n, 3n, 4n, 5n].map((i) => 0x1000n + i);
  const addrs = keys.map(privKeyToAddress);
  const CONTRACT_ERC20 = '0x000000000000000000000000000000000000c001';
  const CONTRACT_DIAG = '0x000000000000000000000000000000000000c002';
  const CONTRACT_STORAGE = '0x000000000000000000000000000000000000c003';
  const FEE_RECIPIENT = '0x000000000000000000000000000000000000fee1';

  const erc20Storage = {};
  for (const a of addrs) erc20Storage['0x' + addrWordHex(a)] = '0x' + u256Hex(1_000_000n);
  const alloc = {
    [CONTRACT_ERC20]: { balance: '0x0', code: buildErc20Code(), storage: erc20Storage },
    [CONTRACT_DIAG]: { balance: '0x0', code: buildDiagContractCode(CONTRACT_ERC20), storage: { ['0x' + u256Hex(7n)]: '0x' + u256Hex(42n) } },
    [CONTRACT_STORAGE]: { balance: '0x0', code: buildColdStorageCode() },
  };
  for (const a of addrs) alloc[a] = { balance: '0x' + (1000n * 10n ** 18n).toString(16) };

  const genesis = {
    config: {
      chainId: CHAIN_ID,
      homesteadBlock: 0,
      eip150Block: 0,
      eip155Block: 0,
      eip158Block: 0,
      eip170Block: 0,
      byzantiumBlock: 0,
      constantinopleBlock: 0,
      petersburgBlock: 0,
      istanbulBlock: 0,
      berlinBlock: 0,
      londonBlock: 0,
      terminalTotalDifficulty: 0,
      terminalTotalDifficultyPassed: true,
      shanghaiTime: 0,
      cancunTime: 0,
      blobSchedule: {
        cancun: { target: 3, max: 6, baseFeeUpdateFraction: 3338477 },
      },
    },
    nonce: '0x0',
    timestamp: '0x66000000',
    extraData: '0x',
    gasLimit: '0x1c9c380',
    difficulty: '0x0',
    mixHash: ZERO32,
    coinbase: '0x0000000000000000000000000000000000000000',
    baseFeePerGas: '0x3b9aca00',
    alloc,
  };

  return { genesis, keys, addrs, CONTRACT_ERC20, CONTRACT_DIAG, CONTRACT_STORAGE, FEE_RECIPIENT };
}

async function sealBlocksOnGeth(geth, jwtHex, ctx) {
  const { keys, addrs, CONTRACT_ERC20, CONTRACT_DIAG, CONTRACT_STORAGE, FEE_RECIPIENT } = ctx;
  const genesisBlock = await rpcOk(geth.rpcPort, 'eth_getBlockByNumber', ['0x0', false]);
  let headHash = genesisBlock.hash;
  let ts = Number(BigInt(genesisBlock.timestamp));
  const nonces = keys.map(() => 0n);
  const nextNonce = (i) => nonces[i]++;

  const sealed = [];
  const allTxHashes = [];

  async function sealOne(label, rawTxs) {
    for (const raw of rawTxs) {
      const txHash = await rpcOk(geth.rpcPort, 'eth_sendRawTransaction', [raw]);
      allTxHashes.push({ label, txHash, raw });
    }
    ts += 12;
    const prevRandao = '0x' + keccak256(Buffer.from(`diff-${label}-${ts}`)).toString('hex');
    const fcu = await rpcOk(geth.enginePort, 'engine_forkchoiceUpdatedV3', [
      { headBlockHash: headHash, safeBlockHash: headHash, finalizedBlockHash: headHash },
      {
        timestamp: '0x' + ts.toString(16),
        prevRandao,
        suggestedFeeRecipient: FEE_RECIPIENT,
        withdrawals: [],
        parentBeaconBlockRoot: ZERO32,
      },
    ], jwtHex);
    const payloadId = fcu.payloadId;
    if (!payloadId) throw new Error(`Geth refused payload build for ${label}: ${JSON.stringify(fcu)}`);
    // Wait briefly so Geth's builder includes all queued txs
    await new Promise((r) => setTimeout(r, 250));
    const got = await rpcOk(geth.enginePort, 'engine_getPayloadV3', [payloadId], jwtHex);
    const payload = got.executionPayload;
    if (payload.transactions.length !== rawTxs.length) {
      throw new Error(`Geth included ${payload.transactions.length}/${rawTxs.length} txs in ${label}`);
    }
    const np = await rpcOk(geth.enginePort, 'engine_newPayloadV3', [payload, [], ZERO32], jwtHex);
    if (np.status !== 'VALID') throw new Error(`Geth newPayloadV3 ${label}: ${JSON.stringify(np)}`);
    await rpcOk(geth.enginePort, 'engine_forkchoiceUpdatedV3', [
      { headBlockHash: payload.blockHash, safeBlockHash: payload.blockHash, finalizedBlockHash: headHash },
      null,
    ], jwtHex);
    headHash = payload.blockHash;
    sealed.push({ label, payload, parentBeaconBlockRoot: ZERO32 });
  }

  const erc20Transfer = (to, amt) => '0xa9059cbb' + addrWordHex(to) + u256Hex(amt);
  const diagStore = (slot, val) => '0x01' + u256Hex(slot) + u256Hex(val);
  const diagRevert = () => '0x03';
  const diagBlockhash = (num) => '0x04' + u256Hex(num);
  const diagSubcall = (addr) => '0x05' + addrWordHex(addr);
  const diagInvalid = () => '0x06';

  // Block 1: Legacy (type 0), EIP-2930 (type 1), and EIP-1559 (type 2) transfers + ERC-20 transfer
  await sealOne('blk1_tx_types', [
    signLegacyTx({ chainId: CHAIN_ID, nonce: nextNonce(0), gasPrice: 3_000_000_000n, gasLimit: 21000n, to: addrs[1], value: 1_000_000n, privKey: keys[0] }),
    signEip2930Tx({
      chainId: CHAIN_ID,
      nonce: nextNonce(1),
      gasPrice: 3_000_000_000n,
      gasLimit: 100000n,
      to: CONTRACT_ERC20,
      data: erc20Transfer(addrs[2], 500n),
      accessList: [[CONTRACT_ERC20, ['0x' + addrWordHex(addrs[1]), '0x' + addrWordHex(addrs[2])]]],
      privKey: keys[1],
    }),
    signEip1559Tx({
      chainId: CHAIN_ID,
      nonce: nextNonce(2),
      maxPriorityFeePerGas: 1_000_000_000n,
      maxFeePerGas: 5_000_000_000n,
      gasLimit: 100000n,
      to: CONTRACT_ERC20,
      data: erc20Transfer(addrs[3], 250n),
      privKey: keys[2],
    }),
  ]);

  // Block 2: Storage writes, multi-topic logs, revert with reason, INVALID opcode, and subcall
  await sealOne('blk2_state_logs_reverts', [
    signEip1559Tx({ chainId: CHAIN_ID, nonce: nextNonce(0), maxPriorityFeePerGas: 1_000_000_000n, maxFeePerGas: 5_000_000_000n, gasLimit: 120000n, to: CONTRACT_DIAG, data: diagStore(1n, 0x1234n), privKey: keys[0] }),
    signEip1559Tx({ chainId: CHAIN_ID, nonce: nextNonce(1), maxPriorityFeePerGas: 1_500_000_000n, maxFeePerGas: 5_000_000_000n, gasLimit: 120000n, to: CONTRACT_DIAG, data: diagStore(2n, 0x5678n), privKey: keys[1] }),
    signEip1559Tx({ chainId: CHAIN_ID, nonce: nextNonce(2), maxPriorityFeePerGas: 2_000_000_000n, maxFeePerGas: 5_000_000_000n, gasLimit: 100000n, to: CONTRACT_DIAG, data: diagRevert(), privKey: keys[2] }),
    signEip1559Tx({ chainId: CHAIN_ID, nonce: nextNonce(3), maxPriorityFeePerGas: 500_000_000n, maxFeePerGas: 5_000_000_000n, gasLimit: 80000n, to: CONTRACT_DIAG, data: diagInvalid(), privKey: keys[3] }),
    signEip1559Tx({ chainId: CHAIN_ID, nonce: nextNonce(4), maxPriorityFeePerGas: 1_000_000_000n, maxFeePerGas: 5_000_000_000n, gasLimit: 100000n, to: CONTRACT_DIAG, data: diagSubcall(addrs[2]), privKey: keys[4] }),
  ]);

  // Block 3: Contract deployment (CREATE) + storage overwrite + storage zero-delete (slot 1 -> 0)
  // Minimal initcode deploying 3-byte runtime 0x602a00 (PUSH1 42; STOP)
  const deployInitCode = '0x62602a006000526003601df3';
  await sealOne('blk3_deploy_and_delete_slot', [
    signEip1559Tx({ chainId: CHAIN_ID, nonce: nextNonce(0), maxPriorityFeePerGas: 1_000_000_000n, maxFeePerGas: 5_000_000_000n, gasLimit: 150000n, to: null, data: deployInitCode, privKey: keys[0] }),
    signEip1559Tx({ chainId: CHAIN_ID, nonce: nextNonce(1), maxPriorityFeePerGas: 1_000_000_000n, maxFeePerGas: 5_000_000_000n, gasLimit: 120000n, to: CONTRACT_DIAG, data: diagStore(1n, 0n), privKey: keys[1] }),
    signEip1559Tx({ chainId: CHAIN_ID, nonce: nextNonce(2), maxPriorityFeePerGas: 1_000_000_000n, maxFeePerGas: 5_000_000_000n, gasLimit: 500000n, to: CONTRACT_STORAGE, data: '0x' + u256Hex(10n) + u256Hex(8n), privKey: keys[2] }),
  ]);

  // Block 4: BLOCKHASH opcode across ancestor blocks + more ERC-20 transfers
  await sealOne('blk4_blockhash_and_erc20', [
    signEip1559Tx({ chainId: CHAIN_ID, nonce: nextNonce(0), maxPriorityFeePerGas: 1_000_000_000n, maxFeePerGas: 5_000_000_000n, gasLimit: 100000n, to: CONTRACT_DIAG, data: diagBlockhash(1n), privKey: keys[0] }),
    signEip1559Tx({ chainId: CHAIN_ID, nonce: nextNonce(1), maxPriorityFeePerGas: 1_000_000_000n, maxFeePerGas: 5_000_000_000n, gasLimit: 100000n, to: CONTRACT_ERC20, data: erc20Transfer(addrs[4], 777n), privKey: keys[1] }),
  ]);

  // Block 5: Post-restart verification block (more transfers + storage mutation)
  await sealOne('blk5_post_restart_block', [
    signEip1559Tx({ chainId: CHAIN_ID, nonce: nextNonce(3), maxPriorityFeePerGas: 1_200_000_000n, maxFeePerGas: 5_000_000_000n, gasLimit: 120000n, to: CONTRACT_DIAG, data: diagStore(99n, 0xbeefn), privKey: keys[3] }),
    signEip1559Tx({ chainId: CHAIN_ID, nonce: nextNonce(4), maxPriorityFeePerGas: 1_000_000_000n, maxFeePerGas: 5_000_000_000n, gasLimit: 100000n, to: CONTRACT_ERC20, data: erc20Transfer(addrs[0], 111n), privKey: keys[4] }),
  ]);

  return { genesisBlock, sealed, allTxHashes, nonces };
}

// --- Differential Test Runner ---
async function runDiffSuite(modeName, geth, zevm, jwtHex, ctx, chain, restartFn) {
  let passed = 0;
  let failed = 0;
  const failures = [];

  function check(name, diffs) {
    if (diffs.length === 0) {
      passed++;
    } else {
      failed++;
      failures.push({ name, diffs: diffs.slice(0, 8) });
      console.error(`  [DIFF FAIL] ${modeName} :: ${name}`);
      for (const d of diffs.slice(0, 5)) console.error(`    - ${d}`);
    }
  }

  async function diffMethod(name, method, params, transform = (x) => x, useEngine = false) {
    const g = await rpcRaw(useEngine ? geth.enginePort : geth.rpcPort, method, params, useEngine ? jwtHex : null);
    const z = await rpcRaw(useEngine ? zevm.enginePort : zevm.rpcPort, method, params, useEngine ? jwtHex : null);
    if (g.json.error || z.json.error) {
      const diffs = [];
      if (Boolean(g.json.error) !== Boolean(z.json.error)) {
        diffs.push(`error presence: geth=${JSON.stringify(g.json.error)} vs zevm=${JSON.stringify(z.json.error)}`);
      } else if (g.json.error.code !== z.json.error.code) {
        diffs.push(`error.code: geth=${g.json.error.code} (${g.json.error.message}) vs zevm=${z.json.error.code} (${z.json.error.message})`);
      }
      if (g.json.error?.data !== undefined || z.json.error?.data !== undefined) {
        if (g.json.error?.data !== z.json.error?.data) {
          diffs.push(`error.data: geth=${g.json.error?.data} vs zevm=${z.json.error?.data}`);
        }
      }
      check(name, diffs);
      return;
    }
    check(name, deepDiff(transform(g.json.result), transform(z.json.result)));
  }

  const { addrs, CONTRACT_ERC20, CONTRACT_DIAG, CONTRACT_STORAGE } = ctx;

  // 1. Import blocks 1..4 via Engine API
  let prevHash = chain.genesisBlock.hash;
  for (let i = 0; i < 4; i++) {
    const item = chain.sealed[i];
    const np = await rpcOk(zevm.enginePort, 'engine_newPayloadV3', [item.payload, [], item.parentBeaconBlockRoot], jwtHex);
    check(`engine_newPayloadV3/${item.label}`, np.status === 'VALID' && np.latestValidHash === item.payload.blockHash ? [] : [`got ${JSON.stringify(np)}`]);
    const fcu = await rpcOk(zevm.enginePort, 'engine_forkchoiceUpdatedV3', [
      { headBlockHash: item.payload.blockHash, safeBlockHash: item.payload.blockHash, finalizedBlockHash: prevHash },
      null,
    ], jwtHex);
    check(`engine_forkchoiceUpdatedV3/${item.label}`, fcu.payloadStatus?.status === 'VALID' ? [] : [`got ${JSON.stringify(fcu)}`]);
    prevHash = item.payload.blockHash;
  }

  // 2. Cold restart mid-chain (for flat_lsm and legacy_disk), then import block 5!
  zevm = await restartFn(zevm);
  {
    const item = chain.sealed[4];
    const np = await rpcOk(zevm.enginePort, 'engine_newPayloadV3', [item.payload, [], item.parentBeaconBlockRoot], jwtHex);
    check(`engine_newPayloadV3/${item.label}_post_restart`, np.status === 'VALID' && np.latestValidHash === item.payload.blockHash ? [] : [`got ${JSON.stringify(np)}`]);
    const fcu = await rpcOk(zevm.enginePort, 'engine_forkchoiceUpdatedV3', [
      { headBlockHash: item.payload.blockHash, safeBlockHash: item.payload.blockHash, finalizedBlockHash: prevHash },
      null,
    ], jwtHex);
    check(`engine_forkchoiceUpdatedV3/${item.label}_post_restart`, fcu.payloadStatus?.status === 'VALID' ? [] : [`got ${JSON.stringify(fcu)}`]);
  }

  // 3. Basic chain/net/web3 methods
  await diffMethod('eth_chainId', 'eth_chainId', []);
  await diffMethod('net_version', 'net_version', []);
  await diffMethod('net_listening', 'net_listening', []);
  await diffMethod('net_peerCount', 'net_peerCount', []);
  await diffMethod('eth_syncing', 'eth_syncing', []);
  await diffMethod('eth_blockNumber', 'eth_blockNumber', []);
  await diffMethod('eth_blobBaseFee', 'eth_blobBaseFee', []);
  await diffMethod('web3_sha3', 'web3_sha3', ['0x68656c6c6f20776f726c64']);

  // 4. Historical & latest state reads (including pre-restart blocks 0..4 and post-restart block 5!)
  for (const tag of ['0x0', '0x1', '0x2', '0x3', '0x4', '0x5', 'earliest', 'latest', 'safe', 'finalized']) {
    await diffMethod(`eth_getBalance/addr0@${tag}`, 'eth_getBalance', [addrs[0], tag]);
    await diffMethod(`eth_getTransactionCount/addr0@${tag}`, 'eth_getTransactionCount', [addrs[0], tag]);
    await diffMethod(`eth_getCode/diag@${tag}`, 'eth_getCode', [CONTRACT_DIAG, tag]);
    await diffMethod(`eth_getStorageAt/diag_slot1@${tag}`, 'eth_getStorageAt', [CONTRACT_DIAG, '0x1', tag]);
    await diffMethod(`eth_getStorageAt/diag_slot2@${tag}`, 'eth_getStorageAt', [CONTRACT_DIAG, '0x2', tag]);
    await diffMethod(`eth_getStorageAt/diag_slot99@${tag}`, 'eth_getStorageAt', [CONTRACT_DIAG, '0x63', tag]);
    await diffMethod(`eth_getStorageAt/erc20_addr2@${tag}`, 'eth_getStorageAt', [CONTRACT_ERC20, '0x' + addrWordHex(addrs[2]), tag]);
  }

  // 5. EIP-1186 eth_getProof (accounts + live/zero/deleted slots)
  for (const [label, addr, slots] of [
    ['eoa', addrs[0], []],
    ['diag_live_and_deleted', CONTRACT_DIAG, ['0x1', '0x2', '0x7', '0x63', '0x999']],
    ['erc20', CONTRACT_ERC20, ['0x' + addrWordHex(addrs[1]), '0x' + addrWordHex(addrs[4])]],
    ['nonexistent', '0x000000000000000000000000000000000000dead', ['0x0']],
  ]) {
    const stripNodes = (p) => ({
      address: p.address.toLowerCase(),
      balance: p.balance,
      codeHash: p.codeHash,
      nonce: p.nonce,
      storageHash: p.storageHash,
      hasAccountProof: Array.isArray(p.accountProof) && p.accountProof.length > 0,
      storageProof: p.storageProof.map((s) => ({
        key: BigInt(s.key).toString(16),
        value: s.value,
        hasProof: Array.isArray(s.proof) && (p.storageHash === '0x56e81f171bcc55a6ff8345e692c0f86e5b48e01b996cadc001622fb5e363b421' || s.proof.length > 0),
      })),
    });
    await diffMethod(`eth_getProof/${label}@latest`, 'eth_getProof', [addr, slots, 'latest'], stripNodes);
  }

  // 6. Blocks, transactions, receipts (both pre-restart historical blocks and post-restart head!)
  for (const tag of ['0x0', '0x1', '0x2', '0x3', '0x4', '0x5', '0x99', 'earliest', 'latest', 'safe', 'finalized']) {
    await diffMethod(`eth_getBlockByNumber/${tag}/false`, 'eth_getBlockByNumber', [tag, false], stripBlockVolatile);
    await diffMethod(`eth_getBlockByNumber/${tag}/true`, 'eth_getBlockByNumber', [tag, true], stripBlockVolatile);
    await diffMethod(`eth_getBlockTransactionCountByNumber/${tag}`, 'eth_getBlockTransactionCountByNumber', [tag]);
    await diffMethod(`eth_getUncleCountByBlockNumber/${tag}`, 'eth_getUncleCountByBlockNumber', [tag]);
    if (tag !== '0x99') {
      await diffMethod(`eth_getBlockReceipts/${tag}`, 'eth_getBlockReceipts', [tag], (rs) => rs && rs.map(normalizeReceipt));
    }
  }
  for (const item of chain.sealed) {
    const bh = item.payload.blockHash;
    await diffMethod(`eth_getBlockByHash/${item.label}`, 'eth_getBlockByHash', [bh, true], stripBlockVolatile);
    await diffMethod(`eth_getBlockTransactionCountByHash/${item.label}`, 'eth_getBlockTransactionCountByHash', [bh]);
    await diffMethod(`eth_getUncleCountByBlockHash/${item.label}`, 'eth_getUncleCountByBlockHash', [bh]);
    await diffMethod(`eth_getTransactionByBlockHashAndIndex/${item.label}/0`, 'eth_getTransactionByBlockHashAndIndex', [bh, '0x0'], (tx) => {
      if (!tx) return tx;
      const t = { ...tx };
      delete t.yParity;
      return t;
    });
  }
  await diffMethod('eth_getBlockByHash/unknown', 'eth_getBlockByHash', ['0x' + 'ab'.repeat(32), false]);

  for (let i = 0; i < chain.allTxHashes.length; i++) {
    const { label, txHash } = chain.allTxHashes[i];
    await diffMethod(`eth_getTransactionByHash/${label}_${i}`, 'eth_getTransactionByHash', [txHash], (tx) => {
      if (!tx) return tx;
      const t = { ...tx };
      delete t.yParity;
      return t;
    });
    await diffMethod(`eth_getTransactionReceipt/${label}_${i}`, 'eth_getTransactionReceipt', [txHash], normalizeReceipt);
  }
  await diffMethod('eth_getTransactionByHash/unknown', 'eth_getTransactionByHash', ['0x' + 'cd'.repeat(32)]);
  await diffMethod('eth_getTransactionReceipt/unknown', 'eth_getTransactionReceipt', ['0x' + 'cd'.repeat(32)]);

  // 7. Raw RLP debug methods (EXACT BYTE-FOR-BYTE PARITY WITH GETH!)
  for (const tag of ['0x0', '0x1', '0x2', '0x3', '0x4', '0x5']) {
    await diffMethod(`debug_getRawHeader/${tag}`, 'debug_getRawHeader', [tag]);
    await diffMethod(`debug_getRawBlock/${tag}`, 'debug_getRawBlock', [tag]);
    await diffMethod(`debug_getRawReceipts/${tag}`, 'debug_getRawReceipts', [tag]);
  }
  await diffMethod('debug_getRawTransaction/tx0', 'debug_getRawTransaction', [chain.allTxHashes[0].txHash]);
  await diffMethod('debug_getRawTransaction/tx1_eip2930', 'debug_getRawTransaction', [chain.allTxHashes[1].txHash]);
  await diffMethod('debug_getRawTransaction/tx2_eip1559', 'debug_getRawTransaction', [chain.allTxHashes[2].txHash]);

  // 8. eth_getLogs & filter lifecycle
  const transferTopic = '0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef';
  const diagTopic = '0x' + '11'.repeat(32);
  await diffMethod('eth_getLogs/all', 'eth_getLogs', [{ fromBlock: '0x0', toBlock: 'latest' }], (ls) => ls.map(normalizeLog));
  await diffMethod('eth_getLogs/by_address', 'eth_getLogs', [{ fromBlock: '0x0', toBlock: '0x5', address: CONTRACT_ERC20 }], (ls) => ls.map(normalizeLog));
  await diffMethod('eth_getLogs/multi_address', 'eth_getLogs', [{ fromBlock: '0x1', toBlock: '0x5', address: [CONTRACT_ERC20, CONTRACT_DIAG] }], (ls) => ls.map(normalizeLog));
  await diffMethod('eth_getLogs/topic0', 'eth_getLogs', [{ fromBlock: '0x0', toBlock: 'latest', topics: [transferTopic] }], (ls) => ls.map(normalizeLog));
  await diffMethod('eth_getLogs/or_topics', 'eth_getLogs', [{ fromBlock: '0x0', toBlock: 'latest', topics: [[transferTopic, diagTopic]] }], (ls) => ls.map(normalizeLog));
  await diffMethod('eth_getLogs/wildcard_topic1', 'eth_getLogs', [{ fromBlock: '0x0', toBlock: 'latest', topics: [null, '0x' + addrWordHex(addrs[1])] }], (ls) => ls.map(normalizeLog));
  await diffMethod('eth_getLogs/by_blockHash', 'eth_getLogs', [{ blockHash: chain.sealed[1].payload.blockHash }], (ls) => ls.map(normalizeLog));

  // Filter roundtrip
  const gFid = await rpcOk(geth.rpcPort, 'eth_newFilter', [{ fromBlock: '0x0', toBlock: 'latest', address: CONTRACT_DIAG }]);
  const zFid = await rpcOk(zevm.rpcPort, 'eth_newFilter', [{ fromBlock: '0x0', toBlock: 'latest', address: CONTRACT_DIAG }]);
  const gFLogs = (await rpcOk(geth.rpcPort, 'eth_getFilterLogs', [gFid])).map(normalizeLog);
  const zFLogs = (await rpcOk(zevm.rpcPort, 'eth_getFilterLogs', [zFid])).map(normalizeLog);
  check('eth_newFilter+eth_getFilterLogs', deepDiff(gFLogs, zFLogs));
  check('eth_uninstallFilter', deepDiff(
    await rpcOk(geth.rpcPort, 'eth_uninstallFilter', [gFid]),
    await rpcOk(zevm.rpcPort, 'eth_uninstallFilter', [zFid]),
  ));

  // 9. eth_call (historical, latest, revert data, BLOCKHASH, subcall, state overrides, block overrides!)
  const callBal = (a) => ({ to: CONTRACT_ERC20, data: '0x70a08231' + addrWordHex(a) });
  await diffMethod('eth_call/erc20_balanceOf@latest', 'eth_call', [callBal(addrs[4]), 'latest']);
  await diffMethod('eth_call/erc20_balanceOf@0x1', 'eth_call', [callBal(addrs[4]), '0x1']);
  await diffMethod('eth_call/diag_sload_slot99@latest', 'eth_call', [{ to: CONTRACT_DIAG, data: '0x02' + u256Hex(99n) }, 'latest']);
  await diffMethod('eth_call/diag_sload_slot1_deleted@latest', 'eth_call', [{ to: CONTRACT_DIAG, data: '0x02' + u256Hex(1n) }, 'latest']);
  await diffMethod('eth_call/diag_sload_slot1_before_delete@0x2', 'eth_call', [{ to: CONTRACT_DIAG, data: '0x02' + u256Hex(1n) }, '0x2']);
  await diffMethod('eth_call/diag_blockhash_blk1@latest', 'eth_call', [{ to: CONTRACT_DIAG, data: '0x04' + u256Hex(1n) }, 'latest']);
  await diffMethod('eth_call/diag_subcall@latest', 'eth_call', [{ to: CONTRACT_DIAG, data: '0x05' + addrWordHex(addrs[2]) }, 'latest']);
  await diffMethod('eth_call/revert_reason_data', 'eth_call', [{ to: CONTRACT_DIAG, data: '0x03' }, 'latest']);
  await diffMethod('eth_call/stateOverride_stateDiff', 'eth_call', [
    { to: CONTRACT_DIAG, data: '0x02' + u256Hex(7n) },
    'latest',
    { [CONTRACT_DIAG]: { stateDiff: { ['0x' + u256Hex(7n)]: '0x' + u256Hex(9999n) } } },
  ]);
  await diffMethod('eth_call/stateOverride_code', 'eth_call', [
    { to: addrs[0] },
    'latest',
    { [addrs[0]]: { code: '0x604260005260206000f3' } },
  ]);

  // 10. eth_estimateGas & eth_createAccessList
  await diffMethod('eth_estimateGas/simple_transfer', 'eth_estimateGas', [{ from: addrs[0], to: addrs[1], value: '0x100' }, 'latest']);
  await diffMethod('eth_estimateGas/revert_reason', 'eth_estimateGas', [{ from: addrs[0], to: CONTRACT_DIAG, data: '0x03' }, 'latest']);
  await diffMethod('eth_createAccessList/subcall', 'eth_createAccessList', [{ from: addrs[0], to: CONTRACT_DIAG, data: '0x05' + addrWordHex(addrs[2]) }, 'latest'], (res) => ({
    gasUsed: res.gasUsed,
    accessList: [...(res.accessList || [])]
      .map((e) => ({ address: e.address.toLowerCase(), storageKeys: [...(e.storageKeys || [])].sort() }))
      .sort((a, b) => a.address.localeCompare(b.address)),
  }));

  // 11. eth_feeHistory
  await diffMethod('eth_feeHistory/5_blocks_percentiles', 'eth_feeHistory', ['0x5', 'latest', [10, 50, 90]]);

  // 12. eth_simulateV1 (both validation fee-too-low error code AND successful execution!)
  await diffMethod('eth_simulateV1/fee_below_base_fee_-38012', 'eth_simulateV1', [{
    blockStateCalls: [{
      calls: [
        { from: addrs[0], to: CONTRACT_ERC20, data: '0xa9059cbb' + addrWordHex(addrs[1]) + u256Hex(50n) },
      ],
    }],
    validation: true,
    traceTransfers: true,
  }, 'latest']);
  await diffMethod('eth_simulateV1/transfer_and_call', 'eth_simulateV1', [{
    blockStateCalls: [{
      calls: [
        { from: addrs[0], to: CONTRACT_ERC20, maxFeePerGas: '0x12a05f200', maxPriorityFeePerGas: '0x3b9aca00', data: '0xa9059cbb' + addrWordHex(addrs[1]) + u256Hex(50n) },
        { from: addrs[0], to: CONTRACT_ERC20, maxFeePerGas: '0x12a05f200', maxPriorityFeePerGas: '0x3b9aca00', data: '0x70a08231' + addrWordHex(addrs[1]) },
      ],
    }],
    validation: true,
    traceTransfers: true,
  }, 'latest'], (blocks) => blocks.map((b) => ({
    number: b.number,
    calls: b.calls.map((c) => ({ status: c.status, returnData: c.returnData, logsCount: c.logs.length })),
  })));

  // 13. debug_traceTransaction / debug_traceBlockByNumber / debug_traceCall
  const normalizeCallTrace = (t) => {
    if (!t || typeof t !== 'object') return t;
    const out = {
      from: t.from?.toLowerCase(),
      to: t.to?.toLowerCase(),
      type: t.type,
      input: t.input,
      output: t.output,
      error: t.error,
      revertReason: t.revertReason,
    };
    if (t.calls) out.calls = t.calls.map(normalizeCallTrace);
    return out;
  };
  // Trace ERC-20 transfer, subcall, and revert tx!
  await diffMethod('debug_traceTransaction/erc20_callTracer', 'debug_traceTransaction', [chain.allTxHashes[2].txHash, { tracer: 'callTracer' }], normalizeCallTrace);
  await diffMethod('debug_traceTransaction/subcall_callTracer', 'debug_traceTransaction', [chain.allTxHashes[7].txHash, { tracer: 'callTracer' }], normalizeCallTrace);
  await diffMethod('debug_traceTransaction/revert_callTracer', 'debug_traceTransaction', [chain.allTxHashes[5].txHash, { tracer: 'callTracer' }], normalizeCallTrace);
  await diffMethod('debug_traceCall/subcall_callTracer', 'debug_traceCall', [{ from: addrs[0], to: CONTRACT_DIAG, data: '0x05' + addrWordHex(addrs[2]) }, 'latest', { tracer: 'callTracer' }], normalizeCallTrace);

  // 14. txpool_* & Engine payload bodies
  await diffMethod('txpool_status', 'txpool_status', []);
  await diffMethod('txpool_content', 'txpool_content', []);
  await diffMethod('engine_getPayloadBodiesByHashV1', 'engine_getPayloadBodiesByHashV1', [[chain.sealed[0].payload.blockHash, chain.sealed[4].payload.blockHash]], (x) => x, true);
  await diffMethod('engine_getPayloadBodiesByRangeV1', 'engine_getPayloadBodiesByRangeV1', ['0x1', '0x5'], (x) => x, true);

  // 15. JSON-RPC 2.0 protocol & error-code edge cases
  {
    const gParse = JSON.parse((await rawHttpPost(geth.rpcPort, '{not valid json')).body);
    const zParse = JSON.parse((await rawHttpPost(zevm.rpcPort, '{not valid json')).body);
    check('jsonrpc/parse_error_-32700', gParse.error?.code === -32700 && zParse.error?.code === -32700 ? [] : [`geth=${JSON.stringify(gParse)} zevm=${JSON.stringify(zParse)}`]);

    await diffMethod('jsonrpc/unknown_method_-32601', 'eth_definitelyDoesNotExist', []);
    await diffMethod('jsonrpc/invalid_params_-32602', 'eth_getBalance', ['not-an-address', 'latest']);

    // Batch request
    const batchReq = JSON.stringify([
      { jsonrpc: '2.0', id: 1, method: 'eth_chainId', params: [] },
      { jsonrpc: '2.0', id: 2, method: 'eth_blockNumber', params: [] },
      { jsonrpc: '2.0', id: 3, method: 'eth_noSuchMethod', params: [] },
    ]);
    const gBatch = JSON.parse((await rawHttpPost(geth.rpcPort, batchReq)).body);
    const zBatch = JSON.parse((await rawHttpPost(zevm.rpcPort, batchReq)).body);
    check('jsonrpc/batch_mixed', deepDiff(
      gBatch.map((r) => ({ id: r.id, result: r.result, errCode: r.error?.code })),
      zBatch.map((r) => ({ id: r.id, result: r.result, errCode: r.error?.code })),
    ));
  }

  return { zevm, passed, failed, failures };
}

async function main() {
  if (!fs.existsSync(ZEVM_BIN)) throw new Error(`ZEVM binary not found at ${ZEVM_BIN}`);
  const workDir = fs.mkdtempSync(path.join(os.tmpdir(), 'zevm-geth-diff-work-'));
  const genesisPath = path.join(workDir, 'genesis.json');
  const jwtPath = path.join(workDir, 'jwt.hex');
  const jwtHex = crypto.randomBytes(32).toString('hex');
  fs.writeFileSync(jwtPath, jwtHex);

  const ctx = await buildTestChain(null, jwtHex);
  fs.writeFileSync(genesisPath, JSON.stringify(ctx.genesis, null, 2));

  const gethRpcPort = await getFreePort();
  const gethEnginePort = await getFreePort();
  console.log(`[geth-diff] Starting Geth (${GETH_IMAGE}) via ${CTR}...`);
  const geth = await startGeth({ genesisPath, jwtPath, rpcPort: gethRpcPort, enginePort: gethEnginePort });

  let totalPassed = 0;
  let totalFailed = 0;
  try {
    const gethVer = await rpcOk(geth.rpcPort, 'web3_clientVersion', []);
    console.log(`[geth-diff] Geth ready: ${gethVer}`);
    const chain = await sealBlocksOnGeth(geth, jwtHex, ctx);
    console.log(`[geth-diff] Sealed ${chain.sealed.length} multi-type canonical blocks (${chain.allTxHashes.length} txs) on Geth`);

    for (const mode of MODES) {
      const datadir = path.join(workDir, `zevm-${mode}`);
      fs.mkdirSync(datadir, { recursive: true });
      const rpcPort = await getFreePort();
      const enginePort = await getFreePort();
      console.log(`[geth-diff] Testing ZEVM (--storage-engine ${mode}) vs Geth...`);
      let zevm = await startZevm({ genesisPath, jwtPath, rpcPort, enginePort, datadir, storageEngine: mode });
      try {
        const res = await runDiffSuite(mode, geth, zevm, jwtHex, ctx, chain, async (cur) => {
          await cur.stop();
          const newRpc = await getFreePort();
          const newEng = await getFreePort();
          return startZevm({ genesisPath, jwtPath, rpcPort: newRpc, enginePort: newEng, datadir, storageEngine: mode });
        });
        zevm = res.zevm;
        totalPassed += res.passed;
        totalFailed += res.failed;
        console.log(`[geth-diff] Mode ${mode}: ${res.passed}/${res.passed + res.failed} differential assertions PASSED (${res.failed} failed)`);
      } finally {
        await zevm.stop();
      }
    }
  } finally {
    await geth.stop();
    fs.rmSync(workDir, { recursive: true, force: true });
  }

  console.log(`[geth-diff] SUMMARY: ${totalPassed}/${totalPassed + totalFailed} assertions passed, ${totalFailed} failed`);
  if (totalFailed > 0) process.exit(1);
}

main().catch((e) => {
  console.error(e);
  process.exit(1);
});
