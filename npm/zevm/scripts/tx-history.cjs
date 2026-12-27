// Historical managed transaction regressions through the real native addon.
'use strict';
const assert = require('node:assert/strict');
const hex = n => '0x' + n.toString(16);
const to = '0x' + '32'.repeat(20);
const fees = { gas: '0x5208', gasPrice: '0x77359400' };

function withNode(native, config, test) {
  const node = native.nodeCreate(JSON.stringify(config));
  let id = 0;
  function call(method, ...params) {
    const response = JSON.parse(native.nodeRpc(node, JSON.stringify({ id: ++id, jsonrpc: '2.0', method, params })));
    assert.equal(response.id, id);
    return response;
  }
  function ok(method, ...params) {
    const response = call(method, ...params);
    assert.equal(response.error, undefined, method + ' ' + JSON.stringify(response.error));
    assert.ok('result' in response);
    return response.result;
  }
  try {
    ok('evm_setAutomine', false);
    const [from] = ok('eth_accounts');
    return test({ call, ok, from });
  } finally {
    native.nodeDestroy(node);
  }
}

// a877341: managed send and sign must choose the same envelope across EIP-155.
function forkBoundary(native, hardfork, protectedFork) {
  const chainId = 5;
  withNode(native, { hardfork, chain_id: chainId }, ({ ok, from }) => {
    for (const amount of [1, 127, 128, 256]) {
      const tx = { from, to, ...fees, value: hex(amount) };
      const raw = ok('eth_signTransaction', tx);
      const hash = ok('eth_sendTransaction', tx);
      assert.equal(hash, ok('web3_sha3', raw), hardfork);
      ok('evm_mine');
      const mined = ok('eth_getTransactionByHash', hash);
      const base = protectedFork ? chainId * 2 + 35 : 27;
      assert.ok([base, base + 1].includes(Number(mined.v)), hardfork + ' v=' + mined.v);
      assert.equal(mined.from.toLowerCase(), from.toLowerCase());
      assert.equal(mined.value, hex(amount));
    }
  });
}

// 2b6f40e: same sender and original nonce determine the attempted CREATE address.
// A successful twin deployment gives the reference independently of the failed receipt.
function createSequence(native, revert) {
  return withNode(native, { hardfork: 'cancun' }, ({ ok, from }) => {
    const addresses = [];
    for (let nonce = 0; nonce < 6; nonce++) {
      const data = revert ? '0x60006000fd' : '0x600160005360016000f3';
      const hash = ok('eth_sendTransaction', { from, data, gas: '0x186a0' });
      ok('evm_mine');
      const receipt = ok('eth_getTransactionReceipt', hash);
      assert.equal(receipt.status, revert ? '0x0' : '0x1');
      assert.match(receipt.contractAddress, /^0x[0-9a-f]{40}$/i);
      assert.equal(ok('eth_getCode', receipt.contractAddress, 'latest'), revert ? '0x' : '0x01');
      assert.equal(ok('eth_getTransactionCount', from, 'latest'), hex(nonce + 1));
      addresses.push(receipt.contractAddress);
    }
    assert.equal(new Set(addresses).size, addresses.length);
    return addresses;
  });
}

// 49c2623, 2059801 (#30, #55). Rejections leave no nonce reservation or balance change.
function rejected(native) {
  withNode(native, { hardfork: 'cancun' }, ({ ok, call, from }) => {
    const tx = { from, to, ...fees };
    const signed = ok('eth_signTransaction', tx);
    ok('eth_sendTransaction', tx);
    ok('evm_mine');
    assert.deepEqual(call('eth_sendRawTransaction', signed).error, { code: -32000, message: 'nonce too low' });
    const max = (1n << 256n) - 1n;
    ok('anvil_setBalance', from, hex(max));
    let seed = 0x49c2623;
    for (let i = 0; i < 32; i++) {
      seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
      for (const [fields, message] of [
        [{ nonce: '0x0' }, 'nonce too low'],
        [{ gas: hex(1 + seed % 20999) }, 'intrinsic gas too low'],
        [{ value: hex(max - BigInt(seed)) }, 'insufficient funds for gas * price + value'],
        [{ gasPrice: hex(max - BigInt(seed)) }, 'insufficient funds for gas * price + value'],
      ]) {
        assert.deepEqual(call('eth_sendTransaction', { ...tx, ...fields }).error, { code: -32000, message });
      }
      assert.equal(ok('eth_getTransactionCount', from, 'pending'), '0x1');
      assert.equal(ok('eth_getBalance', from, 'latest'), hex(max));
    }
  });
}

// EIP-7825. The per-transaction admission cap begins in Osaka, independently
// of the larger block budget (fb1e567, eea770e).
function gasCap(native, hardfork) {
  withNode(native, { hardfork }, ({ ok, call, from }) => {
    const cap = 1 << 24;
    for (const delta of [-1, 0, 1, 257, 8192]) {
      const tx = { from, to, ...fees, gas: hex(cap + delta) };
      const response = call('eth_sendTransaction', tx);
      if (hardfork === 'osaka' && delta > 0) {
        assert.equal(response.error.code, -32000);
        assert.match(response.error.message, /Osaka cap/);
      } else {
        assert.match(response.result, /^0x[0-9a-f]{64}$/i);
        ok('evm_mine');
        assert.equal(ok('eth_getTransactionReceipt', response.result).status, '0x1');
      }
    }
  });
}

module.exports = { forkBoundary, createSequence, rejected, gasCap };
