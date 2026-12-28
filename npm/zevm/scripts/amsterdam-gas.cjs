const assert = require('node:assert/strict');

// Amsterdam gas on a node created with { hardfork: 'amsterdam' }. The native addon and the
// WASM reactor both run this file, so each must produce these exact amounts.
module.exports = (send) => {
  const reply = (method, params = []) => JSON.parse(send(JSON.stringify({ jsonrpc: '2.0', id: 1, method, params })));
  const rpc = (method, params) => {
    const { error, result } = reply(method, params);
    assert.equal(error, undefined, `${method}: ${error?.message}`);
    return result;
  };
  const [from] = rpc('eth_accounts');
  const mine = (tx) => {
    const hash = rpc('eth_sendTransaction', [{ from, ...tx }]);
    rpc('evm_mine');
    return rpc('eth_getTransactionReceipt', [hash]);
  };
  // A full-size contract needs more gas than one block holds by default.
  rpc('evm_setBlockGasLimit', ['0x3938700']); // 60,000,000

  // PUSH2 24576, PUSH0, RETURN deploys 24,576 zero bytes. Intrinsic: 24,000 + 68 calldata +
  // 2 init code. Execution: 5 + 3,456 memory. Deposit: 6 per word. State: 1,530 for each of
  // 120 account bytes and 24,576 code bytes.
  const data = '0x6160005ff3';
  const total = 24_070 + 3_461 + 6 * 768 + (120 + 24_576) * 1_530;
  assert.equal(Number(rpc('eth_estimateGas', [{ from, data }])), total);
  const deployed = mine({ data, gas: '0x' + total.toString(16) });
  assert.equal(deployed.status, '0x1');
  assert.equal(Number(deployed.gasUsed), total);
  assert.equal(rpc('eth_getCode', [deployed.contractAddress, 'latest']), '0x' + '00'.repeat(24_576));
  // Regular gas alone, at its cap of 2^24, cannot pay for the state.
  const capped = mine({ data, gas: '0x1000000' });
  assert.deepEqual([capped.status, Number(capped.gasUsed)], ['0x0', 16_777_216]);

  // PUSH1 1, PUSH1 0, SSTORE: 15,000 for a call without value, 6, 12,100 regular, 64 bytes of state.
  const target = '0x' + '0'.repeat(36) + 'c0de';
  rpc('anvil_setCode', [target, '0x6001600055']);
  const stored = mine({ to: target, gas: '0x30d40' });
  assert.deepEqual([stored.status, Number(stored.gasUsed)], ['0x1', 15_006 + 12_100 + 64 * 1_530]);
  // A transfer to oneself pays the base charge only.
  assert.equal(Number(mine({ to: from, value: '0x1', gas: '0x5208' }).gasUsed), 12_000);
};
