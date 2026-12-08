#!/usr/bin/env node
// Controlled steady-peer memory soak for one ZEVM binary (never a live node).
//
// Topology, all on loopback inside one scratch directory:
//
//   driver --eth_sendRawTransaction--> peer 1..N   (peer binary, same every run)
//                                         | devp2p eth/68+69 gossip
//                                         v
//   driver --newPayload + FCU---------> subject    (binary under test, flat_lsm)
//                                         ^ gossip
//   driver --FCU(attrs) + getPayload--> builder    (peer binary, peer N+1)
//
// As on a public network the subject only validates: every `--block-time` the
// builder assembles a block from its gossiped pool and the driver hands that
// payload to the subject. The subject serves headers and bodies to every peer
// and re-announces transactions to them. Peer count is N + 1 throughout. The driver samples /proc/<pid>/status of the subject every
// `--sample-secs` and decides "plateau" from the criteria in `soak_stats.mjs`.
//
// Usage:
//   node bench/cross-client/peer_soak.mjs --subject-bin=<path> --peer-bin=<path> \
//     --peers=40 --duration-min=60 --tx-rate=150 --label=<name> --out=<json> \
//     [--subject-commit=<sha>] [--subject-env=ZEVM_HEAP_ACCOUNTING=1,ZEVM_ALLOCATOR=c] \
//     [--block-time=2] [--cache-mb=2048] [--sample-secs=10] [--workdir=<dir>]

import { spawn } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { privKeyToAddress, signEip1559Tx, makeEngineJwt } from './eth_tx.mjs';
import { parseProcStatus, parsePrometheus, evaluatePlateau, PLATEAU_CRITERIA } from './soak_stats.mjs';

const args = Object.fromEntries(
  process.argv.slice(2).map((a) => {
    const i = a.indexOf('=');
    return i < 0 ? [a.replace(/^--/, ''), 'true'] : [a.slice(2, i), a.slice(i + 1)];
  }),
);
const need = (k) => {
  if (!args[k]) throw new Error(`missing --${k}`);
  return args[k];
};

const SUBJECT_BIN = path.resolve(need('subject-bin'));
const PEER_BIN = path.resolve(need('peer-bin'));
const OUT_PATH = path.resolve(need('out'));
const LABEL = args.label || path.basename(SUBJECT_BIN);
const PEERS = Number(args.peers || 40);
const DURATION_S = Number(args['duration-min'] || 60) * 60;
const TX_RATE = Number(args['tx-rate'] || 150);
const BLOCK_TIME_S = Number(args['block-time'] || 2);
const CACHE_MB = Number(args['cache-mb'] || 2048);
const SAMPLE_S = Number(args['sample-secs'] || 10);
const SUBJECT_FLAGS = (args['subject-flags'] || '').split(/\s+/).filter(Boolean);
const SUBJECT_ENV = Object.fromEntries(
  (args['subject-env'] || '').split(',').filter(Boolean).map((kv) => kv.split('=')),
);
const SENDER_COUNT = Number(args.senders || 512);
const FINALITY_LAG = 64;

const CHAIN_ID = 31337;
const GAS_LIMIT = 60_000_000;
const JWT_SECRET = '7365637265747365637265747365637265747365637265747365637265747365';
const FEE_RECIPIENT = '0x000000000000000000000000000000000000fee1';
const ZERO32 = '0x' + '00'.repeat(32);

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const log = (msg) => console.log(`[${new Date().toISOString()}] ${msg}`);
const sha256File = (file) => crypto.createHash('sha256').update(fs.readFileSync(file)).digest('hex');

const senders = Array.from({ length: SENDER_COUNT }, (_, i) => {
  const privKey = BigInt(i + 1) * 0x10001n + 0x50a4c0ffee1234n;
  return { privKey, address: privKeyToAddress(privKey), nonce: 0 };
});

function buildGenesis() {
  const alloc = { [FEE_RECIPIENT.slice(2)]: { balance: '0x1' } };
  for (const s of senders) alloc[s.address.slice(2)] = { balance: '0x' + (10n ** 24n).toString(16) };
  return {
    config: {
      chainId: CHAIN_ID,
      homesteadBlock: 0, eip150Block: 0, eip155Block: 0, eip158Block: 0, byzantiumBlock: 0,
      constantinopleBlock: 0, petersburgBlock: 0, istanbulBlock: 0, berlinBlock: 0, londonBlock: 0,
      mergeNetsplitBlock: 0, terminalTotalDifficulty: 0, terminalTotalDifficultyPassed: true,
      shanghaiTime: 0, cancunTime: 0,
      blobSchedule: { cancun: { target: 3, max: 6, baseFeeUpdateFraction: 3338477 } },
    },
    nonce: '0x0', timestamp: '0x0', extraData: '0x', gasLimit: '0x' + GAS_LIMIT.toString(16),
    difficulty: '0x0', mixHash: ZERO32, coinbase: '0x' + '00'.repeat(20),
    baseFeePerGas: '0x3b9aca00', excessBlobGas: '0x0', blobGasUsed: '0x0', alloc,
  };
}

