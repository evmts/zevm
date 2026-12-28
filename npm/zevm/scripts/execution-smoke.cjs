const assert = require('node:assert/strict');
const { createHook } = require('node:async_hooks');
const fs = require('node:fs');
const http = require('node:http');
const os = require('node:os');
const path = require('node:path');
const native = require(path.resolve(process.argv[2]));
const txHistory = require('./tx-history.cjs');
for (const fork of ['frontier', 'tangerineWhistle']) txHistory.forkBoundary(native, fork, false);
for (const fork of ['spuriousDragon', 'cancun']) txHistory.forkBoundary(native, fork, true);
for (const fork of ['prague', 'osaka']) txHistory.gasCap(native, fork);
txHistory.rejected(native);
assert.deepEqual(txHistory.createSequence(native, true), txHistory.createSequence(native, false));
console.log('Managed signing, submission errors, Osaka cap and CREATE receipts passed');
const indexes = native.nodeCreate('{}');
try {
  require('./index-history.cjs')(json => native.nodeRpc(indexes, json));
} finally {
  native.nodeDestroy(indexes);
}
const simulation = native.nodeCreate('{}');
try {
  require('./simulation-history.cjs')(json => native.nodeRpc(simulation, json));
} finally {
  native.nodeDestroy(simulation);
}
const runtimeHistory = native.nodeCreate('{}');
try {
  require('./runtime-history.cjs')(json => native.nodeRpc(runtimeHistory, json));
} finally {
  native.nodeDestroy(runtimeHistory);
}
const historical = native.nodeCreate('{}');
try {
  require('./rpc-history.cjs')(json => native.nodeRpc(historical, json));
} finally {
  native.nodeDestroy(historical);
}
const node = native.nodeCreate('{"chain_id":31337}');
const other = native.nodeCreate('{}');
const address = '0x0000000000000000000000000000000000000123';
const rpc = (method, params = [], handle = node) => JSON.parse(native.nodeRpc(handle, JSON.stringify({ jsonrpc: '2.0', id: 1, method, params })));
try {
  assert.equal(rpc('eth_chainId').result, '0x7a69');
  assert.equal(rpc('anvil_reset', [{forking:{jsonRpcUrl:'http://127.0.0.1:1',blockNumber:1}}], other).error, undefined);
  assert.equal(rpc('anvil_reset', [null], other).error, undefined);
  for (const value of ['0x9', '0x' + '0'.repeat(63) + '9']) {
    assert.equal(rpc('anvil_setStorageAt', [address, '0x0', value]).error, undefined);
    assert.equal(rpc('eth_getStorageAt', [address, '0x0', 'latest']).result, '0x' + '0'.repeat(63) + '9');
  }
  assert.equal(rpc('anvil_setStorageAt', [address, '0x0', '-0x1']).error.code, -32602);
  assert.equal(JSON.parse(native.nodeRpc(node, '{"jsonrpc":"2.0","id":1,"method":"evm_mine"}')).error, undefined);
  for (const interval of [0, '0x0']) assert.equal(rpc('evm_setIntervalMining', [interval]).error, undefined);
  for (const interval of [-1, 1.5, '0x00']) assert.equal(rpc('evm_setIntervalMining', [interval]).error.code, -32602);
  assert.equal(rpc('evm_setAutomine', [true]).error, undefined);
  const [from] = rpc('eth_accounts').result;
  assert.equal(rpc('eth_call', [{from, data:'0x602a60005260206000f3'}, 'latest']).result, '0x' + '0'.repeat(62) + '2a');
  assert.equal(rpc('evm_setAutomine', [false]).error, undefined);
  const deployment = rpc('eth_sendTransaction', [{from, data: '0x600a600c600039600a6000f3602a60005260206000f3'}]);
  assert.equal(deployment.error, undefined);
  const pendingTx = rpc('eth_getTransactionByHash', [deployment.result]).result;
  assert.equal(pendingTx.hash, deployment.result);
  assert.equal(pendingTx.blockHash, null);
  assert.equal(pendingTx.blockNumber, null);
  assert.equal(pendingTx.transactionIndex, null);
  assert.equal('blockTimestamp' in pendingTx, false);
  assert.equal(rpc('evm_mine').error, undefined);
  const tx = rpc('eth_getTransactionByHash', [deployment.result]).result;
  assert.equal(tx.hash, deployment.result);
  assert.equal(tx.transactionIndex, '0x0');
  for (const [method, selector] of [['eth_getBlockByNumber', tx.blockNumber], ['eth_getBlockByHash', tx.blockHash]]) {
    const [included] = rpc(method, [selector, true]).result.transactions;
    assert.equal(included.hash, tx.hash);
    assert.equal('blockTimestamp' in included, false);
  }
  assert.equal('blockTimestamp' in tx, false);
  const receipt = rpc('eth_getTransactionReceipt', [deployment.result]).result;
  assert.equal(receipt.status, '0x1');
  assert.equal(rpc('eth_call', [{to: receipt.contractAddress}, 'latest']).result, '0x' + '0'.repeat(62) + '2a');
  assert.equal(rpc('anvil_setBalance', [address, '0x2a']).error, undefined);
  assert.equal(rpc('eth_getBalance', [address, 'latest']).result, '0x2a');
  assert.equal(rpc('eth_getBalance', [address, 'latest'], other).result, '0x0');
  assert.equal(rpc('anvil_setCode', [address, '0x602a60005260206000f3']).error, undefined);
  assert.equal(rpc('eth_call', [{ to: address }, 'latest']).result, '0x' + '0'.repeat(62) + '2a');
  assert.deepEqual(rpc('missing_method'), { jsonrpc: '2.0', id: 1, error: { code: -32601, message: 'Method not found' } });
  assert.equal(JSON.parse(native.nodeRpc(node, '{')).error.code, -32700);
  assert.equal(native.nodeRpc(node, JSON.stringify({ jsonrpc: '2.0', method: 'anvil_setBalance', params: [address, '0x3'] })), null);
  assert.equal(rpc('eth_getBalance', [address, 'latest']).result, '0x3');
  assert.equal(rpc('anvil_setCode', [address, '0x60006000a000']).error, undefined);
  const logged = rpc('eth_sendTransaction', [{from, to: address}]).result;
  assert.equal(rpc('evm_mine').error, undefined);
  const loggedReceipt = rpc('eth_getTransactionReceipt', [logged]).result;
  assert.equal('blockTimestamp' in loggedReceipt, false);
  assert.equal(loggedReceipt.logs.length, 1);
  assert.equal('blockTimestamp' in loggedReceipt.logs[0], false);
  const logs = rpc('eth_getLogs', [{blockHash: loggedReceipt.blockHash, address}]).result;
  assert.equal(logs.length, 1);
  assert.equal('blockTimestamp' in logs[0], false);
  const trace = rpc('debug_traceCall', [{to:address}, 'latest']).result;
  assert.equal(trace.failed, false);
  assert.ok(Array.isArray(trace.structLogs) && trace.structLogs.length > 0);
  const blockFilter = rpc('eth_newBlockFilter').result;
  assert.match(blockFilter, /^0x[0-9a-f]+$/i);
  assert.equal(rpc('eth_uninstallFilter', [blockFilter]).result, true);
  const txTrace = rpc('debug_traceTransaction', [logged]).result;
  assert.equal(txTrace.failed, false);
  assert.ok(Array.isArray(txTrace.structLogs) && txTrace.structLogs.length > 0);
  assert.equal(rpc('debug_traceTransaction', ['0x' + '00'.repeat(32)]).error.code, -32000);
  assert.equal(rpc('debug_traceUnsupported', []).error.code, -32601);
  rpc('anvil_setCode', [address, '0x5b600056']);
  const exhausted = rpc('eth_call', [{to:address,gas:'0x5300'}, 'latest']);
  assert.deepEqual(exhausted.error, {code:-32000,message:'out of gas'});
  const snapshot = rpc('evm_snapshot').result;
  rpc('anvil_setBalance', [address, '0x9']);
  assert.equal(rpc('evm_revert', [snapshot]).result, true);
  assert.equal(rpc('eth_getBalance', [address, 'latest']).result, '0x3');
} finally {
  native.nodeDestroy(node);
  native.nodeDestroy(other);
}
// Amsterdam has SLOTNUM (EIP-7843) and logs plain transfers (EIP-7708). Osaka has neither.
// Simulation, mining, and tracing must agree on which rules apply.
for (const [hardfork, amsterdam] of [['osaka', false], ['amsterdam', true]]) {
  const handle = native.nodeCreate(JSON.stringify({ hardfork }));
  try {
    const [from] = rpc('eth_accounts', [], handle).result;
    const mine = (tx) => {
      const hash = rpc('eth_sendTransaction', [{ from, gas: '0x30d40', ...tx }], handle).result;
      assert.equal(rpc('evm_mine', [], handle).error, undefined);
      return rpc('eth_getTransactionReceipt', [hash], handle).result;
    };
    assert.equal(rpc('anvil_setCode', [address, '0x4b5000'], handle).error, undefined); // SLOTNUM POP STOP
    assert.equal(rpc('eth_call', [{ from, to: address }, 'latest'], handle).error === undefined, amsterdam);
    const estimate = rpc('eth_estimateGas', [{ from, to: address }], handle);
    if (amsterdam) assert.equal(Number(estimate.result), 15004);
    const slotnum = mine({ to: address });
    assert.equal(slotnum.status, amsterdam ? '0x1' : '0x0');
    assert.equal(Number(slotnum.gasUsed), amsterdam ? 15004 : 200000);
    const trace = rpc('debug_traceTransaction', [slotnum.transactionHash], handle).result;
    assert.deepEqual([trace.failed, trace.gas], [!amsterdam, Number(slotnum.gasUsed)]);

    // Creating the recipient costs 120 * 1530 state gas in Amsterdam (EIP-2780, EIP-8037).
    const absent = '0x' + '0'.repeat(36) + 'beed';
    const created = amsterdam ? 204600 : 21000;
    assert.equal(Number(rpc('eth_estimateGas', [{ from, to: absent, value: '0x1' }], handle).result), created);
    if (amsterdam) {
      const short = mine({ to: absent, value: '0x1', gas: '0x31f37' }); // 204,599
      assert.deepEqual([short.status, Number(short.gasUsed), short.logs.length], ['0x0', 204599, 0]);
    }
    const creation = mine({ to: absent, value: '0x1', gas: '0x31f38' }); // 204,600
    assert.deepEqual([creation.status, Number(creation.gasUsed)], ['0x1', created]);

    assert.equal(rpc('anvil_setBalance', ['0x' + '0'.repeat(36) + 'beef', '0x1'], handle).error, undefined);
    const transfer = mine({ to: '0x' + '0'.repeat(36) + 'beef', value: '0x1' });
    assert.equal(transfer.status, '0x1');
    assert.equal(Number(transfer.gasUsed), 21000);
    assert.deepEqual(transfer.logs.map((log) => log.address), amsterdam ? ['0x' + 'f'.repeat(39) + 'e'] : []);
  } finally {
    native.nodeDestroy(handle);
  }
}
const amsterdamNode = native.nodeCreate('{"hardfork":"amsterdam"}');
try {
  require('./amsterdam-gas.cjs')(json => native.nodeRpc(amsterdamNode, json));
  require('./point-evaluation.cjs')(json => native.nodeRpc(amsterdamNode, json));
} finally {
  native.nodeDestroy(amsterdamNode);
}
assert.throws(() => native.nodeRpc(node, '{}'), /closed/);
native.nodeDestroy(node);
console.log('native execution smoke passed');

