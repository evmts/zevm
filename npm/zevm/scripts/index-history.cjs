'use strict';
const assert = require('node:assert/strict');
const target = '0x' + '00'.repeat(18) + 'c0de';
const topic = '0x' + '00'.repeat(31) + '2a';

module.exports = function indexHistory(send) {
  let id = 0;
  function request(method, ...params) {
    const result = JSON.parse(send(JSON.stringify({ jsonrpc: '2.0', id: ++id, method, params })));
    assert.equal(result.id, id);
    return result;
  }
  function ok(method, ...params) {
    const reply = request(method, ...params);
    assert.equal(reply.error, undefined, method + ': ' + JSON.stringify(reply.error));
    return reply.result;
  }
  const [from] = ok('eth_accounts');
  const transfer = { from, to: target, value: '0x1', gas: '0x5208', gasPrice: '0x2540be400' };

  // #56. A block at max u64 has no valid successor. Both submission
  // paths admit a valid transaction before the mining pass must fail.
  const snapshot = ok('evm_snapshot');
  assert.equal(ok('evm_setNextBlockTimestamp', '0xffffffffffffffff'), true);
  assert.equal(ok('evm_mine'), true);
  const block = ok('eth_getBlockByNumber', 'latest', false);
  assert.equal(block.timestamp, '0xffffffffffffffff');
  const raw = ok('eth_signTransaction', transfer);
  for (const [method, input] of [['eth_sendTransaction', transfer], ['eth_sendRawTransaction', raw]]) {
    const reply = request(method, input);
    assert.equal(reply.error.code, -32603);
    assert.ok(!('result' in reply));
    assert.equal(ok('eth_getTransactionCount', from, 'pending'), '0x0');
    assert.equal(ok('eth_getTransactionCount', from, 'latest'), '0x0');
    assert.equal(ok('eth_getBalance', target, 'latest'), '0x0');
    assert.equal(ok('eth_getBlockByNumber', 'latest', false).hash, block.hash);
  }
  assert.equal(ok('evm_revert', snapshot), true);
  const retried = ok('eth_sendRawTransaction', raw);
  assert.equal(ok('eth_getTransactionReceipt', retried).status, '0x1');
  assert.equal(ok('eth_getBalance', target, 'latest'), '0x1');

  // #53 and 75ec7af. LOG0 and LOG1 in the same receipt must remain
  // distinguishable when the compiled filter contains only wildcards.
  assert.equal(ok('anvil_setCode', target, '0x60006000a0602a60006000a100'), true);
  const read = (topics) => ok('eth_getLogs', { address: target, fromBlock: 'earliest', toBlock: 'latest', topics });
  const all = [];
  let seed = 0xe49cb5d;
  for (let step = 0; step < 12; step++) {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    const marker = ok('evm_snapshot');
    const hash = ok('eth_sendTransaction', { from, to: target, gas: '0x186a0', data: '0x' + seed.toString(16).padStart(8, '0') });
    const receipt = ok('eth_getTransactionReceipt', hash);
    assert.equal(receipt.status, '0x1');
    assert.deepEqual(receipt.logs.map(log => log.topics), [[], [topic]]);
    assert.deepEqual(ok('eth_getLogs', { blockHash: receipt.blockHash }), receipt.logs);
    assert.deepEqual(ok('eth_getBlockReceipts', receipt.blockNumber), [receipt]);
    if (step % 3 === 1) {
      assert.equal(ok('evm_revert', marker), true);
      assert.equal(ok('eth_getTransactionReceipt', hash), null);
    } else {
      all.push(...receipt.logs);
    }
    assert.deepEqual(read([]), all);
    assert.deepEqual(read([null]), all.filter(log => log.topics.length === 1));
    assert.deepEqual(read([null, null]), []);
  }
  console.log('Automining, receipt and log rollback regressions passed (' + id + ' calls)');
};