function nodeConfig(genesisPath, rpcPort, enginePort) {
  const zeroForks = Object.fromEntries([
    'homesteadBlock', 'tangerineWhistleBlock', 'spuriousDragonBlock', 'byzantiumBlock', 'constantinopleBlock',
    'petersburgBlock', 'istanbulBlock', 'muirGlacierBlock', 'berlinBlock', 'londonBlock', 'arrowGlacierBlock',
    'grayGlacierBlock', 'mergeBlock', 'shanghaiTimestamp', 'cancunTimestamp',
  ].map((k) => [k, 0]));
  return {
    rpc: { host: '127.0.0.1', port: rpcPort },
    ...(enginePort ? { engineRpc: { host: '127.0.0.1', port: enginePort } } : {}),
    mode: {
      trusted: {
        chainId: CHAIN_ID,
        blobBaseFee: '1',
        mining: { type: 'manual' },
        genesis: genesisPath,
        hardfork: { ...zeroForks, pragueTimestamp: 9223372036854775807 },
      },
    },
  };
}

function freePort() {
  return new Promise((resolve, reject) => {
    const srv = net.createServer();
    srv.listen(0, '127.0.0.1', () => {
      const { port } = srv.address();
      srv.close(() => resolve(port));
    });
    srv.on('error', reject);
  });
}

const agent = new http.Agent({ keepAlive: true, maxSockets: 256 });

function httpRequest(port, method, urlPath, body, headers = {}) {
  return new Promise((resolve, reject) => {
    const req = http.request(
      { host: '127.0.0.1', port, path: urlPath, method, headers, agent, timeout: 30_000 },
      (res) => {
        const chunks = [];
        res.on('data', (c) => chunks.push(c));
        res.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
      },
    );
    req.on('timeout', () => req.destroy(new Error(`timeout ${urlPath}`)));
    req.on('error', reject);
    if (body) req.write(body);
    req.end();
  });
}

async function rpc(port, method, params = [], jwt = false) {
  const body = JSON.stringify({ jsonrpc: '2.0', id: 1, method, params });
  const headers = { 'content-type': 'application/json', 'content-length': Buffer.byteLength(body) };
  if (jwt) headers.authorization = `Bearer ${makeEngineJwt(JWT_SECRET)}`;
  // A server may close an idle keep-alive socket just as it is reused; that is
  // a transport hiccup, not an answer, so the same request is sent again.
  for (let attempt = 0; ; attempt++) {
    try {
      return JSON.parse(await httpRequest(port, 'POST', '/', body, headers));
    } catch (e) {
      // An empty body ("Unexpected end of JSON input") is the same hiccup seen from the other side.
      if (attempt >= 3 || !/socket hang up|ECONNRESET|EPIPE|Unexpected end of JSON/.test(e.message)) throw e;
      await sleep(50 * (attempt + 1));
    }
  }
}

async function waitFor(what, fn, timeoutMs) {
  const deadline = Date.now() + timeoutMs;
  let lastErr = null;
  while (Date.now() < deadline) {
    try {
      const v = await fn();
      if (v) return v;
    } catch (e) {
      lastErr = e;
    }
    await sleep(100);
  }
  throw new Error(`timed out waiting for ${what}${lastErr ? `: ${lastErr.message}` : ''}`);
}

function startNode(bin, argv, logPath, extraEnv = {}) {
  const fd = fs.openSync(logPath, 'a');
  const env = { ...process.env, ZEVM_LOG_LEVEL: args['log-level'] || 'warn', ...extraEnv };
  const proc = spawn(bin, argv, { env, stdio: ['ignore', fd, fd] });
  fs.closeSync(fd);
  proc.exited = new Promise((resolve) => proc.on('exit', (code, signal) => resolve({ code, signal })));
  return proc;
}

async function stopNode(proc) {
  if (proc.exitCode !== null || proc.signalCode !== null) return;
  proc.kill('SIGTERM');
  await Promise.race([proc.exited, sleep(15_000)]);
  if (proc.exitCode === null && proc.signalCode === null) proc.kill('SIGKILL');
}