// rpcAsync: fork reads against an upstream served by this same process. The
// sync nodeRpc would deadlock here because the mock needs the event loop.
const FORK_BLOCK = 0x10;
const FORKED_ADDRESS = '0x00000000000000000000000000000000000f0a2c';
const FORKED_BALANCE = '0xde0b6b3a7640000';
const zero32 = '0x' + '0'.repeat(64);
function mockResult(method, params) {
  const hex = (n) => '0x' + n.toString(16);
  switch (method) {
    case 'eth_chainId': return hex(31337);
    case 'net_version': return '31337';
    case 'eth_blockNumber': return hex(FORK_BLOCK);
    case 'eth_getBlockByNumber':
    case 'eth_getBlockByHash': {
      const number = method === 'eth_getBlockByNumber' && /^0x[0-9a-f]+$/i.test(params[0]) ? Number(params[0]) : FORK_BLOCK;
      return {
        number: hex(number), hash: '0x' + (number + 1).toString(16).padStart(64, '0'),
        parentHash: '0x' + number.toString(16).padStart(64, '0'), timestamp: hex(1700000000 + number * 12),
        gasLimit: hex(30000000), gasUsed: '0x0', baseFeePerGas: hex(1000000000), miner: '0x' + '0'.repeat(40),
        difficulty: '0x0', mixHash: zero32, nonce: '0x0000000000000000', stateRoot: zero32,
        transactionsRoot: zero32, receiptsRoot: zero32, sha3Uncles: zero32, logsBloom: '0x' + '0'.repeat(512),
        extraData: '0x', size: '0x0', totalDifficulty: '0x0', uncles: [], transactions: [],
        withdrawals: [], withdrawalsRoot: zero32, blobGasUsed: '0x0', excessBlobGas: '0x0', parentBeaconBlockRoot: zero32,
      };
    }
    case 'eth_getBalance': return String(params[0]).toLowerCase() === FORKED_ADDRESS ? FORKED_BALANCE : '0x0';
    case 'eth_getTransactionCount': return '0x0';
    case 'eth_getCode': return '0x';
    case 'eth_getStorageAt': return zero32;
    default: return undefined; // eth_getProof included: forces the scalar fallback
  }
}
function startMockUpstream() {
  const seen = [];
  const answer = (call) => {
    seen.push(call.method);
    const result = mockResult(call.method, call.params ?? []);
    return result === undefined
      ? { jsonrpc: '2.0', id: call.id, error: { code: -32601, message: 'Method not found' } }
      : { jsonrpc: '2.0', id: call.id, result };
  };
  const server = http.createServer((req, res) => {
    let body = '';
    req.on('data', (chunk) => { body += chunk; });
    req.on('end', () => {
      const parsed = JSON.parse(body);
      const reply = Array.isArray(parsed) ? parsed.map(answer) : answer(parsed);
      // Delay so the async request stays in flight while the test probes it.
      setTimeout(() => {
        res.writeHead(200, { 'content-type': 'application/json' });
        res.end(JSON.stringify(reply));
      }, 20);
    });
  });
  return new Promise((resolve) => server.listen(0, '127.0.0.1', () => resolve({ server, seen })));
}

