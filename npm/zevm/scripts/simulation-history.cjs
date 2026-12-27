// Run against a fresh native addon or browser reactor.
'use strict';
const assert = require('node:assert/strict');
const word = value => '0x' + BigInt(value).toString(16).padStart(64, '0');
const quantity = n => '0x' + n.toString(16);

module.exports = function simulationHistory(send) {
  let id = 0;
  function call(method, ...params) {
    const reply = JSON.parse(send(JSON.stringify({ jsonrpc: '2.0', id: ++id, method, params })));
    assert.equal(reply.id, id);
    return reply;
  }
  function ok(method, ...params) {
    const reply = call(method, ...params);
    assert.equal(reply.error, undefined, method + ': ' + JSON.stringify(reply.error));
    return reply.result;
  }
  // #27. Non-WebSocket transports and unsupported debug tracers are
  // rejected before validating parameters specific to the unavailable API.
  for (const method of ['eth_subscribe', 'eth_unsubscribe', 'debug_traceUnknown']) {
    for (const params of [[], ['newHeads'], [{}], [1, false]]) {
      assert.equal(call(method, ...params).error.code, -32601);
    }
  }

  const accounts = ok('eth_accounts');
  function mine(tx) {
    const hash = ok('eth_sendTransaction', { gas: '0x3d090', ...tx });
    const receipt = ok('eth_getTransactionReceipt', hash);
    assert.equal(receipt.status, '0x1');
    return receipt;
  }
  // As in historical_replay_test.zig, record CALLER for empty calldata,
  // otherwise return slot zero. Deploy via a transaction so a cold replay
  // has to reconstruct the code as well as the storage.
  const code = '3615600d575f545f5260205ff35b335f5500';
  const first = mine({ from: accounts[0], data: '0x71' + code + '5f526012600ef3' });
  const to = first.contractAddress;
  assert.equal(first.blockNumber, '0x1');
  const read = { from: accounts[0], to, data: '0x01' };
  const expected = ['0x', word(0)];
  const liveEstimate = ok('eth_estimateGas', read, 'latest');
  const genesisEstimate = ok('eth_estimateGas', read, 'earliest');
  assert.ok(Number(liveEstimate) > Number(genesisEstimate));
  for (const from of accounts.slice(0, 7)) {
    const receipt = mine({ from, to });
    assert.equal(receipt.blockNumber, quantity(expected.length));
    expected.push(word(from));
    assert.equal(ok('eth_call', read, 'latest'), word(from));
  }
  const head = expected.length - 1;
  assert.ok(head >= 4);

  // #31, b9258d8. Moving the replay cache in both directions must leave
  // live state intact, including after a failed past-block call.
  let seed = 0xb9258d8;
  const sequence = [0, 1, head, 2, head - 1, 1];
  for (let i = 0; i < 32; i++) {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    sequence.push(seed % expected.length);
  }
  for (const height of sequence) {
    const selector = quantity(height);
    assert.equal(ok('eth_call', read, selector), expected[height]);
    assert.equal(ok('eth_estimateGas', read, selector), height ? liveEstimate : genesisEstimate);
    const access = ok('eth_createAccessList', read, selector);
    assert.deepEqual(access.accessList, height ? [{ address: to, storageKeys: [word(0)] }] : []);
    const override = { [to]: { code: '0x4360005260206000f3' } }; // NUMBER
    assert.equal(ok('eth_call', read, selector, override), word(height));
    assert.equal(ok('eth_call', read, 'latest'), expected[head]);
  }
  for (const method of ['eth_call', 'eth_estimateGas', 'eth_createAccessList']) {
    assert.equal(call(method, read, quantity(head + 1)).error.code, -32602);
  }
  assert.ok(call('eth_call', read, '0x2', { [to]: { code: '0x60006000fd' } }).error);
  assert.equal(ok('eth_call', read, '0x2'), expected[2]);
  assert.equal(ok('eth_call', read, 'latest'), expected[head]);

  // 04f8e0f. The MSTORE immediately after SLOAD must expose the observed
  // slot exactly when requested. Options on one trace cannot affect another.
  for (let mask = 0; mask < 8; mask++) {
    const disableStorage = !!(mask & 1), disableStack = !!(mask & 2), enableMemory = !!(mask & 4);
    const trace = ok('debug_traceCall', read, 'latest', { disableStorage, disableStack, enableMemory });
    assert.equal(trace.truncated, false);
    assert.equal(trace.failed, false);
    const step = trace.structLogs.find(entry => entry.op === 'MSTORE');
    assert.equal('storage' in step, !disableStorage);
    assert.equal('stack' in step, !disableStack);
    assert.equal('memory' in step, enableMemory);
    if (!disableStorage) assert.deepEqual(step.storage, { [word(0).slice(2)]: expected[head].slice(2) });
  }
  assert.equal(ok('eth_blockNumber'), quantity(head));
  console.log('Simulation selector and trace regressions passed (' + id + ' calls)');
};
