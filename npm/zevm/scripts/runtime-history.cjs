// Shared native and WASM regression corpus, on an isolated fresh node.
'use strict';
const assert = require('node:assert/strict');
const target = '0x' + '00'.repeat(18) + 'c0de';
const consoleTarget = '0x000000000000000000636f6e736f6c652e6c6f67';
const hex = n => '0x' + n.toString(16);
const word = n => '0x' + n.toString(16).padStart(64, '0');

function runtimeHistory(send) {
  let id = 0;
  function rpc(method, ...params) {
    const reply = JSON.parse(send(JSON.stringify({ jsonrpc: '2.0', id: ++id, method, params })));
    assert.equal(reply.id, id);
    assert.equal(reply.error, undefined, method + ': ' + JSON.stringify(reply.error));
    return reply.result;
  }
  let seed = 0x5793659;
  function random() {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    return seed;
  }

  // 5793659. Exercise the real journal and the public snapshot handle map.
  const snapshots = [];
  for (let i = 0; i < 70; i++) {
    const balance = hex(random());
    const storage = word(random());
    rpc('anvil_setBalance', target, balance);
    rpc('anvil_setStorageAt', target, '0x0', storage);
    const snapshot = rpc('evm_snapshot');
    assert.equal(snapshot, hex(i + 1));
    snapshots.push({ snapshot, balance, storage });
  }
  for (const { snapshot } of snapshots.slice(0, 6)) assert.equal(rpc('evm_revert', snapshot), false);
  const check = index => {
    assert.equal(rpc('eth_getBalance', target, 'latest'), snapshots[index].balance);
    assert.equal(rpc('eth_getStorageAt', target, '0x0', 'latest'), snapshots[index].storage);
  };
  check(69);
  for (const index of [61, 48, 17, 6]) {
    assert.equal(rpc('evm_revert', snapshots[index].snapshot), true);
    assert.equal(rpc('evm_revert', snapshots[index].snapshot), false);
    assert.equal(rpc('evm_revert', snapshots[index + 1].snapshot), false);
    check(index);
  }

  // 11cb316 and 4547857. Signing and access-list probes must not append,
  // internal estimation must not duplicate, and a drain consumes exactly once.
  const [from] = rpc('eth_accounts');
  const drain = () => rpc('tevm_drainConsoleLogs');
  assert.deepEqual(drain(), []);
  for (const opcode of ['f1', 'fa']) {
    const code = '0x36600060003760006000366000' + (opcode === 'f1' ? '6000' : '') +
      '73' + consoleTarget.slice(2) + '5a' + opcode + '60005260206000f3';
    rpc('anvil_setCode', target, code);
    for (let i = 0; i < 6; i++) {
      const data = '0x' + random().toString(16).padStart(8, '0') + 'ab'.repeat(random() % 65);
      const tx = { from, to: target, data };
      const direct = '0x1234' + data.slice(2);
      assert.equal(rpc('eth_call', { from, to: consoleTarget, data: direct }, 'latest'), '0x');
      assert.equal(rpc('eth_call', tx, 'latest'), word(1));
      rpc('eth_signTransaction', tx);
      rpc('eth_createAccessList', tx);
      assert.ok(Number(rpc('eth_estimateGas', tx)) > 21000);
      assert.deepEqual(drain(), [direct, data, data]);
      const hash = rpc('eth_sendTransaction', tx);
      assert.equal(rpc('eth_getTransactionReceipt', hash).status, '0x1');
      assert.deepEqual(drain(), [data]);
      assert.deepEqual(drain(), []);
    }
  }
  console.log('Snapshot eviction, rollback and console capture passed (' + id + ' RPCs)');
}
module.exports = runtimeHistory;