async function asyncSmoke() {
  const { server, seen } = await startMockUpstream();
  const url = `http://127.0.0.1:${server.address().port}`;
  const forked = native.nodeCreate('{"chain_id":31337}');
  const call = (method, params = []) => JSON.stringify({ jsonrpc: '2.0', id: 1, method, params });
  const rpcAsync = async (method, params, handle = forked) => JSON.parse(await native.nodeRpcAsync(handle, call(method, params)));
  try {
    assert.equal(typeof native.nodeRpcAsync, 'function');
    const reset = await rpcAsync('anvil_reset', [{ forking: { jsonRpcUrl: url, blockNumber: FORK_BLOCK } }]);
    assert.equal(reset.error, undefined, JSON.stringify(reset.error));

    // Busy guard: one in-flight request per node, deterministic because the
    // flag is set before nodeRpcAsync returns.
    const pending = native.nodeRpcAsync(forked, call('eth_getBalance', [FORKED_ADDRESS, 'latest']));
    assert.ok(pending instanceof Promise);
    assert.throws(() => native.nodeRpc(forked, call('eth_chainId')), { code: 'ZEVM_BUSY', message: /busy with an in-flight rpcAsync/ });
    assert.throws(() => native.nodeRpcAsync(forked, call('eth_chainId')), { code: 'ZEVM_BUSY' });
    const balance = JSON.parse(await pending);
    assert.equal(balance.error, undefined, JSON.stringify(balance.error));
    assert.equal(balance.result, FORKED_BALANCE);
    assert.ok(seen.includes('eth_getBalance') || seen.includes('eth_getProof'), `upstream saw ${seen.join(',')}`);

    // Same results and error contract as the sync path.
    assert.equal(JSON.parse(native.nodeRpc(forked, call('eth_chainId'))).result, '0x7a69');
    assert.equal((await rpcAsync('eth_chainId')).result, '0x7a69');
    assert.equal(await native.nodeRpcAsync(forked, JSON.stringify({ jsonrpc: '2.0', method: 'eth_chainId', params: [] })), null);
    assert.equal(JSON.parse(await native.nodeRpcAsync(forked, '{')).error.code, -32700);
    assert.throws(() => native.nodeRpcAsync(forked, 42), /expected a string/);
    assert.equal((await rpcAsync('eth_chainId')).result, '0x7a69');

    // Both resource constructors can run an init hook before returning.
    const attempted = new Map();
    const hook = createHook({
      init(_id, type) {
        if (!['PROMISE', 'zevm.nodeRpcAsync'].includes(type) || attempted.has(type)) return;
        attempted.set(type, undefined);
        try {
          native.nodeRpcAsync(forked, call('eth_chainId'));
        } catch (error) {
          attempted.set(type, error.code);
        }
      },
    });
    hook.enable();
    let hooked;
    try {
      hooked = native.nodeRpcAsync(forked, call('eth_chainId'));
    } finally {
      hook.disable();
    }
    assert.equal(JSON.parse(await hooked).result, '0x7a69');
    assert.equal(attempted.get('PROMISE'), 'ZEVM_BUSY');
    assert.equal(attempted.get('zevm.nodeRpcAsync'), 'ZEVM_BUSY');

    // close() during an in-flight request defers the destroy to completion.
    const other = '0x00000000000000000000000000000000000f0a2d';
    const inflight = native.nodeRpcAsync(forked, call('eth_getBalance', [other, 'latest']));
    native.nodeDestroy(forked);
    assert.throws(() => native.nodeRpc(forked, call('eth_chainId')), /closed/);
    assert.throws(() => native.nodeRpcAsync(forked, call('eth_chainId')), /closed/);
    assert.equal(JSON.parse(await inflight).result, '0x0');
    assert.throws(() => native.nodeRpc(forked, call('eth_chainId')), /closed/);
    native.nodeDestroy(forked);

    // GC path: drop the only JS reference while a request is in flight.
    let dropped = native.nodeCreate('{}');
    const orphan = native.nodeRpcAsync(dropped, call('eth_chainId'));
    dropped = undefined;
    if (typeof global.gc === 'function') global.gc();
    assert.equal(JSON.parse(await orphan).result, '0x7a69');
  } finally {
    native.nodeDestroy(forked);
    await new Promise((resolve) => server.close(resolve));
  }
  console.log('native rpcAsync smoke passed');
}

