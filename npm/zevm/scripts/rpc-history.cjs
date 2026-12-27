// Shared by the Node addon and browser reactor. Always start on a fresh local chain.
'use strict';
const assert = require('node:assert/strict');
const hex = value => '0x' + value.toString(16);
const target = '0x' + '07'.repeat(20);
const envelope = (id, method, params = []) => ({ jsonrpc: '2.0', id, method, params });

function harness(send) {
  let id = 0;
  const raw = value => JSON.parse(send(JSON.stringify(value)));
  const call = (method, ...params) => {
    const response = raw(envelope(++id, method, params));
    assert.equal(response.id, id);
    assert.equal(response.jsonrpc, '2.0');
    return response;
  };
  function ok(method, ...params) {
    const reply = call(method, ...params);
    assert.equal(reply.error, undefined, method + ': ' + JSON.stringify(reply.error));
    assert.ok('result' in reply);
    return reply.result;
  }
  let seed = 0x2059801;
  const random = n => {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    return Math.floor(seed / 2 ** 32 * n);
  };
  return { raw, call, ok, random };
}

// #28, #34, #44, #48 (2059801). Rejected writes must leave the previous value intact.
function quantities({ call, ok, random }) {
  for (let i = 0; i < 32; i++) {
    const value = hex(random(2 ** 32));
    const set = ['zevm_setBalance', 'anvil_setBalance', 'hardhat_setBalance'][i % 3];
    assert.equal(ok(set, target, value), true);
    for (const bad of [-1 - random(2 ** 30), '0x0' + value.slice(2), '-' + value, '0x']) {
      assert.equal(call(set, target, bad).error?.code, -32602, set + ' ' + bad);
      assert.equal(ok('eth_getBalance', target, 'latest'), value);
    }
    const slot = hex(i);
    const word = '0x' + value.slice(2).padStart(64, '0');
    ok('anvil_setStorageAt', target, slot, word);
    assert.equal(ok('eth_getStorageAt', target, slot, 'latest'), word);
    assert.equal(ok('eth_getStorageAt', target, '0x' + slot.slice(2).padStart(64, '0'), 'latest'), word);
  }
}

// #33, #35, #39, #40. Clamp against the selected block, not the current head.
function history({ ok, call, random }) {
  for (const name of ['evm_mine', 'hardhat_mine', 'zevm_mine', 'anvil_mine']) {
    const before = Number(ok('eth_blockNumber'));
    assert.equal(ok(name), true);
    assert.equal(ok('eth_blockNumber'), hex(before + 1));
  }
  const blocks = Array.from({ length: 5 }, (_, i) => ok('eth_getBlockByNumber', hex(i), false));
  for (const block of blocks.slice(1)) {
    assert.equal(block.difficulty, '0x0');
    assert.ok(!('totalDifficulty' in block)); // cfd10a9, then execution-apis (621f492)
    assert.deepEqual(block.transactions, []);
  }
  assert.equal(call('eth_feeHistory', '0x0', 'latest').error?.code, -32602);
  for (let i = 0; i < 64; i++) {
    const newest = random(blocks.length);
    const count = [1, 2, 4, 5, 1025, 0xffffffff][random(6)];
    const start = Math.max(0, newest + 1 - count);
    const expected = blocks.slice(start, newest + 1);
    const result = ok('eth_feeHistory', hex(count), hex(newest), [0, 50, 100]);
    assert.equal(result.oldestBlock, hex(start));
    assert.equal(result.baseFeePerGas.length, expected.length + 1);
    assert.deepEqual(result.baseFeePerGas.slice(0, -1), expected.map(b => b.baseFeePerGas));
    assert.deepEqual(result.gasUsedRatio, expected.map(() => 0));
    assert.deepEqual(result.reward, expected.map(() => ['0x0', '0x0', '0x0']));
  }
}