async function main() {
  const workdir = fs.mkdtempSync(path.join(path.resolve(args.workdir || os.tmpdir()), `peer-soak-${LABEL}-`));
  const genesisPath = path.join(workdir, 'genesis.json');
  const jwtPath = path.join(workdir, 'jwt.hex');
  fs.writeFileSync(genesisPath, JSON.stringify(buildGenesis()));
  fs.writeFileSync(jwtPath, JWT_SECRET);
  const procs = [];
  const result = {
    schemaVersion: 1,
    kind: 'zevm-peer-soak',
    label: LABEL,
    environment: 'isolated loopback devnet, scratch datadir, not a public network',
    host: os.hostname(),
    startedAt: new Date().toISOString(),
    config: {
      peers: PEERS, durationSeconds: DURATION_S, txRatePerSecond: TX_RATE, blockTimeSeconds: BLOCK_TIME_S,
      cacheMb: CACHE_MB, sampleSeconds: SAMPLE_S, senders: SENDER_COUNT, subjectFlags: SUBJECT_FLAGS,
      subjectEnv: SUBJECT_ENV,
    },
    subject: { binaryPath: SUBJECT_BIN, binarySha256: sha256File(SUBJECT_BIN), commit: args['subject-commit'] || null },
    peerBinary: { binaryPath: PEER_BIN, binarySha256: sha256File(PEER_BIN), commit: args['peer-commit'] || null },
    plateauCriteria: PLATEAU_CRITERIA,
    samples: [],
  };
  try {
    // --- subject ---
    const [sRpc, sEngine, sMetrics, sP2p] = [await freePort(), await freePort(), await freePort(), await freePort()];
    const sCfg = path.join(workdir, 'subject.json');
    fs.writeFileSync(sCfg, JSON.stringify(nodeConfig(genesisPath, sRpc, sEngine)));
    const subject = startNode(SUBJECT_BIN, [
      '--config', sCfg, '--authrpc.jwtsecret', jwtPath,
      '--datadir', path.join(workdir, 'subject-data'), '--storage-engine', 'flat_lsm', '--cache-mb', String(CACHE_MB),
      '--p2p-port', String(sP2p), '--max-peers', String(PEERS + 8),
      '--metrics-port', String(sMetrics), ...SUBJECT_FLAGS,
    ], path.join(workdir, 'subject.log'), SUBJECT_ENV);
    procs.push(subject);
    await waitFor('subject rpc', async () => (await rpc(sRpc, 'eth_chainId')).result, 120_000);
    // The hash of the executable the kernel is running, not of the path we asked for.
    result.subject.procExeSha256 = sha256File(`/proc/${subject.pid}/exe`);
    result.subject.pid = subject.pid;
    if (result.subject.procExeSha256 !== result.subject.binarySha256) throw new Error('subject /proc exe hash != binary hash');
    const enode = (await rpc(sRpc, 'admin_nodeInfo')).result?.enode;
    if (!enode) throw new Error('subject has no enode (p2p disabled?)');
    const peerCount = async () => Number((await rpc(sRpc, 'net_peerCount')).result);

    // --- peers, one at a time so each takes its single slot on the subject ---
    const peerRpcPorts = [];
    for (let i = 0; i < PEERS; i++) {
      const [pRpc, pP2p] = [await freePort(), await freePort()];
      const cfg = path.join(workdir, `peer-${i}.json`);
      fs.writeFileSync(cfg, JSON.stringify(nodeConfig(genesisPath, pRpc, null)));
      procs.push(startNode(PEER_BIN, [
        '--config', cfg, '--p2p-port', String(pP2p), '--bootnodes', enode, '--max-peers', '1',
      ], path.join(workdir, `peer-${i}.log`)));
      await waitFor(`peer ${i} connected`, async () => (await peerCount()) >= i + 1, 60_000);
      peerRpcPorts.push(pRpc);
    }
    // --- builder: the last peer, driven through its own Engine API ---
    const [bRpc, bEngine, bP2p] = [await freePort(), await freePort(), await freePort()];
    const bCfg = path.join(workdir, 'builder.json');
    fs.writeFileSync(bCfg, JSON.stringify(nodeConfig(genesisPath, bRpc, bEngine)));
    procs.push(startNode(PEER_BIN, [
      '--config', bCfg, '--authrpc.jwtsecret', jwtPath, '--p2p-port', String(bP2p), '--bootnodes', enode, '--max-peers', '1',
      // --builder-flat=true builds on flat_lsm, the engine a public-network node uses.
      ...(args['builder-flat'] === 'true' ? ['--datadir', path.join(workdir, 'builder-data'), '--storage-engine', 'flat_lsm'] : []),
    ], path.join(workdir, 'builder.log')));
    const builder = procs[procs.length - 1];
    await waitFor('builder connected', async () => (await peerCount()) >= PEERS + 1, 60_000);
    const EXPECTED_PEERS = PEERS + 1;
    result.config.expectedPeers = EXPECTED_PEERS;
    log(`subject pid=${subject.pid} sha256=${result.subject.procExeSha256.slice(0, 12)} peers=${await peerCount()}`);

    // --- workload ---
    const counters = { txSent: 0, txRejected: 0, txIncluded: 0, txShed: 0, blocks: 0, blockErrors: 0, sendErrors: 0, sampleErrors: 0,
      buildMs: 0, subjectMs: 0, builderMs: 0,
    };
    const genesisBlock = (await rpc(sRpc, 'eth_getBlockByNumber', ['0x0', false])).result;
    const chain = [{ hash: genesisBlock.hash, timestamp: 0 }];
    let stop = false;
    let fatal = null;
    let txCursor = 0;

    let inFlight = 0;
    function sendTick(count) {
      for (let k = 0; k < count; k++) {
        // Shed load instead of queueing without bound when peers answer slowly.
        if (inFlight >= 2000) { counters.txShed++; continue; }
        const idx = txCursor++ % senders.length;
        const s = senders[idx];
        const raw = signEip1559Tx({
          chainId: CHAIN_ID, nonce: s.nonce++, maxPriorityFeePerGas: 1_000_000_000n, maxFeePerGas: 50_000_000_000n,
          // A fresh recipient per transaction: state grows as it does on a public network.
          gasLimit: 21_000, to: '0x' + (0x7000n * 2n ** 144n + BigInt(txCursor)).toString(16).padStart(40, '0'), value: 1n,
          data: '0x', privKey: s.privKey,
        });
        inFlight++;
        // A sender always enters through the same peer so its nonces stay ordered.
        rpc(peerRpcPorts[idx % PEERS], 'eth_sendRawTransaction', [raw]).then(
          (r) => { if (r.error) counters.txRejected++; else counters.txSent++; },
          () => { counters.sendErrors++; },
        ).finally(() => { inFlight--; });
      }
    }

    async function txLoop() {
      const tickMs = 100;
      let last = Date.now();
      let owed = 0;
      while (!stop) {
        const now = Date.now();
        // Owe by elapsed wall time so a slow tick does not lower the rate.
        owed = Math.min(owed + (TX_RATE * (now - last)) / 1000, TX_RATE * 2);
        last = now;
        const n = Math.floor(owed);
        owed -= n;
        if (n > 0) sendTick(n);
        await sleep(tickMs);
      }
    }

    // A built payload stays pending until the subject and the builder have both
    // accepted it; only then does the driver's chain advance. A transport error
    // mid-way is retried with the same payload on the next tick.
    let pending = null;
    const timed = async (key, fn) => {
      const t = Date.now();
      try {
        return await fn();
      } finally {
        counters[key] += Date.now() - t;
      }
    };

    async function buildPayload() {
      const head = chain[chain.length - 1];
      const finalized = chain[Math.max(0, chain.length - 1 - FINALITY_LAG)].hash;
      const state = { headBlockHash: head.hash, safeBlockHash: finalized, finalizedBlockHash: finalized };
      const timestamp = head.timestamp + 12;
      const attrs = {
        timestamp: '0x' + timestamp.toString(16), prevRandao: ZERO32, suggestedFeeRecipient: FEE_RECIPIENT,
        withdrawals: [], parentBeaconBlockRoot: ZERO32,
      };
      const fcu = await rpc(bEngine, 'engine_forkchoiceUpdatedV3', [state, attrs], true);
      const payloadId = fcu.result?.payloadId;
      if (!payloadId) throw new Error(`no payloadId: ${JSON.stringify(fcu).slice(0, 200)}`);
      const got = await rpc(bEngine, 'engine_getPayloadV3', [payloadId], true);
      const payload = got.result?.executionPayload;
      if (!payload) throw new Error(`getPayload: ${JSON.stringify(got).slice(0, 200)}`);
      return { payload, timestamp, accepted: new Set() };
    }

    async function buildBlock() {
      if (!pending) pending = await timed('buildMs', buildPayload);
      const { payload, timestamp, accepted } = pending;
      const finalIndex = Math.max(0, chain.length - FINALITY_LAG);
      const newFinal = chain[finalIndex].hash;
      const next = { headBlockHash: payload.blockHash, safeBlockHash: newFinal, finalizedBlockHash: newFinal };
      for (const [name, port, key] of [['subject', sEngine, 'subjectMs'], ['builder', bEngine, 'builderMs']]) {
        if (accepted.has(name)) continue;
        await timed(key, async () => {
          const np = await rpc(port, 'engine_newPayloadV3', [payload, [], ZERO32], true);
          if (np.result?.status !== 'VALID') throw new Error(`${name} newPayload: ${JSON.stringify(np).slice(0, 200)}`);
          const done = await rpc(port, 'engine_forkchoiceUpdatedV3', [next, null], true);
          if (done.result?.payloadStatus?.status !== 'VALID') throw new Error(`${name} fcu: ${JSON.stringify(done).slice(0, 200)}`);
        });
        accepted.add(name);
      }
      chain.push({ hash: payload.blockHash, timestamp });
      pending = null;
      counters.blocks++;
      counters.txIncluded += payload.transactions.length;
    }

    async function blockLoop() {
      while (!stop) {
        const t0 = Date.now();
        try {
          await buildBlock();
        } catch (e) {
          counters.blockErrors++;
          if (counters.blockErrors <= 5) log(`block error: ${e.message}`);
          // A node that rejects a block the other accepted cannot be retried into agreement.
          if (/newPayload: |fcu: /.test(e.message) && !/SYNCING/.test(e.message)) { fatal = e; stop = true; }
        }
        await sleep(Math.max(0, BLOCK_TIME_S * 1000 - (Date.now() - t0)));
      }
    }

    async function sample(t0) {
      const status = parseProcStatus(fs.readFileSync(`/proc/${subject.pid}/status`, 'utf8'));
      let metrics = {};
      try {
        metrics = parsePrometheus(await httpRequest(sMetrics, 'GET', '/metrics'), /^zevm_(process_|heap_|p2p_|lsm_|flat_|txpool_)/);
      } catch {
        // Old binaries may not expose every gauge; /proc is the common measure.
      }
      const row = {
        t: Math.round((Date.now() - t0) / 1000),
        peers: await peerCount(),
        ...status,
        head: chain.length - 1,
        ...counters,
        metrics,
      };
      result.samples.push(row);
      return row;
    }

    const t0 = Date.now();
    const loops = [txLoop(), blockLoop()];
    let nextLog = 0;
    while (Date.now() - t0 < DURATION_S * 1000) {
      if (fatal) throw fatal;
      if (builder.exitCode !== null || builder.signalCode !== null) {
        throw new Error(`builder exited during the soak (code=${builder.exitCode} signal=${builder.signalCode})`);
      }
      if (subject.exitCode !== null || subject.signalCode !== null) {
        throw new Error(`subject exited during the soak (code=${subject.exitCode} signal=${subject.signalCode})`);
      }
      let row = null;
      try {
        row = await sample(t0);
      } catch (e) {
        // One failed sample is a gap in the series, never a reason to lose the run.
        counters.sampleErrors++;
        log(`sample error: ${e.message}`);
      }
      if (row && row.t >= nextLog) {
        log(
          `t=${row.t}s peers=${row.peers} rss=${row.vmRssMiB} anon=${row.rssAnonMiB} file=${row.rssFileMiB} ` +
          `thr=${row.threads} head=${row.head} sent=${row.txSent} incl=${row.txIncluded} rej=${row.txRejected} ` +
          `shed=${row.txShed} ms/blk build=${Math.round(row.buildMs / Math.max(1, row.blocks))} ` +
          `subject=${Math.round(row.subjectMs / Math.max(1, row.blocks))} builder=${Math.round(row.builderMs / Math.max(1, row.blocks))}`,
        );
        nextLog += 60;
      }
      fs.writeFileSync(OUT_PATH + '.partial', JSON.stringify(result));
      await sleep(SAMPLE_S * 1000);
    }
    stop = true;
    await Promise.all(loops);
    result.finishedAt = new Date().toISOString();
    result.totals = counters;
    result.plateau = evaluatePlateau(result.samples, EXPECTED_PEERS);
    log(`plateau=${result.plateau.plateau} ${result.plateau.summary}`);
  } finally {
    await Promise.all(procs.map(stopNode));
    fs.mkdirSync(path.dirname(OUT_PATH), { recursive: true });
    fs.writeFileSync(OUT_PATH, JSON.stringify(result, null, 1));
    fs.rmSync(OUT_PATH + '.partial', { force: true });
    if (args['keep-workdir'] !== 'true') fs.rmSync(workdir, { recursive: true, force: true });
  }
}

main().catch((err) => {
  console.error(`[FAIL] ${err.stack || err.message}`);
  process.exit(1);
});