function flatLsmFullClientSmoke() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'zevm-napi-flat-lsm-'));
  const target = '0x000000000000000000000000000000000000c0de';
  const cfg = JSON.stringify({
    chain_id: 31337,
    datadir: dir,
    storage_engine: 'flat_lsm',
    cache_mb: 32,
    history_retention: 64,
    allow_engine_methods: true,
  });
  const call = (handle, method, params = []) =>
    JSON.parse(native.nodeRpc(handle, JSON.stringify({ jsonrpc: '2.0', id: 1, method, params })));
  try {
    const first = native.nodeCreate(cfg);
    try {
      const stats = call(first, 'zevm_storageStats').result;
      assert.equal(stats.storageEngine, 'flat_lsm');
      assert.equal(call(first, 'anvil_setBalance', [target, '0x1234']).error, undefined);
      assert.equal(call(first, 'evm_mine').error, undefined);
      assert.equal(call(first, 'eth_blockNumber').result, '0x1');
      assert.equal(call(first, 'eth_getBalance', [target, 'latest']).result, '0x1234');
      assert.ok(Array.isArray(call(first, 'engine_exchangeCapabilities', [[]]).result));
      // One node owns a datadir: a second handle is refused with either engine.
      for (const engine of ['flat_lsm', 'legacy_disk']) {
        const second = JSON.stringify({ ...JSON.parse(cfg), storage_engine: engine });
        assert.throws(() => native.nodeCreate(second), { code: 'ZEVM_INIT_FAILED' });
      }
      assert.equal(call(first, 'eth_blockNumber').result, '0x1');
    } finally {
      native.nodeDestroy(first);
    }

    // Cold reopen against the same flat_lsm datadir verifies O(1) reopen + durable state!
    const reopened = native.nodeCreate(cfg);
    try {
      assert.equal(call(reopened, 'eth_blockNumber').result, '0x1');
      assert.equal(call(reopened, 'eth_getBalance', [target, 'latest']).result, '0x1234');
      assert.equal(call(reopened, 'zevm_storageStats').result.storageEngine, 'flat_lsm');
    } finally {
      native.nodeDestroy(reopened);
    }
    console.log('native flat_lsm full-client cold-reopen smoke passed');
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

flatLsmFullClientSmoke();
const storageHistory = require('./storage-history.cjs');
for (const engine of ['legacy_disk', 'flat_lsm']) {
  storageHistory.recover(native, engine);
  storageHistory.exclusion(native, path.resolve(process.argv[2]), engine);
}
storageHistory.damagedBatch(native);
// Exercise the public SDK against the exact addon being qualified.
require('node:child_process').execFileSync(process.execPath, [path.join(__dirname, 'dev-state-smoke.mjs')], {
  env: { ...process.env, ZEVM_NATIVE_PATH: path.resolve(process.argv[2]) },
  stdio: 'inherit',
});
asyncSmoke().catch((err) => {
  console.error(err);
  process.exitCode = 1;
});