// #29, #32, #36–38. f0d7ea8 restored pending visibility with null block references.
// e891cf6 made the pending nonce account for transactions still in the pool.
function transactions({ ok, random }) {
  assert.equal(ok('evm_setAutomine', false), true);
  const [from] = ok('eth_accounts');
  const pending = ok('eth_newPendingTransactionFilter');
  const mined = ok('eth_newBlockFilter');
  ok('anvil_setCode', target, '0x60006000a000'); // LOG0, STOP
  for (let i = 0; i < 8; i++) {
    const hash = ok('eth_sendTransaction', { from, to: target, value: hex(random(65536)) });
    assert.equal(ok('eth_getTransactionCount', from, 'latest'), hex(i));
    assert.equal(ok('eth_getTransactionCount', from, 'pending'), hex(i + 1));
    assert.deepEqual(ok('eth_getFilterChanges', pending), [hash]);
    assert.deepEqual(ok('eth_getFilterChanges', pending), []);
    const queued = ok('eth_getTransactionByHash', hash);
    for (const key of ['blockNumber', 'blockHash', 'transactionIndex']) assert.equal(queued[key], null);
    assert.ok(!('blockTimestamp' in queued));
    assert.equal(ok('eth_getTransactionReceipt', hash), null);
    assert.equal(ok('evm_mine'), true);
    const block = ok('eth_getBlockByNumber', 'latest', true);
    assert.deepEqual(ok('eth_getFilterChanges', mined), [block.hash]);
    assert.deepEqual(ok('eth_getFilterChanges', mined), []);
    const tx = ok('eth_getTransactionByHash', hash);
    const receipt = ok('eth_getTransactionReceipt', hash);
    assert.equal(receipt.transactionHash, hash);
    assert.equal(receipt.logs.length, 1);
    assert.equal(tx.hash, hash);
    assert.equal(tx.blockHash, block.hash);
    assert.equal(tx.blockNumber, block.number);
    assert.equal(tx.transactionIndex, '0x0');
    assert.deepEqual(block.transactions, [tx]);
    for (const item of [tx, receipt, ...receipt.logs]) assert.ok(!('blockTimestamp' in item));
    for (const [key, selector] of [['Hash', block.hash], ['Number', block.number]]) {
      assert.equal(ok('eth_getBlockTransactionCountBy' + key, selector), '0x1');
      assert.deepEqual(ok('eth_getTransactionByBlock' + key + 'AndIndex', selector, '0x0'), tx);
      assert.equal(ok('eth_getTransactionByBlock' + key + 'AndIndex', selector, hex(1 + random(128))), null);
      assert.deepEqual(ok('eth_getBlockReceipts', selector), [receipt]);
    }
    assert.deepEqual(ok('eth_getLogs', { address: target }), receipt.logs);
    assert.equal(ok('eth_getLogs', { fromBlock: 'earliest', toBlock: 'pending', address: target }).length, i + 1);
  }
  for (const filter of [pending, mined]) assert.equal(ok('eth_uninstallFilter', filter), true);
}

// 9997720 and 2e2b45d. A nested batch must produce one error without dispatching its contents.
function notifications({ raw, ok, random }) {
  const valid = envelope(undefined, 'eth_chainId');
  assert.equal(raw(valid), null);
  const changes = envelope(8, 'zevm_setBalance', [target, '0x777']);
  const before = ok('eth_getBalance', target, 'latest');
  const bad = [null, {}, [], [changes], [changes, changes], { jsonrpc: '2.0', method: 0 },
    { method: 'eth_chainId' }, { jsonrpc: '1.0', method: 'eth_chainId' }];
  for (const input of bad) {
    const replies = raw([input]);
    assert.equal(replies?.length, 1, JSON.stringify(input) + ' must produce one error');
    const [reply] = replies;
    assert.equal(reply.id, null);
    assert.equal(reply.error.code, -32600);
  }
  for (let i = 0; i < 64; i++) {
    const count = i === 0 ? 256 : 1 + random(32);
    const batch = Array.from({ length: count }, (_, id) => {
      const pick = random(bad.length + 2);
      return pick === bad.length ? valid : pick > bad.length ? envelope(id, 'eth_chainId') : bad[pick];
    });
    const expected = batch.filter(item => item !== valid);
    const replies = raw(batch);
    if (!expected.length) {
      assert.equal(replies, null);
      continue;
    }
    assert.equal(replies.length, expected.length);
    expected.forEach((input, index) => {
      const reply = replies[index];
      assert.equal(reply.id, input?.id ?? null);
      if (input?.id !== undefined) assert.equal(reply.result, '0x7a69');
      else assert.equal(reply.error.code, -32600);
    });
  }
  assert.equal(ok('eth_getBalance', target, 'latest'), before);
}

module.exports = function checkHistory(send) {
  const api = harness(send);
  quantities(api);
  history(api);
  transactions(api);
  notifications(api);
  console.log('RPC history: quantities, chain reads, transaction lifecycle and batch handling passed');
};
